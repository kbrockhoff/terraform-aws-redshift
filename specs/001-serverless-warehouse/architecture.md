# Architecture: Serverless Data Warehouse Module (MVP)

**Plan**: [plan.md](./plan.md) | **Research**: [research.md](./research.md) | **Date**: 2026-12-22

## 1. Component View

```mermaid
flowchart LR
  subgraph Consumer["Consumer-owned (inputs)"]
    VPC["VPC, subnets\n(NetworkTags)"]
    SG["Security groups\nNetworkTags=database"]
    ZONE["Route 53 zone\n+ ACM cert (opt)"]
    IDC["IAM Identity Center\ninstance (opt)"]
    S3T["S3 table buckets\n+ s3tablescatalog (opt)"]
  end

  subgraph Module["kbrockhoff/redshift/aws"]
    KMS["KMS CMK"]
    NS["Serverless namespace\n(db, admin secret, roles, log exports)"]
    WG["Serverless workgroup\n(RPUs, config params)"]
    UL["Usage limits"]
    EPA["Endpoint access (opt)"]
    LG["Log groups\n(audit + Lambda)"]
    WR["Workload IAM role\n(default role)"]
    OPS["Lambda: warehouse_ops\n(restore, schedules,\nfinal snapshot, protection,\ncatalog registration)"]
    SQL["Lambda: sql_executor\n(bootstrap, IdC provider,\nusers/roles/grants,\nshares, S3T schemas)"]
    IDCAPP["Redshift IdC app (opt)"]
    RL["Glue resource links +\nLake Formation grants (opt)"]
    DNS["Route 53 record +\ncustom domain (opt)"]
    AL["Alarms → SNS"]
  end

  VPC --> WG
  SG --> WG
  KMS --> NS & LG & SQL & OPS
  LG --> NS
  WR --> NS
  NS --> WG --> UL
  WG --> EPA
  WG --> OPS --> SQL
  IDC --> IDCAPP --> SQL
  S3T --> RL --> SQL
  ZONE --> DNS
  WG --> DNS
  WG --> AL
  SQL -. Data API .-> WG
  OPS -. redshift-serverless API .-> NS
```

## 2. Resource Inventory

| File | Resource | Count / condition |
|------|----------|-------------------|
| dependencies.tf | `data.aws_subnets.database`, `data.aws_security_groups.database` | when IDs not supplied |
| kms.tf | `aws_kms_key.main`, `aws_kms_alias.main` (existing, policy extended) | `encryption_config.create_kms_key` |
| logs.tf | `aws_cloudwatch_log_group.redshift[for each export]`, `.sql_executor`, `.warehouse_ops` | per export; per function created |
| iam.tf | `aws_iam_role.workload` (+ policy, attachments), `.sql_executor`, `.warehouse_ops`, `.snapshot_scheduler` | workload always; others when their function exists |
| namespace.tf | `aws_redshiftserverless_namespace.this` | 1 |
| workgroup.tf | `aws_redshiftserverless_workgroup.this`, `aws_redshiftserverless_usage_limit.this[*]`, `aws_redshiftserverless_endpoint_access.this[*]`, `aws_redshiftserverless_snapshot.manual[*]` | 1; per limit; per endpoint; per manual snapshot |
| operations.tf | `data.archive_file.warehouse_ops`, `aws_lambda_function.warehouse_ops`, `aws_lambda_invocation.warehouse_ops` | when any of restore, schedules, final snapshot, protection, catalog applies |
| sql.tf | `data.archive_file.sql_executor`, `aws_lambda_function.sql_executor`, `aws_lambda_invocation.sql_reconcile` | when `method = "data_api"` and something is declared |
| identity.tf | `aws_redshift_idc_application.this`, `aws_iam_role.idc` | `idc_config.enabled` |
| sharing.tf | `aws_redshift_data_share_authorization`, `aws_redshift_data_share_consumer_association`, `aws_redshift_authentication_profile` | per declaration |
| lakehouse.tf | `aws_glue_catalog_database.s3tables_link[*]`, `aws_lakeformation_permissions.*` | `s3tables_config.enabled` |
| dns.tf | `aws_route53_record.stable`, `aws_redshiftserverless_custom_domain_association.this` | `stable_dns_config.enabled`; cert supplied |
| alarms.tf | `aws_sns_topic.alarms` (existing), `aws_cloudwatch_metric_alarm.*` | alarms enabled |

## 3. Lifecycle Flows

### 3.1 Create (empty database)

1. Lookups resolve subnets and security groups; preconditions fail the plan when there are too
   few subnets, no security group, MissionCritical, IdC enabled without an instance, or DNS
   enabled without a zone.
2. Create the KMS key, log groups and workload role.
3. Create the namespace (managed admin secret) and then the workgroup.
4. Create usage limits and endpoint access.
5. Invoke `warehouse_ops` (`create`): create snapshot schedules, register in the catalog when
   enabled, and record `deletion_protection`.
6. Invoke `sql_executor` (`create`):
   1. Bootstrap with the admin secret: create `module_admin`, grant it `sys:superuser`, and
      create schema `module_admin` with the `managed_objects` ledger.
   2. Switch to IAM authentication.
   3. If IdC is enabled, create the identity provider.
   4. Create roles, users, grants, data shares and S3 Tables external schemas.
   5. Write ledger rows.
7. Create the DNS record and custom domain, alarms, and the cost estimate.

### 3.2 Create from backup

Same as 3.1, except that in step 5 `warehouse_ops` first calls `RestoreFromSnapshot` or
`RestoreFromRecoveryPoint` (with `manageAdminPassword = true` and the module key). It waits for
the namespace to be `AVAILABLE`, re-applies KMS key, IAM roles and log exports if they changed,
and then continues. The bootstrap in step 6 is skipped when the restored database already has
the ledger. Undeclared objects from the snapshot are never touched.

### 3.3 Update

- **Terraform-managed settings** (capacity, parameters, limits, roles, KMS key, tags) change in
  place.
- **`warehouse_ops` (`update`)** diffs `input` against `tf.prev_input` and changes the schedules,
  catalog registration and protection flag. It ignores changes to `restore_from`.
- **`sql_executor` (`update`)**:
  1. Reads the ledger and the actual catalog (`svv_user_info`, `svv_roles`, `svv_role_grants`,
     `svv_relation_privileges`, `svv_datashares`, `svv_external_schemas`).
  2. Computes `declared − ledger` (create), `ledger − declared` (drop) and `declared ∩ ledger`
     where actual differs (repair).
  3. Runs one batch and updates the ledger.
- **`db_name` and `admin_username`**: ignored after creation.

### 3.4 Destroy or namespace replacement

Terraform destroys dependents first. The `protection_guard` invocation of `warehouse_ops`
depends on every other module resource, so it is created last and destroyed first:

1. `protection_guard` (`delete`), with input `{guard, namespace_name, workgroup_name,
   deletion_protection, final_snapshot, final_snapshot_retention_days}`:
   - If `deletion_protection` is on, it raises `DeletionProtected` and the destroy stops here,
     before any module resource is removed.
   - Otherwise, when `final_snapshot` is on (off for Ephemeral by default), it creates
     `<ns>-final-<UTC timestamp>` with the environment retention and waits for `AVAILABLE`.
     The warehouse is still whole at this point: the declared users, roles and grants are in
     the snapshot.
   - Create and update do nothing.
2. DNS and alarms are destroyed.
3. `sql_executor` (`delete`) drops ledger objects in reverse dependency order (shares, schemas,
   grants, users, roles, identity provider). It keeps `module_admin` and the ledger schema; they
   go with the namespace.
4. `warehouse_ops` (`delete`) deletes the schedules and deregisters from the catalog. Its input
   carries `final_snapshot_by_guard = true`, so it takes no snapshot of its own.
5. The workgroup, namespace, roles, log groups and key are destroyed. The key enters its
   deletion window.

To decommission Production: set `backup_config.deletion_protection = false`, apply (this updates
the guard input), then destroy.

Namespace replacement follows the same order because the guard and both invocations are
replaced with the namespace (`replace_triggered_by` on `namespace_id`). The protection check
and final snapshot therefore run against the old namespace before anything is removed.

## 4. Network Paths

| Path | From → To | Requirement |
|------|-----------|-------------|
| Client SQL | Clients → workgroup endpoint (or stable name / endpoint access) TCP 5439 | Inbound rule on the supplied security group |
| COPY/UNLOAD, S3 Tables data | Workgroup ENIs → S3 (enhanced VPC routing) | S3 gateway endpoint on subnet route tables; outbound 443 to the S3 prefix list |
| Glue/Lake Formation metadata | Redshift service → Glue/LF | AWS-managed (no customer route needed) |
| Data API | Lambda → `redshift-data` regional endpoint | Public AWS endpoint; Lambda not in VPC |
| Operations API | Lambda → `redshift-serverless`, `redshift` endpoints | Public AWS endpoints |

## 5. Security Boundaries

- **Encryption**:
  - The module key covers the namespace, admin secret (unless another key is supplied), log
    groups, Lambda environment variables and the SNS topic.
  - TLS is enforced by `require_ssl`; `use_fips_ssl` is optional.
- **Identity**:
  - People use IAM federation or Identity Center; there are no password users.
  - The SQL executor connects as `IAMR:<function-role>` with the `module_admin` role.
  - The admin secret is read only during bootstrap.
- **Blast radius**:
  - Each function's role is scoped to this namespace or workgroup ARN.
  - Data API statement reads are limited to statements the caller owns
    (`redshift-data:statement-owner-iam-userid`).
  - Lake Formation grants are scoped to the declared namespaces and tables.

## 6. Environment Configuration

See plan.md, Environment Configuration. Derived values come from `local.environment_defaults` and
are overridden by any non-null `*_config` attribute. With `environment_type = "None"`, every
required value must be set explicitly; validation lists any that are missing.

## 7. State

The module is consumer-state agnostic. Values stored in state that need care:

- Lambda invocation `result`: it contains ledger summaries and must never contain secrets.
- `input`: it contains the declaration, which is not secret.

Write-only passwords are never stored.
