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

locals {
  # Matches schedule_name() in functions/warehouse_ops/handler.py
  snapshot_schedule_names = [
    for sched in local.snapshot_schedules : replace(substr("${local.namespace_name}-${sched.label}", 0, 60), "/-+$/", "")
  ]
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
    final_snapshot_by_guard       = true # aws_lambda_invocation.protection_guard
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

    # Scheduled actions are named "<namespace>-<label>", cut to 60 characters (functions/warehouse_ops)
    precondition {
      condition     = length(distinct(local.snapshot_schedule_names)) == length(local.snapshot_schedule_names)
      error_message = "Snapshot schedule names \"<namespace>-<label>\", cut to 60 characters, must be distinct, but these collide: ${join(", ", local.snapshot_schedule_names)}. Use labels that differ within their first ${max(1, 59 - length(local.namespace_name))} characters."
    }
  }
}

# Deletion protection guard. It depends on every other resource in the module, so Terraform
# creates it last and destroys it first: a destroy or namespace replacement under protection fails
# here, before anything else is removed (beads awsrs-m09.5). Otherwise it takes the final snapshot
# here, while the warehouse is still whole: the SQL executor drops its users, roles and grants
# when it is destroyed (awsrs-m09.6). Create and update do nothing.
resource "aws_lambda_invocation" "protection_guard" {
  count = local.create_warehouse_ops ? 1 : 0

  function_name   = aws_lambda_function.warehouse_ops[0].function_name
  lifecycle_scope = "CRUD"

  input = jsonencode({
    guard                         = true
    namespace_name                = aws_redshiftserverless_namespace.this[0].namespace_name
    workgroup_name                = aws_redshiftserverless_workgroup.this[0].workgroup_name
    deletion_protection           = local.deletion_protection
    final_snapshot                = local.final_snapshot
    final_snapshot_retention_days = local.final_snapshot_retention_days
  })

  depends_on = [
    aws_cloudwatch_event_rule.platform_events,
    aws_cloudwatch_event_target.platform_events,
    aws_cloudwatch_log_group.audit,
    aws_cloudwatch_log_group.sql_executor,
    aws_cloudwatch_log_group.warehouse_ops,
    aws_cloudwatch_metric_alarm.compute_capacity,
    aws_cloudwatch_metric_alarm.data_storage,
    aws_cloudwatch_metric_alarm.lambda_errors,
    aws_cloudwatch_metric_alarm.queries_failed,
    aws_cloudwatch_metric_alarm.queries_queued,
    aws_cloudwatch_metric_alarm.usage_limit,
    aws_glue_catalog_database.s3tables_link,
    aws_iam_role.idc,
    aws_iam_role.snapshot_scheduler,
    aws_iam_role.sql_executor,
    aws_iam_role.warehouse_ops,
    aws_iam_role.workload,
    aws_iam_role_policy.idc,
    aws_iam_role_policy.restore_source_key,
    aws_iam_role_policy.s3tables_read,
    aws_iam_role_policy.snapshot_scheduler,
    aws_iam_role_policy.sql_executor,
    aws_iam_role_policy.warehouse_ops,
    aws_iam_role_policy.workload_inline,
    aws_iam_role_policy_attachment.workload,
    aws_kms_alias.main,
    aws_kms_key.main,
    aws_lakeformation_permissions.s3tables_link,
    aws_lakeformation_permissions.s3tables_tables,
    aws_lakeformation_permissions.s3tables_target_database,
    aws_lambda_function.sql_executor,
    aws_lambda_invocation.sql_reconcile,
    aws_lambda_invocation.warehouse_ops,
    aws_redshift_authentication_profile.this,
    aws_redshift_data_share_authorization.this,
    aws_redshift_data_share_consumer_association.this,
    aws_redshift_idc_application.this,
    aws_redshiftserverless_custom_domain_association.this,
    aws_redshiftserverless_endpoint_access.this,
    aws_redshiftserverless_snapshot.manual,
    aws_redshiftserverless_usage_limit.this,
    aws_route53_record.stable,
    aws_sns_topic.alarms,
    aws_sns_topic_policy.alarms,
    aws_vpc_security_group_egress_rule.s3tables_https,
  ]

  lifecycle {
    # A namespace replacement destroys the guard first, so the check also runs before the
    # replacement removes anything
    replace_triggered_by = [aws_redshiftserverless_namespace.this[0].namespace_id]
  }
}
