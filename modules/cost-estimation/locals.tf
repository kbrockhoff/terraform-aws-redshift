# ----
# Cost calculation
# ----

locals {
  # The parent passes a provider pinned to us-east-1, where the Pricing API is available
  pricing_enabled = var.enabled

  # Raw Pricing API results keyed by cost component
  pricing_results = local.pricing_enabled ? {
    kms_keys                    = data.aws_pricing_product.kms_keys[0].result
    cloudwatch_alarms           = data.aws_pricing_product.cloudwatch_alarms[0].result
    sns_requests                = data.aws_pricing_product.sns_requests[0].result
    redshift_serverless_compute = data.aws_pricing_product.redshift_serverless_compute[0].result
    redshift_managed_storage    = data.aws_pricing_product.redshift_managed_storage[0].result
    redshift_snapshot_storage   = data.aws_pricing_product.redshift_snapshot_storage[0].result
    secretsmanager_secrets      = data.aws_pricing_product.secretsmanager_secrets[0].result
    lambda_requests             = data.aws_pricing_product.lambda_requests[0].result
    cloudwatch_logs_ingestion   = data.aws_pricing_product.cloudwatch_logs_ingestion[0].result
    cloudwatch_logs_storage     = data.aws_pricing_product.cloudwatch_logs_storage[0].result
  } : {}

  # us-east-1 on-demand prices in USD, used only when a result cannot be parsed
  default_unit_prices = {
    kms_keys                    = 1.00      # per key-month
    cloudwatch_alarms           = 0.10      # per standard alarm-month
    sns_requests                = 0.0000005 # per request beyond the free tier
    redshift_serverless_compute = 0.375     # per RPU-hour
    redshift_managed_storage    = 0.024     # per GB-month
    redshift_snapshot_storage   = 0.023     # per GB-month
    secretsmanager_secrets      = 0.40      # per secret-month
    lambda_requests             = 0.0000002 # per request
    cloudwatch_logs_ingestion   = 0.50      # per GB ingested
    cloudwatch_logs_storage     = 0.03      # per GB-month stored
  }

  # Paid price tiers of each product's on-demand offer. $0 free tiers are account-wide,
  # so they are not credited to a single module.
  paid_price_dimensions = {
    for k, r in local.pricing_results : k => try([
      for d in values(values(jsondecode(r).terms.OnDemand)[0].priceDimensions) : d
      if tonumber(d.pricePerUnit.USD) > 0
    ], [])
  }

  # Unit price of the lowest paid tier per component
  unit_prices = {
    for k, default in local.default_unit_prices : k => try([
      for d in local.paid_price_dimensions[k] : tonumber(d.pricePerUnit.USD)
      if tonumber(d.beginRange) == min([for t in local.paid_price_dimensions[k] : tonumber(t.beginRange)]...)
    ][0], default)
  }

  # Assumes each alarm sends one notification per day (30 per month)
  sns_requests_per_month = var.cloudwatch_alarm_count * 30

  # Retention-based log storage at steady state: monthly volume x retention in months
  cloudwatch_logs_stored_gb = var.cloudwatch_logs_ingestion_gb * var.cloudwatch_logs_retention_days / 30

  costs = {
    kms_keys                    = var.kms_key_count * local.unit_prices.kms_keys
    cloudwatch_alarms           = var.cloudwatch_alarm_count * local.unit_prices.cloudwatch_alarms
    sns_requests                = local.sns_requests_per_month * local.unit_prices.sns_requests
    redshift_serverless_compute = var.redshift_serverless_rpu_hours * local.unit_prices.redshift_serverless_compute
    redshift_managed_storage    = var.redshift_managed_storage_gb * local.unit_prices.redshift_managed_storage
    redshift_snapshot_storage   = var.redshift_snapshot_storage_gb * local.unit_prices.redshift_snapshot_storage
    secretsmanager_secrets      = var.secretsmanager_secret_count * local.unit_prices.secretsmanager_secrets
    lambda_requests             = var.lambda_requests_monthly * local.unit_prices.lambda_requests
    cloudwatch_logs_ingestion   = var.cloudwatch_logs_ingestion_gb * local.unit_prices.cloudwatch_logs_ingestion
    cloudwatch_logs_storage     = local.cloudwatch_logs_stored_gb * local.unit_prices.cloudwatch_logs_storage
  }

  total_monthly_cost = sum(values(local.costs))
}
