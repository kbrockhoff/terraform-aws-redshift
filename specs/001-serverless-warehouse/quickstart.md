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
| Go (for Terratest) and Python 3.13 (for Lambda unit tests) | Only for running `make test` / `make validate` |
| Network | VPC with ≥ 3 private subnets in 3 AZs tagged `NetworkTags = private` (or supply IDs); ≥ 1 security group tagged `NetworkTags = database` |
| Security group rules | Inbound TCP 5439 from clients; outbound TCP 443 to the S3 managed prefix list |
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
terraform plan -out tfplan
terraform apply tfplan
```

What to expect:

- The defaults example needs only a name prefix, environment type and tagged network. It finishes
  in about 10 to 15 minutes; namespace and workgroup creation take most of it.
- With a restore source, add the restore time (minutes to hours, depending on data size).
- The apply ends after the SQL executor has reconciled the declared database objects.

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
   aws redshift-data get-statement-result --id <id>
   ```

4. **Encryption and logging**: `aws redshift-serverless get-namespace --namespace-name <ns>` shows
   the module key ARN and the three `logExports`. The three log groups
   `/aws/redshift/<ns>/<type>` exist with the expected retention.
5. **Snapshot schedules**: `aws redshift-serverless list-scheduled-actions --namespace-name <ns>`
   lists the environment schedules.
6. **Usage limits**:
   `aws redshift-serverless list-usage-limits --resource-arn <workgroup-arn>`.
7. **Declared access**: connect as a declared IdC or IAM user and confirm the granted roles. A
   user created by hand is unchanged after another `terraform apply`.
8. **S3 Tables** (if enabled): `select * from <schema_name>.<table> limit 10` as a granted role
   succeeds; a table outside the declared namespaces fails with a permission error.
9. **Stable name** (if enabled): the name resolves to the workgroup endpoint from inside the VPC,
   and a TLS client with certificate verification connects when a certificate is supplied.

## 4. Operations

| Task | Steps |
|------|-------|
| Change capacity, parameters, limits, schedules, grants | Edit inputs, `terraform plan`, `terraform apply` (in place) |
| Restore into a new environment | Set `backup_config.restore_from` in a **new** module instance (new state), apply. Changing `restore_from` on an existing warehouse does nothing by design. |
| Re-restore an existing warehouse | Not done by the module. Take a manual snapshot first, then restore with `aws redshift-serverless restore-from-snapshot`. The next apply reconciles declared objects. |
| Decommission Production | Set `backup_config.deletion_protection = false`, apply, then `terraform destroy`. A final snapshot `<ns>-final-<timestamp>` is kept for the environment's retention. |
| Rotate admin password | Managed secret: rotated by Redshift. Write-only password: change `admin_password` and increment `admin_password_version`, apply. |

## 5. Rollback and Recovery

| Symptom | Cause | Recovery |
|---------|-------|----------|
| Plan fails: "no security group tagged NetworkTags=database" | Lookup found nothing | Tag the database security group, or set `network_config.security_group_ids` |
| Plan fails on MissionCritical | Not supported in the MVP | Use `Production`, or wait for provisioned support |
| Apply fails: `ReconcileFailed: statement #n ...` | Invalid grant, missing object or name conflict | Fix the declaration; re-apply. Statements run in one transaction where Redshift allows it, so nothing partial remains in that case. Otherwise, the ledger records what was done and the next apply continues from there. |
| Apply fails: `a secret with a matching name exists` after a namespace replacement | Redshift still deleting the old managed secret | Wait a few minutes; `terraform apply` again |
| Apply fails: `ResourceAlreadyExistsException` on a log group | Redshift created the group before the module | Import it with an `import` block or delete it; re-apply |
| Restore times out in the operations Lambda | Large snapshot | Re-run `terraform apply`; the handler resumes waiting on a namespace already in `RESTORING` |
| Destroy fails: `DeletionProtected` | Production protection | Intended. Follow *Decommission Production* above. |
| Destroy fails while creating the final snapshot | Snapshot quota or KMS permission | Fix the cause and re-run `terraform destroy`; the namespace is not deleted until the snapshot exists |
| Bad change applied | Configuration error | Revert the inputs and apply; for data damage, restore a snapshot or recovery point into a new module instance and switch clients (stable name) |
| COPY hangs | No S3 route or egress rule under enhanced VPC routing | Add the S3 gateway endpoint and the outbound 443 rule; cancel the query (`pg_cancel_backend`) |
