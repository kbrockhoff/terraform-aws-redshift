# Sandbox deployer roles for the Security Validation run (T056): roles carrying the
# modules/deployer policies for the fixed test names, which the apply tests assume through
# deployer_role_arn. Apply with the caller's admin credentials, then run the apply tests
# (make test is plan-only) from the repository root:
#
#   terraform -chdir=test/fixtures/deployer-role init
#   terraform -chdir=test/fixtures/deployer-role apply -var name_suffix=<name_suffix> \
#     -var trusted_principal_arn=<arn of the identity running the tests>
#   export TEST_NAME_SUFFIX=<name_suffix>
#   export TEST_DEPLOYER_ROLE_ARN=$(terraform -chdir=test/fixtures/deployer-role output -raw role_arn)
#   export TEST_COMPLETE_DEPLOYER_ROLE_ARN=$(terraform -chdir=test/fixtures/deployer-role output -raw complete_role_arn)
#   export TEST_DNS_ZONE_ID=$(terraform -chdir=test/fixtures/deployer-role output -raw dns_zone_id)
#   make test-defaults
#   make test-complete
#   make test-apply RUN=TestRestoreFromSnapshot
#
# Each deployment gets three managed policies (main, operations, workload) and a role holds 10
# managed policies by default, so the six deployments are split over two roles of three each:
# role_arn for the defaults and restore tests, complete_role_arn for the complete test
# (including its rename and the restore at its end).
#
# The roles are not Lake Formation administrators: the complete example makes its Lake Formation
# grants with the caller's credentials, outside the module (separation of duties). Only the
# complete role uses S3 Tables, and it creates the resource links through the account default
# CREATE_DATABASE grant to IAMAllowedPrincipals. Destroy this fixture after the run.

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
  # complete after its rename, the restore at the end of the complete test, and the restore
  # test's source and destination. The rename is mirrored through name_prefix because the
  # namespace name is the same and policy names derive from name_prefix. role picks the IAM
  # role: at most three deployments per role keeps each under 10 managed policies.
  deployments = {
    def                               = { role = "default", s3tables = false, dns = false }
    rsrc                              = { role = "default", s3tables = false, dns = false }
    rdst                              = { role = "default", s3tables = false, dns = false }
    comp                              = { role = "complete", s3tables = true, dns = true }
    "comp-${var.name_suffix}-renamed" = { role = "complete", s3tables = true, dns = true }
    rst                               = { role = "complete", s3tables = false, dns = false }
  }

  roles = {
    default  = "redshift-test-deployer-${var.name_suffix}"
    complete = "redshift-test-deployer-comp-${var.name_suffix}"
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
  for_each = local.roles

  name                 = each.value
  description          = "Sandbox role carrying the terraform-aws-redshift deployer policies for a test run (${each.key})"
  assume_role_policy   = data.aws_iam_policy_document.trust.json
  max_session_duration = 3600
}

module "deployer" {
  source   = "../../../modules/deployer"
  for_each = local.deployments

  name_prefix        = startswith(each.key, "comp-") ? each.key : "${each.key}-${var.name_suffix}"
  iam_role_name      = aws_iam_role.deployer[each.value.role].name
  partition          = data.aws_partition.current.partition
  region             = data.aws_region.current.region
  account_id         = local.account_id
  s3tables_enabled   = each.value.s3tables
  stable_dns_zone_id = each.value.dns ? aws_route53_zone.stable.zone_id : ""
}

output "role_arn" {
  description = "Deployer role for the defaults and restore tests (TEST_DEPLOYER_ROLE_ARN)"
  value       = aws_iam_role.deployer["default"].arn
}

output "complete_role_arn" {
  description = "Deployer role for the complete test (TEST_COMPLETE_DEPLOYER_ROLE_ARN)"
  value       = aws_iam_role.deployer["complete"].arn
}

output "dns_zone_id" {
  value = aws_route53_zone.stable.zone_id
}

output "policy_names" {
  value = { for k, m in module.deployer : k => m.policy_names }
}

# The single role of earlier runs becomes the default role
moved {
  from = aws_iam_role.deployer
  to   = aws_iam_role.deployer["default"]
}
