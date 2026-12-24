# ----
# AWS Pricing API lookups
#
# aws_pricing_product fails the plan unless its filters match exactly one product, so each
# lookup filters on regionCode plus attributes that are identical in every region. Validate
# new filters against the Pricing API in every supported region before adding them.
# ----

data "aws_pricing_product" "kms_keys" {
  count = local.pricing_enabled ? 1 : 0

  service_code = "AWSKMS"

  filters {
    field = "productFamily"
    value = "Encryption Key"
  }

  filters {
    field = "regionCode"
    value = var.region
  }
}

# Standard resolution metric alarms
data "aws_pricing_product" "cloudwatch_alarms" {
  count = local.pricing_enabled ? 1 : 0

  service_code = "AmazonCloudWatch"

  filters {
    field = "productFamily"
    value = "Alarm"
  }

  filters {
    field = "group"
    value = "Alarm"
  }

  filters {
    field = "alarmType"
    value = "Standard"
  }

  filters {
    field = "regionCode"
    value = var.region
  }
}

data "aws_pricing_product" "sns_requests" {
  count = local.pricing_enabled ? 1 : 0

  service_code = "AmazonSNS"

  filters {
    field = "productFamily"
    value = "API Request"
  }

  filters {
    field = "group"
    value = "SNS-Requests-Tier1"
  }

  filters {
    field = "regionCode"
    value = var.region
  }
}

# Redshift Serverless on-demand compute (RPU-Hr); excludes reservations
data "aws_pricing_product" "redshift_serverless_compute" {
  count = local.pricing_enabled ? 1 : 0

  service_code = "AmazonRedshift"

  filters {
    field = "productFamily"
    value = "Serverless"
  }

  filters {
    field = "description"
    value = "Redshift Serverless compute charges"
  }

  filters {
    field = "regionCode"
    value = var.region
  }
}

# Redshift Serverless managed storage (GB-Mo); provisioned RA3 storage has no storageMedia
data "aws_pricing_product" "redshift_managed_storage" {
  count = local.pricing_enabled ? 1 : 0

  service_code = "AmazonRedshift"

  filters {
    field = "productFamily"
    value = "Redshift Managed Storage"
  }

  filters {
    field = "storageMedia"
    value = "Amazon S3"
  }

  filters {
    field = "regionCode"
    value = var.region
  }
}

# Redshift Serverless unique snapshot storage (GB-Mo)
data "aws_pricing_product" "redshift_snapshot_storage" {
  count = local.pricing_enabled ? 1 : 0

  service_code = "AmazonRedshift"

  filters {
    field = "productFamily"
    value = "Storage Snapshot"
  }

  filters {
    field = "usageFamily"
    value = "Serverless"
  }

  filters {
    field = "regionCode"
    value = var.region
  }
}

# Secrets Manager secret-month (the managed admin secret)
data "aws_pricing_product" "secretsmanager_secrets" {
  count = local.pricing_enabled ? 1 : 0

  service_code = "AWSSecretsManager"

  filters {
    field = "productFamily"
    value = "Secret"
  }

  filters {
    field = "group"
    value = "AWSSecretsManager-Secret"
  }

  filters {
    field = "regionCode"
    value = var.region
  }
}

# Lambda invocation requests
data "aws_pricing_product" "lambda_requests" {
  count = local.pricing_enabled ? 1 : 0

  service_code = "AWSLambda"

  filters {
    field = "group"
    value = "AWS-Lambda-Requests"
  }

  filters {
    field = "regionCode"
    value = var.region
  }
}

# CloudWatch Logs standard ingestion (GB), current pricing version
data "aws_pricing_product" "cloudwatch_logs_ingestion" {
  count = local.pricing_enabled ? 1 : 0

  service_code = "AmazonCloudWatch"

  filters {
    field = "productFamily"
    value = "Data Payload"
  }

  filters {
    field = "group"
    value = "Ingested Logs"
  }

  filters {
    field = "groupDescription"
    value = "Existing system, application, and custom log files"
  }

  filters {
    field = "version"
    value = "Current"
  }

  filters {
    field = "regionCode"
    value = var.region
  }
}

# CloudWatch Logs standard storage (GB-Mo), current pricing version
data "aws_pricing_product" "cloudwatch_logs_storage" {
  count = local.pricing_enabled ? 1 : 0

  service_code = "AmazonCloudWatch"

  filters {
    field = "productFamily"
    value = "Storage Snapshot"
  }

  filters {
    field = "group"
    value = "Amazon CloudWatch Standard Storage pricing current"
  }

  filters {
    field = "regionCode"
    value = var.region
  }
}
