# Module Lambda functions

The module ships two Python 3.13 (arm64) functions. Terraform runs each one through an
`aws_lambda_invocation` with `lifecycle_scope = "CRUD"`, so a function runs on create, on every
change to its input, and on destroy. Every invocation receives the input below plus a `tf` block
from Terraform: `{"action": "create" | "update" | "delete", "prev_input": {...}}`. Both
invocations are replaced when the namespace is replaced, so their delete handlers run before
the old namespace goes away.

Neither function runs in a VPC: they call AWS APIs only (Redshift Serverless, the Redshift Data
API, Secrets Manager). They log JSON lines to `/aws/lambda/<namespace>-<function>`, encrypted
with the module key, and never log secret values or SQL literals (statements are redacted).

## sql_executor (`<namespace>-sql-executor`)

Reconciles the declared database objects (`database_config` and Identity Center group mappings)
through the Redshift Data API. Created only when `sql_execution_config.method = "data_api"`
and something is declared. Submissions are retried for up to 10 minutes while the workgroup is
busy (`ConflictException`, or `ValidationException: Redshift endpoint is not available` while a
usage limit change settles).

### Input

| Key | Meaning |
|-----|---------|
| `workgroup_name`, `database` | Where statements run |
| `admin_secret_arn` | Redshift-managed admin secret, used only for the one-time bootstrap |
| `auth` | `iam` (default): after the bootstrap, connect with IAM credentials as `module_admin`; `secret`: always use the admin secret |
| `account_id` | Account of the warehouse, for datashare and S3 Tables statements |
| `idc` | Identity Center provider name, namespace, application and role ARNs, group mappings |
| `declaration`, `declaration_hash` | The desired objects and a hash that changes when they do |

### Bootstrap

On the first run (no ledger table yet) it uses the admin secret to run:
`CREATE ROLE module_admin`, `GRANT ROLE sys:superuser TO ROLE module_admin`,
`CREATE SCHEMA module_admin` and the ledger table. Later runs connect with
`redshift-serverless:GetCredentials`; the function role is tagged
`RedshiftDbRoles = module_admin`, which maps its IAM session to that role.

### Ledger

`module_admin.managed_objects (object_key, object_type, declaration_hash, recorded_at)` records
every object the module created or adopted. Each run:

1. reads the current state (users, roles, groups, schemas, datashares) and the ledger;
2. **creates** declared objects that are missing, **adopts** declared objects that already exist,
   and **repairs** declared users whose settings drifted (for example `CONNECTION LIMIT`). A
   changed setting of an existing consumer database (producer or share), S3 Tables schema (link
   database, region, catalog) or Identity Center provider fails with `ReconcileFailed`: rename
   the object, or remove and re-add it in separate applies;
3. **drops**, in reverse dependency order, ledger objects no longer declared.

Objects that are not in the ledger are never dropped, so users and grants made by hand survive.
Grants, S3 Tables usage and datashare `ALL TABLES` are trusted from the ledger and not re-checked,
except that they are re-issued when the role, schema or datashare they depend on is recreated in
the same run. Statements run in transactional batches of up to 40, each batch carrying the ledger
rows for the objects it creates, so a later failure never leaves created objects unrecorded.
Identity Center provider, datashare database and external schema statements run on their own
(Redshift does not allow them in a transaction), each followed by its own ledger row.

On `delete` (the module stops declaring objects, or the warehouse is destroyed or replaced),
the function drops every ledger object still present, in reverse order. When there is no ledger
yet, it does nothing.

### Result

`{"declaration_hash", "created", "repaired", "dropped", "ledger_count"}`

### Permissions

Data API execute, describe and result calls on the workgroup (reads limited to its own
statements), `redshift-serverless:GetCredentials`, `secretsmanager:GetSecretValue` on the admin
secret, `kms:Decrypt` on the module and secret keys, and its own log group.

## warehouse_ops (`<namespace>-warehouse-ops`)

Performs namespace operations Terraform resources do not cover. Created when a restore,
snapshot schedule, final snapshot, deletion protection, catalog registration, endpoint access,
custom domain or manual snapshot is configured. It also gates the workgroup: Terraform invokes it
after endpoint access, custom domain and manual snapshots and before the usage limits, and every
action except a refused delete (and a create with a restore, which restores first) waits for the
namespace and workgroup to read `AVAILABLE` on two consecutive polls, so the `MODIFYING` window a usage limit opens never reaches another
workgroup operation, in apply or destroy order.

### Input

| Key | Meaning |
|-----|---------|
| `namespace_name`, `workgroup_name`, `account_id`, `environment_type` | The warehouse |
| `restore_from` | Snapshot name or ARN, or recovery point, restored on `create` only |
| `schedules`, `scheduler_role_arn` | Native scheduled snapshot actions (`<namespace>-<label>`) |
| `final_snapshot`, `final_snapshot_retention_days` | Final snapshot on delete or replacement |
| `deletion_protection` | Refuse delete or replacement |
| `catalog` | Glue Data Catalog registration and its consumer account |
| `expected`, `kms_key_arn`, `manage_admin_password`, `admin_secret_kms_key_id` | Settings re-applied after a restore, which resets them |

### Behaviour

- **create**: restores into the new namespace when `restore_from` is set, waits for it to be
  available and re-applies the expected IAM roles and default role, KMS key and log exports
  (one update each, as the API requires) and admin password management; then reconciles
  schedules and catalog registration. A retry after a timed-out create finds the function's own
  `restore_started` log line for that namespace and resumes waiting instead of restoring twice.
- **update**: reconciles schedules (create, update, delete by label) and catalog registration;
  a scheduled action that already exists under the generated name is adopted, and labels that
  generate the same name are refused. A changed `restore_from` is logged and ignored.
- **guard** (input `guard = true`, a second invocation named `protection_guard`): does nothing
  on create and update. On delete it raises `DeletionProtected` when protection is on; otherwise
  it takes the final snapshot `<namespace>-final-<yyyymmddhhmmss>` and waits for it (a final
  snapshot still `CREATING` from a timed-out attempt is waited on, not duplicated). It depends
  on every other module resource, so Terraform destroys it first: a refused destroy or
  replacement removes nothing, and the snapshot is taken before the SQL executor drops the
  users, roles and grants it created.
- **delete**: raises `DeletionProtected` when protection is on; takes the final snapshot only when
  the guard did not (`final_snapshot_by_guard`, set by current versions of the module); then
  deletes the schedules and deregisters the catalog.

### Result

`{"restored_from", "schedules", "final_snapshot_name", "catalog_status"}`

### Permissions

Namespace get, update, restore and snapshot actions on the module namespace, scheduled action
management, `iam:PassRole` of the snapshot scheduler role to `scheduler.redshift.amazonaws.com`,
the Redshift-managed secret (`secret:redshift!*`) and `GetRandomPassword` for password
management after a restore, `iam:PassRole` of the namespace roles to Redshift Serverless (the
re-apply after a restore), catalog register and deregister, the module key, and its own log group
(including `logs:FilterLogEvents`, to find its restore marker).

## Troubleshooting

| Symptom | Cause and fix |
|---------|---------------|
| `DeletionProtected` on destroy or rename | Set `backup_config.deletion_protection = false`, apply, then destroy or rename. |
| `OperationTimeout ... run terraform apply again` (or `... before the Lambda time limit`) | A restore or snapshot outlasted the 15-minute Lambda limit. It continues in AWS; the next apply resumes it without starting it again. |
| `ReconcileFailed: ledger update "..." failed` | Objects in a transactional batch rolled back with it; an object created on its own (provider, datashare database, external schema) stays and is adopted on the next apply. Apply again. |
| `ReconcileFailed: statement #N "..." failed: ...` | A declared object conflicts with the database (for example a grant on a missing table). Fix the declaration or the database and apply again; earlier batches stay applied. |
| `OperationTimeout ... not AVAILABLE after 600 s` | The workgroup stayed busy for 10 minutes (a long modification in progress). Apply again once it is `AVAILABLE`. |
| `AccessDenied` that clears on a second apply | A role policy created in the same apply had not reached IAM; both functions retry access denied errors for 5 minutes, which covers almost every case. |
| `ReconcileFailed` mentioning the admin secret | The bootstrap needs the Redshift-managed secret. With `admin_password` set, use `method = "none"` or `"provider"`. |
| A hand-altered declared user was not repaired | Reconciliation runs only when the input changes; any declaration change triggers it. |
| Final snapshot `ended FAILED` | The namespace was kept. Check the snapshot in the console, delete it, and destroy again. |

Logs: `aws logs tail /aws/lambda/<namespace>-sql-executor --follow`.

## Development

```bash
make test-functions   # creates functions/.venv and runs both pytest suites
```

Tests stub AWS with botocore `Stubber` (warehouse_ops) and a fake Data API (sql_executor); no
credentials are needed. Terraform zips each function directory without `tests/` and caches.
