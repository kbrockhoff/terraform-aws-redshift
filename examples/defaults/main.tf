# Main AWS provider - uses the current region. Assumes deployer_role_arn when set, as a CI/CD
# pipeline would.
provider "aws" {
  dynamic "assume_role" {
    for_each = var.deployer_role_arn == null ? [] : [var.deployer_role_arn]
    content {
      role_arn = assume_role.value
    }
  }
}

# Pricing provider - always uses us-east-1 where the AWS Pricing API is available
provider "aws" {
  alias  = "pricing"
  region = "us-east-1"

  dynamic "assume_role" {
    for_each = var.deployer_role_arn == null ? [] : [var.deployer_role_arn]
    content {
      role_arn = assume_role.value
    }
  }
}

module "main" {
  source = "../../"

  providers = {
    aws         = aws
    aws.pricing = aws.pricing
  }

  # Subnets and security groups are found through NetworkTags (private / database)
  name_prefix      = var.name_prefix
  environment_type = "Development"
  tags             = var.tags
}
