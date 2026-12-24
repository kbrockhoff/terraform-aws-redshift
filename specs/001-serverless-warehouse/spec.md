# Infrastructure Specification: Serverless Data Warehouse Module (MVP)

**Spec ID**: `001-serverless-warehouse`
**Created**: 2026-12-22
**Status**: Draft
**Input**: User description: "based on intent.md"

## Executive Summary *(mandatory)*

This specification defines the MVP of a reusable infrastructure module that provisions a
**serverless data warehouse**: its storage namespace and compute workgroup, together with the
access model, database users and roles, data sharing, backups and restore, audit logging,
monitoring, cost guardrails and a stable connection name. One `environment_type` input sets
secure, recoverable and cost-appropriate defaults for every environment from Ephemeral to
Production. MissionCritical is not supported on serverless in the MVP.

The MVP covers only the serverless deployment model. Provisioned clusters, switching between the
two models and the cost advisor come in later specifications. The MVP's inputs, outputs and stable
name MUST let those arrive without breaking consumers.

## Clarifications

### Session 2026-12-22

- Q: When is the stable DNS name required? → A: Optional in every environment type, behind an
  explicit enable flag that defaults to false; never enforced by environment type.
- Q: How far does database reconciliation reach? → A: Only objects the module declared; it tracks
  what it created, and users, roles and grants it never declared are left untouched.
- Q: Is single sign-on integration on by default? → A: Optional in every environment type, behind
  an enable flag that defaults to false; enabling it without the identity provider reference fails
  at preview.
- Q: How is a Production warehouse legitimately decommissioned? → A: An explicit deletion-protection
  input, on by default for Production and off elsewhere; the operator turns it off, applies, then
  destroys, and the final backup still runs.
- Q: What happens if the restore source changes after creation? → A: It is used only at creation;
  later changes or removal are ignored, and re-restoring an existing warehouse requires an explicit
  separate action guarded by deletion protection and the final backup.

### Session 2026-12-22 (amendment)

- Q: Must the warehouse access managed open-table storage? → A: Yes. It MUST support querying
  Apache Iceberg tables in the organization's managed open-table storage through the shared data
  catalog, opt-in, read in place (FR-021).

## Problem Statement *(mandatory)*

### Current State

No module exists. Teams that need a warehouse create the namespace and workgroup with low-level
resources and then handle the rest themselves:

- Database users, roles, grants, single sign-on mappings and data shares are created with SQL
  scripts or by hand, and drift from what anyone recorded.
- Backups are left at platform defaults that do not match the environment's RPO/RTO. When the
  warehouse is deleted, no final backup is taken, and the automatic recovery points are deleted
  with it.
- Encryption with a customer-managed key, a platform-managed admin credential, required TLS, user
  activity logging and log retention each have to be remembered and set.
- Compute has no cap, so a runaway query or a forgotten workload bills without limit.
- Clients connect to a platform-generated endpoint that changes if the warehouse is recreated.
- Network placement is inconsistent: subnet and firewall choices differ per environment and per
  team.

### Desired State

A consumer adds one module block with a name prefix and an environment type and gets a private,
encrypted serverless warehouse that:

- Places itself on the organization's database subnets and firewall rules, found by network tags
  unless given explicitly.
- Keeps its admin credential in a managed secret store, never in configuration or state.
- Declares users, roles, grants, single sign-on mappings and data shares as data, and reconciles
  the database to that declaration on every apply without opening network access to the database.
- Backs itself up to meet the environment's RPO, cannot be deleted in production, takes a final
  backup before any deletion it allows, and can be created from an existing backup.
- Writes audit logs to log groups it owns, with set retention and encryption, and raises alarms in
  production.
- Caps compute with usage limits and reports its estimated monthly cost before apply.
- Can be reached through a stable DNS name, when the consumer enables it, that survives
  replacement and future model switches.

### Business Impact

- **Benefits**: Days of setup reduced to one module block; consistent security and recovery posture
  in every environment; database access reviewed in code; compute spend capped; clients unaffected
  by warehouse replacement.
- **Risks if not implemented**: Accidental data loss on deletion or rename; over-privileged or
  undocumented database access; unbounded compute bills; audit logs missing or kept forever in
  unmanaged storage; brittle client connections.

## Infrastructure Requirements *(mandatory)*

### Functional Requirements

#### Warehouse

- **FR-001**: Infrastructure MUST provision a serverless data warehouse consisting of a storage
  namespace (databases, users, data) and a compute workgroup (query capacity and client endpoint),
  named from the consumer's name prefix.
- **FR-002**: Infrastructure MUST create an initial database with a consumer-chosen name and an
  admin user.
- **FR-003**: Infrastructure MUST let the consumer set base compute capacity and a maximum compute
  capacity, with environment-based defaults, and MUST reject capacity values the platform does not
  accept at preview time.
- **FR-004**: Infrastructure MUST allow a price-performance scaling target as an alternative to a
  fixed base capacity.
- **FR-005**: Infrastructure MUST apply a complete, explicit set of database settings (including
  required TLS, user activity logging, maximum query run time and FIPS-validated TLS as an option)
  with secure defaults, so that a second preview after apply shows no changes.
- **FR-006**: Infrastructure MUST provide a deployment-model input whose only accepted value in the
  MVP is serverless, so that provisioned support can be added later without renaming inputs.

#### Network and Access

- **FR-007**: Infrastructure MUST place the workgroup in subnets supplied by the consumer or, when
  none are supplied, in subnets found by the organization's network tag key.
- **FR-008**: Infrastructure MUST attach firewall rule groups supplied by the
  consumer or, when none are supplied, existing groups in the network tagged with the network tag
  key and the value `database`. It MUST fail at preview with a clear message when neither yields a
  group. It MUST NOT create firewall rule groups.
- **FR-009**: Infrastructure MUST keep the workgroup endpoint private by default, with public
  access only by explicit consumer choice.
- **FR-010**: Infrastructure MUST route the warehouse's traffic to object storage through the
  private network by default (enhanced private routing), and MUST document the outbound rule and
  route the supplied firewall rule groups need for data loads and for queries against managed
  open-table storage (FR-021) to work.
- **FR-011**: Infrastructure MUST let the consumer create managed private endpoints to the
  workgroup in other networks or accounts.
- **FR-012**: Infrastructure MUST create a default workload role the warehouse uses for loading and
  unloading data and for querying external tables. The role has no data permissions until the
  consumer grants them, and the consumer can attach additional existing roles.

#### Credentials and Encryption

- **FR-013**: Infrastructure MUST encrypt the warehouse with a customer-managed key, created by the
  module by default or supplied by the consumer. The key policy MUST allow the warehouse, secret
  store and log services to use it and nothing broader.
- **FR-014**: Infrastructure MUST keep the admin password in a managed secret store, generated and
  rotated by the platform, by default. A consumer-supplied password MUST be accepted only through a
  mechanism that keeps it out of state, previews and outputs. Supplying a password is an explicit
  opt-out from platform management and rotation, and is documented as such.
- **FR-015**: Infrastructure MUST allow the secret to be encrypted with a key different from the
  warehouse key.

#### Database Users, Roles and Sharing

- **FR-016**: Infrastructure MUST let the consumer declare database users, groups, roles and grants
  as input data.
- **FR-017**: Infrastructure MUST provide single sign-on integration controlled by an explicit
  enable flag that defaults to false in every environment type. When enabled, Infrastructure MUST
  integrate the warehouse with the organization's single sign-on identity provider, map
  identity-provider groups to database roles, and fail at preview if no identity provider reference
  is supplied.
- **FR-018**: Infrastructure MUST let the consumer declare authentication profiles.
- **FR-019**: Infrastructure MUST let the consumer declare data shares the warehouse produces
  (to other warehouses in the same account, other accounts or other regions) and data shares it
  consumes, including authorizing and associating shares across accounts.
- **FR-020**: Infrastructure MUST support registering the warehouse in the organization's shared
  data catalog, so its databases can be discovered and governed alongside the lakehouse and used
  from the unified analytics studio. Registration MUST be optional, off by default in every
  environment type, and MUST grant the catalog only the access the registration needs.
- **FR-021**: Infrastructure MUST support querying tables held in the organization's managed
  open-table storage (Apache Iceberg tables managed in object storage), discovered through the
  shared data catalog. The consumer declares which table stores and namespaces the warehouse may
  access. Access MUST be granted to the warehouse's workload role and to declared database roles
  only for those declared tables, through the catalog's fine-grained permissions, and MUST NOT
  require copying the data into the warehouse. The feature MUST be optional and off by default in
  every environment type, and works independently of registering the warehouse in the catalog
  (FR-020).
- **FR-022**: Infrastructure MUST apply declared database state by **reconciling**: read the current
  state, run only the statements needed to match the declaration, restore declared objects changed
  outside the module, and remove what it created when the warehouse's declared objects are removed
  or the module is destroyed. Applying the same declaration twice MUST change nothing.
  Reconciliation MUST be scoped to objects the module declared: it records which users, roles,
  groups, grants and data shares it created, and MUST NOT alter or drop any object it did not
  declare (such as users created by hand, by another tool, or carried in from a restored backup).
- **FR-023**: By default, Infrastructure MUST run the reconciliation through a module-owned
  serverless function that calls the warehouse's managed HTTPS query API, using temporary
  identity-based database credentials after a one-time setup that uses the platform-managed admin
  secret. This path MUST NOT need network access from the machine running the deployment, inbound
  firewall rules, or a password in configuration. It therefore requires the platform-managed admin
  password (FR-014); with a consumer-supplied password, the consumer MUST choose the output-only
  method, and preview MUST say so.
- **FR-024**: Infrastructure MUST support two alternative execution methods that consume the same
  declaration: a consumer-configured database provider for the deployment tool, and output-only,
  where the module emits the SQL for external tooling and runs nothing.
- **FR-025**: A failed SQL statement MUST fail the deployment, reporting the failing statement and
  the database's error, with secret values redacted.

#### Backup, Restore and Deletion

- **FR-026**: Infrastructure MUST take scheduled manual backups (snapshots) at the frequency and
  retention derived from the environment type, in addition to the platform's automatic recovery
  points.
- **FR-027**: Infrastructure MUST be able to create the warehouse from an existing backup instead of
  an empty database. The source can be a serverless snapshot, a recovery point or a provisioned
  cluster snapshot. The restore source MUST be used only at creation: changing or removing it on an
  existing warehouse MUST produce no change in the preview and MUST NOT replace or overwrite the
  warehouse. Restoring an existing warehouse again requires an explicit, separate action that is
  subject to deletion protection (FR-029) and the final backup (FR-028).
- **FR-028**: Infrastructure MUST take a final backup before it deletes or replaces the namespace,
  except in Ephemeral environments, which MAY skip it.
- **FR-029**: Infrastructure MUST provide a deletion-protection input that defaults to on for
  Production and off for every other environment type. While it is on, any change that would delete
  or replace the namespace MUST fail. To decommission, an operator sets it to off and applies, then
  destroys; the final backup in FR-028 still runs.
- **FR-030**: Infrastructure MUST replace the workgroup whenever it replaces the namespace (the
  platform refuses to delete a namespace that still has a workgroup), and MUST document which
  inputs cause replacement.
- **FR-031**: Infrastructure MUST reject `environment_type = MissionCritical` at preview, with a
  message explaining that its RPO cannot be met by serverless backups and that MissionCritical
  arrives with provisioned support. Cross-region backup copies are not part of the MVP.

#### Stable Connection Name

- **FR-032**: Infrastructure MUST provide a stable DNS name feature controlled by an explicit
  enable flag that defaults to false in every environment type. When enabled, Infrastructure MUST
  publish a stable DNS name for the workgroup endpoint in a consumer-supplied DNS zone (private by
  default) and MUST fail at preview if no zone is supplied. The name MUST keep pointing at the live
  endpoint across warehouse replacement and future deployment-model switches. When disabled, no DNS
  record is created and clients use the endpoint address output.
- **FR-033**: When the stable DNS name is enabled, Infrastructure MUST support associating a
  consumer-supplied certificate with it so TLS verification succeeds against the stable name. The
  certificate is optional and never required by environment type.

#### Observability and Accountability

- **FR-034**: Infrastructure MUST create log groups for connection, user-change and user-activity
  audit logs **before** the warehouse starts writing to them, with retention and encryption derived
  from the environment type, and MUST create the reconciliation function's log group the same way.
- **FR-035**: Infrastructure MUST create alarms on compute capacity in use, queued queries, stored
  data volume and reconciliation failures, sent to a notification topic (created by the module or
  supplied), and MUST enable them by default for UAT and Production. Infrastructure MUST also
  send the warehouse's platform events (for example capacity, maintenance and failure events) to
  the same topic when alarms are enabled.
- **FR-036**: Infrastructure MUST apply the common tags from the organization's context module to
  every resource, add module name, version and environment type tags, and add data tags to data
  storage resources.

#### Cost

- **FR-037**: Infrastructure MUST create compute usage limits (compute-hours per period) with a
  breach action derived from the environment type, and MUST allow usage limits on cross-region data
  sharing.
- **FR-038**: Infrastructure MUST output an estimated monthly cost broken down by component
  (compute at the configured capacity and assumed usage, stored data, backups, secret, key, logs,
  alarms, function).

#### Module Contract

- **FR-039**: Infrastructure MUST derive security, recovery, monitoring, logging and cost settings
  from `environment_type`, and MUST use only explicit configuration values when it is `None`.
- **FR-040**: Infrastructure MUST create no resources when the module is disabled.
- **FR-041**: Infrastructure MUST output, in a structured form usable by automated agents: the stable
  name, endpoint address and port, namespace and workgroup identifiers, database name, admin secret
  reference, workload role references, key reference, active deployment model, log group names and
  the cost estimate. Outputs MUST NOT contain secret values.
- **FR-042**: Infrastructure MUST publish the permissions needed to deploy it (a least-privilege
  deployer policy) covering every resource the module creates.

### Non-Functional Requirements

#### Performance

- A new warehouse with default settings is ready to accept connections within 15 minutes of apply
  starting.
- Reconciling a declaration of up to 100 users, 50 roles and 500 grants completes within 5 minutes.
- Re-applying an unchanged configuration completes reconciliation in under 1 minute and runs no
  data-changing statements.
- Default database settings cancel any query that runs longer than the environment's maximum query
  time (1 hour by default in Ephemeral, Development and Testing; 4 hours in UAT and Production),
  so a stalled load cannot bill indefinitely.

#### Availability

- Recovery objectives per environment type:

  | Environment | RPO | RTO |
  |-------------|-----|-----|
  | Ephemeral | none | 48h |
  | Development | 24h | 48h |
  | Testing | 24h | 48h |
  | UAT | 12h | 24h |
  | Production | 1h | 4h |
  | MissionCritical | not supported in the MVP (FR-031) | — |

- The warehouse's managed storage remains available through the loss of one availability zone
  (inherited from the platform); the module adds no single-zone component in the data path.
- When enabled, the stable DNS name moves to a replacement endpoint as part of the same apply that
  creates it.

#### Security

- All data encrypted at rest with a customer-managed key with automatic rotation; TLS required for
  every client connection.
- Endpoint private by default; inbound access only through consumer-controlled firewall rule
  groups.
- No password or secret value in configuration, state, previews, logs or outputs.
- Every role the module creates (workload role, reconciliation function role, backup roles) grants
  only the actions it needs, on the resources it manages, with confused-deputy protection on
  service trust.
- Database access granted only through the declared roles and single sign-on mappings; no shared
  human credentials.
- Connection, user-change and user-activity logging on in every environment.

#### Scalability

- Compute scales automatically between base and maximum capacity in response to query load, with
  no consumer action.
- Storage grows automatically with data volume.
- The declaration supports at least 500 users, 200 roles and 50 data shares per warehouse.

## Service Level Objectives (SLOs) *(mandatory)*

- **Recoverability**: A restore from the most recent backup meets the environment's RTO in the
  table above, verified by a restore test at least once per release for the Production profile.
- **Data protection**: Zero namespaces deleted without a final backup, measured by audit of delete
  events against backups (Ephemeral excluded).
- **Configuration stability**: 100% of applies of an unchanged configuration produce a preview with
  zero changes, measured by the test suite on every pull request.
- **Access correctness**: After every apply, database users, roles and grants match the declaration
  with zero differences, measured by the reconciliation function's post-apply report.
- **Alerting**: Alarms for UAT and Production profiles deliver to the notification topic within 5 minutes
  of the threshold breach, verified during release testing.
- **Cost transparency**: The estimated monthly cost is within ±20% of the billed cost for the
  module's fixed components (key, secret, logs, alarms, function) in the first full month.

## Cost Constraints *(mandatory)*

### Budget

The module is reusable, so budgets belong to consumers. The module's own targets:

- **Idle fixed cost**: With no queries running and excluding stored data, a Baseline deployment
  (Ephemeral, Development, Testing) costs no more than USD 10 per month (key, secret, log storage,
  function, and the DNS record when enabled).
- **Compute cap**: Every environment has a compute usage limit by default. Baseline defaults stop
  queries when breached; Enhanced defaults alert. Default limits are set in the plan and can be
  overridden.
- **Estimate before apply**: Every deployment outputs an estimated monthly cost.

### Cost Optimization

- Compute billed only while queries run; smallest base capacity in Baseline environments.
- Default maximum query run time prevents stalled queries from billing for hours.
- Backup retention and log retention scale with environment type; Baseline keeps them short.
- The reconciliation function runs only when the declaration changes or on demand.
- No always-on compute is created by the module.

## Compliance Requirements *(include if applicable)*

### Regulatory Frameworks

No framework is mandated by this specification. The controls it requires (encryption with
customer-managed keys, required TLS, audit logging with set retention, least privilege, access as
code) support consumers operating under SOC 2, HIPAA, PCI DSS or GDPR.

### Data Requirements

- Warehouse data, backups and logs stay in the deployment region. The MVP makes no cross-region
  copies.
- Audit log retention by environment: Baseline short (7 to 30 days), Enhanced at least 365 days.
  Exact values are set in the plan.
- Final backups taken before deletion are retained for at least the environment's backup retention
  period.

## Success Criteria *(mandatory)*

### Code Validation

- [ ] Format, validation, lint and documentation checks pass for the module, submodules and
  examples.
- [ ] The defaults example deploys a warehouse with only a name prefix, environment type and
  network tags; the complete example exercises every FR in this specification.
- [ ] A second preview after apply of each example shows zero changes.
- [ ] With the module disabled, a preview shows zero resources.
- [ ] Invalid inputs (capacity, log types, retention days, references, deployment model) fail at
  preview with a clear message.
- [ ] Every resource carries the common tags; data storage resources carry the data tags.

### Security Validation

- [ ] Static security analysis reports no unsuppressed HIGH or CRITICAL findings, and every
  suppression carries a justification.
- [ ] The warehouse, secret, logs and function configuration are encrypted with customer-managed
  keys.
- [ ] No secret value appears in state, previews, outputs or logs (verified by searching test
  artifacts for the admin password).
- [ ] The endpoint is not publicly reachable with default settings.
- [ ] Every module-created role passes a least-privilege review: no wildcard actions on wildcard
  resources, confused-deputy conditions on service trust.
- [ ] The deployer policy is sufficient to deploy and destroy both examples, and grants nothing the
  module does not use.

### Performance Validation

- [ ] The defaults example is ready for connections within 15 minutes of apply starting.
- [ ] Reconciliation of the complete example's declaration finishes within 5 minutes, and a repeat
  apply runs no data-changing statements.
- [ ] A query exceeding the configured maximum run time is cancelled.

### Operational Validation

- [ ] Audit log groups exist before the first connection and receive connection and user-activity
  events with the configured retention.
- [ ] A Production-profile alarm reaches the notification topic.
- [ ] Usage limit breaches perform the environment's breach action.
- [ ] With the stable DNS name enabled, a warehouse restored from a backup is reachable through the
  same stable name; with it disabled (the default), no DNS record is created.
- [ ] Enabling the stable DNS name without supplying a DNS zone fails at preview.
- [ ] Destroying a Development deployment takes a final backup first; destroying a Production
  deployment is blocked while deletion protection is on, and succeeds with a final backup after it
  is turned off and applied.
- [ ] A preview with `environment_type = MissionCritical` fails with the FR-031 message.
- [ ] With single sign-on enabled, a member of a mapped identity-provider group connects with the
  mapped database role; with it disabled (the default), no integration is created; enabling it
  without an identity provider reference fails at preview.
- [ ] With catalog registration enabled, the warehouse's databases are visible in the shared data
  catalog; with it disabled (the default), nothing is registered.
- [ ] A SQL failure during reconciliation fails the apply with the statement and error shown.
- [ ] With managed open-table storage access enabled, a declared database role can query a declared
  table in place, and querying a table outside the declared stores and namespaces is denied; with
  it disabled (the default), the warehouse has no access to managed open-table storage.
- [ ] Changing or removing the restore source on an existing warehouse shows no change in the
  preview.
- [ ] A declared user changed by hand in the database is restored on the next reconciliation (the
  next apply in which the declarations or other reconciliation inputs change); an apply with no
  such change does not run reconciliation.
- [ ] A user created by hand (not declared) is unchanged after apply and after removing other
  declared users.

## Assumptions *(include if making assumptions)*

- Target platform is a single cloud account and region per module instance; the MVP has no
  multi-region element (cross-account data shares and private endpoints excepted).
- Networks, subnets, firewall rule groups, private routes to object storage, DNS zones and
  certificates already exist and are tagged by the organization's network tag convention; this
  module consumes them.
- The organization's single sign-on identity provider instance already exists; the module creates
  only the warehouse's integration with it.
- Names and tags come from the organization's context module and are passed in as a name prefix
  and tag maps.
- How to restore a warehouse from a backup through the deployment tool is still being researched
  (tracked separately). FR-027 stands; the plan chooses the mechanism.
- How the final backup is taken before deletion (FR-028) is an implementation decision for the plan.
- Default compute capacity, usage limits, backup frequency and retention, and log retention per
  environment are set in the plan's environment defaults, consistent with the RPO/RTO table above.
- Periodic drift detection for database state between applies is not required in the MVP; the
  reconciliation function runs on apply or on demand.

## Out of Scope *(include if explicitly excluding items)*

- Provisioned clusters, switching between serverless and provisioned, and the cost advisor (later
  specifications).
- Creating networks, subnets, firewall rule groups, object storage routes, DNS zones or
  certificates.
- Creating managed open-table stores, namespaces or tables, or integrating them with the shared
  data catalog (the lakehouse module owns them; this module only reads them).
- Schemas, tables, data loading, transformation jobs and BI tooling.
- Zero-ETL integrations from operational databases.
- Workload management queues and query monitoring rules beyond the database settings in FR-005.
- Machine learning features of the warehouse.
- MissionCritical environments and cross-region backup copies (arrive with provisioned support).

## Dependencies *(include if external dependencies exist)*

- Organization context module for the name prefix and tags.
- Existing network with database subnets and firewall rule groups tagged by the network tag
  convention (`NetworkTags = database` for firewall rule groups).
- A private route from the database subnets to object storage, for data loads under enhanced
  private routing.
- A DNS zone for the stable name, and optionally a certificate, when the stable DNS name is
  enabled.
- An existing single sign-on identity provider instance, when single sign-on is enabled.
- The organization's shared data catalog, when catalog registration (FR-020) or managed open-table
  storage access (FR-021) is enabled.
- Existing managed open-table storage, its tables, and its integration with the shared data
  catalog, when managed open-table storage access (FR-021) is enabled.
- A notification topic, when the consumer supplies one instead of letting the module create it.
- The platform's pricing data for the cost estimate.

## Notes

- Source: `intent.md` (scope, decisions, gaps from reference modules) and
  `.specify/memory/principles.md` v1.0.0.
- Known platform behaviours the plan must handle: changing the namespace name or initial database
  name replaces the namespace and deletes its data; a replacement can briefly fail because the old
  managed secret still exists; after a port change the platform reports the old value for a minute
  or two; log groups that already exist with the same name fail the apply.
- Data loads without an outbound route to object storage hang until the maximum query run time,
  which is why FR-010 requires documentation and the maximum query time default matters.
