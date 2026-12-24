<!--
Sync Impact Report
==================
Version change: 1.2.0 → 1.3.0
Bump rationale: MINOR. Adds one narrow, materially new exception to two principles: the T056
deployer-role test run showed that a warehouse fronting Iceberg tables in S3 Tables cannot reach
the catalog and table endpoints through database security groups that, by convention, allow no
outbound traffic. No principle is removed or renamed.

Modified principles:
- Make Dependencies Explicit — security groups are still inputs or NetworkTags lookups; with S3
  Tables read access enabled the module adds one HTTPS egress rule to the looked-up groups only
- Compose, Don't Accumulate — security groups still belong to other modules, with that single
  egress rule as the recorded exception

Added sections: none
Removed sections: none

Templates and commands reviewed:
- ✅ .specify/templates/*.md, .claude/commands/iac.*.md — no change needed
- ✅ specs/001-serverless-warehouse/plan.md — Compose row and security group bullet describe the
  egress rule
- ✅ README.md — Network Requirements documents the rule and the caller-supplied group case
- ✅ AGENTS.md — NetworkTags lookup paragraph mentions the egress rule

Deferred TODOs: none
-->

# AWS Redshift Terraform Module Principles

## Cloud Architecture Principles

### Protect Warehouse Data by Default

A data warehouse holds an organization's consolidated business data, and one exposed endpoint,
leaked admin password or broad grant exposes all of it. Data MUST be encrypted at rest with a
customer-controlled key and in transit with TLS required. Endpoints are private unless a consumer
explicitly opts out. Credentials are managed by the platform and rotated by default; a consumer
may explicitly supply one instead, but it MUST never be stored in configuration, state or outputs. Every human, workload and consuming account gets only the database,
schema and object access its purpose requires, and that access is declared as code rather than
granted by hand. Administrative paths into the database (such as running SQL) MUST NOT require
opening network access or storing passwords.

- **Baseline** (Ephemeral, Development, Testing): Customer-managed key, TLS required, private
  endpoint, platform-managed admin credential, least-privilege roles, user and audit logging on.
- **Enhanced** (UAT, Production, MissionCritical): Adds credential rotation and explicit
  authorization for every data share across accounts.
- **Any tier, opt-in**: Single sign-on mapped to database roles is available in every environment
  type behind an explicit flag that is off by default, because it depends on an identity provider
  the module does not own. When enabled, it MUST fail early if that provider is not supplied.

### Never Lose Data by Accident

A warehouse is often the only place curated history lives, and several of its changes (a rename, a
switch between deployment models, a destroy) delete data with no undo. Recovery capability MUST
match the RPO/RTO of the selected environment type, and no change the module makes may destroy data
without a recoverable copy first. Moving data between deployment models removes the source only
after the target is restored and verified. Changes that would replace the database are surfaced
before apply, never discovered after it.

- **Baseline**: Snapshots at the environment's RPO with short retention. Ephemeral environments
  may skip the final snapshot and allow forced teardown.
- **Enhanced**: A final snapshot is always taken, retention covers the recovery window, and
  MissionCritical keeps a copy in a second region. Production blocks destroy by default; UAT can
  opt in, because UAT environments are routinely rebuilt.

### Pay Only for the Warehouse the Workload Needs

Warehouse compute is the largest and least predictable cost: idle provisioned capacity and runaway
queries both burn money silently. The module MUST default to capacity that bills only while work
runs, cap compute with usage limits, and stop or scale down non-production capacity outside working
hours. Every deployment reports an estimated monthly cost before apply. The module observes actual
usage and recommends the cheaper deployment model, but a human makes the change: cost tooling
advises and MUST NOT alter the deployment on its own.

- **Baseline**: Smallest capacity, usage limits that stop work when breached, off-hours shutdown.
- **Enhanced**: Capacity sized for production load, usage limits that alert rather than stop, and
  the cost advisor's recommendation reported to operators.

### Insulate Clients from Change

Applications, BI tools and data pipelines connect to the warehouse long after it is deployed. If
the endpoint changes whenever the deployment model changes, the database is restored, or the
underlying resources are replaced, every client breaks. The module's outputs MUST keep the same
names and meaning regardless of the deployment model, in every environment type. The module MUST
offer a stable name that it moves to whichever deployment is live; because the name depends on a
DNS zone the module does not own, it is opt-in behind an explicit flag that is off by default in
every environment type. When enabled, the name MUST survive replacement, restore and model switches,
and MUST fail early if no zone is supplied. A switch between models is an operator decision with a
planned cut-over, and consumers who want it to be invisible to clients enable the stable name.

- **Baseline**: Outputs identical in shape for every deployment model; stable name available,
  off by default.
- **Enhanced**: Same as Baseline. Enabling the stable name with a certificate that matches it is
  recommended so TLS verification works across cut-overs, but is never forced.

### Make Operations Observable and Accountable

Operators need to know who connected, what changed, what it cost and when the warehouse is
unhealthy, and auditors need the same answers months later. Every deployment MUST capture
connection, user-change and query activity in logs that the module creates with set retention and
encryption, so nothing lands in unmanaged storage that keeps data forever. Every resource carries
predictable names and common tags, and data storage resources carry additional data tags.

- **Baseline**: Audit logs with short retention; names and tags from the shared context module,
  including module name, version and environment type.
- **Enhanced**: Longer log retention, alarms on capacity, queueing, storage and health, usage-limit
  breaches and platform events sent to the notification topic.

## IaC Code Principles

### Define One Validated Contract for Both Models

Consumers choose serverless or provisioned with one input, and the rest of the interface MUST mean
the same thing for both: database name, admin user, encryption, networking, IAM roles, logging,
users and datashares share names and types. Inputs are minimal, typed, grouped into `*_config`
objects with environment-driven defaults, and checked with `validation` blocks so mistakes (an
invalid RPU value, an unknown log type, a malformed ARN) fail at `plan`, not at `apply`. Inputs that
apply only to one model live in a clearly named object for that model. The top-level `enabled` flag
disables every resource. Outputs expose identifiers and connection metadata (stable name, endpoint,
port, ARNs, secret ARN, active model, cost estimate) in a structured form an AI agent can use
without reading the code, and never internal resource objects.

### Secure by Construction

Insecure configuration MUST be impossible or require an explicit override. IAM and resource policies
are written with `aws_iam_policy_document`, never inline JSON, with no wildcard principals and with
confused-deputy conditions on service trust. Passwords use write-only arguments or platform-managed
secrets and never appear in state, plans, logs or outputs. KMS keys are created by default with an
option to supply an existing key. Log groups, including those for the module's Lambda functions,
are created explicitly with retention and encryption. Each Lambda function gets its own
least-privilege role. Checkov runs on every change in CI, and findings are fixed or suppressed
inline with a justification.

### Manage Database State Idempotently

Users, roles, grants, Identity Center mappings and datashares live inside the database and change
outside Terraform's view. Database state MUST be declared as data and reconciled, not replayed:
applying the same declaration twice changes nothing, objects changed by hand are restored on the
next apply, and destroy removes what the module created. The default execution path is a module
Lambda that calls the Redshift Data API (no network path from the runner, no stored password).
Alternative paths (a Terraform Redshift provider, or output-only SQL for external tooling) consume
the same declaration, so changing the path never changes what is created. Any SQL failure fails the
Terraform apply with the failing statement and its error.

### Make Dependencies Explicit

Hidden coupling makes changes unpredictable and failures hard to diagnose. External lookups MUST be
centralized in `dependencies.tf`, and values flow one way from variables through `locals.tf` into
resources and submodules. Identifiers of existing resources (KMS keys, SNS topics, hosted zones,
certificates, IAM roles, security groups) are accepted as inputs. The only discovery by convention
is the organization's network tagging: when subnets or security groups are not supplied, the module
looks them up by the `NetworkTags` key (security groups tagged `database`), and fails the plan with
a clear message when the lookup finds nothing. Looked-up groups follow the organization's
convention that databases have no outbound access; the one change the module MAY make to them is
the S3 Tables egress rule recorded under Compose, Don't Accumulate. Supplied security groups are
never modified.

### Validate Before Merge

Every change MUST pass the validation gates in the `Makefile`, run through `make` targets rather
than by invoking `terraform`, `tflint`, `terraform-docs` or `go test` directly, so every
contributor and agent runs identical checks. Use `make pre-commit` before each commit and
`make validate` before each push. A target skipped because its tool is missing does not count as
passing. Terratest tests against the examples verify the module contract: expected resources,
feature flags, `enabled = false`, input validation failures, and a second plan with no changes after
apply. Lambda code has its own unit tests that run in the same gates. GitHub Actions runs the same
checks on every pull request.

### Lock Versions and Release Semantically

Consumers need reproducible plans and an auditable change history. Terraform `>= 1.11` and AWS
provider `>= 6.0` constraints MUST be declared in `versions.tf` for the root module, submodules and
examples. Nested module sources are pinned to exact versions, and Lambda dependencies are pinned in
their requirements files. Releases are tagged on `main` with semantic versioning through
release-please, and `module_version` and the CHANGELOG stay in sync.

## Implementation Approaches

### Environment-Driven Defaults

Consumers select one `environment_type`; the module derives security, recovery, monitoring and cost
settings from it, so most callers set few or no individual options. Ephemeral, Development and
Testing map to Baseline; UAT, Production and MissionCritical map to Enhanced, with the RPO/RTO
targets documented in the README. `None` disables derived defaults and uses explicit `*_config`
values. New capabilities MUST define their per-environment defaults in the `environment_defaults`
map in `locals.tf` before they are exposed as inputs.

### Serverless First, Provisioned by Choice

Serverless fits most workloads at lower operational and idle cost, so it is the default and the MVP.
Provisioned clusters, switching between models and the cost advisor come after it, behind the same
contract. Work on serverless MUST NOT introduce inputs, outputs or behaviour that would have to
change incompatibly when provisioned support arrives; when a design choice is ambiguous, pick the
one that both models can honour. Added complexity (a new resource, input or always-on component)
requires a documented justification tied to security, a recovery objective or a measured cost
saving.

### Compose, Don't Accumulate

The module owns the warehouse: namespace or cluster, its recovery, its access model, its logs and
alarms, its stable name and its cost tooling. VPCs, subnets, security groups, S3 endpoints, schemas
and tables, data loading, ETL, zero-ETL integrations and BI tooling belong in other modules or
tools that consume this module's outputs. Requests to add them here are resolved by exposing the
outputs they need, not by adding feature flags.

One narrow exception is recorded: when read access to Iceberg tables in S3 Tables is enabled, the
module adds a single HTTPS (TCP 443) egress rule to the database security groups it looked up by
`NetworkTags`. Fronting Iceberg tables requires outbound HTTPS to the catalog, permissions, token
and table endpoints, which the no-outbound database convention denies, and the rule's lifetime is
tied to the feature that needs it. The module still creates no security groups, never edits
security groups a consumer supplies, and adds no other rules; any further exception requires its
own amendment.

## Governance

**Authority and Precedence**: These principles govern all specifications, plans, tasks and code for
this module. They supersede individual preference and conflicting tactical guidance; when in doubt,
they decide. `intent.md` records what the module does; these principles record how it must be built.

**Compliance and Review**: `/iac.plan` MUST complete a Principles Check against every principle,
and `/iac.analyze` treats any conflict with a MUST statement as CRITICAL. Pull request review
confirms alignment, and CI enforces the Validate Before Merge and Secure by Construction principles.

**Justification for Complexity**: Anything beyond Baseline patterns, and every new input or
resource, is recorded with its rationale in the plan's Complexity Tracking section.

**Deviation and Exceptions**: Deviations require explicit acknowledgment, documented rationale and
maintainer approval in the pull request. Static-analysis suppressions carry an inline justification.
Exceptions are reviewed at each minor release for patterns that warrant amending these principles.

**Amendment and Versioning**: Amendments are made through `/iac.principles` in a dedicated pull
request and follow semantic versioning: MAJOR for removing or redefining a principle, MINOR for
adding a principle or materially expanding guidance, PATCH for clarifications. Amendments that
affect existing consumers include migration guidance in the CHANGELOG.

**Relationship to Operational Guidance**: These principles establish WHAT and WHY. Day-to-day HOW
(file layout, style and test patterns) lives in `AGENTS.md`, which changes more often and MUST NOT
contradict these principles.

**Version**: 1.3.0 | **Ratified**: 2026-12-22 | **Last Amended**: 2026-12-23
