# ----
# CloudWatch log groups (FR-034)
# Created before the namespace so Redshift exports into groups with retention and encryption,
# instead of creating its own with "Never Expire".
# ----

resource "aws_cloudwatch_log_group" "audit" {
  # checkov:skip=CKV_AWS_338:Retention follows environment_type (365 days in UAT and Production); shorter non-production retention is a deliberate cost choice
  for_each = var.enabled ? toset(var.logging_config.exports) : toset([])

  name              = "/aws/redshift/${local.namespace_name}/${each.value}"
  retention_in_days = local.log_retention_days
  kms_key_id        = local.kms_key_id_or_null

  tags = merge(local.common_tags, {
    Name = "/aws/redshift/${local.namespace_name}/${each.value}"
  })
}

resource "aws_cloudwatch_log_group" "sql_executor" {
  # checkov:skip=CKV_AWS_338:Retention follows environment_type (365 days in UAT and Production); shorter non-production retention is a deliberate cost choice
  count = local.create_sql_executor ? 1 : 0

  name              = "/aws/lambda/${local.sql_executor_function_name}"
  retention_in_days = local.lambda_log_retention_days
  kms_key_id        = local.kms_key_id_or_null

  tags = merge(local.common_tags, {
    Name = "/aws/lambda/${local.sql_executor_function_name}"
  })
}

resource "aws_cloudwatch_log_group" "warehouse_ops" {
  # checkov:skip=CKV_AWS_338:Retention follows environment_type (365 days in UAT and Production); shorter non-production retention is a deliberate cost choice
  count = local.create_warehouse_ops ? 1 : 0

  name              = "/aws/lambda/${local.warehouse_ops_function_name}"
  retention_in_days = local.lambda_log_retention_days
  kms_key_id        = local.kms_key_id_or_null

  tags = merge(local.common_tags, {
    Name = "/aws/lambda/${local.warehouse_ops_function_name}"
  })
}
