# ----
# Least privilege permissions to provision and deprovision the parent module's resources.
# Terraform state backend access is granted by terraform-aws-cicdrole, not here.
# ----

data "aws_iam_policy_document" "main" {
  count = var.enabled ? 1 : 0

  # Caller identity lookups used by the parent module's data sources
  statement {
    sid       = "CallerIdentity"
    effect    = "Allow"
    actions   = ["sts:GetCallerIdentity"]
    resources = ["*"]
  }

  # Pricing API access (required for cost estimation)
  statement {
    sid    = "PricingRead"
    effect = "Allow"
    actions = [
      "freetier:GetAccountPlanState",
      "pricing:GetAttributeValues",
      "pricing:GetProducts",
    ]
    resources = ["*"]
  }

  # Subnet and security group lookups, plus the reads Redshift performs as the caller when it
  # places the workgroup and managed VPC endpoints (no resource-level support)
  statement {
    sid    = "Ec2Describe"
    effect = "Allow"
    actions = [
      "ec2:DescribeAccountAttributes",
      "ec2:DescribeAddresses",
      "ec2:DescribeAvailabilityZones",
      "ec2:DescribeInternetGateways",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeSecurityGroupRules",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeSubnets",
      "ec2:DescribeVpcEndpoints",
      "ec2:DescribeVpcs",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "Ec2VpcAttributes"
    effect    = "Allow"
    actions   = ["ec2:DescribeVpcAttribute"]
    resources = ["${format(local.arn_prefix_regional, "ec2")}:vpc/*"]
  }

  # Redshift-managed VPC endpoints (endpoint_access) are created as the caller
  statement {
    sid    = "Ec2ManagedVpcEndpoints"
    effect = "Allow"
    actions = [
      "ec2:CreateVpcEndpoint",
      "ec2:DeleteVpcEndpoints",
      "ec2:ModifyVpcEndpoint",
    ]
    resources = [
      "${format(local.arn_prefix_regional, "ec2")}:security-group/*",
      "${format(local.arn_prefix_regional, "ec2")}:subnet/*",
      "${format(local.arn_prefix_regional, "ec2")}:vpc-endpoint/*",
      "${format(local.arn_prefix_regional, "ec2")}:vpc/*",
    ]
  }

  # Namespace, workgroup and snapshot ARNs end in AWS-generated IDs
  statement {
    sid    = "RedshiftServerlessManagement"
    effect = "Allow"
    actions = [
      "redshift-serverless:CreateCustomDomainAssociation",
      "redshift-serverless:CreateEndpointAccess",
      "redshift-serverless:CreateNamespace",
      "redshift-serverless:CreateSnapshot",
      "redshift-serverless:CreateWorkgroup",
      "redshift-serverless:DeleteCustomDomainAssociation",
      "redshift-serverless:DeleteEndpointAccess",
      "redshift-serverless:DeleteNamespace",
      "redshift-serverless:DeleteSnapshot",
      "redshift-serverless:DeleteWorkgroup",
      "redshift-serverless:GetCustomDomainAssociation",
      "redshift-serverless:GetEndpointAccess",
      "redshift-serverless:GetNamespace",
      "redshift-serverless:GetSnapshot",
      "redshift-serverless:GetWorkgroup",
      "redshift-serverless:ListTagsForResource",
      "redshift-serverless:TagResource",
      "redshift-serverless:UntagResource",
      "redshift-serverless:UpdateCustomDomainAssociation",
      "redshift-serverless:UpdateEndpointAccess",
      "redshift-serverless:UpdateNamespace",
      "redshift-serverless:UpdateSnapshot",
      "redshift-serverless:UpdateWorkgroup",
    ]
    resources = [
      "${format(local.arn_prefix_regional, "redshift-serverless")}:managedvpcendpoint/*",
      "${format(local.arn_prefix_regional, "redshift-serverless")}:namespace/*",
      "${format(local.arn_prefix_regional, "redshift-serverless")}:snapshot/*",
      "${format(local.arn_prefix_regional, "redshift-serverless")}:workgroup/*",
    ]
  }

  # Usage limits and authentication profiles have no resource-level permissions
  statement {
    sid    = "RedshiftGlobal"
    effect = "Allow"
    actions = concat([
      "redshift-serverless:CreateUsageLimit",
      "redshift-serverless:DeleteUsageLimit",
      "redshift-serverless:GetUsageLimit",
      "redshift-serverless:UpdateUsageLimit",
      "redshift:CreateAuthenticationProfile",
      "redshift:DeleteAuthenticationProfile",
      "redshift:DescribeAuthenticationProfiles",
      "redshift:DescribeDataShares",
      "redshift:ModifyAuthenticationProfile",
    ], var.idc_enabled ? ["redshift:CreateRedshiftIdcApplication", "redshift:DescribeRedshiftIdcApplications"] : [])
    resources = ["*"]
  }

  # Producer side: datashares on this account's namespace (names come from the declaration)
  statement {
    sid    = "RedshiftDataShareProducer"
    effect = "Allow"
    actions = [
      "redshift:AuthorizeDataShare",
      "redshift:DeauthorizeDataShare",
    ]
    resources = ["${format(local.arn_prefix_regional, "redshift")}:datashare:*/*"]
  }

  # Consumer side: the producer datashare lives in another account, so the account is a wildcard
  statement {
    sid    = "RedshiftDataShareConsumer"
    effect = "Allow"
    actions = [
      "redshift:AssociateDataShareConsumer",
      "redshift:DisassociateDataShareConsumer",
    ]
    resources = ["arn:${var.partition}:redshift:${var.region}:*:datashare:*/*"]
  }

  statement {
    sid       = "RedshiftServiceLinkedRole"
    effect    = "Allow"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["${local.iam_prefix}:role/aws-service-role/redshift.amazonaws.com/AWSServiceRoleForRedshift"]

    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values   = ["redshift.amazonaws.com"]
    }
  }

  dynamic "statement" {
    for_each = var.idc_enabled ? [1] : []
    content {
      sid    = "RedshiftIdcApplication"
      effect = "Allow"
      actions = [
        "redshift:CreateTags",
        "redshift:DeleteRedshiftIdcApplication",
        "redshift:DeleteTags",
        "redshift:DescribeTags",
        "redshift:ModifyRedshiftIdcApplication",
      ]
      resources = ["${format(local.arn_prefix_regional, "redshift")}:redshiftidcapplication:*"]
    }
  }

  # Redshift registers a managed application in the Identity Center instance as the caller.
  # The instance may be owned by the organization's management account.
  dynamic "statement" {
    for_each = var.idc_enabled ? [1] : []
    content {
      sid    = "IdentityCenterApplication"
      effect = "Allow"
      actions = [
        "sso:CreateApplication",
        "sso:DeleteApplication",
        "sso:DeleteApplicationAccessScope",
        "sso:DeleteApplicationGrant",
        "sso:DescribeApplication",
        "sso:DescribeInstance",
        "sso:GetApplicationGrant",
        "sso:ListApplicationAccessScopes",
        "sso:PutApplicationAccessScope",
        "sso:PutApplicationAssignmentConfiguration",
        "sso:PutApplicationAuthenticationMethod",
        "sso:PutApplicationGrant",
        "sso:UpdateApplication",
      ]
      resources = [
        "arn:${var.partition}:sso:::instance/*",
        "arn:${var.partition}:sso::*:application/*/*",
      ]
    }
  }

  # Resource-link databases are named <namespace>_<s3 tables namespace>
  dynamic "statement" {
    for_each = var.s3tables_enabled ? [1] : []
    content {
      sid    = "GlueResourceLinks"
      effect = "Allow"
      actions = [
        "glue:CreateDatabase",
        "glue:DeleteDatabase",
        "glue:GetDatabase",
        "glue:GetTags",
        "glue:TagResource",
        "glue:UntagResource",
        "glue:UpdateDatabase",
      ]
      # DeleteDatabase also authorizes against the database's tables and functions
      resources = [
        "${format(local.arn_prefix_regional, "glue")}:catalog",
        "${format(local.arn_prefix_regional, "glue")}:database/${local.glue_name}_*",
        "${format(local.arn_prefix_regional, "glue")}:table/${local.glue_name}_*/*",
        "${format(local.arn_prefix_regional, "glue")}:userDefinedFunction/${local.glue_name}_*/*",
      ]
    }
  }

  # Lake Formation grants on the link and the S3 Tables target; the table bucket may belong to
  # another account. The caller must also be a Lake Formation administrator or hold grantable
  # permissions on the target.
  dynamic "statement" {
    for_each = var.s3tables_enabled ? [1] : []
    content {
      sid    = "LakeFormationGrants"
      effect = "Allow"
      # GetDataAccess: Glue reads the federated S3 Tables metadata with Lake Formation vended
      # credentials, which Lake Formation checks before it grants on the target
      actions = [
        "lakeformation:GetDataAccess",
        "lakeformation:GrantPermissions",
        "lakeformation:ListPermissions",
        "lakeformation:RevokePermissions",
      ]
      resources = ["*"]
    }
  }

  # Reads of the S3 Tables catalog that Lake Formation grants resolve
  dynamic "statement" {
    for_each = var.s3tables_enabled ? [1] : []
    content {
      sid    = "GlueS3TablesCatalogRead"
      effect = "Allow"
      actions = [
        "glue:GetCatalog",
        "glue:GetDatabase",
        "glue:GetTable",
        "glue:GetTables",
      ]
      resources = [
        "arn:${var.partition}:glue:${var.region}:*:catalog",
        "arn:${var.partition}:glue:${var.region}:*:catalog/s3tablescatalog",
        "arn:${var.partition}:glue:${var.region}:*:catalog/s3tablescatalog/*",
        "arn:${var.partition}:glue:${var.region}:*:database/s3tablescatalog/*",
        "arn:${var.partition}:glue:${var.region}:*:table/s3tablescatalog/*",
      ]
    }
  }
}

data "aws_iam_policy_document" "operations" {
  count = var.enabled ? 1 : 0

  # Exact role names: a name_prefix wildcard would also match the cicdrole deployer role
  statement {
    sid    = "IamRoleManagement"
    effect = "Allow"
    actions = [
      "iam:CreateRole",
      "iam:DeleteRole",
      "iam:DeleteRolePolicy",
      "iam:GetRole",
      "iam:GetRolePolicy",
      "iam:ListAttachedRolePolicies",
      "iam:ListInstanceProfilesForRole",
      "iam:ListRolePolicies",
      "iam:ListRoleTags",
      "iam:PutRolePolicy",
      "iam:TagRole",
      "iam:UntagRole",
      "iam:UpdateAssumeRolePolicy",
      "iam:UpdateRole",
      "iam:UpdateRoleDescription",
    ]
    resources = local.module_role_arns
  }

  statement {
    sid       = "PassRoleToLambda"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = [local.sql_executor_role_arn, local.warehouse_ops_role_arn]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["lambda.amazonaws.com"]
    }
  }

  # The two module functions; InvokeFunction runs them on create, update and destroy
  statement {
    sid    = "LambdaManagement"
    effect = "Allow"
    actions = [
      "lambda:CreateFunction",
      "lambda:DeleteFunction",
      "lambda:GetFunction",
      "lambda:GetFunctionCodeSigningConfig",
      "lambda:GetFunctionConfiguration",
      "lambda:InvokeFunction",
      "lambda:ListTags",
      "lambda:ListVersionsByFunction",
      "lambda:TagResource",
      "lambda:UntagResource",
      "lambda:UpdateFunctionCode",
      "lambda:UpdateFunctionConfiguration",
    ]
    # aws_lambda_invocation invokes the qualified ARN (function:<name>:$LATEST)
    resources = concat(local.function_arns, [for arn in local.function_arns : "${arn}:*"])
  }

  # Redshift creates the managed admin secret as the caller
  statement {
    sid    = "SecretsManagerAdminSecret"
    effect = "Allow"
    actions = [
      "secretsmanager:CreateSecret",
      "secretsmanager:DeleteSecret",
      "secretsmanager:DescribeSecret",
      "secretsmanager:RotateSecret",
      "secretsmanager:TagResource",
      "secretsmanager:UpdateSecret",
    ]
    resources = ["${format(local.arn_prefix_regional, "secretsmanager")}:secret:redshift!*"]
  }

  statement {
    sid       = "SecretsManagerRandomPassword"
    effect    = "Allow"
    actions   = ["secretsmanager:GetRandomPassword"]
    resources = ["*"]
  }

  statement {
    sid       = "LogsDescribe"
    effect    = "Allow"
    actions   = ["logs:DescribeLogGroups"]
    resources = ["*"]
  }

  statement {
    sid    = "LogGroupManagement"
    effect = "Allow"
    actions = [
      "logs:AssociateKmsKey",
      "logs:CreateLogGroup",
      "logs:DeleteLogGroup",
      "logs:DeleteRetentionPolicy",
      "logs:DisassociateKmsKey",
      "logs:ListTagsForResource",
      "logs:PutRetentionPolicy",
      "logs:TagResource",
      "logs:UntagResource",
    ]
    resources = [
      "${format(local.arn_prefix_regional, "logs")}:log-group:/aws/lambda/${local.namespace_name}-*",
      "${format(local.arn_prefix_regional, "logs")}:log-group:/aws/redshift/${local.namespace_name}/*",
    ]
  }

  # KMS actions which do not support resource-level permissions
  statement {
    sid    = "KmsGlobal"
    effect = "Allow"
    actions = [
      "kms:CreateKey",
      "kms:ListAliases",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "KmsKeyManagement"
    effect = "Allow"
    actions = [
      "kms:CreateGrant",
      "kms:DescribeKey",
      "kms:EnableKeyRotation",
      "kms:GetKeyPolicy",
      "kms:GetKeyRotationStatus",
      "kms:ListResourceTags",
      "kms:PutKeyPolicy",
      "kms:ScheduleKeyDeletion",
      "kms:TagResource",
      "kms:UntagResource",
      "kms:UpdateKeyDescription",
    ]
    resources = ["${format(local.arn_prefix_regional, "kms")}:key/*"]
  }

  # Lambda encrypts the function environment and Secrets Manager encrypts the managed admin
  # secret with the module key as the caller while the resources are created; Redshift
  # Serverless retires its grants as the caller when the namespace is deleted
  statement {
    sid    = "KmsUseViaServices"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:Encrypt",
      "kms:GenerateDataKey",
      "kms:RetireGrant",
    ]
    resources = ["${format(local.arn_prefix_regional, "kms")}:key/*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values = [
        "lambda.${var.region}.amazonaws.com",
        "redshift-serverless.${var.region}.amazonaws.com",
        "secretsmanager.${var.region}.amazonaws.com",
      ]
    }
  }

  # Alias management requires permission on both the alias and the target key
  statement {
    sid    = "KmsAliasManagement"
    effect = "Allow"
    actions = [
      "kms:CreateAlias",
      "kms:DeleteAlias",
      "kms:UpdateAlias",
    ]
    resources = [
      "${format(local.arn_prefix_regional, "kms")}:alias/${var.name_prefix}-cmk",
      "${format(local.arn_prefix_regional, "kms")}:key/*",
    ]
  }

  statement {
    sid    = "AlarmManagement"
    effect = "Allow"
    actions = [
      "cloudwatch:DeleteAlarms",
      "cloudwatch:DescribeAlarms",
      "cloudwatch:ListTagsForResource",
      "cloudwatch:PutMetricAlarm",
      "cloudwatch:TagResource",
      "cloudwatch:UntagResource",
    ]
    resources = ["${format(local.arn_prefix_regional, "cloudwatch")}:alarm:${local.namespace_name}-*"]
  }

  statement {
    sid    = "EventRuleManagement"
    effect = "Allow"
    actions = [
      "events:DeleteRule",
      "events:DescribeRule",
      "events:ListTagsForResource",
      "events:ListTargetsByRule",
      "events:PutRule",
      "events:PutTargets",
      "events:RemoveTargets",
      "events:TagResource",
      "events:UntagResource",
    ]
    resources = ["${format(local.arn_prefix_regional, "events")}:rule/${local.namespace_name}-redshift-events"]
  }

  statement {
    sid    = "TopicManagement"
    effect = "Allow"
    actions = [
      "sns:CreateTopic",
      "sns:DeleteTopic",
      "sns:GetTopicAttributes",
      "sns:ListTagsForResource",
      "sns:SetTopicAttributes",
      "sns:TagResource",
      "sns:UntagResource",
    ]
    resources = ["${format(local.arn_prefix_regional, "sns")}:${var.name_prefix}-alarms"]
  }
}

# Statements that grow with the mirrored caller lists (policy ARNs, additional roles) or are
# optional (boundary, Route 53, S3 Tables egress), kept apart so main and operations stay under
# the managed policy size limit at the longest names whatever the caller passes
data "aws_iam_policy_document" "workload" {
  count = var.enabled ? 1 : 0

  # Namespace default role, extra roles and the IdC application role
  statement {
    sid       = "PassRoleToRedshift"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = local.warehouse_role_arns

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["redshift-serverless.amazonaws.com", "redshift.amazonaws.com"]
    }
  }

  dynamic "statement" {
    for_each = length(var.workload_role_policy_arns) > 0 ? [1] : []
    content {
      sid       = "IamWorkloadPolicyAttachment"
      effect    = "Allow"
      actions   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
      resources = [local.workload_role_arn]

      condition {
        test     = "ArnEquals"
        variable = "iam:PolicyARN"
        values   = var.workload_role_policy_arns
      }
    }
  }

  dynamic "statement" {
    for_each = var.workload_role_permissions_boundary == null ? [] : [1]
    content {
      sid       = "IamWorkloadBoundary"
      effect    = "Allow"
      actions   = ["iam:DeleteRolePermissionsBoundary", "iam:PutRolePermissionsBoundary"]
      resources = [local.workload_role_arn]

      condition {
        test     = "ArnEquals"
        variable = "iam:PermissionsBoundary"
        values   = [var.workload_role_permissions_boundary]
      }
    }
  }

  dynamic "statement" {
    for_each = var.stable_dns_zone_id != "" ? [1] : []
    content {
      sid    = "Route53StableName"
      effect = "Allow"
      actions = [
        "route53:ChangeResourceRecordSets",
        "route53:GetHostedZone",
        "route53:ListResourceRecordSets",
      ]
      resources = ["arn:${var.partition}:route53:::hostedzone/${var.stable_dns_zone_id}"]
    }
  }

  dynamic "statement" {
    for_each = var.stable_dns_zone_id != "" ? [1] : []
    content {
      sid       = "Route53ChangeStatus"
      effect    = "Allow"
      actions   = ["acm:DescribeCertificate", "route53:GetChange"]
      resources = ["arn:${var.partition}:route53:::change/*", "arn:${var.partition}:acm:${var.region}:${var.account_id}:certificate/*"]
    }
  }

  # HTTPS egress rule the parent adds to its looked-up database security groups for S3 Tables
  dynamic "statement" {
    for_each = var.s3tables_enabled ? [1] : []
    content {
      sid    = "Ec2EgressOnDatabaseGroups"
      effect = "Allow"
      actions = [
        "ec2:AuthorizeSecurityGroupEgress",
        "ec2:RevokeSecurityGroupEgress",
        "ec2:UpdateSecurityGroupRuleDescriptionsEgress",
      ]
      resources = ["${format(local.arn_prefix_regional, "ec2")}:security-group/*"]

      condition {
        test     = "StringEquals"
        variable = "aws:ResourceTag/${var.networktags_name}"
        values   = [var.security_group_networktag]
      }
    }
  }

  dynamic "statement" {
    for_each = var.s3tables_enabled ? [1] : []
    content {
      sid    = "Ec2EgressRules"
      effect = "Allow"
      actions = [
        "ec2:AuthorizeSecurityGroupEgress",
        "ec2:CreateTags",
        "ec2:DeleteTags",
        "ec2:RevokeSecurityGroupEgress",
        "ec2:UpdateSecurityGroupRuleDescriptionsEgress",
      ]
      resources = ["${format(local.arn_prefix_regional, "ec2")}:security-group-rule/*"]
    }
  }
}

resource "aws_iam_policy" "this" {
  for_each = local.policy_documents

  name        = "${local.policy_name_prefix}-${each.key}"
  description = "Least privilege permissions for CI/CD to deploy the ${local.module_short_name} module (${each.key})"
  policy      = each.value

  tags = merge(var.tags, {
    Name = "${local.policy_name_prefix}-${each.key}"
  })
}

# Optional attachment, e.g. to the role created by terraform-aws-cicdrole
resource "aws_iam_role_policy_attachment" "this" {
  for_each = local.attach_to_role ? aws_iam_policy.this : {}

  role       = var.iam_role_name
  policy_arn = each.value.arn
}
