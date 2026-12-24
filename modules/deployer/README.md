# Deployer IAM Terraform Module

Creates the least privilege IAM managed policies a CI/CD pipeline needs to provision and
deprovision the parent module's resources. The policies are designed to be attached to the
role created by [terraform-aws-cicdrole](https://github.com/kbrockhoff/terraform-aws-cicdrole),
which already grants Terraform S3 backend access and the OIDC trust, so neither is included here.

Apply this module from a privileged platform configuration, not from the pipeline itself.

## Usage

```hcl
module "cicd_role" {
  source = "github.com/kbrockhoff/terraform-aws-cicdrole"

  name_prefix   = "prod-usw2"
  cicd_provider = "github-actions"
  git_repos     = ["my-infra-repo"]
  # ...
}

module "deployer" {
  source = "github.com/kbrockhoff/terraform-aws-redshift//modules/deployer"

  name_prefix   = "prod-usw2" # same prefix the pipeline uses for the parent module
  iam_role_name = module.cicd_role.role_name
  partition     = data.aws_partition.current.partition
  region        = data.aws_region.current.region
  account_id    = data.aws_caller_identity.current.account_id
}
```

Leave `iam_role_name` empty to only create the policies and attach `policy_arns` elsewhere.

Three policies are created, always with the same keys so `policy_arns` can be attached with
`for_each`:

- `main`: Redshift Serverless, EC2 reads and managed VPC endpoints, data sharing, Identity
  Center and the S3 Tables Glue resource links. It has no Lake Formation permissions.
- `operations`: the module's IAM roles, Lambda functions, logs, KMS, alarms, the EventBridge
  rule, SNS and the managed admin secret.
- `workload`: everything that grows with the mirrored lists or is optional: `iam:PassRole` to
  Redshift for the workload, IdC and additional roles, attaching the allowed managed policies,
  the permissions boundary, Route 53 for the stable name and the S3 Tables egress rule.

`main` and `operations` have a fixed size and stay under the 6,144 character managed policy
limit at the longest names (a 24 character `name_prefix` and a 48 character namespace name).
`workload` is about 3,100 characters with 10 policy ARNs, 5 additional roles, a boundary, DNS
and S3 Tables at those lengths; each further ARN adds about 70 characters.

A role holds 10 managed policies by default, so one role can carry the policy sets of three
deployments of this module next to nothing else.

## Mirrored parent settings

Pass the same values the pipeline gives the parent module. They let the policies name exact
resources and grant optional features only when used:

| Deployer input | Parent setting |
|---|---|
| `name` | `name` |
| `workload_role_policy_arns` | `workload_role_config.policy_arns` |
| `workload_role_permissions_boundary` | `workload_role_config.permissions_boundary` |
| `workload_role_additional_role_arns` | `workload_role_config.additional_role_arns` |
| `stable_dns_zone_id` | `stable_dns_config.zone_id` (when enabled) |
| `idc_enabled` | `idc_config.enabled` |
| `s3tables_enabled` | `s3tables_config.enabled` |

`name` follows the parent's rule: `<name_prefix>-<name>` is at most 48 characters.

### Apply order when a mirrored setting changes

The deployer is applied by the platform configuration and the parent by the pipeline, so the
two applies are separate. Order them so the pipeline always holds what both the current and the
next parent state need:

- **Adding** a feature or an ARN (enabling `idc_enabled`, `s3tables_enabled` or stable DNS,
  adding a policy ARN or an additional role): apply the deployer first, then the parent.
- **Removing** one: apply the parent first, while the deployer still allows the delete or
  detach, then narrow the deployer.
- **Replacing** A with B (another boundary, another hosted zone, swapping a policy ARN): mirror
  both A and B in the deployer, apply the parent, and only after the parent apply finishes
  remove A from the deployer. A single-valued input such as `workload_role_permissions_boundary`
  or `stable_dns_zone_id` can't hold both, so pass the new value only after the parent has
  removed the old one, or make the change in two parent applies (remove, then add).

## Permissions wider than usual

- IAM roles, Lambda functions, the SNS topic, the KMS alias and the EventBridge rule are named
  exactly. Roles are never matched by a `name_prefix` wildcard, which would include the
  cicdrole deployer role.
- Namespace, workgroup, snapshot and managed endpoint ARNs end in AWS-generated IDs, so they
  are scoped to the account and region.
- Usage limits, authentication profiles, `DescribeDataShares`, `GetRandomPassword`, the EC2
  reads have no resource-level permissions and use `*`.
- Redshift-managed VPC endpoints are created as the caller, which needs `ec2:CreateVpcEndpoint`,
  `ec2:ModifyVpcEndpoint` and `ec2:DeleteVpcEndpoints` in the account.
- Consumed datashares and the Identity Center application can live in another account, so
  those ARNs use `*` for the account.
- `kms:Decrypt`, `kms:Encrypt` and `kms:GenerateDataKey` are allowed only through Lambda,
  Redshift Serverless and Secrets Manager. Those services use the module key as the caller
  while they create the function environment and the managed admin secret.
- The policies grant no `lakeformation:*` action, and the pipeline role should not be a Lake
  Formation administrator. For separation of duties, a Lake Formation administrator makes the
  S3 Tables grants outside the pipeline, from the parent's `lakeformation_grants_required`
  output (see the parent README, "S3 Tables and Lake Formation"). With `s3tables_enabled`, the
  pipeline role needs Lake Formation `CREATE_DATABASE` on the account's catalog to create the
  resource links. The account default grants it through `IAMAllowedPrincipals`. If that default
  was removed, the Lake Formation administrator grants it to the pipeline role.

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.11 |
| <a name="requirement_aws"></a> [aws](#requirement\_aws) | >= 6.28 |

## Providers

| Name | Version |
| ---- | ------- |
| <a name="provider_aws"></a> [aws](#provider\_aws) | 6.75.0 |

## Modules

No modules.

## Resources

| Name | Type |
| ---- | ---- |
| [aws_iam_policy.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_policy) | resource |
| [aws_iam_role_policy_attachment.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_account_id"></a> [account\_id](#input\_account\_id) | AWS account ID where the parent module is deployed | `string` | n/a | yes |
| <a name="input_name_prefix"></a> [name\_prefix](#input\_name\_prefix) | Organization unique prefix to use for resource names. Must match the name\_prefix used when deploying the parent module. e.g. 'prod-usw2'. | `string` | n/a | yes |
| <a name="input_region"></a> [region](#input\_region) | AWS region where the parent module is deployed | `string` | n/a | yes |
| <a name="input_enabled"></a> [enabled](#input\_enabled) | Set to false to prevent the module from creating any resources. | `bool` | `true` | no |
| <a name="input_iam_role_name"></a> [iam\_role\_name](#input\_iam\_role\_name) | Name of an existing IAM role to attach the policies to, typically the role\_name output of terraform-aws-cicdrole. Leave empty to only create the policies. | `string` | `""` | no |
| <a name="input_idc_enabled"></a> [idc\_enabled](#input\_idc\_enabled) | Mirror of the parent's idc\_config.enabled: grants the IAM Identity Center application permissions. | `bool` | `false` | no |
| <a name="input_name"></a> [name](#input\_name) | Mirror of the parent's name: namespace, workgroup, role and function names are <name\_prefix>-<name>, or <name\_prefix> when null. | `string` | `null` | no |
| <a name="input_networktags_name"></a> [networktags\_name](#input\_networktags\_name) | Mirror of the parent's networktags\_name: tag key of the looked-up database security groups. | `string` | `"NetworkTags"` | no |
| <a name="input_partition"></a> [partition](#input\_partition) | AWS partition | `string` | `"aws"` | no |
| <a name="input_s3tables_enabled"></a> [s3tables\_enabled](#input\_s3tables\_enabled) | Mirror of the parent's s3tables\_config.enabled: grants the Glue resource link and S3 Tables security group egress permissions (no Lake Formation permissions). | `bool` | `false` | no |
| <a name="input_security_group_networktag"></a> [security\_group\_networktag](#input\_security\_group\_networktag) | Mirror of the parent's network\_config.security\_group\_networktag: only security groups with this tag value get the S3 Tables egress rule. | `string` | `"database"` | no |
| <a name="input_stable_dns_zone_id"></a> [stable\_dns\_zone\_id](#input\_stable\_dns\_zone\_id) | Mirror of the parent's stable\_dns\_config.zone\_id when stable DNS is enabled; empty grants no Route 53 access. | `string` | `""` | no |
| <a name="input_tags"></a> [tags](#input\_tags) | Tags/labels to apply to all resources. | `map(string)` | `{}` | no |
| <a name="input_workload_role_additional_role_arns"></a> [workload\_role\_additional\_role\_arns](#input\_workload\_role\_additional\_role\_arns) | Mirror of the parent's workload\_role\_config.additional\_role\_arns: extra roles the pipeline may pass to the namespace. | `list(string)` | `[]` | no |
| <a name="input_workload_role_permissions_boundary"></a> [workload\_role\_permissions\_boundary](#input\_workload\_role\_permissions\_boundary) | Mirror of the parent's workload\_role\_config.permissions\_boundary: the only boundary the pipeline may set on the workload role. | `string` | `null` | no |
| <a name="input_workload_role_policy_arns"></a> [workload\_role\_policy\_arns](#input\_workload\_role\_policy\_arns) | Mirror of the parent's workload\_role\_config.policy\_arns: the only managed policies the pipeline may attach to the workload role. | `list(string)` | `[]` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_policy_arns"></a> [policy\_arns](#output\_policy\_arns) | Map of deployer IAM policy ARNs keyed by policy purpose |
| <a name="output_policy_names"></a> [policy\_names](#output\_policy\_names) | Map of deployer IAM policy names keyed by policy purpose |
<!-- END_TF_DOCS -->
