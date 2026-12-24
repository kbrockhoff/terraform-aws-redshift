package test

import (
	"fmt"
	"strings"
	"testing"

	"github.com/gruntwork-io/terratest/modules/terraform"
	tfjson "github.com/hashicorp/terraform-json"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// Plan-only tests for the examples and the plan fixture variants. They read AWS (subnet and
// security group lookups, pricing) but create nothing; the apply tests behind the integration
// build tag cover the same behaviour against real resources (make test-apply).

const testBucketArn = "arn:aws:s3tables:us-east-1:123456789012:bucket/plan-test-tables"

// planExample plans folder with vars and returns the saved plan.
func planExample(t *testing.T, folder string, vars map[string]interface{}) *terraform.PlanStruct {
	t.Helper()
	opts := copiedOptions(t, folder, vars)
	opts.PlanFilePath = "tfplan"
	return terraform.InitAndPlanAndShowWithStruct(t, opts)
}

// mustPlan returns the planned values of address, failing the test when it is not planned.
func mustPlan(t *testing.T, plan *terraform.PlanStruct, address string) map[string]interface{} {
	t.Helper()
	r := findPlanned(plan, address)
	require.NotNil(t, r, "%s is not planned", address)
	return r.AttributeValues
}

// plannedOfType returns the planned addresses of a resource type inside module.main.
func plannedOfType(plan *terraform.PlanStruct, resourceType string) []string {
	var out []string
	for addr, r := range plan.ResourcePlannedValuesMap {
		if r.Type == resourceType && r.Mode == tfjson.ManagedResourceMode && strings.HasPrefix(addr, "module.main.") {
			out = append(out, addr)
		}
	}
	return out
}

// moduleResourceConfig returns the configuration of a resource inside module.main.
func moduleResourceConfig(t *testing.T, plan *terraform.PlanStruct, address string) *tfjson.ConfigResource {
	t.Helper()
	require.NotNil(t, plan.RawPlan.Config)
	call, ok := plan.RawPlan.Config.RootModule.ModuleCalls["main"]
	require.True(t, ok, "module.main not in configuration")
	for _, r := range call.Module.Resources {
		if r.Address == address {
			return r
		}
	}
	t.Fatalf("%s not in module configuration", address)
	return nil
}

func stringSet(v interface{}) map[string]bool {
	out := map[string]bool{}
	if list, ok := v.([]interface{}); ok {
		for _, s := range list {
			out[s.(string)] = true
		}
	}
	return out
}

func TestDefaultsExamplePlan(t *testing.T) {
	t.Parallel()
	plan := planExample(t, "examples/defaults", map[string]interface{}{
		"name_prefix": generateTestNamePrefix("pdef"),
	})

	mustPlan(t, plan, "module.main.aws_redshiftserverless_namespace.this[0]")
	wg := mustPlan(t, plan, "module.main.aws_redshiftserverless_workgroup.this[0]")
	assert.Equal(t, false, wg["publicly_accessible"], "private endpoint by default")
	assert.Equal(t, true, wg["enhanced_vpc_routing"], "enhanced VPC routing by default")

	key := mustPlan(t, plan, "module.main.aws_kms_key.main[0]")
	assert.Equal(t, true, key["enable_key_rotation"])

	limit := mustPlan(t, plan, `module.main.aws_redshiftserverless_usage_limit.this["0"]`)
	assert.Equal(t, "deactivate", limit["breach_action"], "Development caps compute")

	assert.Len(t, plannedOfType(plan, "aws_cloudwatch_log_group"), 4, "3 audit log groups and the warehouse-ops log group")
	mustPlan(t, plan, "module.main.aws_lambda_invocation.warehouse_ops[0]") // final snapshot in Development
	assert.Len(t, plannedOfType(plan, "aws_lambda_function"), 1, "only the warehouse-ops function")
	assert.Empty(t, plannedOfType(plan, "aws_vpc_security_group_egress_rule"), "no egress rule without S3 Tables")
}

func TestCompleteExamplePlan(t *testing.T) {
	t.Parallel()
	plan := planExample(t, "examples/complete", map[string]interface{}{
		"name_prefix": generateTestNamePrefix("pcomp"),
	})

	for _, addr := range []string{
		"module.main.aws_redshiftserverless_workgroup.this[0]",
		"module.main.aws_lambda_invocation.sql_reconcile[0]",
		"module.main.aws_lambda_invocation.warehouse_ops[0]",
		"module.main.aws_sns_topic.alarms[0]",
		"module.main.aws_route53_record.stable[0]",
		`module.main.aws_glue_catalog_database.s3tables_link["sales_lake"]`,
		"aws_s3tables_table_bucket.example[0]",
	} {
		mustPlan(t, plan, addr)
	}
	assert.Len(t, plannedOfType(plan, "aws_redshiftserverless_usage_limit"), 2)
	assert.Len(t, plannedOfType(plan, "aws_redshiftserverless_endpoint_access"), 1)
	// Separation of duties: the module makes no Lake Formation grants; the example's
	// administrator-side resources make one per lakeformation_grants_required entry
	assert.Empty(t, plannedOfType(plan, "aws_lakeformation_permissions"), "module grants nothing in Lake Formation")
	for _, key := range []string{"sales_lake/link", "sales_lake/namespace", "sales_lake/table/orders"} {
		mustPlan(t, plan, fmt.Sprintf("aws_lakeformation_permissions.s3tables[%q]", key))
	}

	// The S3 Tables egress rule opens 443 on every looked-up database security group, and only those
	wg := mustPlan(t, plan, "module.main.aws_redshiftserverless_workgroup.this[0]")
	groups := stringSet(wg["security_group_ids"])
	rules := plannedOfType(plan, "aws_vpc_security_group_egress_rule")
	require.Len(t, rules, len(groups), "one egress rule per looked-up security group")
	for _, addr := range rules {
		rule := mustPlan(t, plan, addr)
		assert.True(t, groups[rule["security_group_id"].(string)], "%s targets a workgroup security group", addr)
		assert.Equal(t, "tcp", rule["ip_protocol"])
		assert.EqualValues(t, 443, rule["from_port"])
		assert.EqualValues(t, 443, rule["to_port"])
		assert.Equal(t, "0.0.0.0/0", rule["cidr_ipv4"])
	}
}

// Usage limits leave the workgroup MODIFYING, so they come after every other workgroup operation
// and the warehouse-ops invocation that waits for the workgroup to settle (workgroup.tf).
func TestUsageLimitsOrderedAfterWorkgroupOperations(t *testing.T) {
	t.Parallel()
	plan := planExample(t, planFixture, map[string]interface{}{
		"name_prefix": generateTestNamePrefix("pord"),
	})

	limits := moduleResourceConfig(t, plan, "aws_redshiftserverless_usage_limit.this")
	assert.Subset(t, limits.DependsOn, []string{
		"aws_redshiftserverless_endpoint_access.this",
		"aws_redshiftserverless_custom_domain_association.this",
		"aws_redshiftserverless_snapshot.manual",
		"aws_lambda_invocation.warehouse_ops",
		"aws_lambda_invocation.sql_reconcile",
	})
	ops := moduleResourceConfig(t, plan, "aws_lambda_invocation.warehouse_ops")
	assert.Subset(t, ops.DependsOn, []string{
		"aws_redshiftserverless_endpoint_access.this",
		"aws_redshiftserverless_custom_domain_association.this",
		"aws_redshiftserverless_snapshot.manual",
	})
}

// Endpoint access alone creates the warehouse-ops gate, even without snapshots or protection.
func TestEndpointAccessCreatesWarehouseOpsGate(t *testing.T) {
	t.Parallel()
	vars := map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("pgate"),
		"environment_type": "Ephemeral",
	}
	plan := planExample(t, planFixture, vars)
	assert.Nil(t, findPlanned(plan, "module.main.aws_lambda_invocation.warehouse_ops[0]"), "no gate without workgroup operations")

	vars = map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("pgate"),
		"environment_type": "Ephemeral",
		"endpoint_access": map[string]interface{}{
			"extra": map[string]interface{}{"subnet_ids": []string{"subnet-0123456789abcdef0"}, "security_group_ids": []string{"sg-0123456789abcdef0"}},
		},
	}
	plan = planExample(t, planFixture, vars)
	mustPlan(t, plan, "module.main.aws_lambda_invocation.warehouse_ops[0]")
}

// Supplied security groups belong to the caller: the module adds the S3 Tables egress rule only
// to groups it looked up (principles v1.3.0).
func TestS3TablesEgressSkipsSuppliedSecurityGroups(t *testing.T) {
	t.Parallel()
	s3tables := map[string]interface{}{
		"enabled": true,
		"namespaces": []map[string]interface{}{{
			"table_bucket_arn": testBucketArn, "namespace": "sales", "tables": []string{"orders"}, "schema_name": "sales_lake",
		}},
	}
	plan := planExample(t, planFixture, map[string]interface{}{
		"name_prefix":     generateTestNamePrefix("psg"),
		"s3tables_config": s3tables,
		"network_config":  map[string]interface{}{"security_group_ids": []string{"sg-0123456789abcdef0"}},
	})
	assert.Empty(t, plannedOfType(plan, "aws_vpc_security_group_egress_rule"), "supplied groups are never modified")
	mustPlan(t, plan, `module.main.aws_glue_catalog_database.s3tables_link["sales_lake"]`)
}

func TestQueryTimeoutConfigured(t *testing.T) {
	t.Parallel()
	plan := planExample(t, planFixture, map[string]interface{}{
		"name_prefix":       generateTestNamePrefix("pqto"),
		"environment_type":  "Ephemeral",
		"serverless_config": map[string]interface{}{"config_parameters": map[string]string{"max_query_execution_time": "60"}},
	})
	wg := mustPlan(t, plan, "module.main.aws_redshiftserverless_workgroup.this[0]")
	found := false
	for _, p := range wg["config_parameter"].([]interface{}) {
		param := p.(map[string]interface{})
		if param["parameter_key"] == "max_query_execution_time" {
			found = true
			assert.Equal(t, "60", param["parameter_value"])
		}
	}
	assert.True(t, found, "max_query_execution_time set on the workgroup")
}

// A supplied admin password never appears in the plan (spec Security Validation, FR-014).
func TestSuppliedPasswordNotInPlan(t *testing.T) {
	t.Parallel()
	password := "PlanOnly1" + strings.ToUpper(generateTestNamePrefix("pw")[3:])
	opts := copiedOptions(t, planFixture, map[string]interface{}{
		"name_prefix":            generateTestNamePrefix("psec"),
		"environment_type":       "Ephemeral",
		"admin_password":         password,
		"admin_password_version": 1,
	})
	opts.PlanFilePath = "tfplan"
	out := terraform.InitAndPlan(t, opts)
	assert.NotContains(t, out, password, "plan output")
	planJSON := terraform.Show(t, opts)
	assert.NotContains(t, planJSON, password, "saved plan")

	plan := terraform.InitAndPlanAndShowWithStruct(t, opts)
	ns := mustPlan(t, plan, "module.main.aws_redshiftserverless_namespace.this[0]")
	assert.NotEqual(t, true, ns["manage_admin_password"], "the platform does not manage a supplied password")
}

// Alarms follow the environment profile: on in UAT, off in Ephemeral.
func TestAlarmsFollowEnvironment(t *testing.T) {
	t.Parallel()
	uat := planExample(t, planFixture, map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("palm"),
		"environment_type": "UAT",
	})
	mustPlan(t, uat, "module.main.aws_sns_topic.alarms[0]")
	assert.NotEmpty(t, plannedOfType(uat, "aws_cloudwatch_metric_alarm"))

	eph := planExample(t, planFixture, map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("palm"),
		"environment_type": "Ephemeral",
	})
	assert.Empty(t, plannedOfType(eph, "aws_cloudwatch_metric_alarm"))
}

func TestIdentityCenterPlanned(t *testing.T) {
	t.Parallel()
	plan := planExample(t, planFixture, map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("pidc"),
		"environment_type": "Ephemeral",
		"idc_config": map[string]interface{}{
			"enabled":      true,
			"instance_arn": "arn:aws:sso:::instance/ssoins-0123456789abcdef",
		},
	})
	app := mustPlan(t, plan, "module.main.aws_redshift_idc_application.this[0]")
	assert.Equal(t, "arn:aws:sso:::instance/ssoins-0123456789abcdef", app["idc_instance_arn"])
	mustPlan(t, plan, "module.main.aws_iam_role.idc[0]")
}

// Catalog registration alone creates the warehouse-ops function that registers the namespace.
func TestCatalogRegistrationPlanned(t *testing.T) {
	t.Parallel()
	plan := planExample(t, planFixture, map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("pcat"),
		"environment_type": "Ephemeral",
		"catalog_config":   map[string]interface{}{"enabled": true},
	})
	mustPlan(t, plan, "module.main.aws_lambda_invocation.warehouse_ops[0]")
}

// Restoring a snapshot encrypted with another key grants the warehouse-ops role that key,
// through Redshift only (beads awsrs-m09.4).
func TestRestoreSourceKeyGranted(t *testing.T) {
	t.Parallel()
	region := awsConfig(t).Region // the region the plan runs in, from the same credentials chain
	require.NotEmpty(t, region, "set AWS_REGION or a profile region")
	sourceKey := "arn:aws:kms:" + region + ":123456789012:key/11111111-2222-3333-4444-555555555555"
	plan := planExample(t, planFixture, map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("prst"),
		"environment_type": "Ephemeral",
		"backup_config": map[string]interface{}{
			"restore_from": map[string]interface{}{"snapshot_name": "source-seed", "kms_key_arn": sourceKey},
		},
	})
	policy, _ := mustPlan(t, plan, "module.main.aws_iam_role_policy.restore_source_key[0]")["policy"].(string)
	require.NotEmpty(t, policy, "grant known at plan time")
	assert.Contains(t, policy, `"Sid":"RestoreSourceKey"`)
	assert.Contains(t, policy, sourceKey)
	assert.Contains(t, policy, "redshift-serverless."+region+".amazonaws.com")

	// Without a source key there is no grant
	plan = planExample(t, planFixture, map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("prst"),
		"environment_type": "Ephemeral",
		"backup_config":    map[string]interface{}{"restore_from": map[string]interface{}{"snapshot_name": "source-seed"}},
	})
	assert.Nil(t, findPlanned(plan, "module.main.aws_iam_role_policy.restore_source_key[0]"))
}

// The protection guard depends on every other module resource, so Terraform destroys it first and
// a refused destroy removes nothing (beads awsrs-m09.5). A new resource must be added to its
// depends_on, or referenced by its input, or this test fails.
func TestProtectionGuardCoversEveryResource(t *testing.T) {
	t.Parallel()
	plan := planExample(t, "examples/complete", map[string]interface{}{
		"name_prefix": generateTestNamePrefix("pgrd"),
	})
	mustPlan(t, plan, "module.main.aws_lambda_invocation.protection_guard[0]")

	guard := moduleResourceConfig(t, plan, "aws_lambda_invocation.protection_guard")
	covered := map[string]bool{
		// referenced by the guard's function_name and input
		"aws_lambda_function.warehouse_ops":      true,
		"aws_redshiftserverless_namespace.this":  true,
		"aws_redshiftserverless_workgroup.this":  true,
		"aws_lambda_invocation.protection_guard": true,
	}
	for _, d := range guard.DependsOn {
		covered[d] = true
	}
	call := plan.RawPlan.Config.RootModule.ModuleCalls["main"]
	for _, r := range call.Module.Resources {
		if r.Mode == tfjson.ManagedResourceMode {
			assert.True(t, covered[r.Address], "%s is not in protection_guard's depends_on", r.Address)
		}
	}
}
