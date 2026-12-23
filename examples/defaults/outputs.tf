output "connection_info" {
  description = "How clients connect to the warehouse (no secret values)"
  value       = module.main.connection_info
}

output "admin_secret_arn" {
  description = "ARN of the Redshift-managed admin secret"
  value       = module.main.admin_secret_arn
}

output "monthly_cost_estimate" {
  description = "Estimated monthly cost in USD"
  value       = module.main.monthly_cost_estimate
}
