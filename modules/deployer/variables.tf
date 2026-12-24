variable "enabled" {
  description = "Set to false to prevent the module from creating any resources."
  type        = bool
  default     = true
}

variable "name_prefix" {
  description = "Organization unique prefix to use for resource names. Must match the name_prefix used when deploying the parent module. e.g. 'prod-usw2'."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,22}[a-z0-9]$", var.name_prefix))
    error_message = "The name_prefix value must be between 2 and 24 characters."
  }
}

variable "iam_role_name" {
  description = "Name of an existing IAM role to attach the policies to, typically the role_name output of terraform-aws-cicdrole. Leave empty to only create the policies."
  type        = string
  default     = ""
}

variable "tags" {
  description = "Tags/labels to apply to all resources."
  type        = map(string)
  default     = {}
}

variable "partition" {
  description = "AWS partition"
  type        = string
  default     = "aws"
}

variable "region" {
  description = "AWS region where the parent module is deployed"
  type        = string
}

variable "account_id" {
  description = "AWS account ID where the parent module is deployed"
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "The account_id value must be a 12 digit AWS account ID."
  }
}

# ----
# Parent module settings mirrored so the policies can name exact resources and gate optional
# features. Use the same values the pipeline passes to the parent module.
# ----

variable "name" {
  description = "Mirror of the parent's name: namespace, workgroup, role and function names are <name_prefix>-<name>, or <name_prefix> when null."
  type        = string
  default     = null

  # Same rule as the parent: the namespace name <name_prefix>-<name> is at most 48 characters
  validation {
    condition = var.name == null || can(regex(
      "^[a-z0-9-]{3,48}$", "${var.name_prefix}-${coalesce(var.name, "x")}"
    ))
    error_message = "name_prefix-name must be 3 to 48 lowercase letters, digits or hyphens."
  }
}

variable "workload_role_policy_arns" {
  description = "Mirror of the parent's workload_role_config.policy_arns: the only managed policies the pipeline may attach to the workload role."
  type        = list(string)
  default     = []
}

variable "workload_role_permissions_boundary" {
  description = "Mirror of the parent's workload_role_config.permissions_boundary: the only boundary the pipeline may set on the workload role."
  type        = string
  default     = null
}

variable "workload_role_additional_role_arns" {
  description = "Mirror of the parent's workload_role_config.additional_role_arns: extra roles the pipeline may pass to the namespace."
  type        = list(string)
  default     = []
}

variable "stable_dns_zone_id" {
  description = "Mirror of the parent's stable_dns_config.zone_id when stable DNS is enabled; empty grants no Route 53 access."
  type        = string
  default     = ""
}

variable "idc_enabled" {
  description = "Mirror of the parent's idc_config.enabled: grants the IAM Identity Center application permissions."
  type        = bool
  default     = false
}

variable "s3tables_enabled" {
  description = "Mirror of the parent's s3tables_config.enabled: grants the Glue resource link and S3 Tables security group egress permissions (no Lake Formation permissions)."
  type        = bool
  default     = false
}

variable "networktags_name" {
  description = "Mirror of the parent's networktags_name: tag key of the looked-up database security groups."
  type        = string
  default     = "NetworkTags"
}

variable "security_group_networktag" {
  description = "Mirror of the parent's network_config.security_group_networktag: only security groups with this tag value get the S3 Tables egress rule."
  type        = string
  default     = "database"
}
