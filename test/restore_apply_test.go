//go:build integration

// Apply tests: billable, run only with -tags integration (make test-apply).

package test

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/redshiftserverless"
	"github.com/gruntwork-io/terratest/modules/terraform"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// Restoring a snapshot into a namespace Terraform created keeps the module's KMS key, IAM roles
// and log exports, brings the data across, and leaves nothing for the next plan to change
// (research.md R3, beads awsrs-mpg). Two Ephemeral warehouses; the source stays up until the
// restore finishes so its key can decrypt the snapshot. Billable, about 30-40 minutes.
func TestRestoreFromSnapshot(t *testing.T) {
	t.Parallel()
	cfg := awsConfig(t)
	ctx := context.Background()

	srcVars := asDeployer(map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("rsrc"),
		"environment_type": "Ephemeral",
	})
	src := copiedOptions(t, planFixture, srcVars)
	defer terraform.Destroy(t, src)
	terraform.InitAndApply(t, src)
	sci := readConnectionInfo(t, src)
	defer deleteFinalSnapshots(t, cfg, sci.NamespaceName)

	// A marker row proves the restored namespace holds the source's data
	res := runSQL(t, cfg, sci, aws.ToString(sci.AdminSecretArn),
		"create table restore_marker (id int)",
		"insert into restore_marker values (42)")
	require.Equal(t, "FINISHED", res.Status, res.Error)

	// The first apply's usage limits leave the namespace busy for about a minute
	waitSettled(t, cfg, sci, 10*time.Minute)
	srcVars["backup_config"] = map[string]interface{}{
		"manual_snapshots": map[string]interface{}{"seed": map[string]interface{}{"retention_days": 1}},
	}
	terraform.Apply(t, src)
	snapshot := sci.NamespaceName + "-seed"

	dst := copiedOptions(t, planFixture, asDeployer(map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("rdst"),
		"environment_type": "Ephemeral",
		"backup_config": map[string]interface{}{"restore_from": map[string]interface{}{
			"snapshot_name": snapshot,
			"kms_key_arn":   terraform.Output(t, src, "kms_key_arn"), // the snapshot is encrypted with the source's key
		}},
	}))
	defer terraform.Destroy(t, dst)
	terraform.InitAndApply(t, dst)
	dci := readConnectionInfo(t, dst)
	defer deleteFinalSnapshots(t, cfg, dci.NamespaceName)

	out, err := redshiftserverless.NewFromConfig(cfg).GetNamespace(ctx, &redshiftserverless.GetNamespaceInput{NamespaceName: aws.String(dci.NamespaceName)})
	require.NoError(t, err)
	ns := out.Namespace
	assert.Equal(t, terraform.Output(t, dst, "kms_key_arn"), aws.ToString(ns.KmsKeyId), "module key after restore")
	assert.NotEqual(t, terraform.Output(t, src, "kms_key_arn"), aws.ToString(ns.KmsKeyId), "not the source's key")
	// AWS reports each role as IamRole(applyStatus=..., iamRoleArn=...)
	assert.Contains(t, strings.Join(ns.IamRoles, " "), terraform.Output(t, dst, "workload_role_arn"), "module roles after restore")
	assert.Len(t, ns.LogExports, 3, "module log exports after restore")

	res = runSQL(t, cfg, dci, aws.ToString(dci.AdminSecretArn), "select id from restore_marker")
	require.Equal(t, "FINISHED", res.Status, res.Error)
	require.NotEmpty(t, res.Rows)
	assert.Equal(t, "42", res.Rows[0][0], "source data restored")

	// No state import is needed: the next plan finds nothing to change
	assert.Equal(t, 0, terraform.PlanExitCode(t, dst), "second plan after restore is empty")
}
