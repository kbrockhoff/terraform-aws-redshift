# Research: Serverless Data Warehouse Module (MVP)

**Spec**: [spec.md](./spec.md) | **Plan**: [plan.md](./plan.md) | **Date**: 2026-12-22

Sources: AWS documentation (searched 2026-12-22); the installed AWS provider schema (6.75.0) and
a version bisection of provider schemas; the reference modules reviewed for `intent.md`
(terraform-aws-modules/redshift, cloudposse/redshift-cluster,
AutomateTheCloud/redshift_serverless).

## 1. Technology Decisions

### Cloud, tool and versions

- **Decision**: AWS; Terraform `>= 1.11`; `hashicorp/aws >= 6.28`; `hashicorp/archive >= 2.4`.
- **Rationale**:
  - Terraform 1.11 introduced write-only arguments, used for `admin_user_password_wo`. Latest
    stable at research time: 1.16.5.
  - `aws_redshift_idc_application` first appears in provider **6.28.0**; it is absent from 6.0.0
    through 6.27.0 (bisected). Every other resource and attribute the design uses exists in
    6.0.0 (`admin_user_password_wo`, `price_performance_target`, `track_name`,
    `aws_lambda_invocation.lifecycle_scope`, `aws_redshiftserverless_custom_domain_association`,
    `aws_redshiftserverless_usage_limit`, `aws_redshiftserverless_endpoint_access`,
    `aws_glue_catalog_database.target_database`, `aws_lakeformation_permissions.catalog_id`).
    Latest at research time: 6.75.0.
  - `archive_file` packages the two Lambda sources inside the module.
- **Alternatives considered**:
  - Keep `>= 6.0`: rejected, because enabling Identity Center would fail on 6.0 to 6.27.
  - Require the consumer to create the IdC application and pass its ARN: rejected; it moves
    Redshift-specific setup out of the module for no benefit.
  - AWSCC provider for the missing serverless operations: rejected, because it would take
    ownership of the namespace and add a second provider.

### Reconciliation and operations engine

- **Decision**: Two Python 3.13 Lambda functions (arm64), invoked by `aws_lambda_invocation` with
  `lifecycle_scope = "CRUD"`.
- **Rationale**: the provider has no resources for serverless restore, serverless snapshot
  schedules, final snapshots, catalog registration or idempotent SQL. A CRUD invocation receives
  `tf.action` (`create`, `update`, `delete`) and `tf.prev_input`, which lets the functions act
  like resources: create on create, diff on update, clean up (or refuse) on delete.
- **Alternatives considered**:
  - `aws_redshiftdata_statement`: runs only on create; no update, delete or drift handling.
  - EventBridge Scheduler universal target calling `CreateSnapshot`: its input is static, so the
    snapshot name repeats and the second run fails. The native serverless scheduled action
    (below) is better.
  - `local-exec` provisioners: need the AWS CLI and credentials on the runner, and cannot block
    a destroy reliably.

## 2. Findings That Resolve the Plan's Risks

### R1. Identity Center on a serverless namespace

- **Finding**: the namespace resource has no Identity Center attribute. An existing serverless
  workgroup is connected to Identity Center with SQL run by a database administrator:
  `CREATE IDENTITY PROVIDER "<name>" TYPE AWSIDC NAMESPACE '<ns>' APPLICATION_ARN
  '<IdC managed application ARN>' IAM_ROLE '<role>'`. `ALTER IDENTITY PROVIDER ... enable|disable`
  and `DROP IDENTITY PROVIDER` manage it afterwards.
- **Decision**:
  - `aws_redshift_idc_application` creates the Redshift IdC application.
  - The **SQL executor** runs `CREATE IDENTITY PROVIDER` with its `idc_managed_application_arn`
    and an IdC IAM role, recorded in the ledger. It also creates the IdC group roles
    (`"<namespace>:<group>"`) and grants.
  - The operations Lambda needs no IdC handling.
- **Not in scope**: `modify-lakehouse-configuration` (federated permissions through Lake
  Formation) is a different, newer feature.

### R2. SQL executor database privileges under IAM authentication

- **Finding**:
  - `GetCredentials` creates the database user on first sign-in and grants the **existing**
    database roles named in the principal tag `RedshiftDbRoles`.
  - The tag value is colon-separated (for example `manager:engineer`), so system roles such as
    `sys:superuser`, whose names contain a colon, cannot be named in it.
  - System roles (`sys:superuser`, `sys:secadmin`, `sys:dba`, ...) can be granted with SQL.
- **Decision**: a one-time **bootstrap** in the SQL executor.
  - **First run**: it connects through the Data API with the admin secret
    (`manage_admin_password`), creates role `module_admin`, runs
    `GRANT ROLE sys:superuser TO ROLE module_admin`, and creates the ledger schema.
  - **Every later run**: it uses IAM authentication. The function role carries the tag
    `RedshiftDbRoles = module_admin`, so its database user receives the role automatically.
  - Bootstrap state is a row in the ledger, so it never runs twice.
- **Constraint**: `sql_execution_config.method = "data_api"` with IAM authentication requires
  `manage_admin_password = true` for the bootstrap. Validation fails the plan otherwise and tells
  the consumer to use `auth = "secret"` (not possible with a write-only password) or
  `method = "none"`.
- **Must be verified in the first apply test**: that `sys:superuser` can be granted to a
  user-defined role on Redshift Serverless. Fallback: grant `sys:secadmin` plus object ownership.

### R3. Restore into a namespace created by Terraform

- **Finding**: `RestoreFromSnapshot(namespaceName, workgroupName, snapshotName | snapshotArn,
  ownerAccount, manageAdminPassword, adminPasswordSecretKmsKeyId, maintainIntegration)` restores
  **into an existing namespace**. `snapshotArn` is required for provisioned cluster snapshots.
  With `manageAdminPassword = true`, Secrets Manager manages the restored admin credentials;
  otherwise the snapshot's credentials apply. `RestoreFromRecoveryPoint` is the recovery-point
  equivalent.
- **Decision**:
  - Terraform creates the empty namespace and workgroup, then the operations Lambda restores into
    them on `create` and waits for `AVAILABLE`.
  - It passes `manageAdminPassword = true` and the module key, so the secret stays managed.
  - The namespace has `ignore_changes = [db_name, admin_username]`, because both come from the
    snapshot after restore.
- **Provider check (2026-12-23)**: hashicorp/aws 6.75.0 still has no restore argument on
  `aws_redshiftserverless_namespace` and no serverless restore resource, so restore stays in the
  operations Lambda. No state import is needed afterwards: the restore keeps the namespace and
  workgroup Terraform created, and the next plan reads them back.
- **Built**: `warehouse_ops` restores on `create` only (`restore_from` is ignored on update),
  resumes a restore that a timed-out attempt left running, and then compares the namespace's KMS
  key, IAM roles, default role and log exports with the module's values, putting them back with
  one `UpdateNamespace` call if the restore changed them. Unit tests cover all three sources.
- **Verified (2026-12-23, `TestRestoreFromSnapshot`)**: a manual snapshot encrypted with another
  deployment's key restored into a new namespace once `restore_from.kms_key_arn` named that key
  (without it, Redshift reports the key as inaccessible). Afterwards the namespace used the
  module's key, its workload role (in sync) and all three log exports, held the source's data,
  and a second plan was empty.

### R4. CloudWatch metrics

- **Finding**: namespace `AWS/Redshift-Serverless`.
  - Workgroup dimension: `ComputeCapacity` (RPU, 30-minute average), `ComputeSeconds`,
    `QueriesQueued` and `QueriesRunning` (dimensions `{QueryType, Workgroup}`),
    `DatabaseConnections`, `QueriesFailed`, `UsageLimitAvailable`.
  - Namespace dimension: data and storage metrics.
- **Decision** (Production defaults):
  - `ComputeCapacity` ≥ 90% of `max_capacity` for 3 × 5-minute periods
  - `QueriesQueued` > 10 for 3 × 5 minutes
  - `UsageLimitAvailable` < 10% of the limit
  - `QueriesFailed` > 0 for 2 periods
  - Storage growth on the namespace storage metric (exact name confirmed during implementation
    from `list-metrics`)
  - `AWS/Lambda` `Errors` ≥ 1 for each function

### R5. Minimum provider version

Resolved above: `>= 6.28`.

### R6. Serverless snapshot schedules

- **Finding**: `redshift-serverless:CreateScheduledAction(namespaceName, scheduledActionName,
  roleArn, schedule {at | cron}, targetAction {createSnapshot}, enabled, startTime, endTime)`.
  - The role must trust `scheduler.redshift.amazonaws.com` and allow `CreateSnapshot`.
  - Invocations must be **at least one hour apart**; cron is `(m h dom mon dow year)` in UTC.
  - Action names are 3 to 60 characters, `[a-z0-9-]+`.
- **Decision**:
  - The operations Lambda creates one scheduled action per schedule in `backup_config`, named
    `<namespace>-<label>`, with a snapshot name prefix and retention.
  - It updates or deletes them on `update` and `delete`.
  - Production uses two schedules: hourly (keep 7 days) and daily (keep 35 days).

### Additional findings

- **S3 Tables access requires a Glue resource link.** Redshift queries S3 Tables through a
  resource link database in the account's default catalog that targets
  `s3tablescatalog/<bucket>/<namespace>` (catalog ID `<account>:s3tablescatalog/<bucket>`).
  - The resource link is an `aws_glue_catalog_database` with `target_database`.
  - The warehouse role needs `glue:GetCatalog`, `glue:GetDatabase`, `glue:GetTable(s)` on the
    resource link and target ARNs, and `lakeformation:GetDataAccess`, plus Lake Formation
    `DESCRIBE` on the resource link and `DESCRIBE`/`SELECT` on the target tables.
  - The module creates resource links. Creating them is warehouse-side access, not table-store
    integration, which stays out of scope.
  - The S3 Tables policy is read-only: no `PutTableData`, `CreateTable`, `UpdateTable` or
    `DeleteTable`.
- **Catalog registration**: `redshift:RegisterNamespace(NamespaceIdentifier.ServerlessIdentifier
  {NamespaceIdentifier, WorkgroupIdentifier}, ConsumerIdentifiers [account])`; the status is
  asynchronous (`Registering`). Accepting the invitation and creating the federated catalog
  happen in Lake Formation; they are documented as a consumer step in the MVP.
- **Provider drift on `config_parameter`**: provider 6.x stores every parameter AWS reports, so
  the module always sends the full set (AutomateTheCloud, seen in AWS).
- **Enhanced VPC routing**: COPY or UNLOAD without an S3 route and egress rule hangs until
  `max_query_execution_time` (AutomateTheCloud, seen in AWS). Documented in the README.

## 3. AWS Well-Architected Framework Mapping

| Pillar | Applies to | Practices adopted |
|--------|-----------|-------------------|
| **Operational Excellence** | Lambdas, alarms, IaC | Everything as code, including database objects (reconciliation); no-diff second plan as a release gate; failures surface in the Terraform apply with statement and error; structured JSON logs; runbook for restore and decommissioning in quickstart.md |
| **Security** | KMS, IAM, network, secrets, Data API | CMK with rotation and service-scoped key policy; Redshift-managed admin secret; write-only password alternative; `require_ssl`; private workgroup; no module-created security groups; least-privilege role per function with `aws:SourceAccount`/`aws:SourceArn` trust conditions; Data API instead of opening network access; Lake Formation fine-grained access for S3 Tables; audit logs on in every environment |
| **Reliability** | Backups, restore, deletion | Recovery points plus scheduled snapshots sized to RPO; final snapshot on destroy or replacement; deletion protection for Production enforced by the operations Lambda's delete handler; restore tested in CI for Production profile; data copied across AZs by managed storage |
| **Performance Efficiency** | Workgroup | Base or price-performance-target scaling; `max_capacity` bound; queries queued alarm; `auto_mv` on |
| **Cost Optimization** | Workgroup, usage limits, retention | Pay-per-use compute; smallest base capacity in Baseline; RPU-hour usage limits that deactivate in Baseline; `max_query_execution_time`; short retention in Baseline; monthly cost estimate output; Lambdas run only on change |
| **Sustainability** | Compute | No idle compute; arm64 Lambdas; retention-bounded storage of snapshots and logs |

## 4. Curated Modules

| Component | Candidate | Decision |
|-----------|-----------|----------|
| Redshift | `terraform-aws-modules/redshift/aws` | Not used: provisioned clusters only |
| Redshift Serverless | `AutomateTheCloud/redshift_serverless` | Not used as a dependency: it creates its own security group and IAM role naming, which conflicts with this module's NetworkTags and context conventions. Its regression findings are adopted. |
| Lambda packaging | `terraform-aws-modules/lambda/aws` | Not used: heavy for two dependency-free functions; `aws_lambda_function` + `archive_file` is simpler and keeps the deployer policy small |
| KMS, SNS, alarms | template's existing resources | Reused |

Direct provider resources are therefore the primary approach. This is justified because no
curated module covers serverless with this contract, and the principle "Compose, Don't
Accumulate" discourages wrapping a module with a narrower interface.

## 5. Best Practices Adopted

- Create log groups before the namespace (`depends_on`), or Redshift creates them with infinite
  retention.
- `replace_triggered_by` on the workgroup for namespace replacement.
- Lambda inputs exclude secret values; outputs (`result`) never contain secrets, because the
  result is stored in state.
- The SQL executor quotes every identifier and validates names against
  `^[A-Za-z_][A-Za-z0-9_$]{0,126}$` before rendering SQL; values are never interpolated from
  free text.
- Data API statement results are fetched only for reconciliation reads; writes use
  `BatchExecuteStatement` with `WithEvent = false`.
- One CRUD invocation per function, so ordering is explicit: namespace → workgroup → operations
  (restore, schedules) → SQL executor (bootstrap, IdC, users, shares, S3 Tables schemas) → DNS.

## 6. References

- RestoreFromSnapshot: https://docs.aws.amazon.com/redshift-serverless/latest/APIReference/API_RestoreFromSnapshot.html
- CreateScheduledAction: https://docs.aws.amazon.com/redshift-serverless/latest/APIReference/API_CreateScheduledAction.html
- TargetAction: https://docs.aws.amazon.com/redshift-serverless/latest/APIReference/API_TargetAction.html
- Federated database roles (`RedshiftDbRoles`): https://docs.aws.amazon.com/redshift/latest/mgmt/redshift-iam-access-federated-db-roles.html
- Serverless metrics: https://docs.aws.amazon.com/redshift/latest/mgmt/serverless-audit-logging.html
- Register namespace to Glue Data Catalog: https://docs.aws.amazon.com/redshift/latest/dg/iceberg-integration-register.html
- Query S3 Tables from Redshift: https://docs.aws.amazon.com/redshift/latest/dg/querying-s3Tables.html
- S3 Tables + Lake Formation integration: https://docs.aws.amazon.com/lake-formation/latest/dg/enable-s3-tables-catalog-integration.html
- IdC with existing workgroups (`CREATE IDENTITY PROVIDER`): https://aws.amazon.com/blogs/big-data/integrate-identity-provider-idp-with-amazon-redshift-query-editor-v2-and-sql-client-using-aws-iam-identity-center-for-seamless-single-sign-on/
