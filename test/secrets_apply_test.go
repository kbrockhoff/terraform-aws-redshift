//go:build integration

// Apply tests: billable, run only with -tags integration (make test-apply).

package test

import (
	"fmt"
	"os"
	"strings"
	"testing"

	"github.com/gruntwork-io/terratest/modules/random"
	"github.com/gruntwork-io/terratest/modules/terraform"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// A supplied admin password never appears in state, plan, outputs or function logs
// (spec Security Validation, FR-014). Uses the plan fixture, which can pass admin_password and
// sql_execution_config (the defaults example fixes its inputs). Billable.
func TestSuppliedPasswordNeverLeaks(t *testing.T) {
	t.Parallel()
	cfg := awsConfig(t)
	password := fmt.Sprintf("Leak%sCheck9", strings.ToUpper(random.UniqueId()))
	opts := copiedOptions(t, planFixture, map[string]interface{}{
		"name_prefix":            generateTestNamePrefix("sec"),
		"environment_type":       "Development",
		"admin_password":         password,
		"admin_password_version": 1,
		"sql_execution_config":   map[string]interface{}{"method": "none"},
	})
	opts.PlanFilePath = "tfplan"

	var ci connectionInfo
	defer func() {
		terraform.Destroy(t, opts)
		if ci.NamespaceName != "" {
			deleteFinalSnapshots(t, cfg, ci.NamespaceName)
		}
	}()

	planJSON := terraform.InitAndPlanAndShow(t, opts)
	assert.NotContains(t, planJSON, password, "plan JSON")

	// Apply from configuration, not the saved plan: a retried apply would find the plan stale
	opts.PlanFilePath = ""
	terraform.Apply(t, opts)
	ci = readConnectionInfo(t, opts)

	state, err := os.ReadFile(statePath(opts))
	require.NoError(t, err)
	assert.NotContains(t, string(state), password, "state file")

	outputs, err := terraform.RunTerraformCommandE(t, opts, "output", "-json")
	require.NoError(t, err)
	assert.NotContains(t, outputs, password, "outputs")

	var groups map[string]string
	terraform.OutputStruct(t, opts, "log_group_names", &groups)
	for _, fn := range []string{"sql_executor", "warehouse_ops"} {
		if g, ok := groups[fn]; ok {
			found, err := logGroupHasEvents(t, cfg, g, startOfTime, fmt.Sprintf("%q", password))
			require.NoError(t, err, "searching %s logs", fn)
			assert.False(t, found, "password in %s logs", fn)
		}
	}
}
