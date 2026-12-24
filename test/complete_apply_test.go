//go:build integration

// Apply tests: billable, run only with -tags integration (make test-apply).

package test

import (
	"context"
	"os"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/kms"
	"github.com/aws/aws-sdk-go-v2/service/redshiftserverless"
	"github.com/aws/aws-sdk-go-v2/service/route53"
	"github.com/gruntwork-io/terratest/modules/terraform"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// Applies the complete example with the Production profile and walks the warehouse
// lifecycle. Billable and long (about 90 minutes): run with explicit approval.
// Prerequisite: the account has the S3 Tables integration with AWS analytics services enabled,
// and the test identity (not the deployer role) is a Lake Formation administrator: the example
// makes the Lake Formation grants with the caller's credentials, outside the module.
func TestTerraformCompleteExample(t *testing.T) {
	t.Parallel()
	cfg := awsConfig(t)
	ctx := context.Background()
	prefix := generateTestNamePrefix("comp")
	renamed := prefix + "-renamed"

	vars := asCompleteDeployer(map[string]interface{}{
		"name_prefix":         prefix,
		"environment_type":    "Production",
		"deletion_protection": true,
		"tags":                map[string]string{"Example": "complete", "TestRun": t.Name()},
	})
	// A deployer role's Route 53 access is scoped to one zone, so it is created in advance
	if zone := os.Getenv("TEST_DNS_ZONE_ID"); zone != "" {
		vars["dns_zone_id"] = zone
	}
	opts := copiedOptions(t, "examples/complete", vars)
	failing := expectingFailure(opts)

	var keyArn string
	destroyed := false
	defer func() {
		// Whatever happened, turn protection off and remove everything the test created. After
		// the test's own successful destroy there is nothing left, and an apply would
		// re-provision the warehouse.
		if !destroyed {
			opts.Vars["deletion_protection"] = false
			if _, err := terraform.ApplyE(t, opts); err != nil {
				t.Logf("cleanup apply: %v", err)
			}
			if _, err := terraform.DestroyE(t, opts); err != nil {
				t.Errorf("cleanup destroy left resources behind: %v", err)
			}
		}
		deleteFinalSnapshots(t, cfg, prefix)
		deleteFinalSnapshots(t, cfg, renamed)
		if keyArn != "" {
			_, _ = kms.NewFromConfig(cfg).ScheduleKeyDeletion(ctx, &kms.ScheduleKeyDeletionInput{KeyId: aws.String(keyArn), PendingWindowInDays: aws.Int32(7)})
		}
	}()

	// First apply: the workload role, resource link and the administrator's Lake Formation grants.
	// The second creates the S3 Tables external schema now that the grants exist.
	terraform.InitAndApply(t, opts)
	opts.Vars["s3tables_lakeformation_granted"] = true
	terraform.Apply(t, opts)
	ci := readConnectionInfo(t, opts)
	secret := aws.ToString(ci.AdminSecretArn)
	keyArn = terraform.Output(t, opts, "kms_key_arn")

	// Reconciliation of the complete declaration finished within 5 minutes
	assert.Less(t, maxLambdaDurationMs(t, cfg, "/aws/lambda/"+ci.NamespaceName+"-sql-executor"), 300000.0)

	// A repeat apply runs nothing: the plan is empty, so the reconciler is not invoked
	assert.Equal(t, 0, terraform.PlanExitCode(t, opts), "repeat plan should be empty")

	// The bootstrap granted sys:superuser to the module's own role (research.md R2)
	res := runSQL(t, cfg, ci, secret, "select count(*) from svv_role_grants where role_name = 'module_admin' and granted_role_name = 'sys:superuser'")
	require.Equal(t, "FINISHED", res.Status, res.Error)
	assert.Equal(t, "1", res.Rows[0][0])

	// A declared role reads the S3 Tables table; a user outside the declaration is denied
	res = runSQL(t, cfg, ci, secret, "set session authorization 'report_reader'", "select count(*) from sales_lake.orders")
	assert.Equal(t, "FINISHED", res.Status, res.Error)

	res = runSQL(t, cfg, ci, secret, "create user hand_made password disable")
	require.Equal(t, "FINISHED", res.Status, res.Error)
	res = runSQL(t, cfg, ci, secret, "set session authorization 'hand_made'", "select count(*) from sales_lake.orders")
	assert.NotEqual(t, "FINISHED", res.Status)
	assert.Regexp(t, regexp.MustCompile(`(?i)permission denied`), res.Error)

	// Alter a declared user by hand
	res = runSQL(t, cfg, ci, secret, "alter user report_reader connection limit 99")
	require.Equal(t, "FINISHED", res.Status, res.Error)

	// The stable name points at the workgroup endpoint
	require.NotNil(t, ci.StableDNSName)
	zone := terraform.Output(t, opts, "dns_zone_id")
	records, err := route53.NewFromConfig(cfg).ListResourceRecordSets(ctx, &route53.ListResourceRecordSetsInput{
		HostedZoneId: aws.String(zone), StartRecordName: ci.StableDNSName, MaxItems: aws.Int32(1),
	})
	require.NoError(t, err)
	require.Len(t, records.ResourceRecordSets, 1)
	assert.Equal(t, strings.TrimSuffix(*ci.StableDNSName, ".")+".", aws.ToString(records.ResourceRecordSets[0].Name))
	assert.Equal(t, ci.EndpointAddress, aws.ToString(records.ResourceRecordSets[0].ResourceRecords[0].Value))

	// Re-apply with a declaration change: the reconciler repairs the declared user and leaves
	// the hand-created one alone
	opts.Vars["additional_database_roles"] = map[string]interface{}{"auditor": map[string]interface{}{}}
	terraform.Apply(t, opts)
	res = runSQL(t, cfg, ci, secret, "select count(*) from pg_user where usename = 'hand_made'")
	require.Equal(t, "FINISHED", res.Status, res.Error)
	assert.Equal(t, "1", res.Rows[0][0], "hand-created user survives")
	res = runSQL(t, cfg, ci, secret, "select useconnlimit from pg_user_info where usename = 'report_reader'")
	require.Equal(t, "FINISHED", res.Status, res.Error)
	assert.Equal(t, "10", strings.TrimSpace(res.Rows[0][0]), "declared connection limit restored")

	// Under deletion protection, renaming and destroying both fail before anything is removed
	// (the protection guard is destroyed first, beads awsrs-m09.5)
	protectedState := managedResources(t, opts)
	failing.Vars["name"] = "renamed"
	_, err = terraform.ApplyE(t, failing)
	require.Error(t, err)
	assert.Contains(t, normalize(err.Error()), "DeletionProtected")
	assert.Equal(t, protectedState, managedResources(t, opts), "refused rename removed nothing")
	delete(failing.Vars, "name")
	_, err = terraform.DestroyE(t, failing)
	require.Error(t, err)
	assert.Contains(t, normalize(err.Error()), "DeletionProtected")
	assert.Equal(t, protectedState, managedResources(t, opts), "refused destroy removed nothing")

	// Without protection, a rename takes a final snapshot of the old namespace first. The rename
	// replaces the workload role and resource link the grants name, so the external schema is
	// withdrawn first (README "S3 Tables and Lake Formation").
	opts.Vars["deletion_protection"] = false
	opts.Vars["s3tables_lakeformation_granted"] = false
	terraform.Apply(t, opts)
	opts.Vars["name"] = "renamed"
	terraform.Apply(t, opts)
	assert.NotEmpty(t, finalSnapshots(t, cfg, prefix), "final snapshot before rename")

	// Destroy succeeds with a final snapshot
	terraform.Destroy(t, opts)
	destroyed = true
	snaps := finalSnapshots(t, cfg, renamed)
	require.NotEmpty(t, snaps, "final snapshot on destroy")

	// Restore that snapshot into a new instance (research.md R3). Destroy scheduled the old key
	// for deletion; keeping the key is what keeps the snapshot restorable.
	kc := kms.NewFromConfig(cfg)
	_, err = kc.CancelKeyDeletion(ctx, &kms.CancelKeyDeletionInput{KeyId: aws.String(keyArn)})
	require.NoError(t, err)
	_, err = kc.EnableKey(ctx, &kms.EnableKeyInput{KeyId: aws.String(keyArn)})
	require.NoError(t, err)

	restored := copiedOptions(t, planFixture, asCompleteDeployer(map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("rst"),
		"environment_type": "Ephemeral",
		"backup_config": map[string]interface{}{"restore_from": map[string]interface{}{
			"snapshot_name": snaps[0],
			"kms_key_arn":   keyArn, // the snapshot is encrypted with the destroyed instance's key
		}},
	}))
	defer terraform.Destroy(t, restored)
	terraform.InitAndApply(t, restored)
	rci := readConnectionInfo(t, restored)

	ns, err := redshiftserverless.NewFromConfig(cfg).GetNamespace(ctx, &redshiftserverless.GetNamespaceInput{NamespaceName: aws.String(rci.NamespaceName)})
	require.NoError(t, err)
	assert.Equal(t, terraform.Output(t, restored, "kms_key_arn"), aws.ToString(ns.Namespace.KmsKeyId), "module key re-applied after restore")
	assert.Contains(t, strings.Join(ns.Namespace.IamRoles, " "), terraform.Output(t, restored, "workload_role_arn"), "roles re-applied after restore")
	assert.Len(t, ns.Namespace.LogExports, 3, "log exports re-applied after restore")
	res = runSQL(t, cfg, rci, aws.ToString(rci.AdminSecretArn), "select count(*) from pg_user where usename = 'report_reader'")
	require.Equal(t, "FINISHED", res.Status, res.Error)
	assert.Equal(t, "1", res.Rows[0][0], "restored data includes the declared users")
}

var lambdaDuration = regexp.MustCompile(`Duration: ([0-9.]+) ms`)

// maxLambdaDurationMs returns the longest invocation recorded in a function's log group.
func maxLambdaDurationMs(t *testing.T, cfg aws.Config, group string) float64 {
	t.Helper()
	var max float64
	eventually(t, 5*time.Minute, 15*time.Second, "REPORT lines in "+group, func() bool {
		messages, err := filterLogEvents(t, cfg, group, startOfTime, "REPORT", 0)
		if err != nil {
			t.Logf("not yet: %v", err)
			return false
		}
		for _, m := range messages {
			if found := lambdaDuration.FindStringSubmatch(m); found != nil {
				if d, err := strconv.ParseFloat(found[1], 64); err == nil && d > max {
					max = d
				}
			}
		}
		return len(messages) > 0
	})
	return max
}
