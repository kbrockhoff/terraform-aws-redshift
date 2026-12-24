//go:build integration

// Apply tests: billable, run only with -tags integration (make test-apply).

package test

import (
	"context"
	"regexp"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/cloudwatchlogs"
	"github.com/aws/aws-sdk-go-v2/service/lambda"
	"github.com/aws/aws-sdk-go-v2/service/redshiftserverless"
	rstypes "github.com/aws/aws-sdk-go-v2/service/redshiftserverless/types"
	"github.com/gruntwork-io/terratest/modules/terraform"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// Applies the defaults example (Development profile). Billable: run with explicit approval.
func TestTerraformDefaultsExample(t *testing.T) {
	t.Parallel()
	cfg := awsConfig(t)
	ctx := context.Background()
	opts := copiedOptions(t, "examples/defaults", asDeployer(map[string]interface{}{
		"name_prefix": generateTestNamePrefix("def"),
		"tags":        map[string]string{"Example": "defaults", "TestRun": t.Name()},
	}))

	var ci connectionInfo
	defer func() {
		// Destroy takes a final snapshot in the Development profile
		terraform.Destroy(t, opts)
		if ci.NamespaceName != "" {
			assert.NotEmpty(t, finalSnapshots(t, cfg, ci.NamespaceName), "destroy should take a final snapshot")
			deleteFinalSnapshots(t, cfg, ci.NamespaceName)
		}
	}()

	started := time.Now()
	terraform.InitAndApply(t, opts)
	ci = readConnectionInfo(t, opts)

	// The usage limit, created last, leaves the workgroup MODIFYING for about a minute
	waitWorkgroupAvailable(t, cfg, ci.WorkgroupName, 15*time.Minute-time.Since(started))
	rs := redshiftserverless.NewFromConfig(cfg)
	wg, err := rs.GetWorkgroup(ctx, &redshiftserverless.GetWorkgroupInput{WorkgroupName: aws.String(ci.WorkgroupName)})
	require.NoError(t, err)
	assert.Equal(t, rstypes.WorkgroupStatusAvailable, wg.Workgroup.Status)
	assert.Less(t, time.Since(started), 15*time.Minute, "apply and workgroup availability within 15 minutes")

	ns, err := rs.GetNamespace(ctx, &redshiftserverless.GetNamespaceInput{NamespaceName: aws.String(ci.NamespaceName)})
	require.NoError(t, err)

	limits, err := rs.ListUsageLimits(ctx, &redshiftserverless.ListUsageLimitsInput{ResourceArn: wg.Workgroup.WorkgroupArn})
	require.NoError(t, err)
	assert.NotEmpty(t, limits.UsageLimits, "usage limit")

	logGroups := map[string]string{}
	for _, lt := range []string{"connectionlog", "userlog", "useractivitylog"} {
		logGroups[lt] = "/aws/redshift/" + ci.NamespaceName + "/" + lt
	}
	logs := cloudwatchlogs.NewFromConfig(cfg)
	for _, g := range logGroups {
		out, err := logs.DescribeLogGroups(ctx, &cloudwatchlogs.DescribeLogGroupsInput{LogGroupNamePrefix: aws.String(g)})
		require.NoError(t, err)
		require.Len(t, out.LogGroups, 1, "log group %s", g)
	}

	// A second plan has no changes
	assert.Equal(t, 0, terraform.PlanExitCode(t, opts), "second plan should be empty")

	// A Data API query succeeds and reaches the audit logs
	queryAt := time.Now().Add(-time.Minute)
	res := runSQL(t, cfg, ci, "", "select 1")
	require.Equal(t, "FINISHED", res.Status, res.Error)
	eventually(t, 20*time.Minute, 30*time.Second, "connection and user activity log events", func() bool {
		for _, g := range []string{logGroups["connectionlog"], logGroups["useractivitylog"]} {
			found, err := logGroupHasEvents(t, cfg, g, queryAt, "")
			if err != nil {
				t.Logf("not yet: %v", err)
				return false
			}
			if !found {
				return false
			}
		}
		return true
	})

	// Common tags on every module resource; data tags on data storage (the namespace)
	common := map[string]string{"Example": "defaults", "ModuleName": "kbrockhoff/redshift/aws", "ModuleEnvType": "Development"}
	for _, arn := range []*string{wg.Workgroup.WorkgroupArn, ns.Namespace.NamespaceArn} {
		tags, err := rs.ListTagsForResource(ctx, &redshiftserverless.ListTagsForResourceInput{ResourceArn: arn})
		require.NoError(t, err)
		got := map[string]string{}
		for _, tg := range tags.Tags {
			got[aws.ToString(tg.Key)] = aws.ToString(tg.Value)
		}
		for k, v := range common {
			assert.Equal(t, v, got[k], "tag %s on %s", k, aws.ToString(arn))
		}
	}
	for _, g := range logGroups {
		out, err := logs.DescribeLogGroups(ctx, &cloudwatchlogs.DescribeLogGroupsInput{LogGroupNamePrefix: aws.String(g)})
		require.NoError(t, err)
		tags, err := logs.ListTagsForResource(ctx, &cloudwatchlogs.ListTagsForResourceInput{ResourceArn: out.LogGroups[0].LogGroupArn})
		require.NoError(t, err)
		for k, v := range common {
			assert.Equal(t, v, tags.Tags[k], "tag %s on %s", k, g)
		}
	}
	fn, err := lambda.NewFromConfig(cfg).GetFunction(ctx, &lambda.GetFunctionInput{FunctionName: aws.String(ci.NamespaceName + "-warehouse-ops")})
	require.NoError(t, err, "the Development profile creates the warehouse-ops function")
	for k, v := range common {
		assert.Equal(t, v, fn.Tags[k], "tag %s on warehouse-ops function", k)
	}
}

var cancelled = regexp.MustCompile(`(?i)cancel|abort|timeout|timed out`)

// With max_query_execution_time = 60, a longer query is cancelled. Uses the Ephemeral profile
// (no final snapshot) through the plan fixture. Billable.
func TestQueryTimeoutCancelsLongQuery(t *testing.T) {
	t.Parallel()
	cfg := awsConfig(t)
	opts := copiedOptions(t, planFixture, map[string]interface{}{
		"name_prefix":       generateTestNamePrefix("qto"),
		"environment_type":  "Ephemeral",
		"serverless_config": map[string]interface{}{"config_parameters": map[string]string{"max_query_execution_time": "60"}},
	})
	defer terraform.Destroy(t, opts)
	terraform.InitAndApply(t, opts)
	ci := readConnectionInfo(t, opts)
	secret := aws.ToString(ci.AdminSecretArn)
	waitWorkgroupAvailable(t, cfg, ci.WorkgroupName, 10*time.Minute)

	// 2^20 rows, then a self cross join of about 10^12 rows runs on the compute nodes
	setup := []string{"create table qto_rows (x int)", "insert into qto_rows values (1)"}
	for i := 0; i < 20; i++ {
		setup = append(setup, "insert into qto_rows select x from qto_rows")
	}
	res := runSQL(t, cfg, ci, secret, setup...)
	require.Equal(t, "FINISHED", res.Status, res.Error)

	started := time.Now()
	res = runSQL(t, cfg, ci, secret, "select count(*) from qto_rows a cross join qto_rows b")
	assert.NotEqual(t, "FINISHED", res.Status, "the long query should not complete")
	assert.Regexp(t, cancelled, res.Error)
	assert.Less(t, time.Since(started), 5*time.Minute, "cancelled near the 60 second limit")
}
