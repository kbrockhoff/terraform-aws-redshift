# Plan-only fixture for validation tests: passes selected root inputs straight through.
terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.28"
    }
  }
}

provider "aws" {
  dynamic "assume_role" {
    for_each = var.deployer_role_arn == null ? [] : [var.deployer_role_arn]
    content {
      role_arn = assume_role.value
    }
  }
}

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

# Role carrying the modules/deployer policies; null uses the caller's credentials
variable "deployer_role_arn" {
  type    = string
  default = null
}

variable "name_prefix" {
  type = string
}

variable "name" {
  type    = string
  default = null
}

variable "enabled" {
  type    = bool
  default = true
}

variable "environment_type" {
  type    = string
  default = "Development"
}

variable "serverless_config" {
  type    = any
  default = {}
}

variable "network_config" {
  type    = any
  default = {}
}

variable "backup_config" {
  type    = any
  default = {}
}

variable "stable_dns_config" {
  type    = any
  default = {}
}

variable "idc_config" {
  type    = any
  default = {}
}

variable "database_config" {
  type    = any
  default = {}
}

variable "s3tables_config" {
  type    = any
  default = {}
}

variable "catalog_config" {
  type    = any
  default = {}
}

variable "endpoint_access" {
  type    = any
  default = {}
}

variable "sql_execution_config" {
  type    = any
  default = {}
}

# Ephemeral, as a caller must declare it: a non-ephemeral variable is written into saved plans
variable "admin_password" {
  type      = string
  default   = null
  ephemeral = true
}

variable "admin_password_version" {
  type    = number
  default = null
}

module "main" {
  source = "../../.."

  providers = {
    aws         = aws
    aws.pricing = aws.pricing
  }

  enabled                = var.enabled
  name_prefix            = var.name_prefix
  name                   = var.name
  environment_type       = var.environment_type
  serverless_config      = var.serverless_config
  network_config         = var.network_config
  backup_config          = var.backup_config
  stable_dns_config      = var.stable_dns_config
  idc_config             = var.idc_config
  database_config        = var.database_config
  sql_execution_config   = var.sql_execution_config
  s3tables_config        = var.s3tables_config
  catalog_config         = var.catalog_config
  endpoint_access        = var.endpoint_access
  admin_password         = var.admin_password
  admin_password_version = var.admin_password_version
}

output "connection_info" {
  value = module.main.connection_info
}

output "alarm_topic_arn" {
  value = module.main.alarm_sns_topic_arn
}

output "log_group_names" {
  value = module.main.log_group_names
}

output "kms_key_arn" {
  value = module.main.kms_key_arn
}

output "workload_role_arn" {
  value = module.main.workload_role_arn
}
