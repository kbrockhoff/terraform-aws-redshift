# ----
# Redshift Serverless workgroup: compute, network placement and database parameters
# (FR-003 to FR-005, FR-009, FR-010, FR-030)
# ----

resource "aws_redshiftserverless_workgroup" "this" {
  count = var.enabled ? 1 : 0

  workgroup_name = local.workgroup_name
  namespace_name = aws_redshiftserverless_namespace.this[0].namespace_name

  base_capacity = local.base_capacity
  max_capacity  = local.max_capacity

  dynamic "price_performance_target" {
    for_each = local.price_performance_enabled ? [var.serverless_config.price_performance_target] : []
    content {
      enabled = true
      level   = price_performance_target.value.level
    }
  }

  port                 = var.serverless_config.port
  track_name           = var.serverless_config.track_name
  publicly_accessible  = var.serverless_config.publicly_accessible
  enhanced_vpc_routing = var.serverless_config.enhanced_vpc_routing
  subnet_ids           = local.subnet_ids
  security_group_ids   = local.security_group_ids

  dynamic "config_parameter" {
    for_each = local.config_parameters
    content {
      parameter_key   = config_parameter.key
      parameter_value = config_parameter.value
    }
  }

  tags = merge(local.common_tags, {
    Name = local.workgroup_name
  })

  lifecycle {
    # A workgroup cannot outlive its namespace (FR-030)
    replace_triggered_by = [aws_redshiftserverless_namespace.this[0].namespace_id]

    precondition {
      condition     = length(local.subnet_ids) >= 3 && length(local.subnet_azs) >= 3
      error_message = "Redshift Serverless needs at least 3 subnets in 3 Availability Zones; found ${length(local.subnet_ids)} subnets in ${length(local.subnet_azs)} zones. Tag more subnets ${var.networktags_name} = ${var.network_config.subnet_networktag} or set network_config.subnet_ids."
    }

    precondition {
      condition     = length(distinct([for s in values(data.aws_subnet.selected) : s.vpc_id])) == 1
      error_message = "All workgroup subnets must be in one VPC. Set network_config.vpc_id to narrow the NetworkTags lookup."
    }

    precondition {
      condition     = length(local.security_group_ids) >= 1
      error_message = "At least one security group is required. Tag one ${var.networktags_name} = ${var.network_config.security_group_networktag} or set network_config.security_group_ids."
    }
  }
}

# Usage limits: RPU-hour caps with an environment breach action (FR-037)
resource "aws_redshiftserverless_usage_limit" "this" {
  for_each = var.enabled ? local.usage_limits_by_key : {}

  resource_arn  = aws_redshiftserverless_workgroup.this[0].arn
  usage_type    = each.value.usage_type
  amount        = each.value.amount
  period        = each.value.period
  breach_action = each.value.breach_action

  # Creating or deleting a usage limit puts the workgroup in MODIFYING for about a minute after
  # the call returns, and Redshift rejects endpoint, domain, snapshot and Data API calls
  # meanwhile. Usage limits are created last and destroyed first, and the warehouse_ops
  # invocation between them and the other workgroup operations waits for the workgroup to settle
  # (the SQL executor retries its Data API calls while the workgroup is busy).
  depends_on = [
    aws_redshiftserverless_endpoint_access.this,
    aws_redshiftserverless_custom_domain_association.this,
    aws_redshiftserverless_snapshot.manual,
    aws_lambda_invocation.warehouse_ops,
    aws_lambda_invocation.sql_reconcile,
  ]
}

# Additional VPC endpoints, including endpoints in other accounts (FR-011)
resource "aws_redshiftserverless_endpoint_access" "this" {
  for_each = var.enabled ? var.endpoint_access : {}

  endpoint_name          = each.key
  workgroup_name         = aws_redshiftserverless_workgroup.this[0].workgroup_name
  subnet_ids             = each.value.subnet_ids
  vpc_security_group_ids = each.value.security_group_ids
  owner_account          = each.value.owner_account
}

# Manual snapshots declared by the caller (kept until their retention ends)
resource "aws_redshiftserverless_snapshot" "manual" {
  for_each = var.enabled ? var.backup_config.manual_snapshots : {}

  namespace_name   = aws_redshiftserverless_namespace.this[0].namespace_name
  snapshot_name    = "${local.namespace_name}-${each.key}"
  retention_period = each.value.retention_days

  depends_on = [aws_redshiftserverless_workgroup.this]
}
