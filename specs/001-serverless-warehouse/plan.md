# Architecture Plan: Serverless Data Warehouse Module (MVP)

**Branch**: `001-serverless-warehouse` | **Date**: 2026-12-22 | **Spec**: [spec.md](./spec.md)
**Input**: Infrastructure specification from `/specs/001-serverless-warehouse/spec.md`

**Note**: This template is filled in by the `/iac.plan` command. For deep research, module specs, and quickstart guide, run `/iac.enrichplan` after planning.

## Summary

Build the serverless MVP of the reusable Terraform module `kbrockhoff/redshift/aws`. It deploys an
**Amazon Redshift Serverless** namespace and workgroup, encrypted with a customer-managed KMS key,
with the admin password managed in Secrets Manager and audit logs in CloudWatch Logs. It places
itself on subnets and security groups found by `NetworkTags` (or supplied) and caps compute with
usage limits. One `environment_type` input drives the defaults.

Two module-owned Python Lambda functions, each invoked by Terraform through `aws_lambda_invocation`
with `lifecycle_scope = "CRUD"`, fill gaps the AWS provider leaves:

- **SQL executor**: reconciles declared users, roles, grants, data shares and S3 Tables external
  schemas through the **Redshift Data API**. It touches only objects the module declared.
- **Warehouse operations**: snapshot schedules, restore from a snapshot or recovery point at
  creation, final snapshot and deletion protection on destroy, and Glue Data Catalog registration.

The provider (6.75.0, checked against its schema) has no serverless resource for restore,
scheduled snapshots, final snapshots or catalog registration, and no Identity Center setting on
the namespace.

Optional features, all off by default: stable DNS name (Route 53 record, optional custom domain
with ACM), IAM Identity Center integration, Glue Data Catalog registration, and read-only access to
Amazon S3 Tables through Lake Formation. `environment_type = MissionCritical` is rejected.

## Technical Context

**Cloud Provider**: AWS (single account and Region per module instance; cross-account only for
data shares and endpoint access)
**IaC Tool**: Terraform `>= 1.11` (write-only arguments). Latest stable at planning time: 1.16.5.
**Provider Versions**: `hashicorp/aws >= 6.28` (latest 6.75.0). The floor was raised from the
earlier `>= 6.0` decision because `aws_redshift_idc_application` first appears in 6.28.0
(bisected; see research.md R5). Every other resource and attribute used exists in 6.0.0.
`hashicorp/archive >= 2.4` (new: packages the Lambda functions). Apply `>= 6.28` to the root
module, submodules and examples.
**Module Versions**: No external modules. The existing local submodules `modules/cost-estimation`
and `modules/deployer` are extended.
**Curated Modules**: Evaluated and not used. `terraform-aws-modules/redshift/aws` covers
provisioned clusters only. `terraform-aws-modules/lambda/aws` would add a large dependency for two
small functions; native `aws_lambda_function` + `archive_file` is simpler (principle: Compose,
Don't Accumulate).
**State Backend**: Consumer's choice (this is a module). Terratest runs examples with local state
in temporary directories.
**Environment Strategy**: Driven by the `environment_type` input and the `environment_defaults`
map in `locals.tf`; consumers instantiate the module once per environment with their own state.
**Testing**: Terratest (Go) against `examples/defaults` and `examples/complete`. `make test` runs
the pytest unit tests and the plan-only Terratest cases (creates nothing); the billable apply
tests (`*_apply_test.go`, build tag `integration`) run through `make test-apply` (optionally
`RUN=<regex>`), `make test-defaults` and `make test-complete`. pytest unit tests for both Lambda
functions are part of `make validate`.
**Security Scanning**: Checkov in CI (existing workflow), TFLint.
**Cost Estimation**: Existing `modules/cost-estimation` (AWS Pricing API), extended for Redshift
Serverless RPU-hours, managed storage, snapshots, Secrets Manager, Lambda, CloudWatch Logs and
Route 53.
**Target Environments**: Ephemeral, Development, Testing (Baseline); UAT, Production (Enhanced);
MissionCritical rejected in the MVP; None (explicit values).
**Compliance**: None mandated. Controls support SOC 2, HIPAA, PCI DSS and GDPR consumers.

## Principles Check

Principles v1.3.0. Every gate passes (re-checked after /iac.analyze remediation, 2026-12-22; v1.3.0 records the S3 Tables egress rule exception, 2026-12-23). Items marked † are recorded in Complexity Tracking.

| Principle | Gate | How the plan satisfies it |
|-----------|------|---------------------------|
| Protect Warehouse Data by Default | CMK encryption, TLS, private endpoint, managed credential, access as code, SQL without network access | Module KMS key (or supplied) on namespace, secret, logs, Lambda env vars. `require_ssl = true`. `publicly_accessible = false`. `manage_admin_password = true` by default; supplied passwords only via `admin_user_password_wo`. Access declared in `database_config`, applied by the SQL executor through the Data API (no inbound rules). IdC opt-in. |
| Never Lose Data by Accident | RPO-matched backups, final snapshot, deletion protection, no silent replacement | Native scheduled snapshots per environment; final snapshot taken by the protection guard (a `warehouse_ops` invocation destroyed before every other module resource); the same guard fails the destroy when `deletion_protection` is on, before anything is removed; `db_name` and `admin_username` are in `ignore_changes`, so a rename cannot replace the namespace. |
| Pay Only for the Warehouse the Workload Needs | Pay-per-use, usage limits, cost estimate, advisor recommends only | Serverless only; smallest base capacity in Baseline; RPU-hour usage limits with environment breach actions; `max_query_execution_time` default; monthly cost output. Advisor is out of the MVP. |
| Insulate Clients from Change | Stable outputs; stable name available, opt-in | Output names do not depend on the deployment model (`endpoint`, `port`, `stable_dns_name`, `deployment_type`). Route 53 record + optional custom domain behind `stable_dns_config.enabled = false`. |
| Make Operations Observable and Accountable | Log groups created first with retention/KMS, alarms in Enhanced, tags | Log groups for `connectionlog`, `userlog`, `useractivitylog` and both Lambdas, created before the namespace; alarms on in Production; `common_tags` and `common_data_tags`. |
| Define One Validated Contract for Both Models | `deployment_type`, `*_config` objects, validations, `enabled`, structured outputs | `deployment_type` (only `serverless` accepted), serverless-only settings in `serverless_config`; validation blocks for RPUs, log types, retention, ARNs, MissionCritical; `enabled` gates every resource; `connection_info` structured output. |
| Secure by Construction | Policy documents, no secrets in state, per-Lambda roles, Checkov | All policies via `aws_iam_policy_document`; each Lambda has its own role scoped to this namespace/workgroup; secrets redacted in logs; Checkov suppressions justified inline. |
| Manage Database State Idempotently | Reconcile declared objects only, Data API default, same declaration for all methods | SQL executor keeps a module-owned ledger table and reconciles only ledger objects; `sql_execution_config.method` = `data_api` (default), `provider`, `none`, all fed from one `database_config` rendered in locals. |
| Make Dependencies Explicit | Lookups in `dependencies.tf`; supplied IDs first; NetworkTags only discovery | Subnet and security group lookups (`NetworkTags`, `database`) in `dependencies.tf` with preconditions; everything else (KMS, SNS, hosted zone, certificate, IdC instance, S3 table buckets) is an input. |
| Validate Before Merge | make targets, Terratest, no-diff second plan, Lambda tests | Terratest asserts expected resources, `enabled = false`, validation failures and an empty second plan; pytest added to `make validate`. |
| Lock Versions and Release Semantically | versions.tf everywhere, pinned Lambda deps, release-please | Root, submodules and examples declare Terraform/AWS/archive constraints; Lambdas use only the runtime's boto3 (no third-party deps) and pin `requirements-dev.txt` for tests; release-please, first release v0.1.0. |
| Environment-Driven Defaults | New capabilities defined in `environment_defaults` first | See Environment Configuration table. |
| Serverless First, Provisioned by Choice | No serverless-only contract that breaks provisioned later | Shared inputs are model-neutral (`database_config`, `network_config`, `backup_config`, `logging_config`); serverless knobs isolated in `serverless_config`. |
| Compose, Don't Accumulate | No VPC/SG/zone/S3 Tables creation | Module creates no security groups, subnets, hosted zones, certificates or S3 table buckets. With S3 Tables enabled it adds one HTTPS egress rule to the looked-up database security groups (Iceberg reads need outbound access the database convention denies). |

## Infrastructure Architecture

### Compute Resources

**Redshift Serverless workgroup** (`aws_redshiftserverless_workgroup`)

- `base_capacity` (RPUs; 4, or a multiple of 8 up to 1024) or `price_performance_target`
  (`enabled`, `level` 1/25/50/75/100) as the alternative (FR-004); exactly one is used.
- `max_capacity` caps scaling.
- `port` 5439 default. `enhanced_vpc_routing = true`. `publicly_accessible = false`.
- `track_name` (`current` default).
- `config_parameter`: the module always sends the **full set** (`auto_mv`, `datestyle`,
  `enable_case_sensitive_identifier`, `enable_user_activity_logging = true`,
  `max_query_execution_time`, `query_group`, `require_ssl = true`, `search_path`, `use_fips_ssl`).
  Provider 6.x reports every parameter, so a partial set drifts on every plan (FR-005).
- `lifecycle.replace_triggered_by = [aws_redshiftserverless_namespace.this.namespace_id]`. The
  workgroup must go when the namespace is replaced (FR-030).

**Lambda: SQL executor** (`aws_lambda_function.sql_executor`, Python 3.13, arm64, 256 MB, 900 s)

- Invoked by `aws_lambda_invocation.sql_reconcile` (`lifecycle_scope = "CRUD"`). Its `input` is the
  rendered `database_config` plus a hash, so it runs on create, on every change, and on destroy.
- Calls the Redshift Data API (`BatchExecuteStatement`, `DescribeStatement`,
  `GetStatementResult`) with `WorkgroupName` and IAM authentication (temporary credentials) by
  default, or `SecretArn` when `sql_execution_config.auth = "secret"`.
- Keeps a ledger table (`module_admin.managed_objects`) of every user, role, group, grant, data
  share and external schema it created, and reconciles only those (spec Clarifications Q2).
- Runs the statements in one transaction where Redshift allows it. Any failure raises, and the
  error carries the statement and the Redshift error (secrets redacted), which fails the apply.
- Not in a VPC: the Data API is a public regional endpoint.

**Lambda: warehouse operations** (`aws_lambda_function.warehouse_ops`, Python 3.13, arm64,
256 MB, 900 s)

Invoked twice, both with `lifecycle_scope = "CRUD"`:

- `aws_lambda_invocation.protection_guard`, input `{guard = true, namespace_name,
  workgroup_name, deletion_protection, final_snapshot, final_snapshot_retention_days}`. It
  depends on every other module resource, so Terraform creates it last and destroys it first.
  Create and update do nothing. On delete it raises `DeletionProtected` when
  `deletion_protection = true`, which fails the destroy before any module resource is removed
  (FR-029); otherwise, when `final_snapshot` is on, it calls `CreateSnapshot`
  (`<namespace>-final-<timestamp>`, environment retention) and waits for it, while the declared
  users, roles and grants still exist.
- `aws_lambda_invocation.warehouse_ops`, the operations input below. It depends on the namespace
  and workgroup, so Terraform destroys it before them.

Destroy order: `protection_guard` (protection check, final snapshot) → DNS and alarms →
`sql_reconcile` delete (drops ledger objects) → `warehouse_ops` delete (schedules, catalog) →
workgroup, namespace, roles, key.

The guard and both invocations (`warehouse_ops` and `sql_reconcile`) set
`lifecycle.replace_triggered_by = [aws_redshiftserverless_namespace.this.namespace_id]`, so a
namespace replacement destroys them first, in the same order, against the old namespace before
it is deleted.

The operations handler:

- **create**: when `backup_config.restore_from` is set, calls `RestoreFromSnapshot` (serverless or
  provisioned snapshot ARN) or `RestoreFromRecoveryPoint` into the new namespace and waits until it
  is available. It then creates the native serverless snapshot schedule (`CreateScheduledAction`
  with a `createSnapshot` target, cron and retention, run by a scheduler role) and registers the
  namespace in the Glue Data Catalog (`RegisterNamespace`) when enabled.
- **update**: applies schedule, retention and registration changes. **Ignores** changes to
  `restore_from` (spec Clarifications Q5).
- **delete**: removes the schedule and the catalog registration. The protection check and the
  final snapshot are the guard's (`final_snapshot_by_guard = true` in this input), so they have
  already run.

**Restore and `db_name`**: after a restore, the namespace's database name and admin user come from
the snapshot. `aws_redshiftserverless_namespace` therefore sets
`lifecycle.ignore_changes = [db_name, admin_username]`, so neither a restore nor a later rename
can trigger replacement. This is documented as "set at creation only".

### Data Storage

**Redshift Serverless namespace** (`aws_redshiftserverless_namespace`)

- `namespace_name = "${name_prefix}-${name}"` (validated to fit the 64-character limit). `db_name`
  default `dev`. `admin_username` default `admin`.
- `manage_admin_password = true`, with `admin_password_secret_kms_key_id` (defaults to the module
  key; may differ, FR-015). Alternative: `admin_user_password_wo` + `admin_user_password_wo_version`.
- `kms_key_id` = module CMK (or supplied).
- `iam_roles` = default workload role + additional ARNs; `default_iam_role_arn` = workload role.
- `log_exports = ["connectionlog", "userlog", "useractivitylog"]`;
  `depends_on = [aws_cloudwatch_log_group.redshift]`.
- Tags: `common_data_tags`.

**Managed storage and backups**

- Automatic recovery points (about every 30 minutes, kept 24 hours) are platform-managed.
- Scheduled snapshots: native serverless scheduled action, created by the operations Lambda. Cron
  and retention come from the environment (see Environment Configuration).
- Final snapshot on destroy or replacement (operations Lambda delete handler).
- Manual one-off snapshots: `aws_redshiftserverless_snapshot` entries in
  `backup_config.manual_snapshots` (optional; used in the complete example).

**Usage limits** (`aws_redshiftserverless_usage_limit`)

- `usage_type = "serverless-compute"`: RPU-hours `amount`, `period`
  (`daily`/`weekly`/`monthly`), `breach_action` (`log`/`emit-metric`/`deactivate`).
- Optional `cross-region-datasharing` limit (TB).

**Amazon S3 Tables access** (FR-021, `s3tables_config.enabled = false` by default)

- The consumer lists table bucket ARNs and namespaces (and optionally tables).
- Redshift reaches S3 Tables through a **Glue resource link** (research.md): the module creates
  one `aws_glue_catalog_database` per declared namespace in the default catalog, with
  `target_database { catalog_id = "<account>:s3tablescatalog/<bucket>", database_name = <ns> }`.
- `aws_lakeformation_permissions` grants the workload role `DESCRIBE` on each resource link, and
  `DESCRIBE`/`SELECT` on the target database's tables (`catalog_id` =
  `<account>:s3tablescatalog/<bucket>`). Read-only.
- The workload role's IAM policy allows `glue:GetCatalog`, `glue:GetDatabase*`, `glue:GetTable*`
  and `lakeformation:GetDataAccess` on those resources.
- The SQL executor runs `CREATE EXTERNAL SCHEMA <name> FROM DATA CATALOG DATABASE
  '<resource_link>' IAM_ROLE default REGION '<region>' CATALOG_ID '<account>'` and grants `USAGE`
  to the declared database roles (ledger-tracked).

**Glue Data Catalog registration** (FR-020, `catalog_config.enabled = false` by default)

- The operations Lambda calls `RegisterNamespace` for the Glue Data Catalog consumer.
- Lake Formation permissions on the resulting catalog are granted only to principals the
  consumer lists.

### Networking

The module creates no VPC resources.

- **Subnets**: `network_config.subnet_ids`, or a `data "aws_subnets"` lookup filtered by
  `tag:${networktags_name} = network_config.subnet_networktag` (default `private`; the value is
  configurable) in `network_config.vpc_id` (or the VPC of a tag lookup). Redshift Serverless needs
  at least 3 subnets in 3 AZs in most Regions; a precondition fails the plan if fewer are found.
- **Security groups**: `network_config.security_group_ids`, else `data "aws_security_groups"`
  filtered by `tag:${networktags_name} = database` in the VPC. A precondition fails the plan with a
  clear message when none is found (FR-008). The module never creates security groups; with S3 Tables enabled it adds an HTTPS (443) egress rule to the looked-up groups only.
- **Required rules (documented in README, FR-010)**: inbound TCP 5439 from clients; outbound TCP
  443 to the S3 managed prefix list (COPY/UNLOAD and S3 Tables under enhanced VPC routing); an S3
  gateway endpoint on the subnets' route tables. Without them, COPY hangs until
  `max_query_execution_time`.
- **Endpoint access** (FR-011): `aws_redshiftserverless_endpoint_access` per entry in
  `endpoint_access` (subnets, security groups, owner account).
- **Stable DNS name** (FR-032/033, `stable_dns_config.enabled = false`):
  - `aws_route53_record` (CNAME, TTL 60) `<record_name>.<zone>` → workgroup endpoint address, in
    `stable_dns_config.zone_id` (private zone expected). A precondition fails if enabled without a
    zone.
  - Optional `aws_redshiftserverless_custom_domain_association` with
    `stable_dns_config.certificate_arn`, so TLS verifies against the stable name.
  - Because the record references the workgroup, it moves in the same apply as a replacement.
- **Data API and Lambdas**: public regional AWS endpoints; no VPC attachment, NAT or inbound rules.

### Security

**KMS**: the existing `aws_kms_key.main` (rotation on). Its policy is extended with statements for
Redshift Serverless (`redshift-serverless.amazonaws.com` / `redshift.amazonaws.com` via grants,
`kms:ViaService`), Secrets Manager, CloudWatch Logs
(`logs.<region>.amazonaws.com` with an encryption-context condition), Lambda (env vars) and SNS
(existing). Every statement carries `aws:SourceAccount`/`kms:CallerAccount` conditions.

**IAM roles** (all via `aws_iam_policy_document`, permission boundary input supported):

| Role | Trusted by | Permissions |
|------|-----------|-------------|
| Workload (default) role | `redshift.amazonaws.com` (+ `redshift-serverless.amazonaws.com`), `aws:SourceAccount` | None by default (consumer adds via `workload_role_config.policy_arns` / `source_policy_documents`); S3 Tables read statements when enabled |
| SQL executor role | `lambda.amazonaws.com` | `redshift-data:BatchExecuteStatement/ExecuteStatement` on the workgroup ARN; `redshift-data:DescribeStatement/GetStatementResult/CancelStatement` (scoped by `redshift-data:statement-owner-iam-userid`); `redshift-serverless:GetCredentials` on the workgroup; `secretsmanager:GetSecretValue` on the admin secret only when `auth = "secret"`; logs to its own log group; `kms:Decrypt` on the module key |
| Warehouse operations role | `lambda.amazonaws.com` | `redshift-serverless:RestoreFromSnapshot/RestoreFromRecoveryPoint/CreateSnapshot/GetSnapshot/GetNamespace/UpdateNamespace/Create/Update/DeleteScheduledAction/GetScheduledAction` on this namespace; `redshift:RegisterNamespace/DeregisterNamespace` when catalog enabled; `iam:PassRole` for the scheduler role only; logs; `kms` as needed |
| Snapshot scheduler role | `scheduler.redshift.amazonaws.com` (with `aws:SourceAccount`) | `redshift-serverless:CreateSnapshot` on this namespace (research.md R6) |

**Database identity bootstrap** (research.md R2): `RedshiftDbRoles` maps a role to *existing*
database roles and uses `:` as its separator, so `sys:superuser` cannot be named in it. On its
first run, the SQL executor connects with the admin secret, creates role `module_admin`, runs
`GRANT ROLE sys:superuser TO ROLE module_admin`, and creates the ledger. Afterwards it connects
with IAM authentication; its function role is tagged `RedshiftDbRoles = module_admin`. Because of
the bootstrap, `method = "data_api"` requires the managed admin password (validated). The first
apply test must verify that `sys:superuser` can be granted to a user-defined role; the fallback
is `sys:secadmin` plus object ownership.

**Secrets**: Redshift-managed admin secret (Secrets Manager, rotation by Redshift). No secret value
in variables (except write-only), state, outputs or logs; the SQL executor redacts
`PASSWORD '...'` literals before logging. Database user passwords are not supported; users
authenticate through IAM or Identity Center.

**Identity Center** (FR-017, `idc_config.enabled = false`): `aws_redshift_idc_application`
(`idc_instance_arn` required when enabled, `identity_namespace`, an IdC role; provider ≥ 6.28).
The SQL executor connects the workgroup with `CREATE IDENTITY PROVIDER "<name>" TYPE AWSIDC
NAMESPACE '<ns>' APPLICATION_ARN '<idc_managed_application_arn>' IAM_ROLE '<role>'`
(research.md R1) and applies group → role mappings (`"<ns>:<group>"` roles and grants). All of
it is ledger-tracked.

**Data shares** (FR-019): producer shares created by SQL (`CREATE DATASHARE`, `ALTER DATASHARE ADD`,
`GRANT USAGE ON DATASHARE ... TO NAMESPACE | ACCOUNT`); cross-account authorization with
`aws_redshift_data_share_authorization`; consumer side with
`aws_redshift_data_share_consumer_association` and `CREATE DATABASE ... FROM DATASHARE` by SQL.

**Authentication profiles**: `aws_redshift_authentication_profile` per entry (FR-018).

**Static analysis**: Checkov in CI; expected suppressions (each justified inline): Lambda not in a
VPC (Data API is public), Lambda without DLQ (synchronous invocation).

### Environment Configuration

Defaults in `local.environment_defaults` (extends the existing map). `None` uses explicit values.

| Setting | Ephemeral | Development | Testing | UAT | Production |
|---------|-----------|-------------|---------|-----|------------|
| Base capacity (RPU) | 4 | 4 | 4 | 8 | 32 |
| Max capacity (RPU) | 16 | 32 | 32 | 64 | 256 |
| Usage limit (RPU-hours / period) | 8 / daily | 24 / daily | 24 / daily | 1,000 / monthly | 10,000 / monthly |
| Usage limit breach action | deactivate | deactivate | deactivate | emit-metric | emit-metric |
| `max_query_execution_time` (s) | 3,600 | 3,600 | 3,600 | 14,400 | 14,400 |
| Scheduled snapshots | none | daily, keep 7 days | daily, keep 7 days | every 12 h, keep 14 days | hourly, keep 7 days + daily, keep 35 days |
| Final snapshot on destroy | no | yes, keep 7 days | yes, keep 7 days | yes, keep 30 days | yes, keep indefinitely |
| Deletion protection | off | off | off | off | **on** |
| Audit log retention (days) | 7 | 7 | 14 | 365 | 365 |
| Lambda log retention (days) | 7 | 7 | 14 | 365 | 365 |
| Alarms | off | off | off | on | on |
| KMS deletion window (days) | 7 | 7 | 14 | 14 | 30 |
| `MissionCritical` | rejected by validation (FR-031) | | | | |

Recovery: Production RPO 1 h is met by the 30-minute recovery points plus hourly snapshots; RTO
4 h by restore into a new namespace through the module (`restore_from`). Development and Testing
RPO 24 h by daily snapshots; UAT 12 h by 12-hourly snapshots.

**Alarms** (UAT and Production default, `alarms_config`; research.md R4), namespace
`AWS/Redshift-Serverless`, all sent to the existing SNS topic (module-created or supplied):

- `ComputeCapacity` ≥ 90% of `max_capacity` for 3 × 5 min
- `QueriesQueued` > 10 for 3 × 5 min
- `UsageLimitAvailable` < 10% of the limit
- `QueriesFailed` > 0 for 2 periods
- namespace storage growth (metric name confirmed from `list-metrics` during implementation)
- `AWS/Lambda` `Errors` ≥ 1 for each function

**Platform events** (FR-035, when alarms are enabled): an EventBridge rule on source
`aws.redshift-serverless`, filtered to this namespace and workgroup, sending to the SNS topic.
Confirm the event source and detail types during implementation.

### Complexity Level

**Both levels, selected per deployment by `environment_type`.** This is a reusable module.
Baseline (Ephemeral, Development, Testing) gives a secure, small, cheap warehouse that stops at its
usage limit. Enhanced (UAT, Production) adds larger capacity, longer retention and alarms; Production also
turns on deletion protection by default (UAT may opt in). The two Lambdas exist in both levels because they deliver requirements the provider
cannot (restore, snapshots, final snapshot, reconciliation). They are created only when a feature
needs them:

- The SQL executor is created only when `database_config` declares something and
  `method = "data_api"`.
- The operations Lambda is created when any of the following applies: snapshots, a final
  snapshot, deletion protection, restore or catalog registration.

### State Management

A module does not choose a backend; consumers keep one state per environment in their own remote
backend (for example S3 with native lockfile, as in `terraform-aws-s3backend`). State contains no
secret values: the admin password is either managed by Redshift or write-only, and Lambda results
exclude secrets. Examples and Terratest use local state in a temporary working directory, with
unique `name_prefix` values per run. `make destroy-examples` cleans up leftovers.

## Project Structure

### Documentation (this infrastructure)

```text
specs/001-serverless-warehouse/
├── spec.md              # Infrastructure specification (technology-agnostic) - /iac.specify
├── plan.md              # This file - architecture plan - /iac.plan
├── tasks.md             # Implementation tasks - /iac.tasks
├── checklists/
│   └── requirements.md  # Spec quality checklist
│
│   # Enrichment artifacts (/iac.enrichplan, 2026-12-22):
├── research.md          # Decisions, findings R1–R6, Well-Architected mapping, references
├── architecture.md      # Component view, resource inventory, lifecycle flows
├── modules.md           # Root module inputs/outputs, Lambda contracts, tests
└── quickstart.md        # Provision, validate, operate, recover
```

### Source Code (repository root)

```text
.
├── versions.tf             # Terraform >= 1.11, aws >= 6.0, archive >= 2.4; module_version
├── variables.tf            # Inputs: deployment_type, serverless_config, database_config,
│                           #   network_config, backup_config, logging_config, sql_execution_config,
│                           #   stable_dns_config, idc_config, catalog_config, s3tables_config,
│                           #   usage_limits, endpoint_access, plus existing common inputs
├── locals.tf               # environment_defaults (extended), effective_config, names, tags,
│                           #   rendered database declaration and config_parameter set
├── dependencies.tf         # Caller identity, Region, partition, subnet and security group
│                           #   NetworkTags lookups with preconditions
├── kms.tf                  # Module CMK and policy (extended)
├── namespace.tf            # aws_redshiftserverless_namespace
├── workgroup.tf            # aws_redshiftserverless_workgroup, usage limits, endpoint access
├── iam.tf                  # Workload, SQL executor, operations and scheduler roles
├── logs.tf                 # CloudWatch log groups (audit logs, Lambda logs)
├── operations.tf           # warehouse_ops Lambda, packaging, aws_lambda_invocation (CRUD)
├── sql.tf                  # sql_executor Lambda, packaging, invocation; provider/none outputs
├── sharing.tf              # Data share authorization/association, authentication profiles
├── identity.tf             # aws_redshift_idc_application + IdC IAM role (optional)
├── lakehouse.tf            # Glue resource links + Lake Formation permissions for S3 Tables
├── dns.tf                  # Route 53 record, custom domain association (optional)
├── alarms.tf               # SNS topic (existing) and CloudWatch alarms (extended)
├── cost-estimation.tf      # pricing submodule call (extended inputs)
├── main.tf                 # Section index / shared resources only
├── outputs.tf              # connection_info, identifiers, secret ARN, roles, logs, SQL (none
│                           #   method), cost estimate
├── functions/
│   ├── sql_executor/
│   │   ├── handler.py      # CRUD entry point, reconciliation, Data API client
│   │   ├── reconcile.py    # Diff of declared vs ledger vs actual
│   │   ├── render.py       # SQL rendering shared with the "none"/"provider" methods' outputs
│   │   └── tests/          # pytest unit tests (botocore Stubber)
│   └── warehouse_ops/
│       ├── handler.py      # create/update/delete: restore, schedule, final snapshot, protection,
│       │                   #   catalog registration, IdC association
│       └── tests/
├── modules/
│   ├── cost-estimation/    # extended for Redshift Serverless, Lambda, Logs, Route 53, Secrets
│   └── deployer/           # regenerated deployer policy for every resource above
├── examples/
│   ├── defaults/           # name_prefix + environment_type + NetworkTags only
│   └── complete/           # every FR: restore, snapshots, usage limits, endpoint access,
│                           #   stable DNS, IdC, data share, catalog, S3 Tables, SQL declaration
├── test/                   # Terratest: defaults, complete, enabled=false, validation,
│                           #   second-plan-no-changes
├── Makefile                # add pytest to test/validate targets
└── README.md               # usage, required network rules, replacement and destroy behaviour
```

**Structure Decision**: Keep the template's flat root-module layout (one file per concern, as the
existing `kms.tf`, `alarms.tf` and `dependencies.tf` already do), with Lambda sources under
`functions/` and the existing `modules/`, `examples/` and `test/` directories. No `iac/`
subdirectory: the repository *is* the module. There are no per-environment tfvars;
`environment_type` replaces them.

## Complexity Tracking

| Violation | Why Needed | Simpler Alternative Rejected Because |
|-----------|------------|-------------------------------------|
| Two module-owned Lambda functions invoked by Terraform | Spec requires reconciliation of database objects (FR-022/023), restore (FR-027), scheduled and final snapshots (FR-026/028) and deletion protection (FR-029). The AWS provider has no resources for restore, serverless snapshot schedules, final snapshots or catalog registration, and `aws_redshiftdata_statement` runs only on create without drift handling | `aws_redshiftdata_statement` (no update, no delete, no drift); EventBridge Scheduler universal target for snapshots (static input cannot produce unique snapshot names); `local-exec` provisioners (need the CLI and credentials on the runner and cannot fail a destroy reliably); AWSCC provider (would take ownership of the namespace and add a second provider) |
| New provider `hashicorp/archive` | Packages the Lambda sources inside the module so consumers need no build step | Prebuilt zip committed to the repo (binary in git, drifts from source); S3-hosted artifacts (extra bucket and release process) |
| `ignore_changes = [db_name, admin_username]` on the namespace | After a restore these come from the snapshot; without ignoring them the next plan would replace (delete) the restored namespace | Conditional ignore is not possible in Terraform; replacing on rename contradicts Never Lose Data by Accident |
| NetworkTags lookups for subnets and security groups | Decided in intent.md and principles (Make Dependencies Explicit allows exactly this) | Requiring IDs in every environment duplicates network data per environment |

## Research Outcomes (`/iac.enrichplan`, 2026-12-22)

| # | Risk | Outcome |
|---|------|---------|
| R1 | Identity Center association | Resolved: SQL `CREATE IDENTITY PROVIDER ... TYPE AWSIDC`, run by the SQL executor; no operations-Lambda fallback |
| R2 | SQL executor privileges | Resolved by design: bootstrap `module_admin` (granted `sys:superuser`) with the admin secret, then IAM auth via `RedshiftDbRoles = module_admin`. Verify the `sys:superuser` grant in the first apply test. |
| R3 | Restore into a Terraform-created namespace | API confirmed (`RestoreFromSnapshot` into an existing namespace/workgroup, `snapshotArn` for provisioned, `manageAdminPassword`). Whether KMS key, roles and log exports persist is verified in an apply test; the handler re-applies them if not. Beads `awsrs-mpg` stays open until then. |
| R4 | Metric names | Resolved: `ComputeCapacity`, `QueriesQueued`, `QueriesFailed`, `UsageLimitAvailable` (storage metric name confirmed during implementation) |
| R5 | Minimum provider | Resolved: `>= 6.28` |
| R6 | Serverless snapshot schedule API | Resolved: `CreateScheduledAction` with `createSnapshot` target; role trusts `scheduler.redshift.amazonaws.com`; invocations ≥ 1 h apart |
| — | S3 Tables access path | New: requires Glue resource links, created by the module |

**Principles Check, after design**: all gates still pass.

- *Make Dependencies Explicit*: the S3 table buckets remain inputs. The resource links the module
  creates belong to the warehouse's access path.
- *Compose, Don't Accumulate*: the module still creates no table buckets, namespaces, tables or
  catalog integration.
- *Lock Versions*: the raised AWS provider floor (`>= 6.28`) is recorded above.
