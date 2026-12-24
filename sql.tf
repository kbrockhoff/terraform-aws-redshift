# ----
# SQL execution (FR-016, FR-019, FR-021 to FR-025)
# data_api (default): a module Lambda reconciles the declaration through the Redshift Data API.
# provider / none: the same declaration is rendered to statements for the caller (rendered_sql).
# ----

data "archive_file" "sql_executor" {
  count = local.create_sql_executor ? 1 : 0

  type        = "zip"
  source_dir  = "${path.module}/functions/sql_executor"
  output_path = "${path.module}/.build/sql_executor.zip"
  excludes    = ["tests/**", ".pytest_cache/**", "**/__pycache__/**"]
}

resource "aws_lambda_function" "sql_executor" {
  count = local.create_sql_executor ? 1 : 0

  # checkov:skip=CKV_AWS_117:Calls only the public regional Data API; a VPC would add NAT cost and no isolation
  # checkov:skip=CKV_AWS_116:Invoked synchronously by Terraform, which receives every failure; a DLQ would never be read
  # checkov:skip=CKV_AWS_115:Runs only during terraform apply or destroy; concurrency is bounded by Terraform
  # checkov:skip=CKV_AWS_272:Code is packaged from this module at plan time; code signing is not used
  # checkov:skip=CKV_AWS_50:X-Ray adds cost and permissions for a function that runs only during applies

  function_name    = local.sql_executor_function_name
  description      = "Reconciles declared database objects in ${local.namespace_name} through the Data API"
  role             = aws_iam_role.sql_executor[0].arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "handler.handler"
  memory_size      = 256
  timeout          = 900
  filename         = data.archive_file.sql_executor[0].output_path
  source_code_hash = data.archive_file.sql_executor[0].output_base64sha256
  kms_key_arn      = local.kms_key_id_or_null

  environment {
    variables = {
      LOG_LEVEL = "INFO"
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.sql_executor[0].name
  }

  tags = merge(local.common_tags, {
    Name = local.sql_executor_function_name
  })

  depends_on = [aws_iam_role_policy.sql_executor]

  lifecycle {
    # The one-time bootstrap needs the Redshift-managed admin secret (research.md R2)
    precondition {
      condition     = local.manage_admin_password
      error_message = "sql_execution_config.method = \"data_api\" needs the Redshift-managed admin password for its one-time bootstrap. With admin_password set, use sql_execution_config.method = \"none\" (or \"provider\") and apply the rendered_sql output yourself."
    }
  }
}

resource "aws_lambda_invocation" "sql_reconcile" {
  count = local.create_sql_executor ? 1 : 0

  function_name   = aws_lambda_function.sql_executor[0].function_name
  lifecycle_scope = "CRUD"

  input = jsonencode({
    workgroup_name   = aws_redshiftserverless_workgroup.this[0].workgroup_name
    database         = aws_redshiftserverless_namespace.this[0].db_name
    admin_secret_arn = local.admin_secret_arn
    auth             = var.sql_execution_config.auth
    account_id       = local.account_id
    idc = {
      enabled             = local.idc_enabled
      provider_name       = local.idc_provider_name
      namespace           = var.idc_config.identity_namespace
      application_arn     = local.idc_enabled ? aws_redshift_idc_application.this[0].idc_managed_application_arn : null
      iam_role_arn        = local.idc_enabled ? aws_iam_role.idc[0].arn : null
      group_role_mappings = var.idc_config.group_role_mappings
    }
    declaration      = local.database_declaration
    declaration_hash = local.declaration_hash
  })

  depends_on = [
    aws_lambda_invocation.warehouse_ops,
    aws_iam_role_policy.sql_executor,
    aws_redshift_idc_application.this,
    aws_redshift_data_share_consumer_association.this,
    aws_lakeformation_permissions.s3tables_link,
    aws_lakeformation_permissions.s3tables_target_database,
    aws_lakeformation_permissions.s3tables_tables,
    aws_iam_role_policy.s3tables_read,
    # CREATE EXTERNAL SCHEMA reaches the Glue Data Catalog through the workgroup's VPC
    aws_vpc_security_group_egress_rule.s3tables_https,
  ]

  lifecycle {
    # Replaced with the namespace: the new namespace is bootstrapped and reconciled from scratch
    replace_triggered_by = [aws_redshiftserverless_namespace.this[0].namespace_id]
  }
}

# ----
# Rendered statements for method = "provider" or "none" (create statements, in dependency order).
# Identifiers are validated by the database_config variable, so plain quoting is safe here.
# ----

locals {
  render_sql = var.enabled && var.sql_execution_config.method != "data_api"

  # Identity Center: the identity provider, one role per mapped group ("<namespace>:<group>") and
  # its memberships, as the Data API executor renders them (functions/sql_executor/render.py)
  idc_group_roles = local.idc_enabled ? {
    for group, roles in var.idc_config.group_role_mappings :
    replace("${var.idc_config.identity_namespace}:${group}", "\"", "\"\"") => roles
  } : {}

  rendered_sql = local.render_sql ? concat(
    local.idc_enabled ? [format(
      "CREATE IDENTITY PROVIDER \"%s\" TYPE AWSIDC NAMESPACE '%s' APPLICATION_ARN '%s' IAM_ROLE '%s'",
      local.idc_provider_name,
      replace(var.idc_config.identity_namespace, "'", "''"),
      aws_redshift_idc_application.this[0].idc_managed_application_arn,
      aws_iam_role.idc[0].arn,
    )] : [],
    [for r in keys(var.database_config.roles) : "CREATE ROLE \"${r}\""],
    [for g in keys(local.idc_group_roles) : "CREATE ROLE \"${g}\""],
    flatten([for g, roles in local.idc_group_roles : [
      for r in roles : "GRANT ROLE \"${replace(r, "\"", "\"\"")}\" TO ROLE \"${g}\""
    ]]),
    flatten([for r, spec in var.database_config.roles : [
      for p in spec.member_of : "GRANT ROLE \"${p}\" TO ROLE \"${r}\""
    ]]),
    [for u, spec in var.database_config.users :
      "CREATE USER \"${u}\" PASSWORD DISABLE${spec.connection_limit == null ? "" : " CONNECTION LIMIT ${spec.connection_limit}"}"
    ],
    flatten([for u, spec in var.database_config.users : [
      for r in spec.roles : "GRANT ROLE \"${r}\" TO \"${u}\""
    ]]),
    [for g in keys(var.database_config.groups) : "CREATE GROUP \"${g}\""],
    flatten([for g, members in var.database_config.groups : [
      for m in members : "ALTER GROUP \"${g}\" ADD USER \"${m}\""
    ]]),
    [for s in local.database_declaration.s3tables_schemas :
      "CREATE EXTERNAL SCHEMA \"${s.schema}\" FROM DATA CATALOG DATABASE '${s.link_database}' IAM_ROLE default REGION '${s.region}' CATALOG_ID '${local.account_id}'"
    ],
    flatten([for share, spec in var.database_config.datashares.produce : concat(
      ["CREATE DATASHARE \"${share}\""],
      [for s in spec.schemas : "ALTER DATASHARE \"${share}\" ADD SCHEMA \"${s}\""],
      spec.tables == null ? [for s in spec.schemas : "ALTER DATASHARE \"${share}\" ADD ALL TABLES IN SCHEMA \"${s}\""] : [
        for t in spec.tables : "ALTER DATASHARE \"${share}\" ADD TABLE ${join(".", [for p in split(".", t) : "\"${p}\""])}"
      ],
      [for c in spec.consumers :
        c.namespace_id != null ? "GRANT USAGE ON DATASHARE \"${share}\" TO NAMESPACE '${c.namespace_id}'" : "GRANT USAGE ON DATASHARE \"${share}\" TO ACCOUNT '${c.account_id}'"
      ],
    )]),
    [for name, spec in var.database_config.datashares.consume :
      "CREATE DATABASE \"${spec.database_name}\" FROM DATASHARE \"${element(split("/", spec.producer_arn), 1)}\" OF${element(split(":", spec.producer_arn), 4) == local.account_id ? "" : " ACCOUNT '${element(split(":", spec.producer_arn), 4)}'"} NAMESPACE '${element(split("/", element(split(":", spec.producer_arn), 6)), 0)}'"
    ],
    flatten([for s in local.database_declaration.s3tables_schemas : [
      for r in s.grant_to_roles : "GRANT USAGE ON SCHEMA \"${s.schema}\" TO ROLE \"${r}\""
    ]]),
    flatten([for r, spec in var.database_config.roles : [
      for g in spec.grants : [
        for p in g.privileges : format("GRANT %s ON %s TO ROLE \"%s\"", upper(p), (
          g.object_type == "all_tables_in_schema" ? "ALL TABLES IN SCHEMA \"${g.object_name}\"" :
          "${upper(g.object_type)} ${join(".", [for part in split(".", g.object_name) : "\"${part}\""])}"
        ), r)
      ]
    ]]),
  ) : []
}
