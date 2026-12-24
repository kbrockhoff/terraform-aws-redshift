locals {
  # Short name of the parent module (repository name without the "terraform-aws-" prefix),
  # used to make deployer policy names unique per module, e.g. "vpc" or "s3backend"
  module_short_name = "redshift"

  policy_name_prefix = "${var.name_prefix}-${local.module_short_name}-deployer"

  # Static keys so for_each is known at plan time; one entry per policy document.
  # Split permissions into additional documents (e.g. network, iam) when one would
  # exceed the 6,144 character managed policy size limit.
  policy_documents = var.enabled ? {
    main       = data.aws_iam_policy_document.main[0].json
    operations = data.aws_iam_policy_document.operations[0].json
    workload   = data.aws_iam_policy_document.workload[0].json
  } : {}

  attach_to_role = var.enabled && var.iam_role_name != ""
}

locals {
  arn_prefix_regional = "arn:${var.partition}:%s:${var.region}:${var.account_id}"
  iam_prefix          = "arn:${var.partition}:iam::${var.account_id}"

  # Same derivation as the parent module
  namespace_name = var.name == null ? var.name_prefix : "${var.name_prefix}-${var.name}"
  glue_name      = lower(replace(local.namespace_name, "-", "_"))

  # Same role names as the parent (iam.tf, identity.tf). The namespace name is at most 48
  # characters (var.name validation), so only the scheduler role can need truncating.
  workload_role_arn      = "${local.iam_prefix}:role/${local.namespace_name}-workload"
  idc_role_arn           = "${local.iam_prefix}:role/${substr("${local.namespace_name}-idc", 0, 64)}"
  sql_executor_role_arn  = "${local.iam_prefix}:role/${local.namespace_name}-sql-executor"
  warehouse_ops_role_arn = "${local.iam_prefix}:role/${local.namespace_name}-warehouse-ops"
  scheduler_role_arn     = "${local.iam_prefix}:role/${substr("${local.namespace_name}-snapshot-scheduler", 0, 64)}"

  module_role_arns = concat(
    [local.workload_role_arn, local.sql_executor_role_arn, local.warehouse_ops_role_arn, local.scheduler_role_arn],
    var.idc_enabled ? [local.idc_role_arn] : [],
  )
  warehouse_role_arns = concat(
    [local.workload_role_arn], var.workload_role_additional_role_arns, var.idc_enabled ? [local.idc_role_arn] : [],
  )

  function_arns = [
    "${format(local.arn_prefix_regional, "lambda")}:function:${local.namespace_name}-sql-executor",
    "${format(local.arn_prefix_regional, "lambda")}:function:${local.namespace_name}-warehouse-ops",
  ]
}

