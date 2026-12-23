variable "enabled" {
  description = "Set to false to prevent the module from creating any resources"
  type        = bool
  default     = true
}

variable "region" {
  description = "AWS region where the parent module deploys its resources, e.g. us-west-2"
  type        = string
}

variable "kms_key_count" {
  description = "Number of KMS keys to include in cost estimation"
  type        = number
  default     = 0

  validation {
    condition     = var.kms_key_count >= 0
    error_message = "KMS key count must be zero or positive."
  }
}

variable "cloudwatch_alarm_count" {
  description = "Number of CloudWatch alarms to include in cost estimation"
  type        = number
  default     = 0

  validation {
    condition     = var.cloudwatch_alarm_count >= 0
    error_message = "CloudWatch alarm count must be zero or positive."
  }
}

variable "redshift_serverless_rpu_hours" {
  description = "Redshift Serverless RPU-hours per month (base RPU x active hours)"
  type        = number
  default     = 0

  validation {
    condition     = var.redshift_serverless_rpu_hours >= 0
    error_message = "redshift_serverless_rpu_hours must be zero or positive."
  }
}

variable "redshift_managed_storage_gb" {
  description = "Average Redshift managed storage in GB"
  type        = number
  default     = 0

  validation {
    condition     = var.redshift_managed_storage_gb >= 0
    error_message = "redshift_managed_storage_gb must be zero or positive."
  }
}

variable "redshift_snapshot_storage_gb" {
  description = "Unique snapshot storage in GB beyond the free recovery points"
  type        = number
  default     = 0

  validation {
    condition     = var.redshift_snapshot_storage_gb >= 0
    error_message = "redshift_snapshot_storage_gb must be zero or positive."
  }
}

variable "secretsmanager_secret_count" {
  description = "Number of Secrets Manager secrets"
  type        = number
  default     = 0

  validation {
    condition     = var.secretsmanager_secret_count >= 0
    error_message = "secretsmanager_secret_count must be zero or positive."
  }
}

variable "lambda_requests_monthly" {
  description = "Lambda invocations per month"
  type        = number
  default     = 0

  validation {
    condition     = var.lambda_requests_monthly >= 0
    error_message = "lambda_requests_monthly must be zero or positive."
  }
}

variable "cloudwatch_logs_ingestion_gb" {
  description = "GB of logs ingested into CloudWatch Logs per month"
  type        = number
  default     = 0

  validation {
    condition     = var.cloudwatch_logs_ingestion_gb >= 0
    error_message = "cloudwatch_logs_ingestion_gb must be zero or positive."
  }
}

variable "cloudwatch_logs_retention_days" {
  description = "Log retention in days, used to estimate steady-state log storage"
  type        = number
  default     = 0

  validation {
    condition     = var.cloudwatch_logs_retention_days >= 0
    error_message = "cloudwatch_logs_retention_days must be zero or positive."
  }
}
