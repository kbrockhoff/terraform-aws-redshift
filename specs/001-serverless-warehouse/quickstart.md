# Quickstart: Serverless Data Warehouse Module (MVP)

**Plan**: [plan.md](./plan.md) | **Modules**: [modules.md](./modules.md) | **Date**: 2026-12-22

This guide covers provisioning a warehouse with the module, validating it, and recovering from
common problems. No state backend setup is needed for the examples, which use local state.
Consumers use their own remote backend.

## 1. Prerequisites

| Requirement | Notes |
|-------------|-------|
| Terraform ≥ 1.11 | 1.16.x tested |
| AWS provider ≥ 6.28 | Pulled by `terraform init` |
| AWS credentials | `aws login` or SSO profile; deployer role with the policy from `modules/deployer` |
| Go (for Terratest) and Python 3.13 (for Lambda unit tests) | Only for `make test` / `make validate` (plan-only, creates nothing) and `make test-apply` (billable apply/destroy tests) |
| Network | VPC with ≥ 3 private subnets in 3 AZs tagged `NetworkTags = private` (or supply IDs); ≥ 1 security group tagged `NetworkTags = database` |
| Security group rules | Inbound TCP 5439 from clients; outbound TCP 443 to the S3 managed prefix list for COPY/UNLOAD. With S3 Tables enabled the module adds an outbound TCP 443 rule to the security groups it looked up; security groups you supply need that rule from you |
| S3 gateway endpoint | On the database subnets' route tables (COPY/UNLOAD and S3 Tables) |
| Optional: Route 53 private zone (+ ACM certificate) | Only if the stable DNS name is enabled |
| Optional: IAM Identity Center instance | Only if Identity Center is enabled |
| Optional: S3 table buckets integrated with the Glue Data Catalog and Lake Formation | Only if S3 Tables access is enabled; the caller must be a Lake Formation administrator or hold grantable permissions |

Confirm the session:

```bash
make check-aws
make aws-info
```

## 2. Provision

From the repository root, or from your own root module that calls the module:

```bash
cd examples/defaults            # or examples/complete
terraform init
terraform plan -var name_prefix=<prefix> -out tfplan   # the examples have no default prefix
terraform apply tfplan
```

What to expect:

- The defaults example needs only a name prefix, environment type and tagged network. An apply
  takes about 5 to 15 minutes (the complete example took under 5); namespace and workgroup
  creation take most of it.
- With a restore source, add the restore time (minutes to hours, depending on data size).
- The apply ends after the SQL executor has reconciled the declared database objects.
- Usage limits are created last and leave the workgroup `MODIFYING` for about a minute after the
  apply returns. Data API calls or another apply in that minute can fail with a conflict; wait
  and retry.

Run the whole cycle through the Makefile instead:

```bash
make plan-examples
make apply-examples
make destroy-examples
```

## 3. Validate

1. **No drift**: `terraform plan` immediately after apply shows *No changes*.
2. **Outputs**: `terraform output connection_info` shows the endpoint, port, database, admin
   secret ARN and (if enabled) the stable name.
3. **Connectivity through the Data API** (no network path needed):

   ```bash
   aws redshift-data execute-statement --workgroup-name <workgroup> --database <db> --sql "select current_user, version()"
   aws redshift-data describe-statement --id <id> --query Status   # repeat until FINISHED
   aws redshift-data get-statement-result --id <id>
   ```

   Without `--secret-arn` the statement runs as your IAM identity (`IAMR:<role>`); add
   `--secret-arn <admin_secret_arn>` to run as the admin user.

4. **Encryption and logging**: `aws redshift-serverless get-namespace --namespace-name <ns>` shows
   the module key ARN and the three `logExports`. The three log groups
   `/aws/redshift/<ns>/<type>` exist with the expected retention.
5. **Snapshot schedules**: `aws redshift-serverless list-scheduled-actions --namespace-name <ns>`
   lists the environment schedules.
6. **Usage limits**:
   `aws redshift-serverless list-usage-limits --resource-arn <workgroup-arn>`.
7. **Declared access**: as the admin user, `select user_name, role_name from svv_user_grants` and
   `select role_name, granted_role_name from svv_role_grants` list the declared users' roles and
   role memberships. Declared database users cannot be impersonated through the Data API on
   serverless; IdC users connect through their Identity Center application. A user created by
   hand is unchanged after another `terraform apply` (the reconciler drops only objects it
   created, as recorded in its ledger).
8. **S3 Tables** (if enabled): `select * from <schema_name>.<table> limit 10` as a granted role
   succeeds. A table not declared (another namespace, or not in `tables`) fails, even for the
   admin user, with `AccessDeniedException from glue - Insufficient Lake Formation
   permission(s) on <table>`.
9. **Stable name** (if enabled): the name resolves to the workgroup endpoint from inside the VPC,
   and a TLS client with certificate verification connects when a certificate is supplied. From
   outside the VPC, confirm the CNAME with `aws route53 list-resource-record-sets
   --hosted-zone-id <zone>` (Route 53's DNS test tool does not answer for private zones).

## 4. Operations

| Task | Steps |
|------|-------|
| Change capacity, parameters, limits, schedules, grants | Edit inputs, `terraform plan`, `terraform apply` (in place) |
| Restore into a new environment | Set `backup_config.restore_from` in a **new** module instance (new state), apply. If the snapshot or recovery point comes from another deployment, also set `restore_from.kms_key_arn` to the key that encrypts it and keep that key enabled until the apply finishes. Changing `restore_from` on an existing warehouse does nothing by design. |
| Re-restore an existing warehouse | Not done by the module. Take a manual snapshot first, then restore with `aws redshift-serverless restore-from-snapshot`. The next apply does **not** reconcile: the reconciler runs only when its input (the declaration) changes, and an in-place restore changes nothing Terraform sees. Declared objects missing from the snapshot stay missing until the declaration next changes, so check them after the restore and recreate any you need by hand, or make a declaration change to trigger a reconcile. |
| Decommission Production | Set `backup_config.deletion_protection = false`, apply, then `terraform destroy`. A final snapshot `<ns>-final-<timestamp>` is kept for the environment's retention. |
| Rotate admin password | Managed secret: rotated by Redshift. Write-only password: change `admin_password` and increment `admin_password_version`, apply. |

## 5. Rollback and Recovery

| Symptom | Cause | Recovery |
|---------|-------|----------|
| Plan fails: "No security groups found tagged NetworkTags = database" | Lookup found nothing | Tag the database security group, or set `network_config.security_group_ids` |
| Plan fails on MissionCritical | Not supported in the MVP | Use `Production`, or wait for provisioned support |
| Apply fails: `ReconcileFailed: statement #n ...` | Invalid grant, missing object or name conflict | Fix the declaration; re-apply. Statements run in transactional batches where Redshift allows it, but the identity provider, consumed-datashare databases and S3 Tables external schemas run on their own and long declarations span several batches, so objects created before the failure may remain. The next apply adopts objects already created that are still declared. If you remove them from the declaration instead, check for leftovers (`svv_user_info`, `svv_roles`, `svv_datashares`, `svv_external_schemas`) and drop them by hand. |
| Apply fails: `a secret with a matching name exists` after a namespace replacement | Redshift still deleting the old managed secret | Wait a few minutes; `terraform apply` again |
| Apply fails: `ResourceAlreadyExistsException` on a log group | Redshift created the group before the module | Import it with an `import` block or delete it; re-apply |
| Apply fails: `RestoreFromSnapshot ... The KMS key ... is inaccessible` | The snapshot is encrypted with another deployment's key | Set `backup_config.restore_from.kms_key_arn` to that key (enabled, and allowing this account if it is in another one); destroy the half-created instance and apply again |
| Apply or Data API call fails: `ConflictException: An operation is running on the serverless workgroup` or `database is not in available status` | The workgroup is still `MODIFYING` after a usage limit or other change | Wait a minute and retry. Inside one apply the module orders these operations and its operations Lambda waits for the workgroup to settle |
| Apply or destroy fails: `OperationTimeout: Namespace ... and workgroup ... not AVAILABLE after 600 s` | The namespace or workgroup stayed busy longer than 10 minutes | Check the workgroup status in the console; re-run the apply or destroy once it reads `AVAILABLE` |
| Restore times out in the operations Lambda | Large snapshot | Re-run `terraform apply`; the handler resumes waiting on a namespace already in `RESTORING` |
| Destroy fails: `DeletionProtected` | Production protection | Intended; nothing has been removed (the protection guard is destroyed first). Follow *Decommission Production* above. |
| Apply fails: `CreateTableBucket ... The bucket is in a transitional state` (complete example) | The example's table bucket was deleted moments ago and its name is not reusable yet | Wait and apply again, or apply with `-var s3tables_enabled=false` to continue without it |
| Destroy fails while creating the final snapshot | Snapshot quota or KMS permission | Fix the cause and re-run `terraform destroy`; the namespace is not deleted until the snapshot exists |
| Bad change applied | Configuration error | Revert the inputs and apply; for data damage, restore a snapshot or recovery point into a new module instance and switch clients (stable name) |
| COPY hangs | No S3 route or egress rule under enhanced VPC routing | Add the S3 gateway endpoint and the outbound 443 rule; cancel the query (`pg_cancel_backend`) |
| S3 Tables query fails: `AwsClientException ... Connection timeout` | Supplied security groups have no outbound HTTPS | Add outbound TCP 443 to the supplied groups (the module adds it only to groups it looked up) |
