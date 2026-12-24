# ----
# Redshift Serverless namespace: databases, credentials, encryption, roles and audit logs
# (FR-001, FR-002, FR-013 to FR-015)
# ----

resource "aws_redshiftserverless_namespace" "this" {
  count = var.enabled ? 1 : 0

  namespace_name = local.namespace_name
  db_name        = var.database_config.db_name
  admin_username = var.database_config.admin_username

  # Default: Redshift generates and rotates the admin password in Secrets Manager.
  # Opt-out: a caller-supplied password is sent write-only and never stored in state.
  manage_admin_password            = local.manage_admin_password ? true : null
  admin_password_secret_kms_key_id = local.manage_admin_password ? local.admin_secret_kms_key_id : null
  admin_user_password_wo           = local.manage_admin_password ? null : var.admin_password
  admin_user_password_wo_version   = local.manage_admin_password ? null : var.admin_password_version

  kms_key_id           = local.kms_key_id_or_null
  iam_roles            = concat([aws_iam_role.workload[0].arn], var.workload_role_config.additional_role_arns)
  default_iam_role_arn = aws_iam_role.workload[0].arn
  log_exports          = var.logging_config.exports

  tags = merge(local.common_data_tags, {
    Name = local.namespace_name
  })

  # Log groups must exist first, or Redshift creates them with no retention or encryption
  depends_on = [aws_cloudwatch_log_group.audit]

  lifecycle {
    # Set only at creation (FR-002). Changing them later has no effect instead of replacing the
    # namespace and its data.
    ignore_changes = [db_name, admin_username]

    # A restore keeps the snapshot's admin credentials; a caller-supplied password would be
    # silently ignored
    precondition {
      condition     = local.manage_admin_password || var.backup_config.restore_from == null
      error_message = "admin_password cannot be combined with backup_config.restore_from: the restored warehouse keeps the snapshot's admin credentials, so the supplied password would be ignored. Remove admin_password and admin_password_version to restore with a Redshift-managed admin password. To use your own password, set it in a later apply, after removing restore_from."
    }
  }
}
