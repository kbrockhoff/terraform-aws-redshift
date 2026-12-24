# ----
# Data sharing and authentication profiles (FR-018, FR-019)
# Shares themselves are created by the SQL executor; these resources handle the cross-account
# authorization and association steps that need the Redshift control plane.
# ----

locals {
  # Only with the Data API executor, which creates the shares during apply. With method = "provider"
  # or "none" the caller creates them from rendered_sql after apply and then authorizes consumer
  # accounts itself (aws_redshift_data_share_authorization or the console).
  produced_share_authorizations = var.enabled && var.sql_execution_config.method == "data_api" ? merge([
    for share, spec in var.database_config.datashares.produce : {
      for c in spec.consumers : "${share}/${c.account_id}" => {
        share   = share
        account = c.account_id
      } if c.account_id != null && c.account_id != local.account_id
    }
  ]...) : {}

  consumed_share_associations = var.enabled ? {
    for name, spec in var.database_config.datashares.consume : name => spec
    if element(split(":", spec.producer_arn), 4) != local.account_id
  } : {}
}

resource "aws_redshift_data_share_authorization" "this" {
  for_each = local.produced_share_authorizations

  data_share_arn      = "arn:${local.partition}:redshift:${local.region}:${local.account_id}:datashare:${aws_redshiftserverless_namespace.this[0].namespace_id}/${each.value.share}"
  consumer_identifier = each.value.account

  # The share must exist before it can be authorized
  depends_on = [aws_lambda_invocation.sql_reconcile]
}

resource "aws_redshift_data_share_consumer_association" "this" {
  for_each = local.consumed_share_associations

  data_share_arn = each.value.producer_arn
  consumer_arn   = aws_redshiftserverless_namespace.this[0].arn
}

resource "aws_redshift_authentication_profile" "this" {
  for_each = var.enabled ? var.authentication_profiles : {}

  authentication_profile_name    = each.key
  authentication_profile_content = jsonencode(each.value)
}
