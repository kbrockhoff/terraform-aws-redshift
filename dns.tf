# ----
# Optional stable DNS name (FR-032, FR-033). Off by default.
# The record follows the workgroup, so a replacement moves it in the same apply.
# ----

resource "aws_route53_record" "stable" {
  count = local.dns_enabled ? 1 : 0

  zone_id = var.stable_dns_config.zone_id
  name    = coalesce(var.stable_dns_config.record_name, local.namespace_name)
  type    = "CNAME"
  ttl     = var.stable_dns_config.ttl
  records = [aws_redshiftserverless_workgroup.this[0].endpoint[0].address]
}

# With a certificate for the stable name, TLS verifies against it instead of the AWS endpoint name
resource "aws_redshiftserverless_custom_domain_association" "this" {
  count = local.dns_enabled && var.stable_dns_config.certificate_arn != null ? 1 : 0

  workgroup_name                = aws_redshiftserverless_workgroup.this[0].workgroup_name
  custom_domain_name            = aws_route53_record.stable[0].fqdn
  custom_domain_certificate_arn = var.stable_dns_config.certificate_arn
}
