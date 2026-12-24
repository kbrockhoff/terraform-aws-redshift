output "connection_info" {
  description = "How clients connect to the warehouse (no secret values)"
  value       = module.main.connection_info
}

output "namespace_name" {
  description = "Redshift Serverless namespace name"
  value       = module.main.namespace_name
}

output "workgroup_name" {
  description = "Redshift Serverless workgroup name"
  value       = module.main.workgroup_name
}

output "stable_dns_name" {
  description = "Stable DNS name"
  value       = module.main.stable_dns_name
}

output "admin_secret_arn" {
  description = "ARN of the Redshift-managed admin secret"
  value       = module.main.admin_secret_arn
}

output "endpoint_access" {
  description = "Additional VPC endpoints"
  value       = module.main.endpoint_access
}

output "log_group_names" {
  description = "CloudWatch log group names"
  value       = module.main.log_group_names
}

output "s3tables_external_schemas" {
  description = "External schemas for S3 Tables"
  value       = module.main.s3tables_external_schemas
}

output "lakeformation_grants_required" {
  description = "Lake Formation grants the Lake Formation administrator makes for S3 Tables access"
  value       = module.main.lakeformation_grants_required
}

output "alarm_topic_arn" {
  description = "SNS topic receiving alarms and platform events"
  value       = module.main.alarm_sns_topic_arn
}

output "sql_executor_function_arn" {
  description = "ARN of the SQL executor Lambda"
  value       = module.main.sql_executor_function_arn
}

output "warehouse_ops_function_arn" {
  description = "ARN of the warehouse operations Lambda"
  value       = module.main.warehouse_ops_function_arn
}

output "monthly_cost_estimate" {
  description = "Estimated monthly cost in USD"
  value       = module.main.monthly_cost_estimate
}

output "cost_breakdown" {
  description = "Estimated monthly cost by component"
  value       = module.main.cost_breakdown
}

output "dns_zone_id" {
  description = "Hosted zone holding the stable name"
  value       = local.dns_enabled ? local.dns_zone_id : null
}

output "kms_key_arn" {
  description = "KMS key encrypting the warehouse"
  value       = module.main.kms_key_arn
}
