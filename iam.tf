# ----
# IAM roles (principles: Secure by Construction). All trust policies are limited to this account.
# ----

locals {
  # The namespace name is at most 48 characters (var.name validation), so these fit the 64-character
  # role name limit. Only the scheduler role can exceed it; truncated, it still starts with
  # "<namespace>-snapshot-sche", which no other role name shares.
  workload_role_name      = "${local.namespace_name}-workload"
  sql_executor_role_name  = "${local.namespace_name}-sql-executor"
  warehouse_ops_role_name = "${local.namespace_name}-warehouse-ops"
  scheduler_role_name     = substr("${local.namespace_name}-snapshot-scheduler", 0, 64)

  redshift_serverless_arn_prefix = "arn:${local.partition}:redshift-serverless:${local.region}:${local.account_id}"
  admin_secret_arn               = var.enabled && local.manage_admin_password ? aws_redshiftserverless_namespace.this[0].admin_password_secret_arn : null
}

data "aws_iam_policy_document" "lambda_trust" {
  count = var.enabled ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.${local.dns_suffix}"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

# ----
# Workload (default) role: assumed by the warehouse for COPY, UNLOAD and external data (FR-012).
# It has no permissions unless the caller grants them or S3 Tables access is enabled.
# ----

data "aws_iam_policy_document" "workload_trust" {
  count = var.enabled ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type = "Service"
      identifiers = [
        "redshift.${local.dns_suffix}",
        "redshift-serverless.${local.dns_suffix}",
      ]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "workload" {
  count = var.enabled ? 1 : 0

  name                 = local.workload_role_name
  description          = "Default role assumed by Redshift Serverless namespace ${local.namespace_name}"
  assume_role_policy   = data.aws_iam_policy_document.workload_trust[0].json
  permissions_boundary = var.workload_role_config.permissions_boundary

  tags = merge(local.common_tags, {
    Name = local.workload_role_name
  })
}

resource "aws_iam_role_policy_attachment" "workload" {
  for_each = var.enabled ? var.workload_role_config.policy_arns : toset([])

  role       = aws_iam_role.workload[0].name
  policy_arn = each.value
}

data "aws_iam_policy_document" "workload_inline" {
  count = var.enabled && length(var.workload_role_config.source_policy_documents) > 0 ? 1 : 0

  source_policy_documents = var.workload_role_config.source_policy_documents
}

resource "aws_iam_role_policy" "workload_inline" {
  count = var.enabled && length(var.workload_role_config.source_policy_documents) > 0 ? 1 : 0

  name   = "caller-supplied"
  role   = aws_iam_role.workload[0].id
  policy = data.aws_iam_policy_document.workload_inline[0].json
}

# ----
# SQL executor role (research.md R2). Tagged RedshiftDbRoles = module_admin so IAM-authenticated
# Data API sessions get the module_admin database role created by the one-time bootstrap.
# ----

data "aws_iam_policy_document" "sql_executor" {
  count = local.create_sql_executor ? 1 : 0

  statement {
    sid       = "DataApiExecute"
    actions   = ["redshift-data:BatchExecuteStatement", "redshift-data:ExecuteStatement"]
    resources = [aws_redshiftserverless_workgroup.this[0].arn]
  }

  statement {
    sid = "DataApiOwnStatements"
    actions = [
      "redshift-data:CancelStatement",
      "redshift-data:DescribeStatement",
      "redshift-data:GetStatementResult",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "redshift-data:statement-owner-iam-userid"
      values   = ["$${aws:userid}"]
    }
  }

  statement {
    sid       = "TemporaryCredentials"
    actions   = ["redshift-serverless:GetCredentials", "redshift-serverless:GetWorkgroup"]
    resources = [aws_redshiftserverless_workgroup.this[0].arn]
  }

  dynamic "statement" {
    for_each = local.admin_secret_arn == null ? [] : [local.admin_secret_arn]
    content {
      sid       = "BootstrapAdminSecret"
      actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      resources = [statement.value]
    }
  }

  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.sql_executor[0].arn}:*"]
  }

  dynamic "statement" {
    for_each = distinct(compact([local.kms_key_id_or_null, local.admin_secret_kms_key_id]))
    content {
      sid       = "Decrypt${statement.key}"
      actions   = ["kms:Decrypt", "kms:DescribeKey"]
      resources = [statement.value]
    }
  }
}

resource "aws_iam_role" "sql_executor" {
  count = local.create_sql_executor ? 1 : 0

  name               = local.sql_executor_role_name
  description        = "Reconciles declared database objects in ${local.namespace_name} through the Data API"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust[0].json

  tags = merge(local.common_tags, {
    Name            = local.sql_executor_role_name
    RedshiftDbRoles = "module_admin"
  })
}

resource "aws_iam_role_policy" "sql_executor" {
  count = local.create_sql_executor ? 1 : 0

  name   = "sql-executor"
  role   = aws_iam_role.sql_executor[0].id
  policy = data.aws_iam_policy_document.sql_executor[0].json
}

# ----
# Warehouse operations role (restore, snapshot schedules, final snapshot, catalog registration)
# ----

data "aws_iam_policy_document" "warehouse_ops" {
  count = local.create_warehouse_ops ? 1 : 0

  statement {
    sid = "NamespaceOperations"
    actions = [
      "redshift-serverless:CreateSnapshot",
      "redshift-serverless:GetNamespace",
      "redshift-serverless:GetRecoveryPoint",
      "redshift-serverless:GetSnapshot",
      "redshift-serverless:GetWorkgroup",
      "redshift-serverless:RestoreFromRecoveryPoint",
      "redshift-serverless:RestoreFromSnapshot",
      "redshift-serverless:ListTagsForResource",
      "redshift-serverless:TagResource",
      "redshift-serverless:UpdateNamespace",
      "redshift-serverless:CreateScheduledAction",
    ]
    resources = compact([
      aws_redshiftserverless_namespace.this[0].arn,
      aws_redshiftserverless_workgroup.this[0].arn,
      "${local.redshift_serverless_arn_prefix}:snapshot/*",
      "${local.redshift_serverless_arn_prefix}:recoverypoint/*",
      try(var.backup_config.restore_from.snapshot_arn, null),
    ])
  }

  # Scheduled actions have no resource-level permissions except create (on the namespace)
  statement {
    sid = "ScheduledActions"
    actions = [
      "redshift-serverless:DeleteScheduledAction",
      "redshift-serverless:GetScheduledAction",
      "redshift-serverless:ListScheduledActions",
      "redshift-serverless:UpdateScheduledAction",
    ]
    resources = ["*"]
  }

  statement {
    sid     = "ListSnapshotsAndRecoveryPoints"
    actions = ["redshift-serverless:ListRecoveryPoints", "redshift-serverless:ListSnapshots"]
    resources = [
      "arn:${local.partition}:redshift-serverless:${local.region}:${local.account_id}:recoverypoint/*",
      "arn:${local.partition}:redshift-serverless:${local.region}:${local.account_id}:snapshot/*",
    ]
  }

  # Restoring with a managed admin password lets Redshift recreate the admin secret
  statement {
    sid = "ManagedAdminSecret"
    actions = [
      "secretsmanager:CreateSecret",
      "secretsmanager:DescribeSecret",
      "secretsmanager:PutSecretValue",
      "secretsmanager:RotateSecret",
      "secretsmanager:TagResource",
      "secretsmanager:UpdateSecret",
    ]
    resources = ["arn:${local.partition}:secretsmanager:${local.region}:${local.account_id}:secret:redshift!*"]
  }

  statement {
    sid       = "RandomPassword"
    actions   = ["secretsmanager:GetRandomPassword"]
    resources = ["*"]
  }

  dynamic "statement" {
    for_each = can(regex(":redshift:", try(var.backup_config.restore_from.snapshot_arn, ""))) ? [1] : []
    content {
      sid       = "ProvisionedSnapshotSource"
      actions   = ["redshift:DescribeClusterSnapshots"]
      resources = [var.backup_config.restore_from.snapshot_arn]
    }
  }

  dynamic "statement" {
    for_each = local.catalog_enabled ? [1] : []
    content {
      sid       = "CatalogRegistration"
      actions   = ["redshift:RegisterNamespace", "redshift:DeregisterNamespace"]
      resources = ["*"]
    }
  }

  dynamic "statement" {
    for_each = length(local.snapshot_schedules) > 0 ? [1] : []
    content {
      sid       = "PassSchedulerRole"
      actions   = ["iam:PassRole"]
      resources = [aws_iam_role.snapshot_scheduler[0].arn]
      condition {
        test     = "StringEquals"
        variable = "iam:PassedToService"
        # CreateScheduledAction passes the role to Redshift Serverless, which hands it to its
        # scheduler (the role trusts scheduler.redshift)
        values = ["redshift-serverless.${local.dns_suffix}"]
      }
    }
  }

  # After a restore, UpdateNamespace reattaches the module's IAM roles (iamRoles and
  # defaultIamRoleArn), which passes them to Redshift Serverless
  statement {
    sid       = "PassNamespaceRoles"
    actions   = ["iam:PassRole"]
    resources = concat([aws_iam_role.workload[0].arn], var.workload_role_config.additional_role_arns)
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["redshift-serverless.${local.dns_suffix}"]
    }
  }

  statement {
    sid = "Logs"
    # FilterLogEvents finds the function's own restore_started marker, so a retried create
    # resumes a restore instead of starting it twice
    actions   = ["logs:CreateLogStream", "logs:FilterLogEvents", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.warehouse_ops[0].arn}:*"]
  }

  dynamic "statement" {
    for_each = local.kms_key_id_or_null == null ? [] : [local.kms_key_id_or_null]
    content {
      sid       = "Key"
      actions   = ["kms:CreateGrant", "kms:Decrypt", "kms:DescribeKey", "kms:Encrypt", "kms:GenerateDataKey*", "kms:ReEncrypt*"]
      resources = [statement.value]
    }
  }
}

resource "aws_iam_role" "warehouse_ops" {
  count = local.create_warehouse_ops ? 1 : 0

  name               = local.warehouse_ops_role_name
  description        = "Restores, snapshots and registers Redshift Serverless namespace ${local.namespace_name}"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust[0].json

  tags = merge(local.common_tags, {
    Name = local.warehouse_ops_role_name
  })
}

resource "aws_iam_role_policy" "warehouse_ops" {
  count = local.create_warehouse_ops ? 1 : 0

  name   = "warehouse-ops"
  role   = aws_iam_role.warehouse_ops[0].id
  policy = data.aws_iam_policy_document.warehouse_ops[0].json
}

# ----
# Snapshot scheduler role: runs the native scheduled snapshot actions (research.md R6)
# ----

data "aws_iam_policy_document" "scheduler_trust" {
  count = local.create_warehouse_ops && length(local.snapshot_schedules) > 0 ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    # Redshift validates this role when the scheduled action is created and rejects it ("must
    # delegate access to Amazon Redshift scheduler") when the trust carries a source condition;
    # the console's "Redshift - Scheduler" role trusts both principals below
    principals {
      type        = "Service"
      identifiers = ["redshift.${local.dns_suffix}", "scheduler.redshift.${local.dns_suffix}"]
    }
  }
}

data "aws_iam_policy_document" "snapshot_scheduler" {
  count = local.create_warehouse_ops && length(local.snapshot_schedules) > 0 ? 1 : 0

  statement {
    actions = ["redshift-serverless:CreateSnapshot", "redshift-serverless:TagResource"]
    resources = [
      aws_redshiftserverless_namespace.this[0].arn,
      "${local.redshift_serverless_arn_prefix}:snapshot/*",
    ]
  }
}

resource "aws_iam_role" "snapshot_scheduler" {
  count = local.create_warehouse_ops && length(local.snapshot_schedules) > 0 ? 1 : 0

  name               = local.scheduler_role_name
  description        = "Takes scheduled snapshots of Redshift Serverless namespace ${local.namespace_name}"
  assume_role_policy = data.aws_iam_policy_document.scheduler_trust[0].json

  tags = merge(local.common_tags, {
    Name = local.scheduler_role_name
  })
}

resource "aws_iam_role_policy" "snapshot_scheduler" {
  count = local.create_warehouse_ops && length(local.snapshot_schedules) > 0 ? 1 : 0

  name   = "create-snapshot"
  role   = aws_iam_role.snapshot_scheduler[0].id
  policy = data.aws_iam_policy_document.snapshot_scheduler[0].json
}

# Restoring a snapshot encrypted with another key (from another deployment, a provisioned cluster
# or another account) needs that key, used only through Redshift. A separate policy built from
# inputs alone, so the grant is visible at plan time.
data "aws_iam_policy_document" "restore_source_key" {
  count = local.create_warehouse_ops && try(var.backup_config.restore_from.kms_key_arn, null) != null ? 1 : 0

  statement {
    sid       = "RestoreSourceKey"
    actions   = ["kms:CreateGrant", "kms:Decrypt", "kms:DescribeKey", "kms:GenerateDataKey*", "kms:ReEncrypt*"]
    resources = [var.backup_config.restore_from.kms_key_arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["redshift-serverless.${local.region}.${local.dns_suffix}", "redshift.${local.region}.${local.dns_suffix}"]
    }
  }
}

resource "aws_iam_role_policy" "restore_source_key" {
  count = length(data.aws_iam_policy_document.restore_source_key)

  name   = "restore-source-key"
  role   = aws_iam_role.warehouse_ops[0].id
  policy = data.aws_iam_policy_document.restore_source_key[0].json
}
