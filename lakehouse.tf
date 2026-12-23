# ----
# Read-only Amazon S3 Tables access (FR-021). Off by default.
# Redshift reads S3 Tables through a Glue resource link in this account's catalog that points at
# the s3tablescatalog namespace; Lake Formation grants the workload role DESCRIBE and SELECT only.
# The SQL executor then creates one external schema per namespace.
# ----

locals {
  s3tables_glue_prefix = "arn:${local.partition}:glue:${local.region}:${local.account_id}"
}

resource "aws_glue_catalog_database" "s3tables_link" {
  for_each = local.s3tables_namespaces

  name       = each.value.link_database
  catalog_id = local.account_id
  # Glue rejects a description on a resource link database

  target_database {
    catalog_id    = "${each.value.bucket_owner}:s3tablescatalog/${each.value.bucket_name}"
    database_name = each.value.namespace
    region        = each.value.bucket_region
  }

  tags = merge(local.common_tags, {
    Name = each.value.link_database
  })

  lifecycle {
    # Glue adds parameters and a federated_database block to the link after creation; updating
    # them back would need Lake Formation ALTER on the S3 Tables namespace
    ignore_changes = [parameters, federated_database]

    precondition {
      condition     = each.value.bucket_region == local.region
      error_message = "S3 Tables bucket ${each.value.table_bucket_arn} is in ${each.value.bucket_region}; it must be in the warehouse Region ${local.region}."
    }
  }
}

resource "aws_lakeformation_permissions" "s3tables_link" {
  for_each = local.s3tables_namespaces

  principal   = aws_iam_role.workload[0].arn
  permissions = ["DESCRIBE"]

  database {
    catalog_id = local.account_id
    name       = aws_glue_catalog_database.s3tables_link[each.key].name
  }
}

resource "aws_lakeformation_permissions" "s3tables_target_database" {
  for_each = local.s3tables_namespaces

  principal   = aws_iam_role.workload[0].arn
  permissions = ["DESCRIBE"]

  database {
    catalog_id = "${each.value.bucket_owner}:s3tablescatalog/${each.value.bucket_name}"
    name       = each.value.namespace
  }
}

resource "aws_lakeformation_permissions" "s3tables_tables" {
  for_each = merge([
    for schema, n in local.s3tables_namespaces : (
      n.tables == null ? { "${schema}/*" = merge(n, { table = null }) } :
      { for t in n.tables : "${schema}/${t}" => merge(n, { table = t }) }
    )
  ]...)

  principal   = aws_iam_role.workload[0].arn
  permissions = ["DESCRIBE", "SELECT"]

  table {
    catalog_id    = "${each.value.bucket_owner}:s3tablescatalog/${each.value.bucket_name}"
    database_name = each.value.namespace
    name          = each.value.table
    wildcard      = each.value.table == null ? true : null
  }
}

data "aws_iam_policy_document" "s3tables_read" {
  count = length(local.s3tables_namespaces) > 0 ? 1 : 0

  statement {
    sid     = "CatalogRead"
    actions = ["glue:GetCatalog", "glue:GetDatabase", "glue:GetDatabases", "glue:GetTable", "glue:GetTables"]
    resources = flatten([
      "${local.s3tables_glue_prefix}:catalog",
      "${local.s3tables_glue_prefix}:catalog/s3tablescatalog",
      [for n in values(local.s3tables_namespaces) : [
        "${local.s3tables_glue_prefix}:catalog/s3tablescatalog/${n.bucket_name}",
        "${local.s3tables_glue_prefix}:database/${n.link_database}",
        "${local.s3tables_glue_prefix}:table/${n.link_database}/*",
        "${local.s3tables_glue_prefix}:database/s3tablescatalog/${n.bucket_name}/${n.namespace}",
        "${local.s3tables_glue_prefix}:table/s3tablescatalog/${n.bucket_name}/${n.namespace}/*",
      ]],
    ])
  }

  statement {
    sid       = "LakeFormationDataAccess"
    actions   = ["lakeformation:GetDataAccess"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "s3tables_read" {
  count = length(local.s3tables_namespaces) > 0 ? 1 : 0

  name   = "s3tables-read"
  role   = aws_iam_role.workload[0].id
  policy = data.aws_iam_policy_document.s3tables_read[0].json
}
