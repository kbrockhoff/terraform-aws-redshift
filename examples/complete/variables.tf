# ----
# Common
# ----

variable "enabled" {
  description = "Set to false to prevent the module from creating any resources"
  type        = bool
  default     = true
}

variable "name_prefix" {
  description = "Organization unique prefix to use for resource names. Recommend including environment and region. e.g. 'prod-usw2'"
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,22}[a-z0-9]$", var.name_prefix))
    error_message = "The name_prefix value must start with a lowercase letter, followed by 0 to 22 alphanumeric or hyphen characters, ending with alphanumeric, for a total length of 2 to 24 characters."
  }
}

variable "tags" {
  description = "Tags/labels to apply to all resources"
  type        = map(string)
  default     = {}
}

variable "data_tags" {
  description = "Tags/labels to apply to all resources with data-at-rest"
  type        = map(string)
  default     = {}
}

variable "environment_type" {
  description = "Environment type for resource configuration defaults. Select 'None' to use individual config values."
  type        = string
  default     = "Development"

  validation {
    condition = contains([
      "None", "Ephemeral", "Development", "Testing", "UAT", "Production", "MissionCritical"
    ], var.environment_type)
    error_message = "Environment type must be one of: None, Ephemeral, Development, Testing, UAT, Production, MissionCritical."
  }
}

variable "cost_estimation_config" {
  description = "Configuration object for monthly cost estimation"
  type = object({
    enabled = bool
  })
  default = {
    enabled = true
  }
}

variable "networktags_name" {
  description = "Name of the network tags key used for subnet classification"
  type        = string
  default     = "NetworkTags"

  validation {
    condition     = var.networktags_name != null && var.networktags_name != ""
    error_message = "Network tags name cannot be null or blank."
  }
}

# ----
# Encryption
# ----

variable "encryption_config" {
  description = "Configuration object for encryption settings and KMS key management"
  type = object({
    create_kms_key               = bool
    kms_key_id                   = string
    kms_key_deletion_window_days = number
  })
  default = {
    create_kms_key               = true
    kms_key_id                   = ""
    kms_key_deletion_window_days = 14
  }

  validation {
    condition = (
      (var.encryption_config.create_kms_key && var.encryption_config.kms_key_id == "") ||
      (!var.encryption_config.create_kms_key && var.encryption_config.kms_key_id != "")
    )
    error_message = "kms_key_id must be empty when create_kms_key is true, or provided when create_kms_key is false."
  }

  validation {
    condition     = var.encryption_config.kms_key_deletion_window_days >= 7 && var.encryption_config.kms_key_deletion_window_days <= 30
    error_message = "KMS key deletion window must be between 7 and 30 days when specified."
  }
}

# ----
# Monitoring
# ----

variable "monitoring_config" {
  description = "Configuration object for CloudWatch monitoring"
  type = object({
    enabled = bool
  })
  default = {
    enabled = false
  }
}

variable "alarms_config" {
  description = "Configuration object for CloudWatch alarms and SNS notifications"
  type = object({
    enabled          = bool
    create_sns_topic = bool
    sns_topic_arn    = string
  })
  default = {
    enabled          = false
    create_sns_topic = true
    sns_topic_arn    = ""
  }

  validation {
    condition = (
      (var.alarms_config.create_sns_topic && var.alarms_config.sns_topic_arn == "") ||
      (!var.alarms_config.create_sns_topic && var.alarms_config.sns_topic_arn != "")
    )
    error_message = "sns_topic_arn must be empty when create_sns_topic is true, or provided when create_sns_topic is false."
  }
}

variable "name" {
  description = "Optional name appended to name_prefix for the warehouse"
  type        = string
  default     = null
}

variable "deletion_protection" {
  description = "Block destroy of the warehouse. Set to false before destroying the example."
  type        = bool
  default     = false
}

variable "stable_dns_enabled" {
  description = "Create the stable DNS name"
  type        = bool
  default     = true
}

variable "dns_zone_id" {
  description = "Existing hosted zone for the stable name. When null, the example creates a private zone in the warehouse VPC."
  type        = string
  default     = null
}

variable "s3tables_enabled" {
  description = "Create S3 Tables fixtures and grant read-only access to them"
  type        = bool
  default     = true
}

variable "s3tables_lakeformation_granted" {
  description = "Set to true after the first apply, once the Lake Formation grants exist, so the module creates the S3 Tables external schema"
  type        = bool
  default     = false
}

variable "catalog_enabled" {
  description = "Register the namespace with the AWS Glue Data Catalog"
  type        = bool
  default     = true
}

variable "catalog_consumer_account_id" {
  description = "Account to register the namespace with (null registers with the warehouse account)"
  type        = string
  default     = null
}

variable "datashare_consumer_account_id" {
  description = "Account to authorize as a consumer of the produced datashare (null creates the share without consumers)"
  type        = string
  default     = null
}

variable "idc_instance_arn" {
  description = "IAM Identity Center instance ARN. Null leaves Identity Center integration off."
  type        = string
  default     = null
}

variable "idc_group_role_mappings" {
  description = "Identity Center group name => database roles"
  type        = map(list(string))
  default     = {}
}

variable "additional_database_roles" {
  description = "Extra database roles to declare, merged with the example's roles"
  type = map(object({
    member_of = optional(list(string), [])
    grants = optional(list(object({
      privileges  = list(string)
      object_type = string
      object_name = string
    })), [])
  }))
  default = {}
}

# ----
# Deployer
# ----

variable "deployer_role_arn" {
  description = "Role for the module's AWS providers to assume, such as a CI/CD role carrying the modules/deployer policies. Null uses the caller's credentials."
  type        = string
  default     = null
}
