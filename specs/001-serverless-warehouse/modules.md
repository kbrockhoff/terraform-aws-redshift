# Module Specifications: Serverless Data Warehouse Module (MVP)

**Plan**: [plan.md](./plan.md) | **Architecture**: [architecture.md](./architecture.md) | **Date**: 2026-12-22

Three deliverables: the root module (`kbrockhoff/redshift/aws`), the two Lambda function
contracts, and changes to the existing submodules. Every input follows the template conventions.
Inputs are grouped into `*_config` objects with `optional()` attributes. A `null` attribute means
"use the environment default".

## 1. Root Module Inputs

### Existing (unchanged)

`enabled`, `name_prefix`, `tags`, `data_tags`, `environment_type`, `networktags_name`,
`encryption_config`, `alarms_config`, `monitoring_config`, `cost_estimation_config`.

**Changed validation**: `environment_type = "MissionCritical"` fails with *"MissionCritical is not
supported for serverless deployments in this release: its 5-minute RPO cannot be met by
serverless backups. It will be available with provisioned support."* (FR-031).

### New

| Variable | Type (abridged) | Default | Validation |
|----------|-----------------|---------|------------|
| `name` | `string` | `null` → namespace/workgroup name = `name_prefix` | `^[a-z0-9-]{3,64}$` after prefixing |
| `deployment_type` | `string` | `"serverless"` | must be `serverless` (FR-006) |
| `serverless_config` | `object({ base_capacity = optional(number), max_capacity = optional(number), price_performance_target = optional(object({ enabled = bool, level = number })), port = optional(number, 5439), track_name = optional(string, "current"), publicly_accessible = optional(bool, false), enhanced_vpc_routing = optional(bool, true), config_parameters = optional(map(string), {}) })` | `{}` | base: 4, or a multiple of 8 from 8 to 1024; max ≥ base, ≤ 1024; level ∈ {1,25,50,75,100}; base and price-performance are exclusive; parameter keys from the allowed nine; port 5431–5455 or 8191–8215 |
| `usage_limits` | `list(object({ usage_type = optional(string, "serverless-compute"), amount = number, period = optional(string, "monthly"), breach_action = optional(string, "log") }))` | `null` → environment limit | usage_type ∈ {serverless-compute, cross-region-datasharing}; period ∈ {daily, weekly, monthly}; breach_action ∈ {log, emit-metric, deactivate} |
| `network_config` | `object({ vpc_id = optional(string), subnet_ids = optional(list(string), []), subnet_networktag = optional(string, "private"), security_group_ids = optional(list(string), []), security_group_networktag = optional(string, "database") })` | `{}` | IDs match `^subnet-` / `^sg-`; precondition: ≥ 3 subnets in ≥ 3 AZs; ≥ 1 security group |
| `endpoint_access` | `map(object({ subnet_ids = list(string), security_group_ids = list(string), owner_account = optional(string) }))` | `{}` | key `^[a-z][a-z0-9-]{0,29}$` |
| `database_config` | see §1.1 | `{}` | see §1.1 |
| `admin_password` | `string`, `ephemeral = true`, `sensitive = true` | `null` → Redshift-managed secret | ≥ 8 chars with upper, lower and a digit; requires `admin_password_version` |
| `admin_password_version` | `number` | `null` | ≥ 1 when `admin_password` is set |
| `sql_execution_config` | `object({ method = optional(string, "data_api"), auth = optional(string, "iam") })` | `{}` | method ∈ {data_api, provider, none}; auth ∈ {iam, secret}; `data_api` requires the managed admin password |
| `workload_role_config` | `object({ policy_arns = optional(set(string), []), source_policy_documents = optional(list(string), []), additional_role_arns = optional(list(string), []), permissions_boundary = optional(string) })` | `{}` | ARNs start `arn:` |
| `backup_config` | see §1.2 | `{}` | see §1.2 |
| `logging_config` | `object({ exports = optional(list(string), ["connectionlog","userlog","useractivitylog"]), retention_days = optional(number) })` | `{}` | exports subset of the three, distinct; retention from the CloudWatch allowed list |
| `stable_dns_config` | `object({ enabled = optional(bool, false), zone_id = optional(string), record_name = optional(string), certificate_arn = optional(string), ttl = optional(number, 60) })` | `{}` | `enabled` requires `zone_id` (FR-032); cert ARN `^arn:[^:]+:acm:` |
| `idc_config` | `object({ enabled = optional(bool, false), instance_arn = optional(string), identity_namespace = optional(string, "awsidc"), display_name = optional(string), group_role_mappings = optional(map(list(string)), {}) })` | `{}` | `enabled` requires `instance_arn` (FR-017) |
| `catalog_config` | `object({ enabled = optional(bool, false), consumer_account_id = optional(string) })` | `{}` | 12-digit account when set (defaults to this account) |
| `s3tables_config` | `object({ enabled = optional(bool, false), namespaces = optional(list(object({ table_bucket_arn = string, namespace = string, tables = optional(list(string)), schema_name = optional(string), grant_to_roles = optional(list(string), []) })), []) })` | `{}` | bucket ARN `^arn:[^:]+:s3tables:`; schema names are valid identifiers; `enabled` requires ≥ 1 namespace |
| `authentication_profiles` | `map(any)` | `{}` | key `^[a-zA-Z0-9-]{1,63}$` |

#### 1.1 `database_config`

```text
object({
  db_name        = optional(string, "dev")      # creation only (ignore_changes)
  admin_username = optional(string, "admin")    # creation only (ignore_changes)
  admin_secret_kms_key_id = optional(string)    # defaults to module key (FR-015)
  roles  = optional(map(object({
    member_of = optional(list(string), [])
    grants    = optional(list(object({
      privileges  = list(string)                 # SELECT, INSERT, USAGE, CREATE, ALL ...
      object_type = string                       # schema | table | all_tables_in_schema | database | datashare
      object_name = string
    })), [])
  })), {})
  users  = optional(map(object({                 # IAM/IdC users; PASSWORD DISABLE
    roles            = optional(list(string), [])
    connection_limit = optional(number)
  })), {})
  groups = optional(map(list(string)), {})       # legacy groups → member users
  datashares = optional(object({
    produce = optional(map(object({
      schemas   = list(string)
      tables    = optional(list(string))         # default: all tables in schemas
      consumers = list(object({ namespace_id = optional(string), account_id = optional(string), region = optional(string) }))
    })), {})
    consume = optional(map(object({
      producer_arn  = string                     # datashare ARN
      database_name = string
    })), {})
  }), {})
})
```

**Validation**: identifiers match `^[A-Za-z_][A-Za-z0-9_$]{0,126}$`; role references resolve to
declared roles, `sys:*` roles or IdC roles; each consumer has exactly one of `namespace_id` or
`account_id`.

#### 1.2 `backup_config`

```text
object({
  restore_from = optional(object({               # creation only (FR-027)
    snapshot_name     = optional(string)
    snapshot_arn      = optional(string)         # required for provisioned snapshots
    recovery_point_id = optional(string)
    owner_account     = optional(string)
  }))
  schedules = optional(list(object({             # null → environment schedules
    label          = string                      # [a-z0-9-]{1,20}
    cron           = string                      # (m h dom mon dow year), ≥ 1h apart
    retention_days = number                      # -1 = indefinitely
  })))
  final_snapshot                = optional(bool)    # null → environment (off only in Ephemeral)
  final_snapshot_retention_days = optional(number)
  deletion_protection           = optional(bool)    # null → on in Production only (FR-029)
  manual_snapshots = optional(map(object({ retention_days = optional(number, -1) })), {})
})
```

**Validation**: `restore_from` has exactly one source; labels are unique.

## 2. Root Module Outputs

| Output | Description |
|--------|-------------|
| `connection_info` | Object: `stable_dns_name` (or null), `endpoint_address`, `port`, `database_name`, `deployment_type`, `workgroup_name`, `namespace_name`, `admin_secret_arn`, `jdbc_url` |
| `deployment_type` | `"serverless"` |
| `namespace_name`, `namespace_id`, `namespace_arn` | Namespace identifiers |
| `workgroup_name`, `workgroup_id`, `workgroup_arn` | Workgroup identifiers |
| `endpoint_address`, `port`, `stable_dns_name` | Connection points |
| `admin_secret_arn` | Secrets Manager ARN of the managed admin secret (null if write-only password) |
| `workload_role_arn`, `workload_role_name` | Default IAM role |
| `endpoint_access` | Map of endpoint name → address/port/VPC endpoint |
| `log_group_names` | Map of log type → log group name |
| `sql_executor_function_arn`, `warehouse_ops_function_arn` | null when not created |
| `rendered_sql` | List of statements (only when `method = "none"` or `"provider"`) |
| `s3tables_external_schemas` | Map of schema name → resource link database |
| existing: `kms_key_id`, `kms_key_arn`, `kms_alias_name`, `alarm_sns_topic_arn`, `alarm_sns_topic_name`, `monthly_cost_estimate`, `cost_breakdown` | unchanged |

No output contains a secret value.

## 3. Lambda Contracts

Both functions receive the `aws_lambda_invocation` CRUD envelope:
`{ ...input, "tf": { "action": "create|update|delete", "prev_input": {...} | null } }`.
They return JSON stored in state, which never contains secrets. Any failure raises, which fails
the Terraform operation.

### 3.1 `warehouse_ops`

**Input**:
`{ namespace_name, workgroup_name, environment_type, kms_key_arn, scheduler_role_arn,
restore_from, schedules[{label, cron, retention_days}], final_snapshot,
final_snapshot_retention_days, deletion_protection, catalog {enabled, consumer_account_id},
expected {kms_key_arn, iam_roles[], default_iam_role_arn, log_exports[]} }`

| Action | Behaviour |
|--------|-----------|
| create | If `restore_from` is set: restore and wait for `AVAILABLE` (timeout 840 s, then fail with resume guidance), then re-apply `expected` through `UpdateNamespace` if different. Create the schedules. `RegisterNamespace` when the catalog is enabled. |
| update | Diff schedules (create/update/delete by label); register or deregister the catalog; ignore `restore_from`. |
| delete | Delete the schedules; deregister. The input carries `final_snapshot_by_guard = true`: the protection check and the final snapshot already ran in the guard invocation below. |

**Result**: `{ restored_from, schedules: [names], final_snapshot_name, catalog_status }`

**Guard input** (`aws_lambda_invocation.protection_guard`, same function):
`{ guard = true, namespace_name, workgroup_name, deletion_protection, final_snapshot,
final_snapshot_retention_days }`

The guard depends on every other module resource, so Terraform creates it last and destroys it
first. Destroy order: guard → DNS and alarms → `sql_executor` delete (drops ledger objects) →
`warehouse_ops` delete (schedules, catalog) → workgroup, namespace, roles, key.

| Action | Behaviour |
|--------|-----------|
| create/update | Nothing. |
| delete | If `deletion_protection`: raise `DeletionProtected: set backup_config.deletion_protection = false and apply before destroying`, before any module resource is removed. Else, if `final_snapshot`: `CreateSnapshot(<ns>-final-<yyyymmddhhmmss>, retention)` and wait, while the declared objects still exist. |

### 3.2 `sql_executor`

**Input**:
`{ workgroup_name, database, admin_secret_arn, auth, idc {enabled, provider_name, namespace,
application_arn, iam_role_arn, group_role_mappings}, declaration {roles, users, groups,
datashares, s3tables_schemas[{schema, link_database, region, grant_to_roles}]},
declaration_hash }`

| Action | Behaviour |
|--------|-----------|
| create/update | Bootstrap if the ledger is missing (admin secret). Then, with IAM auth: read actual state and the ledger, compute the plan (create, repair, drop for ledger-owned objects only), execute one batch, update the ledger. |
| delete | Drop all ledger-owned objects in reverse dependency order; keep `module_admin` and the ledger. |

**Result**: `{ declaration_hash, created: n, repaired: n, dropped: n, ledger_count: n }`

**Error format**:
`ReconcileFailed: statement #<i> "<SQL with literals redacted>" failed: <Redshift error>`

## 4. Submodule Changes

- **`modules/cost-estimation`**: new inputs `redshift_serverless_base_rpu`,
  `redshift_serverless_assumed_hours_per_month` (environment default: Baseline 20, UAT 80,
  Production 300), `redshift_managed_storage_gb` (default 100), `snapshot_storage_gb`,
  `secrets_count`, `lambda_invocations_per_month`, `log_ingest_gb`, `route53_records`. Prices come
  from the Pricing API (`AmazonRedshift` serverless RPU-hour, RMS GB-month). Output adds
  breakdown keys `redshift_compute`, `redshift_storage`, `snapshots`, `secrets`, `lambda`,
  `logs`, `dns`.
- **`modules/deployer`**: regenerate with the `generate-deployer-module` skill / deppolicy MCP so
  the policy covers every resource in architecture.md §2, the Lambda invoke, `iam:PassRole` for
  the module roles, Lake Formation and Glue resource-link actions. Three policies with static
  keys: `main` and `operations` (fixed size, under 6,144 characters at a 24 character
  `name_prefix` and a 48 character namespace name) and `workload` (the statements that grow
  with the mirrored policy ARN and additional role lists, plus the boundary, Route 53 and the
  S3 Tables egress rule).

## 5. Testing Strategy

| Layer | Tool | Cases |
|-------|------|-------|
| Static | `make pre-commit` (fmt, validate, tflint, terraform-docs), Checkov | All modules and examples |
| Plan-only | Terratest | `enabled = false` → 0 resources; each validation error (MissionCritical, DNS without zone, IdC without instance, invalid RPU, exclusive base/price-performance, restore with two sources, data_api without managed password) |
| Apply | Terratest (`examples/defaults`, `examples/complete`) | Resources exist; second plan has no changes; Data API query succeeds; declared role can read an S3 Tables table and is denied outside scope; hand-made user survives reconcile; declared user altered by hand is repaired; Production-profile destroy blocked, then succeeds with final snapshot after protection off; restore from the final snapshot works and the stable name resolves |
| Unit | pytest + botocore Stubber | Reconcile diff (create/repair/drop/ignore undeclared), SQL rendering and quoting, redaction, bootstrap idempotence, ops handler per action including protection and restore-ignored-on-update |

Apply tests create real resources and incur cost. They are the `*_apply_test.go` files behind
the `integration` build tag: run them with `make test-apply` (optionally `RUN=<regex>`),
`make test-defaults` or `make test-complete` (requires an AWS session), and clean up with
`make destroy-examples`. `make test` runs only the Lambda unit tests and the plan-only Terratest
cases and creates nothing.
