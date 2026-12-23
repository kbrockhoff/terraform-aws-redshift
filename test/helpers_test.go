package test

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/cloudwatchlogs"
	"github.com/aws/aws-sdk-go-v2/service/redshiftdata"
	rdtypes "github.com/aws/aws-sdk-go-v2/service/redshiftdata/types"
	"github.com/aws/aws-sdk-go-v2/service/redshiftserverless"
	"github.com/gruntwork-io/terratest/modules/terraform"
	test_structure "github.com/gruntwork-io/terratest/modules/test-structure"
	"github.com/stretchr/testify/require"
)

// connectionInfo mirrors the module's connection_info output.
type connectionInfo struct {
	StableDNSName   *string `json:"stable_dns_name"`
	EndpointAddress string  `json:"endpoint_address"`
	Port            int     `json:"port"`
	DatabaseName    string  `json:"database_name"`
	WorkgroupName   string  `json:"workgroup_name"`
	NamespaceName   string  `json:"namespace_name"`
	AdminSecretArn  *string `json:"admin_secret_arn"`
}

// copiedOptions copies the repository to a temp folder so tests can run in parallel, and
// returns options for the given folder (relative to the repository root).
func copiedOptions(t *testing.T, folder string, vars map[string]interface{}) *terraform.Options {
	t.Helper()
	dir := test_structure.CopyTerraformFolderToTemp(t, "..", folder)
	opts := getBaseTerraformOptions(dir)
	opts.Vars = vars
	return opts
}

// expectingFailure drops retries so an expected error is reported at once.
func expectingFailure(opts *terraform.Options) *terraform.Options {
	c := *opts
	c.RetryableTerraformErrors = nil
	c.MaxRetries = 0
	return &c
}

var whitespace = regexp.MustCompile(`[\s│]+`)

// normalize collapses Terraform's wrapped, boxed diagnostics into one line.
func normalize(s string) string {
	return whitespace.ReplaceAllString(s, " ")
}

func awsConfig(t *testing.T) aws.Config {
	t.Helper()
	cfg, err := config.LoadDefaultConfig(context.Background())
	require.NoError(t, err)
	return cfg
}

func readConnectionInfo(t *testing.T, opts *terraform.Options) connectionInfo {
	t.Helper()
	var ci connectionInfo
	require.NoError(t, json.Unmarshal([]byte(terraform.OutputJson(t, opts, "connection_info")), &ci))
	return ci
}

func statePath(opts *terraform.Options) string {
	return filepath.Join(opts.TerraformDir, "terraform.tfstate")
}

// eventually polls fn until it returns true or the timeout passes.
func eventually(t *testing.T, timeout, every time.Duration, what string, fn func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		if fn() {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out after %s waiting for %s", timeout, what)
		}
		time.Sleep(every)
	}
}

// sqlResult is the outcome of a Data API call.
type sqlResult struct {
	Status string
	Error  string
	Rows   [][]string
}

// runSQL runs statements through the Data API in one session. With secretArn empty it
// authenticates as the caller's IAM identity.
func runSQL(t *testing.T, cfg aws.Config, ci connectionInfo, secretArn string, sqls ...string) sqlResult {
	t.Helper()
	ctx := context.Background()
	client := redshiftdata.NewFromConfig(cfg)
	var id *string
	if len(sqls) == 1 {
		in := &redshiftdata.ExecuteStatementInput{WorkgroupName: aws.String(ci.WorkgroupName), Database: aws.String(ci.DatabaseName), Sql: aws.String(sqls[0])}
		if secretArn != "" {
			in.SecretArn = aws.String(secretArn)
		}
		out, err := client.ExecuteStatement(ctx, in)
		require.NoError(t, err)
		id = out.Id
	} else {
		in := &redshiftdata.BatchExecuteStatementInput{WorkgroupName: aws.String(ci.WorkgroupName), Database: aws.String(ci.DatabaseName), Sqls: sqls}
		if secretArn != "" {
			in.SecretArn = aws.String(secretArn)
		}
		out, err := client.BatchExecuteStatement(ctx, in)
		require.NoError(t, err)
		id = out.Id
	}

	var desc *redshiftdata.DescribeStatementOutput
	eventually(t, 15*time.Minute, 2*time.Second, "Data API statement", func() bool {
		var err error
		desc, err = client.DescribeStatement(ctx, &redshiftdata.DescribeStatementInput{Id: id})
		require.NoError(t, err)
		switch desc.Status {
		case rdtypes.StatusStringFinished, rdtypes.StatusStringFailed, rdtypes.StatusStringAborted:
			return true
		}
		return false
	})

	res := sqlResult{Status: string(desc.Status), Error: aws.ToString(desc.Error)}
	if desc.Status != rdtypes.StatusStringFinished || !aws.ToBool(desc.HasResultSet) {
		return res
	}
	resultID := id
	if len(desc.SubStatements) > 0 {
		resultID = desc.SubStatements[len(desc.SubStatements)-1].Id
	}
	out, err := client.GetStatementResult(ctx, &redshiftdata.GetStatementResultInput{Id: resultID})
	require.NoError(t, err)
	for _, rec := range out.Records {
		row := make([]string, 0, len(rec))
		for _, f := range rec {
			switch v := f.(type) {
			case *rdtypes.FieldMemberStringValue:
				row = append(row, v.Value)
			case *rdtypes.FieldMemberLongValue:
				row = append(row, fmt.Sprint(v.Value))
			case *rdtypes.FieldMemberBooleanValue:
				row = append(row, fmt.Sprint(v.Value))
			case *rdtypes.FieldMemberDoubleValue:
				row = append(row, fmt.Sprint(v.Value))
			default:
				row = append(row, "")
			}
		}
		res.Rows = append(res.Rows, row)
	}
	return res
}

// logGroupHasEvents reports whether a log group received any event since start. FilterLogEvents
// can return empty pages with a next token while it scans streams, so every page is read.
func logGroupHasEvents(t *testing.T, cfg aws.Config, group string, start time.Time, pattern string) bool {
	t.Helper()
	return len(filterLogEvents(t, cfg, group, start, pattern, 1)) > 0
}

// filterLogEvents returns up to max matching messages (all of them when max is 0).
func filterLogEvents(t *testing.T, cfg aws.Config, group string, start time.Time, pattern string, max int) []string {
	t.Helper()
	in := &cloudwatchlogs.FilterLogEventsInput{LogGroupName: aws.String(group), StartTime: aws.Int64(start.UnixMilli())}
	if pattern != "" {
		in.FilterPattern = aws.String(pattern)
	}
	var messages []string
	pages := cloudwatchlogs.NewFilterLogEventsPaginator(cloudwatchlogs.NewFromConfig(cfg), in)
	for pages.HasMorePages() {
		out, err := pages.NextPage(context.Background())
		if err != nil {
			return messages
		}
		for _, e := range out.Events {
			messages = append(messages, aws.ToString(e.Message))
			if max > 0 && len(messages) >= max {
				return messages
			}
		}
	}
	return messages
}

// finalSnapshots lists snapshots the module took for a namespace on delete or replacement.
func finalSnapshots(t *testing.T, cfg aws.Config, namespace string) []string {
	t.Helper()
	out, err := redshiftserverless.NewFromConfig(cfg).ListSnapshots(context.Background(), &redshiftserverless.ListSnapshotsInput{NamespaceName: aws.String(namespace)})
	require.NoError(t, err)
	var names []string
	for _, s := range out.Snapshots {
		if strings.HasPrefix(aws.ToString(s.SnapshotName), namespace+"-final-") {
			names = append(names, aws.ToString(s.SnapshotName))
		}
	}
	return names
}

// deleteFinalSnapshots removes final snapshots a test left behind, so it stops paying for them.
func deleteFinalSnapshots(t *testing.T, cfg aws.Config, namespace string) {
	client := redshiftserverless.NewFromConfig(cfg)
	for _, name := range finalSnapshots(t, cfg, namespace) {
		if _, err := client.DeleteSnapshot(context.Background(), &redshiftserverless.DeleteSnapshotInput{SnapshotName: aws.String(name)}); err != nil {
			t.Logf("could not delete snapshot %s: %v", name, err)
		}
	}
}

var startOfTime = time.Unix(0, 0)

func containsAll(s string, parts ...string) bool {
	for _, p := range parts {
		if !strings.Contains(s, p) {
			return false
		}
	}
	return true
}
