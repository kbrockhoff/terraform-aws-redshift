# ----
# Warehouse operations Lambda: restore at creation, snapshot schedules, final snapshot,
# deletion protection and catalog registration (FR-020, FR-026 to FR-029)
# ----

data "archive_file" "warehouse_ops" {
  count = local.create_warehouse_ops ? 1 : 0

  type        = "zip"
  source_dir  = "${path.module}/functions/warehouse_ops"
  output_path = "${path.module}/.build/warehouse_ops.zip"
  excludes    = ["tests/**", ".pytest_cache/**", "**/__pycache__/**"]
}

resource "aws_lambda_function" "warehouse_ops" {
  count = local.create_warehouse_ops ? 1 : 0

  # checkov:skip=CKV_AWS_117:Calls only public regional AWS APIs; a VPC would add NAT cost and no isolation
  # checkov:skip=CKV_AWS_116:Invoked synchronously by Terraform, which receives every failure; a DLQ would never be read
  # checkov:skip=CKV_AWS_115:Runs only during terraform apply or destroy; concurrency is bounded by Terraform
  # checkov:skip=CKV_AWS_272:Code is packaged from this module at plan time; code signing is not used
  # checkov:skip=CKV_AWS_50:X-Ray adds cost and permissions for a function that runs only during applies

  function_name    = local.warehouse_ops_function_name
  description      = "Restore, snapshot schedules, final snapshot and catalog registration for ${local.namespace_name}"
  role             = aws_iam_role.warehouse_ops[0].arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "handler.handler"
  memory_size      = 256
  timeout          = 900
  filename         = data.archive_file.warehouse_ops[0].output_path
  source_code_hash = data.archive_file.warehouse_ops[0].output_base64sha256
  kms_key_arn      = local.kms_key_id_or_null

  environment {
    variables = {
      LOG_LEVEL = "INFO"
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.warehouse_ops[0].name
  }

  tags = merge(local.common_tags, {
    Name = local.warehouse_ops_function_name
  })

  depends_on = [aws_iam_role_policy.warehouse_ops]
}

resource "aws_lambda_invocation" "warehouse_ops" {
  count = local.create_warehouse_ops ? 1 : 0

  function_name   = aws_lambda_function.warehouse_ops[0].function_name
  lifecycle_scope = "CRUD"

  input = jsonencode({
    namespace_name                = aws_redshiftserverless_namespace.this[0].namespace_name
    workgroup_name                = aws_redshiftserverless_workgroup.this[0].workgroup_name
    account_id                    = local.account_id
    environment_type              = var.environment_type
    kms_key_arn                   = local.kms_key_id_or_null
    manage_admin_password         = local.manage_admin_password
    admin_secret_kms_key_id       = local.admin_secret_kms_key_id
    scheduler_role_arn            = length(local.snapshot_schedules) > 0 ? aws_iam_role.snapshot_scheduler[0].arn : null
    restore_from                  = var.backup_config.restore_from
    schedules                     = local.snapshot_schedules
    final_snapshot                = local.final_snapshot
    final_snapshot_retention_days = local.final_snapshot_retention_days
    deletion_protection           = local.deletion_protection
    catalog = {
      enabled             = local.catalog_enabled
      consumer_account_id = var.catalog_config.consumer_account_id
    }
    expected = {
      kms_key_arn          = local.kms_key_id_or_null
      iam_roles            = aws_redshiftserverless_namespace.this[0].iam_roles
      default_iam_role_arn = aws_redshiftserverless_namespace.this[0].default_iam_role_arn
      log_exports          = var.logging_config.exports
    }
  })

  # Runs after every other workgroup operation and before the usage limits, and waits for the
  # workgroup to settle first, in apply and in destroy order (see workgroup.tf)
  depends_on = [
    aws_redshiftserverless_workgroup.this,
    aws_iam_role_policy.warehouse_ops,
    aws_iam_role_policy.restore_source_key,
    aws_iam_role_policy.snapshot_scheduler,
    aws_redshiftserverless_endpoint_access.this,
    aws_redshiftserverless_custom_domain_association.this,
    aws_redshiftserverless_snapshot.manual,
  ]

  lifecycle {
    # Replacing the namespace destroys this invocation first, so the protection check and the
    # final snapshot run against the old namespace before it is deleted.
    replace_triggered_by = [aws_redshiftserverless_namespace.this[0].namespace_id]
  }
}
