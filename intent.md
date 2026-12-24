# Intent: AWS Redshift Terraform Module

## Summary

Build a Terraform module (`kbrockhoff/redshift/aws`) that provisions an Amazon
Redshift data warehouse as **either a Redshift Serverless namespace and workgroup
or a provisioned cluster**, together with everything needed to run it: database
user management, IAM Identity Center integration, datashares, snapshots and
backups, audit logging and monitoring. The module can create a new, empty
database or restore one from a snapshot, can switch a deployment between
serverless and provisioned, and ships a **cost advisor Lambda** that tells the
operator which of the two would cost less for the workload it observes.

The module follows the kbrockhoff `terraform-module` template: names and tags come
from `terraform-external-context`, defaults come from `environment_type`, subnets
are found by `NetworkTags`, and the module includes `cost-estimation` and
`deployer` submodules.

**The MVP is serverless** (this branch is `feat/mvp-serverless`). Provisioned
clusters, switching between the two, and the cost advisor come after it.

## Problem

Standing up Redshift well takes much more than the `aws_redshift_cluster` or
`aws_redshiftserverless_namespace` resource:

- **Two deployment models, two sets of resources.** Serverless (namespace,
  workgroup, usage limits, snapshots) and provisioned (cluster, parameter group,
  subnet group, snapshot schedule, scheduled actions) have different Terraform
  resources and different settings. Teams pick one early, and moving to the other
  later means a manual snapshot, restore and cut-over.
- **Nobody knows which model is cheaper.** Serverless bills RPU-hours while
  queries run. Provisioned bills node-hours while the cluster runs. Which costs
  less depends on how much of the day the workload is busy, and that changes over
  time. Nothing watches for it.
- **What happens inside the database is not in Terraform.** Users, groups, roles,
  Identity Center mappings and datashares are made with SQL. They end up in
  scripts or get done by hand.
- **Backups do not match the environment.** Snapshot schedules, retention, copies
  to another Region and the final snapshot on destroy are rarely tuned to the
  environment's RPO and RTO. Serverless also takes **no final snapshot** when the
  provider deletes a namespace, and its recovery points are deleted with it.
- **Secure defaults are easy to miss.** Customer-managed KMS keys, a managed admin
  secret, `require_ssl`, user activity logging, private endpoints, enhanced VPC
  routing and log retention each need setting on purpose.

## Goals

1. **One module, either model.** `deployment_type = "serverless" | "provisioned"`
   chooses the model. Inputs that mean the same thing in both (database name,
   admin user, KMS key, port, subnets, IAM roles, logging) have one name.
2. **Create or restore.** Create an empty database, or restore from a serverless
   snapshot, a recovery point, or a provisioned cluster snapshot (AWS can restore
   a provisioned snapshot into serverless and the other way round). Terraform
   creates the empty namespace and workgroup, and the operations Lambda restores
   into them (research.md R3; the provider has no restore support).
3. **Switch safely.** Changing `deployment_type` takes a snapshot, restores it
   into the new model, and only then removes the old one. Data is never lost by
   accident. Clients can connect through an optional **stable DNS name** (off by
   default) that the module points at whichever model is live, so a switch needs
   no client change.
4. **Cost advisor (recommends only).** A Lambda reads usage metrics
   (RPU-seconds, query hours, storage) and publishes a recommendation, serverless
   or provisioned with a node type and count, with the estimated monthly cost of
   each. It never changes the deployment; an operator acts on it by changing
   `deployment_type`.
5. **Users and access as code.** Manage database users, groups and roles, map IAM
   Identity Center groups to Redshift roles (optional, off by default), and set
   up authentication profiles.
   SQL runs through a **module Lambda that calls the Redshift Data API** by
   default, with other execution methods available (see SQL Execution).
6. **Datashares.** Producer and consumer datashares across namespaces, clusters,
   accounts and Regions, including AWS Data Exchange and Lake Formation-governed
   shares.
7. **Backups that match the environment.** Snapshot frequency, retention,
   copies to another Region and the final snapshot follow the RPO/RTO of
   `environment_type`.
8. **Secure by default.** A customer-managed KMS key, an admin password managed
   in Secrets Manager (with rotation), TLS required, private endpoints, enhanced
   VPC routing, audit logs, least-privilege IAM.
9. **Observable.** CloudWatch alarms, audit log groups with set retention,
   usage-limit breaches and Redshift events sent to SNS.
10. **Cost guardrails.** Usage limits on serverless RPU-hours, provisioned
    concurrency scaling and Spectrum, and cross-Region data sharing, plus pause
    and resume schedules for non-production clusters.
11. **Friendly to AI agents.** Structured outputs and metadata (endpoint, ports,
    ARNs, secret ARN, IAM roles, model in use, cost estimate) that an agent can
    use without reading the code.

## Non-Goals (MVP)

- Provisioned clusters, switching between models, and the cost advisor Lambda
  (all follow the serverless MVP).
- Creating S3 table buckets, namespaces or tables, or their catalog
  integration (owned by `terraform-aws-lakehouse`).
- Creating the VPC, subnets, security groups or S3 gateway endpoint (use
  `terraform-aws-vpc`).
- Managing schemas, tables or data loads (`COPY` jobs, dbt, ETL).
- Zero-ETL integrations from Aurora, RDS or DynamoDB (candidate for a later
  release).
- Workload management (WLM) queues and query monitoring rules beyond what the
  parameter group exposes.
- Redshift ML and the Bedrock integration.

## Users and Use Cases

| User | Use case |
|------|----------|
| Platform engineer | Deploy a Redshift warehouse per environment with sensible defaults from `environment_type` |
| Data engineer | Get a database, a default IAM role for `COPY`/`UNLOAD`/Spectrum, and Identity Center access for analysts |
| Data product owner | Share data with other namespaces or accounts through datashares |
| FinOps | See the monthly cost estimate and the advisor's serverless-or-provisioned recommendation |
| SRE | Restore from a snapshot, meet the RPO/RTO, and receive alarms |
| AI agent | Read the structured outputs to connect, load data or explain the deployment |

## Scope

### 1. Serverless (MVP)

- `aws_redshiftserverless_namespace`: database name, admin user, managed admin
  password (`manage_admin_password`, its own KMS key for the secret), KMS key,
  IAM roles and default IAM role, `log_exports`.
- `aws_redshiftserverless_workgroup`: base and max capacity in RPUs (base is 4,
  or a multiple of 8 from 8 to 1024), the **price-performance target** (AI-driven
  scaling) as an alternative to base capacity, port, enhanced VPC routing,
  publicly accessible (off), subnets, security groups, `config_parameter`, and
  the maintenance track.
- Usage limits (`aws_redshiftserverless_usage_limit`) on RPU-hours and
  cross-Region data sharing, with a breach action (log, emit metric, deactivate).
- Snapshots (`aws_redshiftserverless_snapshot`), snapshot retention, scheduled
  snapshots, and a **final snapshot before the namespace is deleted**.
- Restore from a snapshot or recovery point.
- Redshift-managed VPC endpoint access (`aws_redshiftserverless_endpoint_access`)
  for clients in other VPCs or accounts.
- Stable DNS name for the workgroup endpoint (see Stable DNS Name).

### 2. Provisioned (after MVP)

- `aws_redshift_cluster`: node type, number of nodes (cluster type follows from
  it), Multi-AZ (RA3), AZ relocation, maintenance window and track, version
  upgrades, elastic IP, `apply_immediately`, timeouts.
- Parameter group and subnet group, created or supplied.
- Snapshot schedule and association, automated and manual snapshot retention,
  final snapshot, cross-Region snapshot copy (with a snapshot copy grant for KMS).
- Scheduled actions to pause, resume and resize the cluster, with their IAM role.
- Usage limits for concurrency scaling, Spectrum and cross-Region data sharing.
- Audit logging to CloudWatch or S3 (`aws_redshift_logging`).
- Event subscription to SNS (`aws_redshift_event_subscription`).

### 3. Switching and the Cost Advisor (after MVP)

- Switching snapshots the current deployment, restores it into the other model,
  repoints outputs, and removes the old deployment only after the restore
  succeeds.
- The stable DNS name moves to the new endpoint as part of the switch.
- The cost advisor Lambda runs on a schedule, reads CloudWatch metrics and the
  Pricing API, and publishes its recommendation as a CloudWatch metric, an SNS
  message and an SSM parameter. It only recommends: it has no permission to
  change the deployment, and the module never reads its output to switch
  automatically.

### 4. Shared Across Both Models

- **Networking.** Subnets looked up by `NetworkTags`. Security groups are
  **supplied, not created**: the caller passes security group IDs in a variable;
  when none are given, the module looks up existing security groups in the VPC
  tagged `NetworkTags = database` (the key follows `networktags_name`). The plan
  fails with a clear error if the lookup finds none. The module documents what
  the group must allow: the Redshift port from clients, and outbound 443 to the
  S3 prefix list, which `COPY`/`UNLOAD` need under enhanced VPC routing.
- **IAM.** A default role for `COPY`, `UNLOAD`, Spectrum and Glue/Lake Formation,
  with no permissions until the caller grants them, plus extra role ARNs.
- **Encryption.** A customer-managed KMS key (already in the template) whose
  policy also allows Redshift, Secrets Manager and CloudWatch Logs. The KMS key
  for the admin secret can differ.
- **Admin credentials.** Managed in Secrets Manager by default, with rotation.
  A supplied password uses write-only arguments so it never reaches state.
- **Audit logs.** CloudWatch log groups for `connectionlog`, `userlog` and
  `useractivitylog`, created **before** Redshift writes to them, with retention
  and KMS.
- **Database settings.** `require_ssl`, `enable_user_activity_logging`,
  `max_query_execution_time`, `use_fips_ssl` and the rest, with secure defaults.
- **Users, groups, roles and Identity Center.** `aws_redshift_idc_application`
  and the namespace's Identity Center settings, plus SQL for users, roles and
  grants (see SQL Execution).
- **Authentication profiles** (`aws_redshift_authentication_profile`).
- **Datashares.** `aws_redshift_data_share_authorization` and
  `aws_redshift_data_share_consumer_association` across accounts, plus the SQL
  that creates the share.
- **Glue Data Catalog / lakehouse registration** of the namespace, so it works
  with `terraform-aws-lakehouse` and SageMaker Unified Studio.
- **Amazon S3 Tables access.** Query Apache Iceberg tables in S3 table buckets
  in place, through the Glue Data Catalog integration, with Lake Formation
  permissions granted to the default IAM role and to declared database roles
  for only the declared table buckets and namespaces. Optional, off by default;
  read-only in the MVP. Table buckets and tables are created by
  `terraform-aws-lakehouse`, not this module.
- **Monitoring.** CloudWatch alarms (serverless: compute capacity, queries
  queued, storage; provisioned: CPU, disk space, health) to the template's SNS
  topic.
- **Cost estimation** submodule extended with RPU-hours, node-hours, managed
  storage, snapshots and Secrets Manager.
- **Deployer** submodule extended with the Redshift, Redshift Serverless, Secrets
  Manager, Logs, Route 53, Lambda and IAM permissions the module needs.

### 5. SQL Execution

SQL for users, roles, grants, Identity Center mappings and datashares runs
through one interface chosen by `sql_execution_config.method`:

| Method | How it works | Notes |
|--------|--------------|-------|
| `data_api` (default) | A module Lambda that calls the Redshift Data API (see below) | No network path from the Terraform runner and no stored password; works with no security group ingress |
| `provider` | A Terraform Redshift provider (for example `brainly/redshift`) configured by the caller | Full drift detection on users and grants; the runner needs network access to the endpoint |
| `none` | The module only outputs the SQL it would run | For teams that apply SQL through their own tooling |

The same SQL definitions feed every method, so switching methods does not change
what is created.

#### SQL executor Lambda (`data_api` method)

- **Invocation.** Terraform invokes the Lambda through `aws_lambda_invocation`
  with `lifecycle_scope = "CRUD"`. The input is the desired state (users, roles,
  grants, Identity Center mappings, datashares) plus its hash, so the Lambda runs
  whenever the desired state changes, and runs again on destroy to remove what it
  created.
- **Reconciles, not replays.** The Lambda reads the current state from system
  tables (`pg_user`, `svv_roles`, `svv_datashares` and so on), works out the
  difference, and runs only the statements needed. Re-running with the same
  input changes nothing, and declared objects changed by hand outside Terraform
  are put back on the next reconciliation: the next apply in which the
  declarations or other inputs change. An apply with no such change does not
  run the Lambda.
- **Authentication.** Temporary credentials through the Data API's IAM
  authentication (serverless `GetCredentials`, provisioned
  `GetClusterCredentials`) by default; the admin secret in Secrets Manager as an
  alternative. No password is passed through Terraform.
- **Execution.** Statements run with `BatchExecuteStatement` in one
  transaction where Redshift allows it. The Lambda polls `DescribeStatement`
  until they finish and returns a per-statement result. Any failure fails the
  Terraform apply, with the failing statement and error in the message.
- **Placement.** Not in a VPC: the Data API is a public AWS endpoint, so the
  Lambda needs no subnets, security group rules or NAT.
- **Security.** Its own least-privilege role (Data API calls on this workgroup or
  cluster, `GetCredentials`, the admin secret only when that method is chosen),
  an encrypted log group with environment-based retention, and the module's KMS
  key for environment variables. SQL text is logged with secrets redacted.
- **Packaging.** Python, built and zipped by the module (`archive_file`), so
  callers need no separate artifact.

### 6. Stable DNS Name

Clients connect through a name that does not change when the endpoint does, for
example when switching between serverless and provisioned, or after a restore
into a new namespace or cluster:

- A Route 53 record (CNAME) in a caller-supplied hosted zone, pointing at the
  live endpoint. Private hosted zones are the default.
- For serverless, optionally a custom domain association
  (`aws_redshiftserverless_custom_domain_association`) with an ACM certificate,
  so TLS verification works against the stable name. Provisioned clusters use
  `aws_redshift_cluster` custom domain settings in the same way.
- The stable name is a module output and is what the examples connect to.

## Environment Type Defaults

| Type | Backups | HA | Monitoring | Cost |
|------|---------|----|------------|------|
| `Ephemeral` | No final snapshot, shortest retention | None | Off | Smallest capacity; serverless usage limit that deactivates |
| `Development` | Daily snapshot, 1-day retention | None | Off | Small capacity; pause/resume schedule for provisioned |
| `Testing` | Daily snapshot | None | Off | As Development |
| `UAT` | Snapshot every 12h | None | Alarms on | Production-like capacity, usage limit that emits a metric |
| `Production` | Hourly, final snapshot required, `prevent_destroy` | Multi-AZ (provisioned) | Alarms on | Usage limit that emits a metric |
| `MissionCritical` | Every 5 minutes (recovery points), cross-Region copy | Multi-AZ, cross-Region copy | Alarms on | As Production |

The exact numbers are settled during specification. `None` uses only the values
given.

## Success Criteria (MVP)

1. `examples/defaults` deploys a private serverless namespace and workgroup with
   a customer-managed KMS key, managed admin secret, TLS required and audit logs
   with set retention.
2. `examples/complete` also shows usage limits, scheduled snapshots, restore
   from a snapshot, endpoint access, Identity Center and a datashare.
3. Destroying a Production deployment is blocked, and a deployment that allows
   destroy takes a final snapshot first when `final_snapshot` is enabled (the
   default for every profile except Ephemeral).
4. A second `terraform plan` after apply shows no changes.
5. `terraform test` covers defaults, validation, each `environment_type` and the
   known regressions listed below.
6. The cost estimate and the deployer policy cover every resource the module
   creates.

## Constraints and Principles

- Terraform `>= 1.11`, AWS provider `>= 6.0` (needed for per-resource `region`,
  write-only arguments and current serverless arguments).
- `name_prefix` is at most 24 characters. Namespace, workgroup, IAM and log group
  names must fit their AWS limits.
- No secret appears in state or outputs.
- Every resource honours `enabled = false`.
- The template's conventions (`*_config` objects, `effective_config`,
  `data_tags` on data resources) apply.

## Gaps Found in the Reference Modules

Reviewed: `terraform-aws-modules/terraform-aws-redshift` (provisioned),
`cloudposse/terraform-aws-redshift-cluster` (provisioned) and
`AutomateTheCloud/terraform-aws-redshift_serverless` (serverless). The README
does not mention these, and the module needs them:

**Infrastructure the README leaves out**

- Security group handling (all three accept security groups; two create one).
  This module takes them from a variable or a `NetworkTags = database` lookup
  instead. Under enhanced VPC routing, `COPY` without a route and egress rule to
  S3 **hangs until `max_query_execution_time`** (4 hours by default), billed the
  whole time (AutomateTheCloud), so the required rules must be documented.
- Default IAM role for `COPY ... IAM_ROLE default`, plus extra roles
  (all three).
- CloudWatch log groups created before the namespace or cluster, otherwise
  Redshift creates them itself, outside Terraform, with events kept forever. An
  existing group fails the apply with `ResourceAlreadyExistsException`
  (AutomateTheCloud, terraform-aws-modules).
- Managed admin password, its secret's KMS key, and rotation through
  `aws_secretsmanager_secret_rotation` (terraform-aws-modules).
- Write-only `master_password_wo` with a version counter (terraform-aws-modules).
- Usage limits as a cost guardrail (terraform-aws-modules).
- Scheduled pause, resume and resize, and the IAM role they need: this is how the
  README's "shut down during off-hours" is achieved for provisioned
  (terraform-aws-modules).
- Cross-Region snapshot copy and snapshot copy grant, needed to meet the
  MissionCritical RPO/RTO if a Region fails (terraform-aws-modules).
- Redshift-managed VPC endpoint access (terraform-aws-modules).
- Authentication profiles (terraform-aws-modules).
- Parameter group and subnet group, created or supplied (terraform-aws-modules,
  cloudposse).
- Multi-AZ, AZ relocation, maintenance window and track, version upgrades,
  elastic IP, timeouts (terraform-aws-modules, cloudposse).

**Behaviour seen in AWS (AutomateTheCloud)**

- With AWS provider 6.x, the workgroup must send **every** `config_parameter`,
  or every later plan tries to remove the ones it left out.
- Changing the namespace name or `db_name` **replaces the namespace and deletes
  its data**. AWS refuses to delete a namespace that still has a workgroup, so
  the workgroup needs `replace_triggered_by` on the namespace ID.
- The serverless provider takes **no final snapshot**, and recovery points go
  with the namespace. This module needs `prevent_destroy` for production and a
  pre-delete snapshot for the rest.
- After a namespace is replaced, the new one can fail with
  `a secret with a matching name exists` until AWS finishes deleting the old
  secret. Retry a few minutes later.
- After a port change, the provider returns before AWS has finished, so the next
  plan briefly shows drift.
- Adding a KMS key later re-encrypts in place (about 5 minutes); removing it
  changes nothing.
- The Data API does not go through the VPC, so it works with no ingress rules.
  That makes it a good way to run user and datashare SQL from Terraform.
- Security group descriptions and IAM role descriptions reject some characters;
  sanitize them.

**Practices worth copying**

- `terraform test` suites for defaults, validation, regressions and least
  privilege (AutomateTheCloud).
- Input validation on capacity, log types, retention days and ARNs
  (AutomateTheCloud).

## Decisions

- The MVP is serverless. Provisioned, switching and the cost advisor follow.
- AWS provider `>= 6.0`.
- SQL runs by default through a module Lambda, invoked by Terraform, that calls
  the Redshift Data API and reconciles the desired state. A Terraform Redshift
  provider and output-only are also supported.
- Security groups come from a variable, otherwise from existing groups tagged
  `NetworkTags = database`. The module does not create security groups.
- The module owns its IAM role and log groups by default and accepts existing
  ones.
- The admin password is managed by AWS in Secrets Manager unless one is supplied.
- A stable DNS name is available so endpoint changes do not reach clients. It is
  optional behind a flag that defaults to false in every environment type; enabling
  it requires a hosted zone, and a certificate is optional.
- IAM Identity Center integration is optional behind a flag that defaults to false
  in every environment type; enabling it requires the Identity Center instance.
- The cost advisor only recommends; it never switches the deployment.
- MissionCritical is not supported on serverless in the MVP: its 5-minute RPO cannot be met by
  serverless backups (recovery points about every 30 minutes). The module rejects it until
  provisioned support arrives; cross-region backup copies come then too.
- Shared data catalog / lakehouse registration is in the MVP as an optional feature, off by
  default. Zero-ETL integrations stay out of scope.
- Amazon S3 Tables access is in the MVP: read-only, in place, through the Glue
  Data Catalog, optional and off by default.

## Open Questions

1. **Restore into serverless.** The namespace resource does not appear to take a
   snapshot to restore from. To be researched later (beads `awsrs-mpg`):
   provider support, or a Lambda / `terraform_data` step that calls
   `RestoreFromSnapshot`.
2. **Final snapshot on serverless destroy.** A destroy-time provisioner, a Lambda
   on the delete event, or require the caller to snapshot first?
3. **Switching overlap.** Can both models run at once during a switch (double
   cost for a while), and how is the DNS cut-over timed against the restore?
4. **Stable DNS details.** CNAME only, or also custom domain associations with
   ACM certificates by default? Who supplies the hosted zone and certificate?
5. **Scheduled snapshots and cross-Region copy for serverless.** Confirm which
   Terraform resources exist for serverless snapshot schedules and snapshot copy
   configuration.
6. **Price-performance target versus base capacity** as the serverless default.
7. **Exact RPO/RTO numbers** per environment type for provisioned, including how MissionCritical's
   5-minute RPO is met.
8. **Drift detection between applies.** The Lambda runs only when the input
   changes or on demand. Should it also run on a schedule and report drift
   to the alarm SNS topic?
