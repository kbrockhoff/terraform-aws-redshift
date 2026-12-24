# AWS Redshift Terraform Module

Provisions an Amazon Redshift Serverless data warehouse (namespace and workgroup) in an existing
VPC, with its encryption key, IAM roles, audit logging, usage limits, snapshots, alarms and the
database roles, users, grants and datashares you declare. A warehouse can start empty or be
restored from a snapshot or recovery point. Optional features add a stable DNS name, IAM Identity
Center sign-in, AWS Glue Data Catalog registration and read-only access to Amazon S3 Tables.

Provisioned clusters are not supported in this release (`deployment_type` accepts only
`"serverless"`); the interface is shaped so they can be added later.

## Features

- **Environment-aware defaults**: capacity, usage limits, query timeout, snapshot schedules,
  final snapshot, deletion protection, log retention and alarms follow `environment_type`.
- **Declared database objects**: roles, users, groups, grants and datashares are reconciled
  through the Redshift Data API by a module Lambda, tracked in a ledger table so objects created
  by hand are left alone.
- **Backups**: native scheduled snapshots, a final snapshot on destroy or replacement, deletion
  protection, and restore at creation.
- **Security**: customer managed KMS key, Redshift-managed admin secret (or a write-only password),
  private workgroup, enhanced VPC routing, least privilege roles and a deployer policy for CI/CD.
- **Observability**: connection, user and user-activity logs in CloudWatch, alarms for capacity,
  queueing, failures, usage limits, storage growth and module functions, and Redshift events,
  all delivered to one SNS topic.
- **Cost estimate**: monthly on-demand estimate from live AWS Pricing API prices.

## Usage

### Defaults example

Only a prefix and environment; subnets and security groups are found through NetworkTags.

```hcl
module "warehouse" {
  source = "kbrockhoff/redshift/aws"

  name_prefix      = "dev-usw2"
  environment_type = "Development"
  tags             = { Team = "analytics" }
}
```

See [examples/defaults](examples/defaults). It creates 16 resources.

### Complete example

[examples/complete](examples/complete) exercises every feature: a price-performance target,
usage limits, a managed VPC endpoint, declared roles, users and a datashare, custom snapshot
schedules, deletion protection, catalog registration, S3 Tables access and a stable name in a
private hosted zone. It creates its own S3 Tables bucket and hosted zone as fixtures.

```hcl
module "warehouse" {
  source = "kbrockhoff/redshift/aws"

  name_prefix      = "prod-usw2"
  name             = "analytics"
  environment_type = "Production"

  serverless_config = {
    max_capacity             = 128
    price_performance_target = { enabled = true, level = 50 }
  }

  database_config = {
    db_name = "analytics"
    roles = {
      analyst = {
        grants = [
          { privileges = ["USAGE"], object_type = "schema", object_name = "public" },
          { privileges = ["SELECT"], object_type = "all_tables_in_schema", object_name = "public" },
        ]
      }
    }
    users = {
      report_reader = { roles = ["analyst"], connection_limit = 10 }
    }
  }

  stable_dns_config = { enabled = true, zone_id = "Z0123456789ABCDEFGHIJ" }
}
```

Connect with the `connection_info` output. It holds the stable name (when enabled), endpoint,
port, database, the admin secret ARN and a JDBC URL, and never a secret value.

## Environment Type Configuration

`environment_type` sets the defaults below. Any attribute you set in a `*_config` object wins over
the default; `None` applies no defaults.

| Type | Base / max RPU | Usage limit | Max query time | Snapshots | Final snapshot | Deletion protection | Log retention | Alarms | RPO | RTO |
|------|---------------|-------------|----------------|-----------|----------------|---------------------|---------------|--------|-----|-----|
| `Ephemeral` | 4 / 16 | 8 RPU-h daily, deactivate | 3600 s | recovery points only | no | no | 7 days | off | N/A | 48h |
| `Development` | 4 / 32 | 24 RPU-h daily, deactivate | 3600 s | daily, kept 7 days | yes | no | 7 days | off | 24h | 48h |
| `Testing` | 4 / 32 | 24 RPU-h daily, deactivate | 3600 s | daily, kept 7 days | yes | no | 14 days | off | 24h | 48h |
| `UAT` | 8 / 64 | 1000 RPU-h monthly, emit-metric | 14400 s | every 12 h, kept 14 days | yes | no | 365 days | on | 12h | 24h |
| `Production` | 32 / 256 | 10000 RPU-h monthly, emit-metric | 14400 s | hourly (7 days) and daily (35 days) | yes | yes | 365 days | on | 1h | 4h |
| `MissionCritical` | not supported in this release: its 5-minute RPO cannot be met by serverless backups | | | | | | | | 5m | 1h |

Redshift Serverless keeps 24 hours of recovery points every 30 minutes in every environment.

## Network Requirements

The module never creates network resources (the one exception is the S3 Tables egress rule
below). It places the workgroup in subnets found by
`NetworkTags` (default `private`, at least three subnets in three Availability Zones) and uses
existing security groups tagged `database`, or the IDs you pass in `network_config`.

The security groups must allow:

- **Inbound TCP 5439** (or your `serverless_config.port`) from the clients. The module's Lambda
  functions run outside the VPC and use the Redshift Data API, so they need no rule.
- **Outbound TCP 443** to the Amazon S3 managed prefix list for `COPY`, `UNLOAD`, Spectrum and
  S3 Tables. With enhanced VPC routing on (the default), the VPC also needs an **S3 gateway
  endpoint** (or a NAT route). Without that route, loads hang until the maximum query time.
- **Outbound TCP 443** to the AWS Glue, AWS Lake Formation, AWS STS and Amazon S3 Tables
  endpoints when `s3tables_config` is enabled, through a NAT route or interface VPC endpoints.
  Database security groups have no outbound access by convention, which is wrong once the
  warehouse fronts Iceberg tables, so **the module adds this rule** (443 to `0.0.0.0/0`) to the
  security groups it looks up by `NetworkTags`. Security groups you pass in
  `network_config.security_group_ids` are left alone: add the rule there yourself. Without it, S3
  Tables queries fail with `AwsClientException ... Connection timeout`.

The module adds no other rules; manage them with the security groups in your network stack.

## Settings Fixed at Creation

- `database_config.db_name` and `database_config.admin_username` are ignored after creation;
  changing them in place would replace the namespace and delete its data.
- `backup_config.restore_from` is read only when the warehouse is created. A snapshot or recovery
  point from another deployment is encrypted with that deployment's KMS key: set
  `restore_from.kms_key_arn` to it, and keep the key enabled until the restore finishes. The
  module lets its operations function use that key through Redshift only. A key in another
  account must also allow this account in its key policy.
- Changing `name_prefix` or `name` replaces the namespace. The module takes a final snapshot first
  (when enabled) and refuses while deletion protection is on.
- The namespace name (`name_prefix`, or `name_prefix-name`) is at most 48 characters, so the IAM
  roles, Lambda functions and EventBridge rule named after it stay within 64 characters.
- `admin_password` cannot be combined with `backup_config.restore_from`: a restored warehouse
  keeps the snapshot's admin credentials, so the plan fails instead of ignoring the password.
  Restore with the managed password, then set your own in a later apply after removing
  `restore_from`.
- Snapshot schedule labels are 1 to 20 lowercase letters, digits or hyphens that start and end with
  a letter or digit. Each schedule is named `<namespace>-<label>` cut to 60 characters, and those
  names must be distinct.

## Destroy, Final Snapshot and Deletion Protection

On destroy or replacement, the warehouse operations Lambda takes a final snapshot before anything
else is removed (so it still holds the declared users, roles and grants), named
`<namespace>-final-<yyyymmddhhmmss>` when `backup_config.final_snapshot` is true, kept for
`final_snapshot_retention_days`. With `deletion_protection` on, destroy and replacement fail with
`DeletionProtected` before anything is removed: a protection guard that depends on every other
module resource is destroyed first, and it refuses. Set protection to false and apply before
destroying. Destroy also schedules the
module's KMS key for deletion: cancel that deletion if you may restore the final snapshot later.

## SQL Execution and the `module_admin` Bootstrap

`sql_execution_config.method` selects how declared database objects are applied:

| Method | Behaviour |
|--------|-----------|
| `data_api` (default) | A module Lambda reconciles the declaration through the Redshift Data API on every change. |
| `provider` | Nothing is run; the `rendered_sql` output holds the statements for a SQL provider you configure. |
| `none` | Nothing is run; apply `rendered_sql` yourself. |

`rendered_sql` holds the same create statements the Data API executor runs, Identity Center
included (`CREATE IDENTITY PROVIDER`, one role per mapped group and its role grants). With
`provider` or `none`, the module does not authorize datashare consumers in other accounts, because
the shares do not exist until you run `rendered_sql`: after running it, authorize each consumer
account yourself (for example with `aws_redshift_data_share_authorization`).

On first run, `data_api` uses the Redshift-managed admin secret once to create the role
`module_admin`, grant it `sys:superuser` and create the ledger table
`module_admin.managed_objects`. After that, it connects with IAM credentials as a role mapped to
`module_admin`. This needs the managed admin secret, so supplying `admin_password` requires
`method = "none"` or `"provider"`.

`admin_password` is ephemeral and sent to Redshift write-only, so the module never stores it.
Pass it from a variable you also declare with `ephemeral = true`, or from an ephemeral resource
(for example `ephemeral "aws_secretsmanager_secret_version"`): Terraform writes ordinary input
variables into saved plan files.

Reconciliation runs only when the declaration (or another Lambda input) changes. Objects created
by hand and not declared are never dropped; declared users altered by hand are repaired on the
next reconciliation, not on an apply that changes nothing. Grants are trusted from the ledger and
not checked for drift.

## Optional Features

| Feature | Enable with | Notes |
|---------|-------------|-------|
| Stable DNS name | `stable_dns_config = { enabled = true, zone_id = "..." }` | CNAME that survives replacement; `certificate_arn` adds a Redshift custom domain for TLS hostname validation. |
| IAM Identity Center | `idc_config = { enabled = true, instance_arn = "..." }` | Creates the Redshift IdC application; `group_role_mappings` grants database roles to IdC groups. |
| Glue Data Catalog | `catalog_config = { enabled = true }` | Registers the namespace with the catalog of `consumer_account_id` (default: this account). Accepting the invitation is a manual step in the consumer account. |
| S3 Tables (read only) | `s3tables_config = { enabled = true, namespaces = [...] }` | Creates a Glue resource link per entry, and an external schema once the entry's `lakeformation_granted` is set. The Lake Formation grants are made outside the module (see [S3 Tables and Lake Formation](#s3-tables-and-lake-formation)). The link is named `<warehouse namespace name>_<schema>` from the entry's schema name (`schema_name`, or `namespace`), lowercased with `-` and `$` replaced by `_`. The table bucket must be in the warehouse region and the account needs the S3 Tables integration with AWS analytics services. |

## S3 Tables and Lake Formation

The module makes **no Lake Formation changes**. Lake Formation permissions decide who can read
which data, so separation of duties (for example SOC 2 change management and least privilege)
keeps them with a Lake Formation administrator, outside the pipeline that deploys this module.
Neither the module nor its `modules/deployer` policies call `lakeformation:GrantPermissions` or
`lakeformation:RevokePermissions`, and the pipeline role does not need to be a Lake Formation
administrator.

Enabling S3 Tables access for an entry takes two applies with a Lake Formation step between them:

1. **Apply with `lakeformation_granted = false`** (the default). The module creates the workload
   role, the Glue resource link, the workload role's IAM read policy and the security group
   egress rule. It does not create the external schema yet. The `lakeformation_grants_required`
   output lists the grants to make.
2. **The Lake Formation administrator grants**, for each entry, to the workload role
   (`workload_role_arn`):

   | Grant | Permissions | Resource |
   |-------|-------------|----------|
   | `<schema>/link` | `DESCRIBE` | Database `<link database>` in this account's catalog (the resource link) |
   | `<schema>/namespace` | `DESCRIBE` | Database `<namespace>` in catalog `<bucket owner>:s3tablescatalog/<bucket>` |
   | `<schema>/table/<table>` or `<schema>/tables` | `DESCRIBE`, `SELECT` | The listed tables, or all tables in the namespace, in the same catalog |

   For example, with the AWS CLI:

   ```sh
   terraform output -json lakeformation_grants_required | jq -c 'to_entries[].value' |
   while read -r g; do
     principal=$(jq -r .principal_arn <<<"$g")
     resource=$(jq -c 'if .table_wildcard then {Table: {CatalogId: .catalog_id, DatabaseName: .database_name, TableWildcard: {}}}
       elif .table_name then {Table: {CatalogId: .catalog_id, DatabaseName: .database_name, Name: .table_name}}
       else {Database: {CatalogId: .catalog_id, Name: .database_name}} end' <<<"$g")
     aws lakeformation grant-permissions \
       --principal DataLakePrincipalIdentifier="$principal" \
       --permissions $(jq -r '.permissions | join(" ")' <<<"$g") \
       --resource "$resource"
   done
   ```

   The `aws_lakeformation_permissions` resources in `examples/complete` do the same from the
   administrator's side, with a provider that uses the administrator's credentials.
3. **Apply again with `lakeformation_granted = true`** on the entry. The SQL executor creates the
   external schema and grants `USAGE` to the entry's `grant_to_roles`.

Lake Formation prerequisites that also stay with the administrator:

- The S3 Tables integration with AWS analytics services is enabled, so the table buckets appear in
  `s3tablescatalog` under Lake Formation.
- The pipeline role can create databases (the resource links) in this account's catalog: Lake
  Formation `CREATE_DATABASE` on the catalog. The account default grants it through
  `IAMAllowedPrincipals`. If that default was removed, grant it to the pipeline role.
- The grants name the workload role and the resource link, which only exist after step 1, and
  both are replaced when `name` or `name_prefix` changes. Before such a rename, set
  `lakeformation_granted = false`, then repeat steps 2 and 3 for the new names. Removing an
  entry, or destroying the module, leaves the administrator's grants on deleted resources. The
  administrator revokes them.

Upgrading from 0.1.0, which made the grants itself: the module forgets those grants without
revoking them (`removed` blocks), so queries keep working. Hand them to the Lake Formation
administrator and set `lakeformation_granted = true` on each entry in the same apply. Otherwise
the SQL executor drops the external schemas.

## Known AWS Behaviours

- Changing the namespace name or initial database name replaces the namespace and deletes its
  data; the module guards this with final snapshots, deletion protection and `ignore_changes`.
- A replacement can briefly fail because the old managed secret still exists; apply again.
- After a port change the platform reports the old value for a minute or two; a follow-up plan
  may show a change until it settles.
- Log groups that already exist with the same name fail the apply; import or delete them first.
- Loads without an outbound route to Amazon S3 hang until the maximum query time.
- Creating or deleting a usage limit puts the workgroup in `MODIFYING` for about a minute after
  the call returns. The module creates usage limits last and destroys them first, and its Lambda
  functions wait or retry through that window; your own Data API calls right after an apply may
  see `Redshift endpoint is not available` and should retry.
- The first Data API call to a workgroup encrypted with a customer managed key creates the Data
  API's KMS grant and can fail with `The KMS key associated with your cluster is not accessible`
  for a few seconds; retry it.
- Long warehouse operations (restore, snapshot) stop at the Lambda's 15-minute limit with an
  error asking you to run `terraform apply` again; the operation continues in AWS and the next
  apply resumes it.

## Network Tags Configuration

Resources deployed to subnets use lookup by `NetworkTags` values to determine which subnets to deploy to.
This eliminates the need to manage different subnet IDs variable values for each environment.

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.11 |
| <a name="requirement_archive"></a> [archive](#requirement\_archive) | >= 2.4 |
| <a name="requirement_aws"></a> [aws](#requirement\_aws) | >= 6.28 |

## Providers

| Name | Version |
| ---- | ------- |
| <a name="provider_archive"></a> [archive](#provider\_archive) | >= 2.4 |
| <a name="provider_aws"></a> [aws](#provider\_aws) | >= 6.28 |

## Modules

| Name | Source | Version |
| ---- | ------ | ------- |
| <a name="module_pricing"></a> [pricing](#module\_pricing) | ./modules/cost-estimation | n/a |

## Resources

| Name | Type |
| ---- | ---- |
| [aws_cloudwatch_event_rule.platform_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_event_rule) | resource |
| [aws_cloudwatch_event_target.platform_events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_event_target) | resource |
| [aws_cloudwatch_log_group.audit](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.sql_executor](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.warehouse_ops](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_metric_alarm.compute_capacity](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.data_storage](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.lambda_errors](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.queries_failed](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.queries_queued](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.usage_limit](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_glue_catalog_database.s3tables_link](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/glue_catalog_database) | resource |
| [aws_iam_role.idc](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.snapshot_scheduler](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.sql_executor](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.warehouse_ops](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.workload](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role_policy.idc](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.restore_source_key](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.s3tables_read](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.snapshot_scheduler](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.sql_executor](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.warehouse_ops](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.workload_inline](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy_attachment.workload](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_kms_alias.main](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_alias) | resource |
| [aws_kms_key.main](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_key) | resource |
| [aws_lambda_function.sql_executor](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_function.warehouse_ops](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_invocation.protection_guard](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_invocation) | resource |
| [aws_lambda_invocation.sql_reconcile](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_invocation) | resource |
| [aws_lambda_invocation.warehouse_ops](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_invocation) | resource |
| [aws_redshift_authentication_profile.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/redshift_authentication_profile) | resource |
| [aws_redshift_data_share_authorization.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/redshift_data_share_authorization) | resource |
| [aws_redshift_data_share_consumer_association.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/redshift_data_share_consumer_association) | resource |
| [aws_redshift_idc_application.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/redshift_idc_application) | resource |
| [aws_redshiftserverless_custom_domain_association.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/redshiftserverless_custom_domain_association) | resource |
| [aws_redshiftserverless_endpoint_access.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/redshiftserverless_endpoint_access) | resource |
| [aws_redshiftserverless_namespace.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/redshiftserverless_namespace) | resource |
| [aws_redshiftserverless_snapshot.manual](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/redshiftserverless_snapshot) | resource |
| [aws_redshiftserverless_usage_limit.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/redshiftserverless_usage_limit) | resource |
| [aws_redshiftserverless_workgroup.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/redshiftserverless_workgroup) | resource |
| [aws_route53_record.stable](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route53_record) | resource |
| [aws_sns_topic.alarms](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sns_topic) | resource |
| [aws_sns_topic_policy.alarms](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sns_topic_policy) | resource |
| [aws_vpc_security_group_egress_rule.s3tables_https](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_egress_rule) | resource |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_name_prefix"></a> [name\_prefix](#input\_name\_prefix) | Organization unique prefix to use for resource names. Designed to be generated by terraform-external-context module. | `string` | n/a | yes |
| <a name="input_admin_password"></a> [admin\_password](#input\_admin\_password) | Optional admin password, sent write-only so it never reaches state or plans. Opts out of the Redshift-managed, rotated secret. Requires admin\_password\_version and sql\_execution\_config.method other than data\_api. | `string` | `null` | no |
| <a name="input_admin_password_version"></a> [admin\_password\_version](#input\_admin\_password\_version) | Version of admin\_password. Required with admin\_password; increment it to change the password. | `number` | `null` | no |
| <a name="input_alarms_config"></a> [alarms\_config](#input\_alarms\_config) | Configuration object for metric alarms and notifications | <pre>object({<br/>    enabled          = bool<br/>    create_sns_topic = bool<br/>    sns_topic_arn    = string<br/>  })</pre> | <pre>{<br/>  "create_sns_topic": true,<br/>  "enabled": false,<br/>  "sns_topic_arn": ""<br/>}</pre> | no |
| <a name="input_authentication_profiles"></a> [authentication\_profiles](#input\_authentication\_profiles) | Redshift authentication profiles, keyed by profile name; each value is the profile content object. | `map(any)` | `{}` | no |
| <a name="input_backup_config"></a> [backup\_config](#input\_backup\_config) | Backup and recovery. Null attributes use the environment default.<br/>restore\_from: used only when the warehouse is created; later changes are ignored. Set kms\_key\_arn to the key that encrypts the snapshot or recovery point when it is not this module's key (any snapshot from another deployment); the restore needs to use it.<br/>schedules: snapshot schedules (cron in the six-field AWS format, at least one hour apart; retention\_days -1 keeps forever).<br/>final\_snapshot / final\_snapshot\_retention\_days: snapshot taken before the namespace is destroyed or replaced.<br/>deletion\_protection: while true, destroying or replacing the namespace fails. On by default in Production. | <pre>object({<br/>    restore_from = optional(object({<br/>      snapshot_name     = optional(string)<br/>      snapshot_arn      = optional(string)<br/>      recovery_point_id = optional(string)<br/>      owner_account     = optional(string)<br/>      kms_key_arn       = optional(string)<br/>    }))<br/>    schedules = optional(list(object({<br/>      label          = string<br/>      cron           = string<br/>      retention_days = number<br/>    })))<br/>    final_snapshot                = optional(bool)<br/>    final_snapshot_retention_days = optional(number)<br/>    deletion_protection           = optional(bool)<br/>    manual_snapshots = optional(map(object({<br/>      retention_days = optional(number, -1)<br/>    })), {})<br/>  })</pre> | `{}` | no |
| <a name="input_catalog_config"></a> [catalog\_config](#input\_catalog\_config) | Optional registration of the namespace in the AWS Glue Data Catalog. Off by default. | <pre>object({<br/>    enabled             = optional(bool, false)<br/>    consumer_account_id = optional(string)<br/>  })</pre> | `{}` | no |
| <a name="input_cost_estimation_config"></a> [cost\_estimation\_config](#input\_cost\_estimation\_config) | Monthly cost estimation and its usage assumptions.<br/>assumed\_hours\_per\_month: active compute hours (null uses the environment: Baseline 20, UAT 80, Production 300).<br/>redshift\_storage\_gb: average managed storage. snapshot\_storage\_gb: unique snapshot storage (counted only when snapshots are kept).<br/>log\_ingestion\_gb\_monthly: audit and Lambda logs ingested per month. | <pre>object({<br/>    enabled                  = bool<br/>    assumed_hours_per_month  = optional(number)<br/>    redshift_storage_gb      = optional(number, 100)<br/>    snapshot_storage_gb      = optional(number, 10)<br/>    log_ingestion_gb_monthly = optional(number, 5)<br/>  })</pre> | <pre>{<br/>  "enabled": true<br/>}</pre> | no |
| <a name="input_data_tags"></a> [data\_tags](#input\_data\_tags) | Additional tags to apply specifically to data storage resources beyond the common tags (usually generated by terraform-external-context). | `map(string)` | `{}` | no |
| <a name="input_database_config"></a> [database\_config](#input\_database\_config) | Database settings and access declared as code. db\_name and admin\_username apply at creation only.<br/>roles, users, groups and datashares are reconciled by the SQL executor; only objects declared<br/>here are ever changed or dropped. | <pre>object({<br/>    db_name                 = optional(string, "dev")<br/>    admin_username          = optional(string, "admin")<br/>    admin_secret_kms_key_id = optional(string)<br/>    roles = optional(map(object({<br/>      member_of = optional(list(string), [])<br/>      grants = optional(list(object({<br/>        privileges  = list(string)<br/>        object_type = string<br/>        object_name = string<br/>      })), [])<br/>    })), {})<br/>    users = optional(map(object({<br/>      roles            = optional(list(string), [])<br/>      connection_limit = optional(number)<br/>    })), {})<br/>    groups = optional(map(list(string)), {})<br/>    datashares = optional(object({<br/>      produce = optional(map(object({<br/>        schemas = list(string)<br/>        tables  = optional(list(string))<br/>        consumers = list(object({<br/>          namespace_id = optional(string)<br/>          account_id   = optional(string)<br/>          region       = optional(string)<br/>        }))<br/>      })), {})<br/>      consume = optional(map(object({<br/>        producer_arn  = string<br/>        database_name = string<br/>      })), {})<br/>    }), {})<br/>  })</pre> | `{}` | no |
| <a name="input_deployment_type"></a> [deployment\_type](#input\_deployment\_type) | Warehouse deployment model. Only 'serverless' is supported in this release; 'provisioned' is planned. | `string` | `"serverless"` | no |
| <a name="input_enabled"></a> [enabled](#input\_enabled) | Set to false to prevent the module from creating any resources | `bool` | `true` | no |
| <a name="input_encryption_config"></a> [encryption\_config](#input\_encryption\_config) | Configuration object for encryption settings and KMS key management | <pre>object({<br/>    create_kms_key               = bool<br/>    kms_key_id                   = string<br/>    kms_key_deletion_window_days = number<br/>  })</pre> | <pre>{<br/>  "create_kms_key": true,<br/>  "kms_key_deletion_window_days": 14,<br/>  "kms_key_id": ""<br/>}</pre> | no |
| <a name="input_endpoint_access"></a> [endpoint\_access](#input\_endpoint\_access) | Additional VPC endpoints for the workgroup, keyed by endpoint name suffix. | <pre>map(object({<br/>    subnet_ids         = list(string)<br/>    security_group_ids = list(string)<br/>    owner_account      = optional(string)<br/>  }))</pre> | `{}` | no |
| <a name="input_environment_type"></a> [environment\_type](#input\_environment\_type) | Environment type for resource configuration defaults. Select 'None' to use individual config values. | `string` | `"Development"` | no |
| <a name="input_idc_config"></a> [idc\_config](#input\_idc\_config) | Optional IAM Identity Center single sign-on. group\_role\_mappings maps an Identity Center group to database roles. Off by default. | <pre>object({<br/>    enabled             = optional(bool, false)<br/>    instance_arn        = optional(string)<br/>    identity_namespace  = optional(string, "awsidc")<br/>    display_name        = optional(string)<br/>    group_role_mappings = optional(map(list(string)), {})<br/>  })</pre> | `{}` | no |
| <a name="input_logging_config"></a> [logging\_config](#input\_logging\_config) | Audit log exports to CloudWatch Logs. retention\_days null uses the environment default. | <pre>object({<br/>    exports        = optional(list(string), ["connectionlog", "userlog", "useractivitylog"])<br/>    retention_days = optional(number)<br/>  })</pre> | `{}` | no |
| <a name="input_monitoring_config"></a> [monitoring\_config](#input\_monitoring\_config) | Configuration object for optional monitoring | <pre>object({<br/>    enabled = bool<br/>  })</pre> | <pre>{<br/>  "enabled": false<br/>}</pre> | no |
| <a name="input_name"></a> [name](#input\_name) | Optional name appended to name\_prefix for the namespace and workgroup. When null, both are named name\_prefix. name\_prefix-name is at most 48 characters, so every name derived from it (roles, functions, rules) fits its AWS limit. | `string` | `null` | no |
| <a name="input_network_config"></a> [network\_config](#input\_network\_config) | Network placement. When subnet\_ids or security\_group\_ids are empty, the module looks them up by<br/>the networktags\_name tag (subnets tagged subnet\_networktag, security groups tagged<br/>security\_group\_networktag), optionally within vpc\_id. The module never creates security groups;<br/>with s3tables\_config enabled it adds an HTTPS (443) egress rule to the looked-up groups. | <pre>object({<br/>    vpc_id                    = optional(string)<br/>    subnet_ids                = optional(list(string), [])<br/>    subnet_networktag         = optional(string, "private")<br/>    security_group_ids        = optional(list(string), [])<br/>    security_group_networktag = optional(string, "database")<br/>  })</pre> | `{}` | no |
| <a name="input_networktags_name"></a> [networktags\_name](#input\_networktags\_name) | Name of the network tags key used for subnet classification | `string` | `"NetworkTags"` | no |
| <a name="input_s3tables_config"></a> [s3tables\_config](#input\_s3tables\_config) | Optional read-only access to Amazon S3 Tables namespaces through Glue resource links. Off by default.<br/>The module makes no Lake Formation changes: a Lake Formation administrator grants the workload<br/>role the permissions listed in the lakeformation\_grants\_required output, then sets<br/>lakeformation\_granted on the entry so the module creates its external schema. | <pre>object({<br/>    enabled = optional(bool, false)<br/>    namespaces = optional(list(object({<br/>      table_bucket_arn      = string<br/>      namespace             = string<br/>      tables                = optional(list(string))<br/>      schema_name           = optional(string)<br/>      grant_to_roles        = optional(list(string), [])<br/>      lakeformation_granted = optional(bool, false)<br/>    })), [])<br/>  })</pre> | `{}` | no |
| <a name="input_serverless_config"></a> [serverless\_config](#input\_serverless\_config) | Serverless workgroup settings. Null attributes use the environment default.<br/>base\_capacity: RPUs (4, or a multiple of 8 from 8 to 1024). Exclusive with price\_performance\_target.<br/>max\_capacity: RPU ceiling (>= base\_capacity, <= 1024).<br/>price\_performance\_target: AI-driven scaling instead of a fixed base capacity (level 1, 25, 50, 75 or 100).<br/>config\_parameters: overrides for the workgroup parameters; the module always sends the full set. | <pre>object({<br/>    base_capacity = optional(number)<br/>    max_capacity  = optional(number)<br/>    price_performance_target = optional(object({<br/>      enabled = bool<br/>      level   = number<br/>    }))<br/>    port                 = optional(number, 5439)<br/>    track_name           = optional(string, "current")<br/>    publicly_accessible  = optional(bool, false)<br/>    enhanced_vpc_routing = optional(bool, true)<br/>    config_parameters    = optional(map(string), {})<br/>  })</pre> | `{}` | no |
| <a name="input_sql_execution_config"></a> [sql\_execution\_config](#input\_sql\_execution\_config) | How declared database objects are applied.<br/>data\_api (default): a module Lambda reconciles through the Redshift Data API; requires the managed admin password.<br/>provider: statements are rendered to the rendered\_sql output for a database provider in the caller.<br/>none: statements are rendered to the rendered\_sql output only.<br/>auth: iam (temporary credentials, default) or secret (admin secret). | <pre>object({<br/>    method = optional(string, "data_api")<br/>    auth   = optional(string, "iam")<br/>  })</pre> | `{}` | no |
| <a name="input_stable_dns_config"></a> [stable\_dns\_config](#input\_stable\_dns\_config) | Optional stable DNS name (CNAME) for the warehouse endpoint, kept the same when the warehouse is replaced. Off by default. | <pre>object({<br/>    enabled         = optional(bool, false)<br/>    zone_id         = optional(string)<br/>    record_name     = optional(string)<br/>    certificate_arn = optional(string)<br/>    ttl             = optional(number, 60)<br/>  })</pre> | `{}` | no |
| <a name="input_tags"></a> [tags](#input\_tags) | Tags/labels to apply to all resources (usually generated by terraform-external-context). | `map(string)` | `{}` | no |
| <a name="input_usage_limits"></a> [usage\_limits](#input\_usage\_limits) | RPU-hour usage limits for the workgroup. Null uses the environment limit; an empty list creates none. | <pre>list(object({<br/>    usage_type    = optional(string, "serverless-compute")<br/>    amount        = number<br/>    period        = optional(string, "monthly")<br/>    breach_action = optional(string, "log")<br/>  }))</pre> | `null` | no |
| <a name="input_workload_role_config"></a> [workload\_role\_config](#input\_workload\_role\_config) | Default IAM role the warehouse assumes for COPY, UNLOAD and external data. It has no permissions unless granted here. | <pre>object({<br/>    policy_arns             = optional(set(string), [])<br/>    source_policy_documents = optional(list(string), [])<br/>    additional_role_arns    = optional(list(string), [])<br/>    permissions_boundary    = optional(string)<br/>  })</pre> | `{}` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_admin_secret_arn"></a> [admin\_secret\_arn](#output\_admin\_secret\_arn) | ARN of the Redshift-managed admin secret (null when a write-only password is supplied) |
| <a name="output_alarm_sns_topic_arn"></a> [alarm\_sns\_topic\_arn](#output\_alarm\_sns\_topic\_arn) | ARN of the SNS topic used for alarm notifications |
| <a name="output_alarm_sns_topic_name"></a> [alarm\_sns\_topic\_name](#output\_alarm\_sns\_topic\_name) | Name of the SNS topic used for alarm notifications |
| <a name="output_connection_info"></a> [connection\_info](#output\_connection\_info) | How clients connect: stable name (or null), endpoint, port, database, deployment type, names, admin secret ARN and JDBC URL. |
| <a name="output_cost_breakdown"></a> [cost\_breakdown](#output\_cost\_breakdown) | Detailed breakdown of monthly costs by service |
| <a name="output_deployment_type"></a> [deployment\_type](#output\_deployment\_type) | Active deployment model |
| <a name="output_endpoint_access"></a> [endpoint\_access](#output\_endpoint\_access) | Additional VPC endpoints: name => address, port and VPC endpoint ID |
| <a name="output_endpoint_address"></a> [endpoint\_address](#output\_endpoint\_address) | Workgroup endpoint address |
| <a name="output_kms_alias_name"></a> [kms\_alias\_name](#output\_kms\_alias\_name) | Name of the KMS key alias |
| <a name="output_kms_key_arn"></a> [kms\_key\_arn](#output\_kms\_key\_arn) | ARN of the KMS key used for encryption |
| <a name="output_kms_key_id"></a> [kms\_key\_id](#output\_kms\_key\_id) | ID of the KMS key used for encryption |
| <a name="output_lakeformation_grants_required"></a> [lakeformation\_grants\_required](#output\_lakeformation\_grants\_required) | Lake Formation grants a Lake Formation administrator must make, outside this module, before<br/>an S3 Tables entry's lakeformation\_granted is set. Keyed by "<schema>/link", "<schema>/namespace"<br/>and "<schema>/table/<table>" (or "<schema>/tables" when all tables are read). Each value names<br/>the principal, permissions, catalog ID, database, and table (null for a database grant;<br/>table\_wildcard = true for all tables). |
| <a name="output_log_group_names"></a> [log\_group\_names](#output\_log\_group\_names) | CloudWatch log group names by log type (audit exports and module functions) |
| <a name="output_monthly_cost_estimate"></a> [monthly\_cost\_estimate](#output\_monthly\_cost\_estimate) | Estimated monthly cost in USD for module resources |
| <a name="output_namespace_arn"></a> [namespace\_arn](#output\_namespace\_arn) | Redshift Serverless namespace ARN |
| <a name="output_namespace_id"></a> [namespace\_id](#output\_namespace\_id) | Redshift Serverless namespace ID |
| <a name="output_namespace_name"></a> [namespace\_name](#output\_namespace\_name) | Redshift Serverless namespace name |
| <a name="output_port"></a> [port](#output\_port) | Workgroup port |
| <a name="output_rendered_sql"></a> [rendered\_sql](#output\_rendered\_sql) | Statements that create the declared database objects, in order (only when sql\_execution\_config.method is provider or none) |
| <a name="output_s3tables_external_schemas"></a> [s3tables\_external\_schemas](#output\_s3tables\_external\_schemas) | S3 Tables access: external schema name => Glue resource link database |
| <a name="output_sql_executor_function_arn"></a> [sql\_executor\_function\_arn](#output\_sql\_executor\_function\_arn) | ARN of the SQL executor Lambda (null when not created) |
| <a name="output_stable_dns_name"></a> [stable\_dns\_name](#output\_stable\_dns\_name) | Stable DNS name that follows the warehouse across replacements (null when not enabled) |
| <a name="output_warehouse_ops_function_arn"></a> [warehouse\_ops\_function\_arn](#output\_warehouse\_ops\_function\_arn) | ARN of the warehouse operations Lambda (null when not created) |
| <a name="output_workgroup_arn"></a> [workgroup\_arn](#output\_workgroup\_arn) | Redshift Serverless workgroup ARN |
| <a name="output_workgroup_id"></a> [workgroup\_id](#output\_workgroup\_id) | Redshift Serverless workgroup ID |
| <a name="output_workgroup_name"></a> [workgroup\_name](#output\_workgroup\_name) | Redshift Serverless workgroup name |
| <a name="output_workload_role_arn"></a> [workload\_role\_arn](#output\_workload\_role\_arn) | ARN of the default IAM role the warehouse assumes |
| <a name="output_workload_role_name"></a> [workload\_role\_name](#output\_workload\_role\_name) | Name of the default IAM role the warehouse assumes |
<!-- END_TF_DOCS -->

## License

This project is licensed under the Apache License, Version 2.0 - see the [LICENSE](LICENSE) file for details.
