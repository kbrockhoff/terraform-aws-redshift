# SNS Topic for alarm notifications (only created if no external topic provided)
resource "aws_sns_topic" "alarms" {
  count = local.create_sns_topic ? 1 : 0

  name              = "${local.name_prefix}-alarms"
  kms_master_key_id = local.kms_key_id

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-alarms"
  })
}

# Allow CloudWatch alarms and EventBridge in this account to publish to the module-created topic
data "aws_iam_policy_document" "alarms_topic" {
  count = local.create_sns_topic ? 1 : 0

  statement {
    sid     = "AllowAccountServicesPublish"
    actions = ["sns:Publish"]
    principals {
      type        = "Service"
      identifiers = ["cloudwatch.${local.dns_suffix}", "events.${local.dns_suffix}"]
    }
    resources = [aws_sns_topic.alarms[0].arn]
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "alarms" {
  count = local.create_sns_topic ? 1 : 0

  arn    = aws_sns_topic.alarms[0].arn
  policy = data.aws_iam_policy_document.alarms_topic[0].json
}

# ----
# Warehouse alarms (FR-035). On by default in UAT and Production. Namespace AWS/Redshift-Serverless.
# ----

locals {
  alarms_enabled = var.enabled && local.effective_config.alarms_enabled
  alarm_actions  = local.alarms_enabled ? [local.alarm_sns_topic_arn] : []

  usage_limit_alarms = local.alarms_enabled ? {
    for k, l in local.usage_limits_by_key : k => l if l.usage_type == "serverless-compute"
  } : {}

  lambda_error_alarms = local.alarms_enabled ? merge(
    local.create_sql_executor ? { sql-executor = local.sql_executor_function_name } : {},
    local.create_warehouse_ops ? { warehouse-ops = local.warehouse_ops_function_name } : {},
  ) : {}
}

resource "aws_cloudwatch_metric_alarm" "compute_capacity" {
  count = local.alarms_enabled ? 1 : 0

  alarm_name          = "${local.workgroup_name}-compute-capacity"
  alarm_description   = "Workgroup ${local.workgroup_name} is using 90% or more of its ${local.max_capacity} RPU maximum."
  namespace           = "AWS/Redshift-Serverless"
  metric_name         = "ComputeCapacity"
  dimensions          = { Workgroup = local.workgroup_name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 3
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = ceil(local.max_capacity * 0.9)
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  tags = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "queries_queued" {
  count = local.alarms_enabled ? 1 : 0

  alarm_name          = "${local.workgroup_name}-queries-queued"
  alarm_description   = "More than 10 queries queued in total on workgroup ${local.workgroup_name} for 15 minutes."
  evaluation_periods  = 15
  comparison_operator = "GreaterThanThreshold"
  threshold           = 10
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  metric_query {
    id          = "queued"
    return_data = true
    # QueriesQueued is published once a minute per {QueryType, Workgroup} series. A one-minute
    # SUM adds one sample of each series, giving the total backlog across query types.
    period     = 60
    expression = "SELECT SUM(QueriesQueued) FROM SCHEMA(\"AWS/Redshift-Serverless\", QueryType, Workgroup) WHERE Workgroup = '${local.workgroup_name}'"
  }

  tags = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "queries_failed" {
  count = local.alarms_enabled ? 1 : 0

  alarm_name          = "${local.workgroup_name}-queries-failed"
  alarm_description   = "Queries failed on workgroup ${local.workgroup_name} in two consecutive 5-minute periods."
  evaluation_periods  = 2
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  metric_query {
    id          = "failed"
    return_data = true
    period      = 300
    expression  = "SELECT SUM(QueriesFailed) FROM SCHEMA(\"AWS/Redshift-Serverless\", QueryType, Workgroup) WHERE Workgroup = '${local.workgroup_name}'"
  }

  tags = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "usage_limit" {
  for_each = local.usage_limit_alarms

  alarm_name          = "${local.workgroup_name}-usage-limit-${each.key}"
  alarm_description   = "Less than 10% of the ${each.value.amount} RPU-hour ${each.value.period} usage limit remains on ${local.workgroup_name}."
  namespace           = "AWS/Redshift-Serverless"
  metric_name         = "UsageLimitAvailable"
  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "LessThanThreshold"
  threshold           = each.value.amount * 0.1
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  dimensions = {
    UsageLimitId = aws_redshiftserverless_usage_limit.this[each.key].id
    UsageType    = "SERVERLESS_COMPUTE"
    Workgroup    = local.workgroup_name
  }

  tags = local.common_tags
}

# Storage growth outside its usual band (DataStorage, megabytes, per namespace)
resource "aws_cloudwatch_metric_alarm" "data_storage" {
  count = local.alarms_enabled ? 1 : 0

  alarm_name          = "${local.namespace_name}-data-storage-growth"
  alarm_description   = "Stored data in namespace ${local.namespace_name} grew above its expected band."
  evaluation_periods  = 3
  comparison_operator = "GreaterThanUpperThreshold"
  threshold_metric_id = "band"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  metric_query {
    id          = "storage"
    return_data = true
    metric {
      namespace   = "AWS/Redshift-Serverless"
      metric_name = "DataStorage"
      dimensions  = { Namespace = local.namespace_name }
      stat        = "Maximum"
      period      = 3600
    }
  }

  metric_query {
    id          = "band"
    expression  = "ANOMALY_DETECTION_BAND(storage, 3)"
    label       = "DataStorage expected band"
    return_data = true
  }

  tags = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "lambda_errors" {
  for_each = local.lambda_error_alarms

  alarm_name          = "${each.value}-errors"
  alarm_description   = "The ${each.key} function for ${local.namespace_name} failed; the last terraform apply or destroy may not have completed."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = each.value }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions

  tags = local.common_tags
}

# ----
# Platform events (capacity, maintenance, configuration and security) for this warehouse
# ----

resource "aws_cloudwatch_event_rule" "platform_events" {
  count = local.alarms_enabled ? 1 : 0

  name        = "${local.namespace_name}-redshift-events"
  description = "Redshift Serverless events for ${local.namespace_name}, sent to the alarm topic"
  event_pattern = jsonencode({
    source    = ["aws.redshift-serverless"]
    resources = [aws_redshiftserverless_workgroup.this[0].arn, aws_redshiftserverless_namespace.this[0].arn]
  })

  tags = local.common_tags
}

resource "aws_cloudwatch_event_target" "platform_events" {
  count = local.alarms_enabled ? 1 : 0

  rule = aws_cloudwatch_event_rule.platform_events[0].name
  arn  = local.alarm_sns_topic_arn
}
