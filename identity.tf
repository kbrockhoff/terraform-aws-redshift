# ----
# IAM Identity Center single sign-on (FR-017). Off by default.
# The application is created here; the SQL executor connects the workgroup with
# CREATE IDENTITY PROVIDER ... TYPE AWSIDC and maps Identity Center groups to database roles.
# ----

locals {
  idc_role_name     = substr("${local.namespace_name}-idc", 0, 64)
  idc_provider_name = substr(replace("${local.namespace_name}_idc", "-", "_"), 0, 127)
}

data "aws_iam_policy_document" "idc_trust" {
  count = local.idc_enabled ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:SetContext"]
    principals {
      type = "Service"
      identifiers = [
        "redshift.${local.dns_suffix}",
        "redshift-serverless.${local.dns_suffix}",
      ]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

data "aws_iam_policy_document" "idc" {
  count = local.idc_enabled ? 1 : 0

  # The Identity Center instance and its identity store may be owned by another account (the
  # organization's management account), so the account segment is a wildcard
  statement {
    sid = "IdentityCenterRead"
    actions = [
      "identitystore:DescribeGroup",
      "identitystore:DescribeUser",
      "identitystore:GetGroupId",
      "identitystore:GetUserId",
      "identitystore:ListGroupMembershipsForMember",
    ]
    resources = [
      "arn:${local.partition}:identitystore::*:identitystore/*",
      "arn:${local.partition}:identitystore:::group/*",
      "arn:${local.partition}:identitystore:::membership/*",
      "arn:${local.partition}:identitystore:::user/*",
    ]
  }

  statement {
    sid     = "IdentityCenterApplicationRead"
    actions = ["sso:DescribeApplication", "sso:DescribeInstance"]
    resources = [
      "arn:${local.partition}:sso:::instance/*",
      "arn:${local.partition}:sso::*:application/*/*",
    ]
  }

  # No resource-level permissions for these list and describe actions
  statement {
    sid = "RedshiftList"
    actions = [
      "redshift:DescribeQev2IdcApplications",
      "redshift-serverless:ListNamespaces",
      "redshift-serverless:ListWorkgroups",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "RedshiftWorkgroupRead"
    actions   = ["redshift-serverless:GetWorkgroup"]
    resources = ["arn:${local.partition}:redshift-serverless:${local.region}:${local.account_id}:workgroup/*"]
  }
}

resource "aws_iam_role" "idc" {
  count = local.idc_enabled ? 1 : 0

  name               = local.idc_role_name
  description        = "Identity Center application role for Redshift Serverless namespace ${local.namespace_name}"
  assume_role_policy = data.aws_iam_policy_document.idc_trust[0].json

  tags = merge(local.common_tags, {
    Name = local.idc_role_name
  })
}

resource "aws_iam_role_policy" "idc" {
  count = local.idc_enabled ? 1 : 0

  name   = "identity-center"
  role   = aws_iam_role.idc[0].id
  policy = data.aws_iam_policy_document.idc[0].json
}

resource "aws_redshift_idc_application" "this" {
  count = local.idc_enabled ? 1 : 0

  idc_instance_arn              = var.idc_config.instance_arn
  redshift_idc_application_name = local.namespace_name
  idc_display_name              = coalesce(var.idc_config.display_name, local.namespace_name)
  identity_namespace            = var.idc_config.identity_namespace
  iam_role_arn                  = aws_iam_role.idc[0].arn

  tags = merge(local.common_tags, {
    Name = local.namespace_name
  })

  depends_on = [aws_iam_role_policy.idc]
}
