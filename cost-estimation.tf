# ----
# Pricing Calculator (FR-038)
# ----

locals {
  cost_enabled = var.enabled && var.cost_estimation_config.enabled

  # Price-performance targets have no fixed base; estimate from the environment's base capacity
  cost_base_rpu = coalesce(local.base_capacity, local.effective_config.base_capacity)
  cost_hours = coalesce(
    var.cost_estimation_config.assumed_hours_per_month, local.effective_config.assumed_hours_per_month
  )

  keeps_snapshots = length(local.snapshot_schedules) > 0 || local.final_snapshot || length(var.backup_config.manual_snapshots) > 0

  cost_alarm_count = local.alarms_enabled ? (
    3 + # compute capacity, queued queries, failed queries
    3 + # storage anomaly detection band is billed as three standard alarms
    length(local.usage_limit_alarms) +
    length(local.lambda_error_alarms)
  ) : 0

  cost_lambda_functions = (local.create_sql_executor ? 1 : 0) + (local.create_warehouse_ops ? 1 : 0)

  # Log ingestion and storage are billed only when the module creates a log group (logs.tf)
  cost_has_logs = var.enabled && (
    length(var.logging_config.exports) > 0 || local.create_sql_executor || local.create_warehouse_ops
  )
}

module "pricing" {
  source = "./modules/cost-estimation"

  providers = {
    aws = aws.pricing
  }

  enabled = local.cost_enabled
  region  = local.region

  kms_key_count          = var.enabled && var.encryption_config.create_kms_key ? 1 : 0
  cloudwatch_alarm_count = local.cost_alarm_count

  redshift_serverless_rpu_hours  = var.enabled ? local.cost_base_rpu * local.cost_hours : 0
  redshift_managed_storage_gb    = var.enabled ? var.cost_estimation_config.redshift_storage_gb : 0
  redshift_snapshot_storage_gb   = var.enabled && local.keeps_snapshots ? var.cost_estimation_config.snapshot_storage_gb : 0
  secretsmanager_secret_count    = var.enabled && local.manage_admin_password ? 1 : 0
  lambda_requests_monthly        = local.cost_lambda_functions * 30
  cloudwatch_logs_ingestion_gb   = local.cost_has_logs ? var.cost_estimation_config.log_ingestion_gb_monthly : 0
  cloudwatch_logs_retention_days = local.cost_has_logs ? local.log_retention_days : 0
}
