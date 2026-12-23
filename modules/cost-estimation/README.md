# Cost Estimation Terraform Module

Estimates the monthly on-demand cost in USD of the resources the parent module provisions, using
live prices from the AWS Pricing API.

The parent passes a provider pinned to `us-east-1`, where the Pricing API is available, and the
`region` it deploys to. Each price is looked up by `regionCode` with filters validated to match
exactly one product in every region.

## Assumptions

- On-demand prices only; no Savings Plans, Reserved capacity or account free tiers.
- Tiered prices use the lowest paid tier.
- SNS requests assume one notification per alarm per day (30 per month).
- If a price can't be parsed, a us-east-1 default is used instead.
- Redshift Serverless compute is billed for RPU-hours actually used. The parent passes base RPU x
  an assumed number of active hours per month (Baseline 20, UAT 80, Production 300), overridable
  through `cost_estimation_config`. Scaling above base capacity is not estimated.
- Managed storage and unique snapshot storage use the parent's GB assumptions; the 24-hour
  recovery points are free and not counted.
- Log storage is priced at steady state: monthly ingested GB x retention in months.
- Lambda requests assume the functions run only during applies (a few invocations per month).
- The stable DNS record adds Route 53 query charges that depend on client traffic; they are not
  estimated.
- Redshift Serverless has no price in `me-south-1`; the module cannot be deployed there.

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.11 |
| <a name="requirement_aws"></a> [aws](#requirement\_aws) | >= 6.28 |

## Providers

| Name | Version |
| ---- | ------- |
| <a name="provider_aws"></a> [aws](#provider\_aws) | 6.75.0 |

## Modules

No modules.

## Resources

No resources.

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_region"></a> [region](#input\_region) | AWS region where the parent module deploys its resources, e.g. us-west-2 | `string` | n/a | yes |
| <a name="input_cloudwatch_alarm_count"></a> [cloudwatch\_alarm\_count](#input\_cloudwatch\_alarm\_count) | Number of CloudWatch alarms to include in cost estimation | `number` | `0` | no |
| <a name="input_cloudwatch_logs_ingestion_gb"></a> [cloudwatch\_logs\_ingestion\_gb](#input\_cloudwatch\_logs\_ingestion\_gb) | GB of logs ingested into CloudWatch Logs per month | `number` | `0` | no |
| <a name="input_cloudwatch_logs_retention_days"></a> [cloudwatch\_logs\_retention\_days](#input\_cloudwatch\_logs\_retention\_days) | Log retention in days, used to estimate steady-state log storage | `number` | `0` | no |
| <a name="input_enabled"></a> [enabled](#input\_enabled) | Set to false to prevent the module from creating any resources | `bool` | `true` | no |
| <a name="input_kms_key_count"></a> [kms\_key\_count](#input\_kms\_key\_count) | Number of KMS keys to include in cost estimation | `number` | `0` | no |
| <a name="input_lambda_requests_monthly"></a> [lambda\_requests\_monthly](#input\_lambda\_requests\_monthly) | Lambda invocations per month | `number` | `0` | no |
| <a name="input_redshift_managed_storage_gb"></a> [redshift\_managed\_storage\_gb](#input\_redshift\_managed\_storage\_gb) | Average Redshift managed storage in GB | `number` | `0` | no |
| <a name="input_redshift_serverless_rpu_hours"></a> [redshift\_serverless\_rpu\_hours](#input\_redshift\_serverless\_rpu\_hours) | Redshift Serverless RPU-hours per month (base RPU x active hours) | `number` | `0` | no |
| <a name="input_redshift_snapshot_storage_gb"></a> [redshift\_snapshot\_storage\_gb](#input\_redshift\_snapshot\_storage\_gb) | Unique snapshot storage in GB beyond the free recovery points | `number` | `0` | no |
| <a name="input_secretsmanager_secret_count"></a> [secretsmanager\_secret\_count](#input\_secretsmanager\_secret\_count) | Number of Secrets Manager secrets | `number` | `0` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_cost_breakdown"></a> [cost\_breakdown](#output\_cost\_breakdown) | Detailed breakdown of monthly costs by service |
| <a name="output_monthly_cost_estimate"></a> [monthly\_cost\_estimate](#output\_monthly\_cost\_estimate) | Total estimated monthly cost in USD for module resources |
<!-- END_TF_DOCS -->    