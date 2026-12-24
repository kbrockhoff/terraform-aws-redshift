//go:build integration

// Apply tests: billable, run only with -tags integration (make test-apply).

package test

import (
	"encoding/json"
	"os"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/gruntwork-io/terratest/modules/terraform"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// Identity Center: a mapped group gets the mapped database role. Needs TEST_IDC_INSTANCE_ARN
// and TEST_IDC_GROUP (a group in that instance). Billable.
func TestIdentityCenterIntegration(t *testing.T) {
	instance, group := os.Getenv("TEST_IDC_INSTANCE_ARN"), os.Getenv("TEST_IDC_GROUP")
	if instance == "" || group == "" {
		t.Skip("set TEST_IDC_INSTANCE_ARN and TEST_IDC_GROUP to test the Identity Center integration")
	}
	t.Parallel()
	cfg := awsConfig(t)
	prefix := generateTestNamePrefix("idc")
	opts := copiedOptions(t, "examples/complete", map[string]interface{}{
		"name_prefix":             prefix,
		"environment_type":        "Ephemeral",
		"s3tables_enabled":        false,
		"stable_dns_enabled":      false,
		"catalog_enabled":         false,
		"idc_instance_arn":        instance,
		"idc_group_role_mappings": map[string][]string{group: {"analyst"}},
	})
	// The complete example takes a final snapshot on destroy (namespace name = name_prefix);
	// deferred first so it runs after the destroy
	defer deleteFinalSnapshots(t, cfg, prefix)
	defer terraform.Destroy(t, opts)
	terraform.InitAndApply(t, opts)
	ci := readConnectionInfo(t, opts)

	res := runSQL(t, cfg, ci, aws.ToString(ci.AdminSecretArn),
		"select count(*) from svv_role_grants where role_name = 'awsidc:"+group+"' and granted_role_name = 'analyst'")
	require.Equal(t, "FINISHED", res.Status, res.Error)
	assert.Equal(t, "1", res.Rows[0][0], "group role granted the mapped role")
}

// Catalog registration is accepted by Redshift. RegisterNamespace is asynchronous and returns
// Registering; Redshift has no API to read the final state, and accepting the invitation in the
// consumer account is a manual step (plan.md). Needs TEST_CATALOG=1. Billable.
func TestCatalogRegistration(t *testing.T) {
	if os.Getenv("TEST_CATALOG") != "1" {
		t.Skip("set TEST_CATALOG=1 to test catalog registration (acceptance stays manual)")
	}
	t.Parallel()
	cfg := awsConfig(t)
	prefix := generateTestNamePrefix("cat")
	opts := copiedOptions(t, "examples/complete", map[string]interface{}{
		"name_prefix":        prefix,
		"environment_type":   "Ephemeral",
		"s3tables_enabled":   false,
		"stable_dns_enabled": false,
		"catalog_enabled":    true,
	})
	// The complete example takes a final snapshot on destroy (namespace name = name_prefix);
	// deferred first so it runs after the destroy
	defer deleteFinalSnapshots(t, cfg, prefix)
	defer terraform.Destroy(t, opts)
	terraform.InitAndApply(t, opts)

	var state struct {
		Values struct {
			RootModule struct {
				ChildModules []struct {
					Resources []struct {
						Address string                 `json:"address"`
						Values  map[string]interface{} `json:"values"`
					} `json:"resources"`
				} `json:"child_modules"`
			} `json:"root_module"`
		} `json:"values"`
	}
	require.NoError(t, json.Unmarshal([]byte(terraform.Show(t, opts)), &state))
	status := ""
	for _, m := range state.Values.RootModule.ChildModules {
		for _, r := range m.Resources {
			if r.Address == "module.main.aws_lambda_invocation.warehouse_ops[0]" {
				var result map[string]interface{}
				require.NoError(t, json.Unmarshal([]byte(r.Values["result"].(string)), &result))
				status, _ = result["catalog_status"].(string)
			}
		}
	}
	assert.Contains(t, []string{"Registering", "Registered"}, status)
}
