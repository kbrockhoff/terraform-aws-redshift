# Sandbox deployer role for the Security Validation run (T056): a role carrying the
# modules/deployer policies for the fixed test names, which the example tests assume through
# deployer_role_arn. Apply with the caller's admin credentials, then run the tests with:
#
#   TEST_NAME_SUFFIX=<name_suffix> \
#   TEST_DEPLOYER_ROLE_ARN=$(terraform output -raw role_arn) \
#   TEST_DNS_ZONE_ID=$(terraform output -raw dns_zone_id) make test
#
# The role must also be a Lake Formation administrator for the S3 Tables grants (account-wide
# setting, managed outside Terraform so the existing admin list is never overwritten).
# Destroy this fixture after the run.

terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.28"
    }
  }
}

provider "aws" {}

variable "name_suffix" {
  description = "Same value as TEST_NAME_SUFFIX: 10 lowercase letters or digits"
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]{10}$", var.name_suffix))
    error_message = "The name_suffix must be 10 lowercase letters or digits."
  }
}

variable "trusted_principal_arn" {
  description = "ARN of the role allowed to assume the deployer role (the identity running the tests). IAM Identity Center role ARNs keep their aws-reserved path."
  type        = string
}

variable "networktags_name" {
  description = "Tag key that marks the private subnets (same as the examples)"
  type        = string
  default     = "NetworkTags"
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

data "aws_subnets" "private" {
  filter {
    name   = "tag:${var.networktags_name}"
    values = ["private"]
  }
}

data "aws_subnet" "first" {
  id = sort(data.aws_subnets.private.ids)[0]
}

locals {
  account_id = data.aws_caller_identity.current.account_id

  # One deployer policy set per namespace the deployer-role tests create: defaults, complete,
  # complete after its rename, and the restore. The rename is mirrored through name_prefix
  # because the namespace name is the same and policy names derive from name_prefix.
  deployments = {
    def                               = { s3tables = false, dns = false }
    comp                              = { s3tables = true, dns = true }
    "comp-${var.name_suffix}-renamed" = { s3tables = true, dns = true }
    rst                               = { s3tables = false, dns = false }
  }
}

# Private zone for the complete example's stable name, created here so the deployer's Route 53
# access can be scoped to its ID
resource "aws_route53_zone" "stable" {
  name          = "deployer-${var.name_suffix}.redshift.internal"
  comment       = "Stable warehouse name for the deployer-role test run"
  force_destroy = true

  vpc {
    vpc_id = data.aws_subnet.first.vpc_id
  }
}

data "aws_iam_policy_document" "trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${local.account_id}:root"]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:PrincipalArn"
      values   = [var.trusted_principal_arn]
    }
  }
}

resource "aws_iam_role" "deployer" {
  name                 = "redshift-test-deployer-${var.name_suffix}"
  description          = "Sandbox role carrying the terraform-aws-redshift deployer policies for a test run"
  assume_role_policy   = data.aws_iam_policy_document.trust.json
  max_session_duration = 3600
}

module "deployer" {
  source   = "../../../modules/deployer"
  for_each = local.deployments

  name_prefix        = startswith(each.key, "comp-") ? each.key : "${each.key}-${var.name_suffix}"
  iam_role_name      = aws_iam_role.deployer.name
  partition          = data.aws_partition.current.partition
  region             = data.aws_region.current.region
  account_id         = local.account_id
  s3tables_enabled   = each.value.s3tables
  stable_dns_zone_id = each.value.dns ? aws_route53_zone.stable.zone_id : ""
}

output "role_arn" {
  value = aws_iam_role.deployer.arn
}

output "dns_zone_id" {
  value = aws_route53_zone.stable.zone_id
}

output "policy_names" {
  value = { for k, m in module.deployer : k => m.policy_names }
}
