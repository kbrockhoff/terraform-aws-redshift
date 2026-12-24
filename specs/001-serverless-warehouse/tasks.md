---

description: "Task list for the serverless data warehouse module MVP"
---

# Tasks: Serverless Data Warehouse Module (MVP)

**Input**: Design documents from `/specs/001-serverless-warehouse/`
**Prerequisites**: plan.md, spec.md, research.md, architecture.md, modules.md, quickstart.md

**Organization**: Tasks are grouped by tier, following the dependency order Foundation → Network
& Identity → Compute & Data → Application → Examples & Tests → Polish. This repository *is* the
module, so files live at the repository root (not `iac/`), with Lambda sources under
`functions/`. See plan.md, Project Structure.

## Format: `[ID] [P?] Description`

- **[ID]**: Sequential task number in execution order
- **[P]**: Can run in parallel with other [P] tasks in the same phase (different files, no
  dependency between them)
- FR-xxx references point to spec.md. Sections in modules.md, architecture.md and research.md
  give the details for each task.

**Validation rule (principles: Validate Before Merge)**: checkpoints use `make` targets, never
raw `terraform`, `tflint` or `go test`. `make check` runs `terraform validate` on the module,
submodules and examples. `make pre-commit` adds formatting, lint and docs.

---

## Phase 1: Setup

**Purpose**: Version constraints, the input contract, environment defaults and tooling

- [X] T001 Raise the AWS provider constraint to `>= 6.28` and add `hashicorp/archive >= 2.4` in versions.tf, examples/defaults/versions.tf, examples/complete/versions.tf, modules/cost-estimation/versions.tf and modules/deployer/versions.tf (research.md R5)
- [X] T002 Add the new input variables with types, defaults and validation blocks exactly as specified in modules.md §1 (`name`, `deployment_type`, `serverless_config`, `usage_limits`, `network_config`, `endpoint_access`, `database_config`, `admin_password` (ephemeral, sensitive), `admin_password_version`, `sql_execution_config`, `workload_role_config`, `backup_config`, `logging_config`, `stable_dns_config`, `idc_config`, `catalog_config`, `s3tables_config`, `authentication_profiles`). `deployment_type` accepts only `serverless` (FR-006). In variables.tf
- [X] T003 Add the MissionCritical rejection to the `environment_type` validation, with the FR-031 message from modules.md §1, in variables.tf
- [X] T004 Extend `local.environment_defaults` with every value in the plan.md Environment Configuration table: base/max RPU, usage limit amount, period and breach action, `max_query_execution_time`, snapshot schedules, final snapshot and its retention, deletion protection, audit and Lambda log retention, alarms, KMS window. Remove the MissionCritical entry, and resolve `effective_config` so non-null `*_config` attributes win (FR-039), in locals.tf
- [X] T005 Add locals for names (`namespace_name`, `workgroup_name` from `name_prefix`/`name`), the full nine-key `config_parameter` map (defaults merged with `serverless_config.config_parameters`, FR-005), feature flags (`create_sql_executor`, `create_warehouse_ops`, `idc_enabled`, `dns_enabled`, `s3tables_enabled`, `catalog_enabled`), and the rendered database declaration plus its SHA-256 hash, in locals.tf
- [X] T006 [P] Create the Lambda source skeletons with package `__init__.py`, `handler.py` stubs returning `{}`, and `tests/` folders in functions/sql_executor/ and functions/warehouse_ops/
- [X] T007 [P] Add `functions/requirements-dev.txt` (pinned `pytest`, `boto3`, `botocore`) and pytest targets `test-functions`, called from the `test` and `validate` targets, in Makefile
- [X] T008 [P] Ignore Lambda build artifacts (`.build/`, `__pycache__/`, `*.zip`) in .gitignore
- [X] T009 Run `make check` (setup checkpoint)

**Checkpoint**: The module validates with the new contract (resources still to come)

---

## Phase 2: Network & Identity Tier

**Purpose**: Network lookups, encryption, IAM roles and log groups (prerequisites for the
warehouse)

**⚠️ CRITICAL**: Must complete before Phase 3. The namespace references the key, roles and log
groups.

- [X] T010 Add `data.aws_subnets.database` (filter `tag:${var.networktags_name} = network_config.subnet_networktag`, VPC filter when `vpc_id` set) and `data.aws_security_groups.database` (filter `tag:${var.networktags_name} = network_config.security_group_networktag`), each used only when IDs are not supplied. Add `local.subnet_ids`/`local.security_group_ids`, with preconditions for ≥ 3 subnets in ≥ 3 AZs and ≥ 1 security group, with clear messages (FR-007, FR-008), in dependencies.tf
- [X] T011 Extend the KMS key policy with statements for Redshift Serverless (`kms:ViaService` redshift-serverless/redshift), Secrets Manager, CloudWatch Logs (`logs.<region>.amazonaws.com` with `kms:EncryptionContext:aws:logs:arn` condition) and Lambda. Each has account conditions (FR-013), in kms.tf
- [X] T012 [P] Create CloudWatch log groups `/aws/redshift/${namespace_name}/${type}` for each `logging_config.exports`, plus `/aws/lambda/<function>` for each Lambda that will be created, with environment retention and the module KMS key and `common_tags` (FR-034, FR-036), in logs.tf
- [X] T013 [P] Create the workload role (trust `redshift.amazonaws.com` and `redshift-serverless.amazonaws.com` with `aws:SourceAccount`; attach `workload_role_config.policy_arns`, `source_policy_documents`, permissions boundary) with no permissions by default (FR-012), in iam.tf
- [X] T014 Add the SQL executor role (Lambda trust with `aws:SourceAccount`; Data API actions on the workgroup ARN; statement reads conditioned on `redshift-data:statement-owner-iam-userid`; `redshift-serverless:GetCredentials`; `secretsmanager:GetSecretValue` on the admin secret only (needed for bootstrap); logs; `kms:Decrypt`; tag `RedshiftDbRoles = module_admin`) per plan.md Security and research.md R2, in iam.tf
- [X] T015 Add the warehouse operations role (Lambda trust with `aws:SourceAccount`; restore, snapshot, namespace get/update, scheduled-action CRUD, `redshift:RegisterNamespace`/`DeregisterNamespace` when catalog enabled, `iam:PassRole` for the scheduler role only, logs, KMS) and the snapshot scheduler role (trust `scheduler.redshift.amazonaws.com` with `aws:SourceAccount`; `redshift-serverless:CreateSnapshot` on this namespace) per research.md R6, in iam.tf
- [X] T016 Run `make check` (network & identity checkpoint)

**Checkpoint**: Network, key, roles and log groups defined. The warehouse can now be built.

---

## Phase 3: Compute & Data Tier

**Purpose**: Namespace, workgroup, limits, the two Lambdas and their invocations, and the
optional access features

**Dependencies**: Phase 2 complete

### Warehouse core

- [X] T017 Create `aws_redshiftserverless_namespace.this`. Set `db_name` and `admin_username` from `database_config`; `manage_admin_password = true` unless `admin_password` is set (then `admin_user_password_wo` + `_version`); `admin_password_secret_kms_key_id`; `kms_key_id`; `iam_roles` (workload + additional); `default_iam_role_arn`; `log_exports`; `depends_on` the audit log groups; `lifecycle.ignore_changes = [db_name, admin_username]`; `common_data_tags` (FR-001, FR-002, FR-013–FR-015). In namespace.tf.
- [X] T018 Create `aws_redshiftserverless_workgroup.this`. Set `base_capacity` or the `price_performance_target` block (exclusive), `max_capacity`, `port`, `track_name`, `publicly_accessible`, `enhanced_vpc_routing`, `subnet_ids`, `security_group_ids`, and one `config_parameter` per key of the full map; add `lifecycle.replace_triggered_by` on the namespace ID (FR-003–FR-005, FR-009, FR-010, FR-030). In workgroup.tf.
- [X] T019 Add `aws_redshiftserverless_usage_limit.this` per effective usage limit (`resource_arn` = workgroup ARN) (FR-037), `aws_redshiftserverless_endpoint_access.this` per `endpoint_access` entry (FR-011), and `aws_redshiftserverless_snapshot.manual` per `backup_config.manual_snapshots` entry, in workgroup.tf

### Warehouse operations Lambda

- [X] T020 [P] Implement functions/warehouse_ops/handler.py per modules.md §3.1:
  - Dispatch on `tf.action`.
  - **create**: restore (`RestoreFromSnapshot`/`RestoreFromRecoveryPoint` with `manageAdminPassword = true` and the KMS key), wait for `AVAILABLE` and resume if already `RESTORING`, then re-apply `expected` through `UpdateNamespace`.
  - Schedules: `CreateScheduledAction` with a `createSnapshot` target (name prefix, retention).
  - Catalog: `RegisterNamespace` (FR-020).
  - **update**: diff schedules by label, register or deregister the catalog, ignore `restore_from`.
  - **delete**: delete schedules and deregister. The protection guard invocation (`guard = true`, destroyed before every other module resource) raises `DeletionProtected` when protected, otherwise takes the final snapshot `<ns>-final-<UTC yyyymmddhhmmss>` and waits (beads awsrs-m09.5, awsrs-m09.6).
  - JSON logging; no secrets in the result.
- [X] T021 [P] Write pytest unit tests with botocore Stubber covering:
  - each action
  - protection raises on delete
  - `restore_from` ignored on update
  - restore resume
  - schedule diffing
  - no final snapshot for Ephemeral

  In functions/warehouse_ops/tests/test_handler.py
- [X] T022 Package and deploy the operations Lambda: `data.archive_file.warehouse_ops` → `.build/warehouse_ops.zip`, and `aws_lambda_function.warehouse_ops` (python3.13, arm64, 256 MB, 900 s, KMS env, its log group, its role). Add `aws_lambda_invocation.warehouse_ops` (`lifecycle_scope = "CRUD"`, input per modules.md §3.1 including `deletion_protection`, `depends_on` the workgroup, `lifecycle.replace_triggered_by` on the namespace ID). All gated by `local.create_warehouse_ops` (FR-026–FR-029). In operations.tf.

### SQL executor Lambda

- [X] T023 [P] Implement SQL rendering in functions/sql_executor/render.py:
  - quoted identifiers validated against `^[A-Za-z_][A-Za-z0-9_$]{0,126}$`
  - roles, users (`PASSWORD DISABLE`), groups, grants
  - `CREATE IDENTITY PROVIDER ... TYPE AWSIDC` and IdC group roles
  - data shares (produce and consume)
  - S3 Tables `CREATE EXTERNAL SCHEMA ... FROM DATA CATALOG DATABASE '<resource_link>' IAM_ROLE default REGION ... CATALOG_ID ...` with `GRANT USAGE`
  - matching DROP statements
  - covers every object type declared in `database_config` (FR-016)
  - redaction of literals for logging
- [X] T024 [P] Implement reconciliation in functions/sql_executor/reconcile.py:
  - Read actual state (`svv_user_info`, `svv_roles`, `svv_role_grants`, `svv_relation_privileges`, `svv_datashares`, `svv_external_schemas`, identity providers) and the ledger `module_admin.managed_objects`.
  - Compute create (declared − ledger), drop (ledger − declared) and repair (declared ∩ ledger with drift).
  - Never touch objects outside the ledger (spec Clarifications Q2, FR-022).
  - Order statements by dependency.
- [X] T025 Implement functions/sql_executor/handler.py:
  - CRUD dispatch.
  - Bootstrap with the admin secret when the ledger is missing: create role `module_admin`, `GRANT ROLE sys:superuser TO ROLE module_admin`, create schema `module_admin` and the ledger table, record the bootstrap (research.md R2).
  - Then use IAM auth through the Data API (`BatchExecuteStatement`, `DescribeStatement` polling, `GetStatementResult`).
  - Run one batch and update the ledger.
  - **delete** drops ledger objects in reverse order.
  - Errors use the `ReconcileFailed: statement #i "<redacted>" failed: <error>` format (FR-023, FR-025).
- [X] T026 Write pytest unit tests covering:
  - rendering and quoting, including rejection of invalid identifiers
  - redaction
  - reconcile create/repair/drop
  - undeclared objects ignored
  - bootstrap runs once
  - error format
  - delete ordering
  - scale: a generated declaration of 500 users, 200 roles and 50 data shares reconciles in one pass with correct ordering and no duplicate statements (spec Scalability)

  In functions/sql_executor/tests/
### Optional access features (inputs to the SQL executor)

- [X] T027 [P] Create `aws_redshift_idc_application.this` (`idc_instance_arn`, `identity_namespace`, display name, IdC IAM role with Redshift trust) and pass its `idc_managed_application_arn` and role ARN into the SQL executor input. Add the precondition that `enabled` requires `instance_arn` (FR-017). In identity.tf.
- [X] T028 [P] Create `aws_redshift_data_share_authorization` for produced shares with account consumers, `aws_redshift_data_share_consumer_association` for consumed shares, and `aws_redshift_authentication_profile` per `authentication_profiles` entry (FR-018, FR-019), in sharing.tf
- [X] T029 [P] For each `s3tables_config.namespaces` entry:
  - Create a resource link `aws_glue_catalog_database` (`target_database { catalog_id = "<account>:s3tablescatalog/<bucket>", database_name = namespace }`).
  - Grant the workload role Lake Formation `DESCRIBE` on the link, and `DESCRIBE`/`SELECT` on the target tables (`catalog_id` = the S3 Tables catalog).
  - Add a read-only IAM policy (`glue:GetCatalog`, `GetDatabase`, `GetTable(s)` on link and target ARNs; `lakeformation:GetDataAccess`) attached to the workload role.

  Gate with `s3tables_config.enabled` (FR-021, research.md). In lakehouse.tf.

### SQL executor packaging and wiring

- [X] T030 Package and deploy the SQL executor: `data.archive_file.sql_executor`, `aws_lambda_function.sql_executor` (python3.13, arm64, 256 MB, 900 s), and `aws_lambda_invocation.sql_reconcile` (`lifecycle_scope = "CRUD"`, input per modules.md §3.2 including `declaration_hash`, `depends_on` `aws_lambda_invocation.warehouse_ops` when it exists, `lifecycle.replace_triggered_by` on the namespace ID). Gate it with `local.create_sql_executor`. For `method = "provider"`/`"none"`, expose rendered statements through `local.rendered_sql` instead (FR-024). In sql.tf.
- [X] T031 Add the precondition that `sql_execution_config.method = "data_api"` requires the managed admin password, with a message pointing to `method = "none"`, in sql.tf

- [X] T032 Run `make check` and `make test-functions` (compute & data checkpoint)

**Checkpoint**: The warehouse, Lambdas and optional access features validate, and the unit tests
pass

---

## Phase 4: Application Tier

**Purpose**: Stable name, alarms, outputs, cost estimation and the deployer policy

**Dependencies**: Phase 3 complete

- [X] T033 [P] Create `aws_route53_record.stable` (CNAME, `stable_dns_config.ttl`, record = `record_name` or `namespace_name`, value = workgroup endpoint address) and `aws_redshiftserverless_custom_domain_association.this` when `certificate_arn` is set. Add the precondition that `enabled` requires `zone_id` (FR-032, FR-033). In dns.tf.
- [X] T034 [P] Add CloudWatch alarms per plan.md Alarms to the existing SNS topic, gated by the effective alarms setting (FR-035): `ComputeCapacity`, `QueriesQueued`, `UsageLimitAvailable`, `QueriesFailed`, namespace storage, and Lambda `Errors` per function; plus an `aws_cloudwatch_event_rule` and target sending Redshift Serverless platform events for this namespace and workgroup to the topic. In alarms.tf.
- [X] T035 [P] Extend the cost-estimation submodule with the inputs and breakdown keys in modules.md §4 (RPU-hours from base RPU × assumed hours, managed storage, snapshots, secret, Lambda, logs, Route 53) using the Pricing API, in modules/cost-estimation/main.tf, modules/cost-estimation/variables.tf and modules/cost-estimation/outputs.tf
- [X] T036 Pass the new cost inputs (environment-derived assumed hours, base RPU, counts) to `module.pricing` (FR-038), in cost-estimation.tf
- [X] T037 Add the outputs in modules.md §2, including the structured `connection_info`, `rendered_sql` and `s3tables_external_schemas`. No secret values; every output safe when `enabled = false` (FR-040, FR-041). In outputs.tf.
- [X] T038 Regenerate the deployer submodule with the `generate-deployer-module` skill so the policy covers every resource in architecture.md §2, Lambda invoke, `iam:PassRole` for module roles, Lake Formation and Glue resource-link actions (FR-042). Keep the AWS provider constraint at `>= 6.28` (set in T001) after regenerating. In modules/deployer/.
- [X] T039 Run `make check` (application tier checkpoint)

**Checkpoint**: The complete module validates

---

## Phase 5: Examples & Tests

**Purpose**: Runnable examples and the Terratest contract tests

**Dependencies**: Phase 4 complete

- [X] T040 [P] Update the defaults example to pass only `name_prefix`, `environment_type = "Development"` and tags (subnets and security groups through NetworkTags), with outputs for `connection_info`, in examples/defaults/main.tf, examples/defaults/variables.tf, examples/defaults/outputs.tf and examples/defaults/terraform.auto.tfvars
- [X] T041 [P] Update the complete example to exercise every FR. It needs S3 Tables fixtures (table bucket, namespace, table) and an optional hosted zone for the stable name, created inside the example and not by the module:
  - `serverless_config` with price-performance target
  - usage limits
  - endpoint access
  - `database_config` with roles, users, a produced data share
  - IdC (variables for instance ARN, default off)
  - catalog registration
  - S3 Tables access
  - stable DNS
  - custom schedules
  - `deletion_protection`

  In examples/complete/main.tf, examples/complete/variables.tf, examples/complete/outputs.tf and examples/complete/terraform.auto.tfvars.
- [X] T042 [P] Add plan-only Terratest cases:
  - `enabled = false` → 0 resources
  - per environment type, the planned usage-limit `breach_action` matches the plan.md table (Baseline `deactivate`, UAT and Production `emit-metric`)
  - each validation failure: MissionCritical, DNS without zone, IdC without instance, invalid RPU, base and price-performance together, two restore sources, `data_api` with write-only password, no security group found

  In test/validation_test.go
- [X] T043 Extend test/defaults_test.go:
  - assert namespace, workgroup, log groups and usage limit exist
  - second plan has no changes
  - a Data API `select 1` succeeds
  - apply completes and the workgroup is available within 15 minutes
  - the connection and user-activity log groups receive events after a Data API query
  - every module resource carries the common tags and data storage resources carry the data tags
  - with `max_query_execution_time = 60`, a query designed to run longer is cancelled
  - destroy takes a final snapshot (Development)
- [X] T044 Extend test/complete_test.go:
  - declared role reads an S3 Tables table and is denied outside scope
  - reconciliation of the complete declaration finishes within 5 minutes, and a repeat apply runs no data-changing statements
  - a hand-created user survives a re-apply
  - a declared user altered by hand is repaired
  - the stable name resolves
  - a Production-profile destroy is blocked, then succeeds with a final snapshot after protection is off
  - restore from that final snapshot into a new instance succeeds, and KMS key, roles and log exports persist (closes beads `awsrs-mpg`, research.md R3)
  - verifies the `sys:superuser` grant bootstrap (research.md R2)
  - renaming the namespace under deletion protection fails; without protection it takes a final snapshot first
- [X] T045 [P] Add a secret-leak test: apply the defaults example with `admin_password` supplied and `sql_execution_config.method = "none"`, then assert the password string is absent from the state file, the `terraform show -json` plan, all outputs and both Lambda log groups (spec Security Validation, FR-014), in test/secrets_test.go
- [X] T046 [P] Add an alarm delivery test: with alarms enabled, subscribe a temporary SQS queue to the alarm topic, force one alarm to `ALARM` with `aws cloudwatch set-alarm-state`, and assert the message arrives within 5 minutes (spec SLO Alerting, FR-035), in test/alarms_test.go
- [X] T047 [P] Add gated optional-feature tests that skip with a clear message when their prerequisites are absent: Identity Center (requires `TEST_IDC_INSTANCE_ARN`; a mapped group's member receives the mapped role) and catalog registration (registration status reaches `Registered`; invitation acceptance documented as a manual step per plan.md), in test/optional_features_test.go
- [X] T048 Update `verify-tests` and `resource-count` targets for the new tests and resource counts in Makefile
- [X] T049 Run `make check` and `make test-functions` (examples checkpoint; apply tests in T056)

**Checkpoint**: Examples validate; plan-only and unit tests pass

---

## Phase 6: Polish & Validation

**Purpose**: Documentation, security scanning and end-to-end validation

- [X] T050 [P] Rewrite README.md usage and feature sections. Cover:
  - defaults and complete examples
  - environment table (MissionCritical not yet supported)
  - required network rules (inbound 5439, outbound 443 to the S3 prefix list, S3 gateway endpoint)
  - settings fixed at creation (`db_name`, `admin_username`, `restore_from`)
  - destroy, final snapshot and deletion protection
  - SQL execution methods and the `module_admin` bootstrap
  - optional features (stable DNS, IdC, catalog, S3 Tables)
  - known AWS behaviours from spec.md Notes
- [X] T051 [P] Document the Lambda functions (inputs, results, ledger, permissions, troubleshooting) in functions/README.md
- [X] T052 [P] Add inline Checkov suppressions with justifications for Lambda not in a VPC and no DLQ (synchronous invocation) in operations.tf and sql.tf
- [X] T053 Clarify the NetworkTags lookup exception in the Terraform style guide (principles v1.1.0 follow-up) in AGENTS.md
- [X] T054 Run `make pre-commit` (format, validate, lint, docs; regenerates terraform-docs sections in README.md and submodule READMEs)
- [X] T055 Run Checkov locally on the repository root and fix or justify every HIGH or CRITICAL finding
- [ ] T056 With user approval and an AWS session (creates billable resources), apply `test/fixtures/deployer-role` and run the apply tests (`make test-defaults`, `make test-complete`, `make test-apply RUN=TestRestoreFromSnapshot`; `make test` is plan-only) while assuming the roles created from the generated deployer policy (see the fixture header), so the policy is proven sufficient for deploy and destroy (spec Security Validation), then `make destroy-examples` and destroy the fixture
- [X] T057 Walk through quickstart.md sections 2–5 against the deployed complete example and correct any step that differs
- [ ] T058 Run `make validate` (final gate before push)

---

## Dependencies & Execution Order

### Phase Dependencies

1. **Setup (T001–T009)**: no dependencies
2. **Network & Identity (T010–T016)**: depends on Setup; blocks Phase 3
3. **Compute & Data (T017–T032)**: depends on Phase 2
4. **Application (T033–T039)**: depends on Phase 3. Outputs, DNS and alarms reference the workgroup and functions.
5. **Examples & Tests (T040–T049)**: depends on Phase 4
6. **Polish (T050–T058)**: depends on Phase 5. T056 needs explicit user approval.

### Resource Ordering (Terraform graph)

```text
dependencies (subnets, SGs) ─┐
kms key ─┬─ log groups ──────┼─> namespace ─> workgroup ─┬─> usage limits / endpoint access / manual snapshots
         └─ IAM roles ───────┘                           ├─> warehouse_ops invocation (restore, schedules, catalog)
idc application ─────────────────────────────────────────┤        └─> sql_reconcile invocation (bootstrap, IdC, objects, S3T schemas)
glue resource links + LF grants ─────────────────────────┘                 (also depends on idc app, links)
workgroup ─> route53 record / custom domain, alarms, outputs
```

Destroy runs in reverse: protection_guard (protection check, final snapshot; depends on every
module resource, so it goes first) → DNS and alarms → sql_reconcile (drops ledger objects) →
warehouse_ops (schedules, catalog) → workgroup → namespace, roles, key.

### Within-Phase Sequencing

- T002 → T003, T004 → T005 (same files: variables.tf, locals.tf)
- T013 → T014 → T015 (same file iam.tf)
- T017 → T018 → T019 (namespace before workgroup; T018/T019 share workgroup.tf)
- T020/T021 can run in parallel; T022 depends on T020
- T023/T024 in parallel; T025 depends on both; T026 depends on T025
- T027, T028, T029 (optional features) are independent of each other and produce inputs for the
  SQL executor, so they come before T030
- T030 depends on T022, T025 and T027–T029; T031 follows T030 (same file sql.tf)
- T035 → T036
- T043 and T044 extend existing test files; T045, T046, T047 add new test files and can run in
  parallel

### Parallel Opportunities

- **Phase 1**: T006, T007, T008
- **Phase 2**: T012, T013 (T014/T015 follow T013 in iam.tf)
- **Phase 3**: T020, T021, T023, T024 (Lambda code), then T027, T028, T029 (optional features,
  separate files)
- **Phase 4**: T033, T034, T035
- **Phase 5**: T040, T041, T042, then T045, T046, T047
- **Phase 6**: T050, T051, T052

Example: after T019, one agent writes the operations Lambda (T020–T022) while another writes SQL
rendering and reconciliation (T023–T026). A third writes identity.tf, sharing.tf and lakehouse.tf
(T027–T029). T030 then wires everything into the SQL executor.

### Environment Order

The module itself is environment-agnostic. Apply tests run Development (defaults example) first,
then the complete example with a Production profile (deletion protection, restore). Consumers
roll out Development → Testing → UAT → Production.

---

## Implementation Strategy

1. Phases 1–2, then `make check`.
2. Phase 3 core (T017–T019), then `make check`. The warehouse is now creatable without the
   optional features or Lambdas.
3. Lambdas and their tests (T020–T031), then `make check` and `make test-functions`.
4. Optional features, application tier and examples.
5. Polish; apply tests only with user approval (T056).
6. Commit after each phase. Do not run `terraform apply` outside the approved test task.

## Notes

- [P] tasks touch different files and have no dependency on each other within the phase.
- Every task cites the file it changes. FR references map to spec.md for acceptance.
- Spec open items addressed by tests: R2 (`sys:superuser` grant) and R3 (restore persistence,
  beads `awsrs-mpg`) in T044.
