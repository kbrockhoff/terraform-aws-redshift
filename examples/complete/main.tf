# Main AWS provider - uses the current region. Assumes deployer_role_arn when set, as a CI/CD
# pipeline would.
provider "aws" {
  dynamic "assume_role" {
    for_each = var.deployer_role_arn == null ? [] : [var.deployer_role_arn]
    content {
      role_arn = assume_role.value
    }
  }
}

# Pricing provider - always uses us-east-1 where the AWS Pricing API is available
provider "aws" {
  alias  = "pricing"
  region = "us-east-1"

  dynamic "assume_role" {
    for_each = var.deployer_role_arn == null ? [] : [var.deployer_role_arn]
    content {
      role_arn = assume_role.value
    }
  }
}

# Fixtures provider - always the caller's credentials. The example's own fixtures (network
# lookups, hosted zone, S3 Tables, Lake Formation grants) are not part of the module, so the
# deployer policies do not cover them.
provider "aws" {
  alias = "fixtures"
}

# ----
# Network lookups for the example's own fixtures (the module does its own lookups)
# ----

data "aws_subnets" "private" {
  count    = var.enabled ? 1 : 0
  provider = aws.fixtures

  filter {
    name   = "tag:${var.networktags_name}"
    values = ["private"]
  }
}

data "aws_subnet" "first" {
  count    = var.enabled ? 1 : 0
  provider = aws.fixtures

  id = sort(data.aws_subnets.private[0].ids)[0]
}

data "aws_security_groups" "database" {
  count    = var.enabled ? 1 : 0
  provider = aws.fixtures

  filter {
    name   = "tag:${var.networktags_name}"
    values = ["database"]
  }
}

# ----
# Fixtures created by the example, not the module
# ----

# Private hosted zone for the stable name (skipped when dns_zone_id is supplied)
resource "aws_route53_zone" "example" {
  count    = local.dns_enabled && var.dns_zone_id == null ? 1 : 0
  provider = aws.fixtures

  name          = "${var.name_prefix}.redshift.internal"
  comment       = "Stable warehouse name for the complete example"
  force_destroy = true

  vpc {
    vpc_id = data.aws_subnet.first[0].vpc_id
  }

  tags = var.tags
}

# S3 Tables fixtures: a table bucket, a namespace and one Iceberg table. The account must have
# the S3 Tables integration with AWS analytics services enabled (see README).
resource "aws_s3tables_table_bucket" "example" {
  count    = local.s3tables_enabled ? 1 : 0
  provider = aws.fixtures

  name = "${var.name_prefix}-tables"
}

resource "aws_s3tables_namespace" "sales" {
  count    = local.s3tables_enabled ? 1 : 0
  provider = aws.fixtures

  namespace        = "sales"
  table_bucket_arn = aws_s3tables_table_bucket.example[0].arn
}

resource "aws_s3tables_table" "orders" {
  count    = local.s3tables_enabled ? 1 : 0
  provider = aws.fixtures

  name             = "orders"
  namespace        = aws_s3tables_namespace.sales[0].namespace
  table_bucket_arn = aws_s3tables_table_bucket.example[0].arn
  format           = "ICEBERG"

  metadata {
    iceberg {
      schema {
        field {
          name     = "order_id"
          type     = "long"
          required = true
        }
        field {
          name = "amount"
          type = "double"
        }
        field {
          name = "ordered_at"
          type = "timestamp"
        }
      }
    }
  }
}

locals {
  s3tables_enabled = var.enabled && var.s3tables_enabled
  dns_enabled      = var.enabled && var.stable_dns_enabled
  dns_zone_id      = var.dns_zone_id != null ? var.dns_zone_id : try(aws_route53_zone.example[0].zone_id, null)
}

module "main" {
  source = "../../"

  providers = {
    aws         = aws
    aws.pricing = aws.pricing
  }

  enabled                = var.enabled
  name_prefix            = var.name_prefix
  name                   = var.name
  tags                   = var.tags
  data_tags              = var.data_tags
  environment_type       = var.environment_type
  cost_estimation_config = var.cost_estimation_config
  networktags_name       = var.networktags_name
  encryption_config      = var.encryption_config
  monitoring_config      = var.monitoring_config
  alarms_config          = var.alarms_config

  # Price-performance target instead of a fixed base capacity
  serverless_config = {
    max_capacity = 64
    price_performance_target = {
      enabled = true
      level   = 50
    }
    config_parameters = {
      max_query_execution_time = "7200"
      require_ssl              = "true"
    }
  }

  usage_limits = [
    { amount = 64, period = "daily", breach_action = "log" },
    { amount = 1000, period = "monthly", breach_action = "emit-metric" },
  ]

  endpoint_access = {
    "${var.name_prefix}-ep" = {
      subnet_ids         = try(data.aws_subnets.private[0].ids, [])
      security_group_ids = try(data.aws_security_groups.database[0].ids, [])
    }
  }

  database_config = {
    db_name = "analytics"
    roles = merge({
      analyst = {
        grants = [
          { privileges = ["USAGE"], object_type = "schema", object_name = "public" },
          { privileges = ["SELECT"], object_type = "all_tables_in_schema", object_name = "public" },
        ]
      }
      etl = {
        member_of = ["analyst"]
        grants = [
          { privileges = ["CREATE", "USAGE"], object_type = "schema", object_name = "public" },
        ]
      }
    }, var.additional_database_roles)
    users = {
      report_reader = { roles = ["analyst"], connection_limit = 10 }
      etl_loader    = { roles = ["etl"] }
    }
    groups = {
      reporting = ["report_reader"]
    }
    datashares = {
      produce = {
        public_share = {
          schemas   = ["public"]
          consumers = var.datashare_consumer_account_id == null ? [] : [{ account_id = var.datashare_consumer_account_id }]
        }
      }
    }
  }

  backup_config = {
    schedules = [
      { label = "every-12h", cron = "0 0/12 * * ? *", retention_days = 7 },
      { label = "weekly", cron = "0 4 ? * SUN *", retention_days = 35 },
    ]
    final_snapshot      = true
    deletion_protection = var.deletion_protection
  }

  logging_config = {
    retention_days = 14
  }

  stable_dns_config = {
    enabled = local.dns_enabled
    zone_id = local.dns_zone_id
  }

  idc_config = {
    enabled             = var.idc_instance_arn != null
    instance_arn        = var.idc_instance_arn
    group_role_mappings = var.idc_group_role_mappings
  }

  catalog_config = {
    enabled             = var.catalog_enabled
    consumer_account_id = var.catalog_consumer_account_id
  }

  # References (not depends_on) order the fixtures first; depends_on on a module would defer
  # every data source inside it to apply time
  s3tables_config = {
    enabled = local.s3tables_enabled
    namespaces = local.s3tables_enabled ? [{
      table_bucket_arn = try(aws_s3tables_table_bucket.example[0].arn, "")
      namespace        = aws_s3tables_namespace.sales[0].namespace
      tables           = [aws_s3tables_table.orders[0].name]
      schema_name      = "sales_lake"
      grant_to_roles   = ["analyst"]
      # Set once the grants below exist; the module then creates the external schema
      lakeformation_granted = var.s3tables_lakeformation_granted
    }] : []
  }
}

# ----
# Lake Formation administrator's grants, made with the fixtures provider (the caller, a Lake
# Formation administrator) and never by the module or its deployer role. In practice these live
# in the Lake Formation administrator's own stack or change process. A first apply creates the
# workload role, the resource link and these grants; a second apply with
# s3tables_lakeformation_granted = true creates the external schema. Being outside the module,
# these grants are not covered by its deletion protection: a refused rename or destroy still
# revokes them here, which a separate administrator stack avoids.
# ----

resource "aws_lakeformation_permissions" "s3tables" {
  for_each = module.main.lakeformation_grants_required
  provider = aws.fixtures

  principal   = each.value.principal_arn
  permissions = each.value.permissions

  dynamic "database" {
    for_each = each.value.table_name == null && !each.value.table_wildcard ? [1] : []
    content {
      catalog_id = each.value.catalog_id
      name       = each.value.database_name
    }
  }

  dynamic "table" {
    for_each = each.value.table_name != null || each.value.table_wildcard ? [1] : []
    content {
      catalog_id    = each.value.catalog_id
      database_name = each.value.database_name
      name          = each.value.table_name
      wildcard      = each.value.table_wildcard ? true : null
    }
  }
}
