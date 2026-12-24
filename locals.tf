locals {
  # Snapshot schedules reused by several environment types (cron fields: min hour dom month dow year)
  daily_schedule_7 = [{ label = "daily", cron = "0 3 * * ? *", retention_days = 7 }]

  # Environment type configuration maps. "None" uses the individual *_config values, falling back
  # to Development-like settings for anything left null.
  environment_defaults = {
    None = {
      rpo_hours                     = null
      rto_hours                     = null
      monitoring_enabled            = var.monitoring_config.enabled
      alarms_enabled                = var.alarms_config.enabled
      kms_key_deletion_window_days  = var.encryption_config.kms_key_deletion_window_days
      base_capacity                 = 4
      max_capacity                  = 32
      usage_limits                  = []
      max_query_execution_time      = 3600
      snapshot_schedules            = []
      final_snapshot                = true
      final_snapshot_retention_days = 7
      deletion_protection           = false
      log_retention_days            = 7
      lambda_log_retention_days     = 7
      assumed_hours_per_month       = 20
    }
    Ephemeral = {
      rpo_hours                    = null
      rto_hours                    = 48
      monitoring_enabled           = false
      alarms_enabled               = false
      kms_key_deletion_window_days = 7 # Minimal window for ephemeral environments
      base_capacity                = 4
      max_capacity                 = 16
      usage_limits = [
        { usage_type = "serverless-compute", amount = 8, period = "daily", breach_action = "deactivate" }
      ]
      max_query_execution_time      = 3600
      snapshot_schedules            = []
      final_snapshot                = false
      final_snapshot_retention_days = 1
      deletion_protection           = false
      log_retention_days            = 7
      lambda_log_retention_days     = 7
      assumed_hours_per_month       = 20
    }
    Development = {
      rpo_hours                    = 24
      rto_hours                    = 48
      monitoring_enabled           = false
      alarms_enabled               = false
      kms_key_deletion_window_days = 7 # Short window for development
      base_capacity                = 4
      max_capacity                 = 32
      usage_limits = [
        { usage_type = "serverless-compute", amount = 24, period = "daily", breach_action = "deactivate" }
      ]
      max_query_execution_time      = 3600
      snapshot_schedules            = local.daily_schedule_7
      final_snapshot                = true
      final_snapshot_retention_days = 7
      deletion_protection           = false
      log_retention_days            = 7
      lambda_log_retention_days     = 7
      assumed_hours_per_month       = 20
    }
    Testing = {
      rpo_hours                    = 24
      rto_hours                    = 48
      monitoring_enabled           = false
      alarms_enabled               = false
      kms_key_deletion_window_days = 14 # Medium window for testing
      base_capacity                = 4
      max_capacity                 = 32
      usage_limits = [
        { usage_type = "serverless-compute", amount = 24, period = "daily", breach_action = "deactivate" }
      ]
      max_query_execution_time      = 3600
      snapshot_schedules            = local.daily_schedule_7
      final_snapshot                = true
      final_snapshot_retention_days = 7
      deletion_protection           = false
      log_retention_days            = 14
      lambda_log_retention_days     = 14
      assumed_hours_per_month       = 20
    }
    UAT = {
      rpo_hours                    = 12
      rto_hours                    = 24
      monitoring_enabled           = false
      alarms_enabled               = true
      kms_key_deletion_window_days = 14 # Medium window for UAT
      base_capacity                = 8
      max_capacity                 = 64
      usage_limits = [
        { usage_type = "serverless-compute", amount = 1000, period = "monthly", breach_action = "emit-metric" }
      ]
      max_query_execution_time = 14400
      snapshot_schedules = [
        { label = "every-12h", cron = "0 0/12 * * ? *", retention_days = 14 }
      ]
      final_snapshot                = true
      final_snapshot_retention_days = 30
      deletion_protection           = false
      log_retention_days            = 365
      lambda_log_retention_days     = 365
      assumed_hours_per_month       = 80
    }
    Production = {
      rpo_hours                    = 1
      rto_hours                    = 4
      monitoring_enabled           = true
      alarms_enabled               = true
      kms_key_deletion_window_days = 30 # Maximum window for production
      base_capacity                = 32
      max_capacity                 = 256
      usage_limits = [
        { usage_type = "serverless-compute", amount = 10000, period = "monthly", breach_action = "emit-metric" }
      ]
      max_query_execution_time = 14400
      snapshot_schedules = [
        { label = "hourly", cron = "0 * * * ? *", retention_days = 7 },
        { label = "daily", cron = "30 3 * * ? *", retention_days = 35 },
      ]
      final_snapshot                = true
      final_snapshot_retention_days = -1
      deletion_protection           = true
      log_retention_days            = 365
      lambda_log_retention_days     = 365
      assumed_hours_per_month       = 300
    }
    # MissionCritical is rejected by variable validation (FR-031); it returns with provisioned support.
  }

  # Apply environment defaults when environment_type is not "None"
  effective_config = var.environment_type == "None" ? (
    local.environment_defaults.None
    ) : (
    local.environment_defaults[var.environment_type]
  )

  # AWS account, partition, and region info
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  region     = data.aws_region.current.region
  dns_suffix = data.aws_partition.current.dns_suffix

  # Common tags for all resources including module metadata
  common_tags = merge(var.tags, {
    ModuleName    = "kbrockhoff/redshift/aws"
    ModuleVersion = local.module_version
    ModuleEnvType = var.environment_type
  })
  # Data tags take precedence over common tags
  common_data_tags = merge(local.common_tags, var.data_tags)

  name_prefix = var.name_prefix

  # KMS key logic - use provided key ID or create new one
  kms_key_id = var.enabled ? (
    var.encryption_config.create_kms_key ? aws_kms_key.main[0].arn : var.encryption_config.kms_key_id
  ) : ""

  kms_key_id_or_null = local.kms_key_id == "" ? null : local.kms_key_id

  # SNS topic logic - use provided topic ARN or create new one
  create_sns_topic = var.enabled && local.effective_config.alarms_enabled && var.alarms_config.create_sns_topic
  alarm_sns_topic_arn = var.enabled && local.effective_config.alarms_enabled ? (
    var.alarms_config.create_sns_topic ? aws_sns_topic.alarms[0].arn : var.alarms_config.sns_topic_arn
  ) : ""

  # ----
  # Warehouse naming and sizing (explicit *_config values win over environment defaults)
  # ----
  namespace_name = var.name == null ? var.name_prefix : "${var.name_prefix}-${var.name}"
  workgroup_name = local.namespace_name

  price_performance_enabled = try(var.serverless_config.price_performance_target.enabled, false)
  base_capacity = local.price_performance_enabled ? null : coalesce(
    var.serverless_config.base_capacity, local.effective_config.base_capacity
  )
  max_capacity = coalesce(
    var.serverless_config.max_capacity,
    max(local.effective_config.max_capacity, coalesce(local.base_capacity, 0))
  )
  usage_limits        = var.usage_limits != null ? var.usage_limits : local.effective_config.usage_limits
  usage_limits_by_key = { for i, l in local.usage_limits : tostring(i) => l }

  # The provider reports every workgroup parameter, so the full set is always sent (FR-005).
  config_parameters = merge({
    auto_mv                          = "true"
    datestyle                        = "ISO, MDY"
    enable_case_sensitive_identifier = "false"
    enable_user_activity_logging     = "true"
    max_query_execution_time         = tostring(local.effective_config.max_query_execution_time)
    query_group                      = "default"
    require_ssl                      = "true"
    search_path                      = "$user, public"
    use_fips_ssl                     = "false"
  }, var.serverless_config.config_parameters)

  # ----
  # Credentials
  # ----
  manage_admin_password   = var.admin_password_version == null
  admin_secret_kms_key_id = var.database_config.admin_secret_kms_key_id != null ? var.database_config.admin_secret_kms_key_id : local.kms_key_id_or_null

  # ----
  # Backup and recovery
  # ----
  snapshot_schedules = var.backup_config.schedules != null ? var.backup_config.schedules : local.effective_config.snapshot_schedules
  final_snapshot = (
    var.backup_config.final_snapshot != null ? var.backup_config.final_snapshot : local.effective_config.final_snapshot
  )
  final_snapshot_retention_days = coalesce(
    var.backup_config.final_snapshot_retention_days, local.effective_config.final_snapshot_retention_days
  )
  deletion_protection = (
    var.backup_config.deletion_protection != null ? var.backup_config.deletion_protection : local.effective_config.deletion_protection
  )

  # ----
  # Logging
  # ----
  log_retention_days        = coalesce(var.logging_config.retention_days, local.effective_config.log_retention_days)
  lambda_log_retention_days = local.effective_config.lambda_log_retention_days

  # ----
  # Feature flags
  # ----
  idc_enabled      = var.enabled && var.idc_config.enabled
  dns_enabled      = var.enabled && var.stable_dns_config.enabled
  s3tables_enabled = var.enabled && var.s3tables_config.enabled
  catalog_enabled  = var.enabled && var.catalog_config.enabled

  # S3 Tables: one Glue resource link per entry, exposed as one external schema. The link is named
  # from the entry's unique key (schema_name, or namespace), so two entries reading the same
  # namespace get separate links. Glue names are lowercase, with - and $ replaced by _.
  s3tables_namespaces = local.s3tables_enabled ? {
    for n in var.s3tables_config.namespaces : coalesce(n.schema_name, n.namespace) => merge(n, {
      bucket_name   = element(split("/", n.table_bucket_arn), 1)
      bucket_region = element(split(":", n.table_bucket_arn), 3)
      bucket_owner  = element(split(":", n.table_bucket_arn), 4)
      link_database = substr(lower(replace("${local.namespace_name}_${coalesce(n.schema_name, n.namespace)}", "/[-$]/", "_")), 0, 255)
    })
  } : {}

  # Everything the SQL executor reconciles (FR-016, FR-019, FR-021)
  database_declaration = {
    roles      = var.database_config.roles
    users      = var.database_config.users
    groups     = var.database_config.groups
    datashares = var.database_config.datashares
    # Only entries whose Lake Formation grants are in place: CREATE EXTERNAL SCHEMA fails without them
    s3tables_schemas = [
      for schema, n in local.s3tables_namespaces : {
        schema         = schema
        link_database  = n.link_database
        region         = local.region
        grant_to_roles = n.grant_to_roles
      } if n.lakeformation_granted
    ]
  }
  declaration_hash = sha256(jsonencode(local.database_declaration))
  has_declaration = (
    length(var.database_config.roles) + length(var.database_config.users) + length(var.database_config.groups) +
    length(var.database_config.datashares.produce) + length(var.database_config.datashares.consume) +
    length(local.database_declaration.s3tables_schemas) + length(var.idc_config.group_role_mappings)
  ) > 0 || local.idc_enabled

  sql_executor_function_name  = "${local.namespace_name}-sql-executor"
  warehouse_ops_function_name = "${local.namespace_name}-warehouse-ops"

  create_sql_executor  = var.enabled && var.sql_execution_config.method == "data_api" && local.has_declaration
  create_custom_domain = local.dns_enabled && var.stable_dns_config.certificate_arn != null
  # warehouse_ops also gates workgroup operations against the usage limits (see workgroup.tf),
  # so it exists whenever there is such an operation to protect
  create_warehouse_ops = var.enabled && (
    var.backup_config.restore_from != null ||
    length(local.snapshot_schedules) > 0 ||
    local.final_snapshot ||
    local.deletion_protection ||
    local.catalog_enabled ||
    length(var.endpoint_access) > 0 ||
    local.create_custom_domain ||
    length(var.backup_config.manual_snapshots) > 0
  )
}
