package test

import (
	"testing"

	"github.com/gruntwork-io/terratest/modules/terraform"
	tfjson "github.com/hashicorp/terraform-json"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// Plan-only tests: they read AWS (subnet and security group lookups, pricing) but create nothing.

const planFixture = "test/fixtures/plan"

func TestEnabledFalseCreatesNothing(t *testing.T) {
	t.Parallel()
	opts := copiedOptions(t, "examples/complete", map[string]interface{}{
		"name_prefix": generateTestNamePrefix("off"),
		"enabled":     false,
	})
	opts.PlanFilePath = "tfplan"

	plan := terraform.InitAndPlanAndShowWithStruct(t, opts)
	for addr, rc := range plan.ResourceChangesMap {
		assert.True(t, rc.Change.Actions.NoOp() || rc.Change.Actions.Read(), "%s would be changed with enabled = false", addr)
	}
}

// The usage-limit breach action follows the environment profile (plan.md table).
func TestUsageLimitBreachActionByEnvironment(t *testing.T) {
	t.Parallel()
	expected := map[string]string{
		"Ephemeral":   "deactivate",
		"Development": "deactivate",
		"Testing":     "deactivate",
		"UAT":         "emit-metric",
		"Production":  "emit-metric",
	}
	for env, action := range expected {
		env, action := env, action
		t.Run(env, func(t *testing.T) {
			t.Parallel()
			opts := copiedOptions(t, planFixture, map[string]interface{}{
				"name_prefix":      generateTestNamePrefix("ul"),
				"environment_type": env,
			})
			opts.PlanFilePath = "tfplan"

			plan := terraform.InitAndPlanAndShowWithStruct(t, opts)
			limit := findPlanned(plan, `module.main.aws_redshiftserverless_usage_limit.this["0"]`)
			require.NotNil(t, limit, "no usage limit planned for %s", env)
			assert.Equal(t, action, limit.AttributeValues["breach_action"])
		})
	}
}

func findPlanned(plan *terraform.PlanStruct, address string) *tfjson.StateResource {
	if r, ok := plan.ResourcePlannedValuesMap[address]; ok {
		return r
	}
	return nil
}

func TestValidationFailures(t *testing.T) {
	t.Parallel()
	cases := map[string]struct {
		vars map[string]interface{}
		want string
	}{
		"MissionCritical": {
			vars: map[string]interface{}{"environment_type": "MissionCritical"},
			want: "MissionCritical is not supported",
		},
		"DnsWithoutZone": {
			vars: map[string]interface{}{"stable_dns_config": map[string]interface{}{"enabled": true}},
			want: "requires stable_dns_config.zone_id",
		},
		"IdcWithoutInstance": {
			vars: map[string]interface{}{"idc_config": map[string]interface{}{"enabled": true}},
			want: "requires idc_config.instance_arn",
		},
		"InvalidRpu": {
			vars: map[string]interface{}{"serverless_config": map[string]interface{}{"base_capacity": 12}},
			want: "a multiple of 8",
		},
		"BaseAndPricePerformance": {
			vars: map[string]interface{}{"serverless_config": map[string]interface{}{
				"base_capacity":            8,
				"price_performance_target": map[string]interface{}{"enabled": true, "level": 50},
			}},
			want: "not both",
		},
		"TwoRestoreSources": {
			vars: map[string]interface{}{"backup_config": map[string]interface{}{
				"restore_from": map[string]interface{}{"snapshot_name": "a", "recovery_point_id": "b"},
			}},
			want: "exactly one of snapshot_name, snapshot_arn or recovery_point_id",
		},
		"RestoreKeyAlias": {
			vars: map[string]interface{}{"backup_config": map[string]interface{}{
				"restore_from": map[string]interface{}{"snapshot_name": "a", "kms_key_arn": "alias/source"},
			}},
			want: "must be a KMS key ARN",
		},
		"DataApiWithSuppliedPassword": {
			// The SQL executor (and this check) exists only when database objects are declared
			vars: map[string]interface{}{
				"admin_password": "Validation1Password", "admin_password_version": 1,
				"database_config": map[string]interface{}{"roles": map[string]interface{}{"analyst": map[string]interface{}{}}},
			},
			want: "needs the Redshift-managed admin password",
		},
		"NameTooLong": {
			vars: map[string]interface{}{"name": "abcdefghijklmnopqrstuvwxyz0123456789"},
			want: "must be 3 to 48 lowercase letters",
		},
		"PasswordWithRestore": {
			vars: map[string]interface{}{
				"admin_password": "Validation1Password", "admin_password_version": 1,
				"backup_config": map[string]interface{}{"restore_from": map[string]interface{}{"snapshot_name": "a"}},
			},
			want: "admin_password cannot be combined with backup_config.restore_from",
		},
		"ScheduleLabelTrailingHyphen": {
			vars: map[string]interface{}{"backup_config": map[string]interface{}{
				"schedules": []map[string]interface{}{{"label": "daily-", "cron": "0 3 * * ? *", "retention_days": 7}},
			}},
			want: "starting and ending with a letter or digit",
		},
		"NoSecurityGroupFound": {
			vars: map[string]interface{}{"network_config": map[string]interface{}{"security_group_networktag": "no-such-networktag"}},
			want: "No security groups found tagged",
		},
	}

	for name, tc := range cases {
		name, tc := name, tc
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			vars := map[string]interface{}{"name_prefix": generateTestNamePrefix("val")}
			for k, v := range tc.vars {
				vars[k] = v
			}
			opts := expectingFailure(copiedOptions(t, planFixture, vars))

			_, err := terraform.InitAndPlanE(t, opts)
			require.Error(t, err, "plan should fail")
			assert.Contains(t, normalize(err.Error()), tc.want)
		})
	}
}
