# ----
# Connection (FR-041). No output contains a secret value.
# ----

locals {
  endpoint_address = var.enabled ? try(aws_redshiftserverless_workgroup.this[0].endpoint[0].address, null) : null
  stable_dns_name  = local.dns_enabled ? aws_route53_record.stable[0].fqdn : null
  connect_host     = coalesce(local.stable_dns_name, local.endpoint_address, "-")
}

output "connection_info" {
  description = "How clients connect: stable name (or null), endpoint, port, database, deployment type, names, admin secret ARN and JDBC URL."
  value = var.enabled ? {
    stable_dns_name  = local.stable_dns_name
    endpoint_address = local.endpoint_address
    port             = var.serverless_config.port
    database_name    = aws_redshiftserverless_namespace.this[0].db_name
    deployment_type  = var.deployment_type
    workgroup_name   = aws_redshiftserverless_workgroup.this[0].workgroup_name
    namespace_name   = aws_redshiftserverless_namespace.this[0].namespace_name
    admin_secret_arn = local.admin_secret_arn
    jdbc_url         = "jdbc:redshift://${local.connect_host}:${var.serverless_config.port}/${aws_redshiftserverless_namespace.this[0].db_name}"
  } : null
}

output "deployment_type" {
  description = "Active deployment model"
  value       = var.deployment_type
}

# ----
# Primary resources IDs and names
# ----

output "namespace_name" {
  description = "Redshift Serverless namespace name"
  value       = var.enabled ? aws_redshiftserverless_namespace.this[0].namespace_name : null
}

output "namespace_id" {
  description = "Redshift Serverless namespace ID"
  value       = var.enabled ? aws_redshiftserverless_namespace.this[0].namespace_id : null
}

output "namespace_arn" {
  description = "Redshift Serverless namespace ARN"
  value       = var.enabled ? aws_redshiftserverless_namespace.this[0].arn : null
}

output "workgroup_name" {
  description = "Redshift Serverless workgroup name"
  value       = var.enabled ? aws_redshiftserverless_workgroup.this[0].workgroup_name : null
}

output "workgroup_id" {
  description = "Redshift Serverless workgroup ID"
  value       = var.enabled ? aws_redshiftserverless_workgroup.this[0].workgroup_id : null
}

output "workgroup_arn" {
  description = "Redshift Serverless workgroup ARN"
  value       = var.enabled ? aws_redshiftserverless_workgroup.this[0].arn : null
}

output "endpoint_address" {
  description = "Workgroup endpoint address"
  value       = local.endpoint_address
}

output "port" {
  description = "Workgroup port"
  value       = var.enabled ? var.serverless_config.port : null
}

output "stable_dns_name" {
  description = "Stable DNS name that follows the warehouse across replacements (null when not enabled)"
  value       = local.stable_dns_name
}

output "admin_secret_arn" {
  description = "ARN of the Redshift-managed admin secret (null when a write-only password is supplied)"
  value       = local.admin_secret_arn
}

output "workload_role_arn" {
  description = "ARN of the default IAM role the warehouse assumes"
  value       = var.enabled ? aws_iam_role.workload[0].arn : null
}

output "workload_role_name" {
  description = "Name of the default IAM role the warehouse assumes"
  value       = var.enabled ? aws_iam_role.workload[0].name : null
}

output "endpoint_access" {
  description = "Additional VPC endpoints: name => address, port and VPC endpoint ID"
  value = {
    for k, e in aws_redshiftserverless_endpoint_access.this : k => {
      address         = e.address
      port            = e.port
      vpc_endpoint_id = try(e.vpc_endpoint[0].vpc_endpoint_id, null)
    }
  }
}

output "log_group_names" {
  description = "CloudWatch log group names by log type (audit exports and module functions)"
  value = merge(
    { for k, g in aws_cloudwatch_log_group.audit : k => g.name },
    local.create_sql_executor ? { sql_executor = aws_cloudwatch_log_group.sql_executor[0].name } : {},
    local.create_warehouse_ops ? { warehouse_ops = aws_cloudwatch_log_group.warehouse_ops[0].name } : {},
  )
}

output "sql_executor_function_arn" {
  description = "ARN of the SQL executor Lambda (null when not created)"
  value       = local.create_sql_executor ? aws_lambda_function.sql_executor[0].arn : null
}

output "warehouse_ops_function_arn" {
  description = "ARN of the warehouse operations Lambda (null when not created)"
  value       = local.create_warehouse_ops ? aws_lambda_function.warehouse_ops[0].arn : null
}

output "rendered_sql" {
  description = "Statements that create the declared database objects, in order (only when sql_execution_config.method is provider or none)"
  value       = local.rendered_sql
}

output "s3tables_external_schemas" {
  description = "S3 Tables access: external schema name => Glue resource link database"
  value       = { for schema, n in local.s3tables_namespaces : schema => n.link_database }
}

output "lakeformation_grants_required" {
  description = <<-EOT
    Lake Formation grants a Lake Formation administrator must make, outside this module, before
    an S3 Tables entry's lakeformation_granted is set. Keyed by "<schema>/link", "<schema>/namespace"
    and "<schema>/table/<table>" (or "<schema>/tables" when all tables are read). Each value names
    the principal, permissions, catalog ID, database, and table (null for a database grant;
    table_wildcard = true for all tables).
  EOT
  value = merge([
    for schema, n in local.s3tables_namespaces : merge(
      {
        "${schema}/link" = {
          principal_arn  = aws_iam_role.workload[0].arn
          permissions    = ["DESCRIBE"]
          catalog_id     = local.account_id
          database_name  = aws_glue_catalog_database.s3tables_link[schema].name
          table_name     = null
          table_wildcard = false
        }
        "${schema}/namespace" = {
          principal_arn  = aws_iam_role.workload[0].arn
          permissions    = ["DESCRIBE"]
          catalog_id     = "${n.bucket_owner}:s3tablescatalog/${n.bucket_name}"
          database_name  = n.namespace
          table_name     = null
          table_wildcard = false
        }
      },
      # "*" stands for all tables in the namespace
      {
        for t in n.tables == null ? ["*"] : n.tables : (t == "*" ? "${schema}/tables" : "${schema}/table/${t}") => {
          principal_arn  = aws_iam_role.workload[0].arn
          permissions    = ["DESCRIBE", "SELECT"]
          catalog_id     = "${n.bucket_owner}:s3tablescatalog/${n.bucket_name}"
          database_name  = n.namespace
          table_name     = t == "*" ? null : t
          table_wildcard = t == "*"
        }
      },
    )
  ]...)
}

# ----
# Encryption
# ----

output "kms_key_id" {
  description = "ID of the KMS key used for encryption"
  value       = var.enabled && var.encryption_config.create_kms_key ? aws_kms_key.main[0].key_id : ""
}

output "kms_key_arn" {
  description = "ARN of the KMS key used for encryption"
  value       = local.kms_key_id
}

output "kms_alias_name" {
  description = "Name of the KMS key alias"
  value       = var.enabled && var.encryption_config.create_kms_key ? aws_kms_alias.main[0].name : ""
}

# ----
# Monitoring
# ----

output "alarm_sns_topic_arn" {
  description = "ARN of the SNS topic used for alarm notifications"
  value       = local.alarm_sns_topic_arn
}

output "alarm_sns_topic_name" {
  description = "Name of the SNS topic used for alarm notifications"
  value       = var.enabled && local.effective_config.alarms_enabled && var.alarms_config.create_sns_topic ? aws_sns_topic.alarms[0].name : ""
}

# ----
# Pricing
# ----

output "monthly_cost_estimate" {
  description = "Estimated monthly cost in USD for module resources"
  value       = module.pricing.monthly_cost_estimate
}

output "cost_breakdown" {
  description = "Detailed breakdown of monthly costs by service"
  value       = module.pricing.cost_breakdown
}
