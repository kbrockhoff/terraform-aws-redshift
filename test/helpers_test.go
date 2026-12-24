package test

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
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

// asDeployer makes the example's module providers assume TEST_DEPLOYER_ROLE_ARN when it is set,
// proving the modules/deployer policies sufficient (spec Security Validation). Fixtures and the
// test's own SDK calls keep the caller's credentials.
func asDeployer(vars map[string]interface{}) map[string]interface{} {
	if arn := os.Getenv("TEST_DEPLOYER_ROLE_ARN"); arn != "" {
		vars["deployer_role_arn"] = arn
	}
	return vars
}

// asCompleteDeployer is asDeployer for the complete example's namespaces. The deployer-role
// fixture gives them their own role (TEST_COMPLETE_DEPLOYER_ROLE_ARN) so neither role exceeds
// the default quota of 10 managed policies; without it, TEST_DEPLOYER_ROLE_ARN is used.
func asCompleteDeployer(vars map[string]interface{}) map[string]interface{} {
	if arn := os.Getenv("TEST_COMPLETE_DEPLOYER_ROLE_ARN"); arn != "" {
		vars["deployer_role_arn"] = arn
		return vars
	}
	return asDeployer(vars)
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

// transientSubmitErrors clear on their own shortly after an apply: the first call to a workgroup
// encrypted with a customer managed key creates the Data API's KMS grant, which takes a few
// seconds to propagate ("The KMS key associated with your cluster is not accessible"), and a
// usage limit created at the end of the apply leaves the workgroup MODIFYING for about a minute
// ("Redshift endpoint is not available"). The SQL executor Lambda retries the same way.
var transientSubmitErrors = []string{"AccessDeniedException", "endpoint is not available"}

// submitWithGrantRetry retries a Data API submission while it fails with a transient error.
func submitWithGrantRetry(t *testing.T, submit func() (*string, error)) (*string, error) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Minute)
	for {
		id, err := submit()
		if err == nil || !isTransientSubmitError(err) || time.Now().After(deadline) {
			return id, err
		}
		t.Logf("Data API submission failed with a transient error, retrying: %v", err)
		time.Sleep(10 * time.Second)
	}
}

func isTransientSubmitError(err error) bool {
	for _, s := range transientSubmitErrors {
		if strings.Contains(err.Error(), s) {
			return true
		}
	}
	return false
}

// waitWorkgroupAvailable waits for the workgroup to leave MODIFYING after an apply.
func waitWorkgroupAvailable(t *testing.T, cfg aws.Config, workgroup string, timeout time.Duration) {
	t.Helper()
	rs := redshiftserverless.NewFromConfig(cfg)
	eventually(t, timeout, 15*time.Second, "workgroup "+workgroup+" AVAILABLE", func() bool {
		out, err := rs.GetWorkgroup(context.Background(), &redshiftserverless.GetWorkgroupInput{WorkgroupName: aws.String(workgroup)})
		require.NoError(t, err)
		return out.Workgroup.Status == "AVAILABLE"
	})
}

// managedResources lists the module's managed resources in state. Data sources are left out: Terraform
// drops them from state when an apply or destroy stops partway.
func managedResources(t *testing.T, opts *terraform.Options) []string {
	t.Helper()
	var out []string
	for _, addr := range strings.Split(terraform.RunTerraformCommand(t, opts, "state", "list"), "\n") {
		// Only the module's resources: deletion protection guards those. The example's own
		// fixtures, such as the Lake Formation administrator's grants, sit outside the module and
		// are destroyed before the guard refuses.
		if strings.HasPrefix(addr, "module.main.") && !strings.Contains(addr, ".data.") {
			out = append(out, addr)
		}
	}
	return out
}

// waitSettled waits until the namespace and workgroup both read AVAILABLE on two consecutive
// polls, as the warehouse-ops function does. Usage limits created at the end of an apply leave
// them busy for about a minute, and snapshots or endpoints requested meanwhile fail.
func waitSettled(t *testing.T, cfg aws.Config, ci connectionInfo, timeout time.Duration) {
	t.Helper()
	rs := redshiftserverless.NewFromConfig(cfg)
	streak := 0
	eventually(t, timeout, 15*time.Second, "namespace and workgroup "+ci.WorkgroupName+" settled", func() bool {
		ns, err := rs.GetNamespace(context.Background(), &redshiftserverless.GetNamespaceInput{NamespaceName: aws.String(ci.NamespaceName)})
		require.NoError(t, err)
		wg, err := rs.GetWorkgroup(context.Background(), &redshiftserverless.GetWorkgroupInput{WorkgroupName: aws.String(ci.WorkgroupName)})
		require.NoError(t, err)
		if ns.Namespace.Status == "AVAILABLE" && wg.Workgroup.Status == "AVAILABLE" {
			streak++
		} else {
			streak = 0
		}
		return streak >= 2
	})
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
		out, err := submitWithGrantRetry(t, func() (*string, error) {
			o, err := client.ExecuteStatement(ctx, in)
			if err != nil {
				return nil, err
			}
			return o.Id, nil
		})
		require.NoError(t, err)
		id = out
	} else {
		in := &redshiftdata.BatchExecuteStatementInput{WorkgroupName: aws.String(ci.WorkgroupName), Database: aws.String(ci.DatabaseName), Sqls: sqls}
		if secretArn != "" {
			in.SecretArn = aws.String(secretArn)
		}
		out, err := submitWithGrantRetry(t, func() (*string, error) {
			o, err := client.BatchExecuteStatement(ctx, in)
			if err != nil {
				return nil, err
			}
			return o.Id, nil
		})
		require.NoError(t, err)
		id = out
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

// logGroupHasEvents reports whether a log group received any matching event since start.
// FilterLogEvents can return empty pages with a next token while it scans streams, so every
// page is read. A failed call returns the error: inside eventually treat it as "not yet", and
// require.NoError on it in a negative assertion so an API failure can't pass as "no events".
func logGroupHasEvents(t *testing.T, cfg aws.Config, group string, start time.Time, pattern string) (bool, error) {
	t.Helper()
	messages, err := filterLogEvents(t, cfg, group, start, pattern, 1)
	return len(messages) > 0, err
}

// filterLogEvents returns up to max matching messages (all of them when max is 0), and the
// error of the first page that failed.
func filterLogEvents(t *testing.T, cfg aws.Config, group string, start time.Time, pattern string, max int) ([]string, error) {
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
			return messages, fmt.Errorf("filter log events in %s: %w", group, err)
		}
		for _, e := range out.Events {
			messages = append(messages, aws.ToString(e.Message))
			if max > 0 && len(messages) >= max {
				return messages, nil
			}
		}
	}
	return messages, nil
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
