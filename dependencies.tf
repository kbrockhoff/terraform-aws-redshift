# AWS account, partition, and region data sources
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

# ----
# Network lookups (principles: Make Dependencies Explicit, NetworkTags exception)
# Used only when the caller does not supply IDs in network_config.
# ----

locals {
  lookup_subnets         = var.enabled && length(var.network_config.subnet_ids) == 0
  lookup_security_groups = var.enabled && length(var.network_config.security_group_ids) == 0
}

data "aws_subnets" "database" {
  count = local.lookup_subnets ? 1 : 0

  filter {
    name   = "tag:${var.networktags_name}"
    values = [var.network_config.subnet_networktag]
  }

  dynamic "filter" {
    for_each = var.network_config.vpc_id == null ? [] : [var.network_config.vpc_id]
    content {
      name   = "vpc-id"
      values = [filter.value]
    }
  }

  lifecycle {
    postcondition {
      condition     = length(self.ids) > 0
      error_message = "No subnets found tagged ${var.networktags_name} = ${var.network_config.subnet_networktag}. Tag at least three subnets in three Availability Zones, or set network_config.subnet_ids."
    }
  }
}

locals {
  subnet_ids = var.enabled ? (
    local.lookup_subnets ? sort(data.aws_subnets.database[0].ids) : var.network_config.subnet_ids
  ) : []
}

data "aws_subnet" "selected" {
  # Keyed by position: supplied subnet IDs may be unknown until apply (created in the same run)
  for_each = { for i, id in local.subnet_ids : tostring(i) => id }

  id = each.value
}

locals {
  subnet_azs = distinct([for s in values(data.aws_subnet.selected) : s.availability_zone])
  vpc_id = var.network_config.vpc_id != null ? var.network_config.vpc_id : try(
    one(distinct([for s in values(data.aws_subnet.selected) : s.vpc_id])), null
  )
}

data "aws_security_groups" "database" {
  count = local.lookup_security_groups ? 1 : 0

  filter {
    name   = "tag:${var.networktags_name}"
    values = [var.network_config.security_group_networktag]
  }

  dynamic "filter" {
    for_each = local.vpc_id == null ? [] : [local.vpc_id]
    content {
      name   = "vpc-id"
      values = [filter.value]
    }
  }

  lifecycle {
    postcondition {
      condition     = length(self.ids) > 0
      error_message = "No security groups found tagged ${var.networktags_name} = ${var.network_config.security_group_networktag}. Tag an existing security group, or set network_config.security_group_ids. The module never creates security groups."
    }
  }
}

locals {
  security_group_ids = var.enabled ? (
    local.lookup_security_groups ? sort(data.aws_security_groups.database[0].ids) : var.network_config.security_group_ids
  ) : []
}
