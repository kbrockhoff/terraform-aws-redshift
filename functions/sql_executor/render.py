"""Render a database declaration into managed objects with their create and drop SQL.

Every object the module manages has a stable key, "type|part|part...", stored in the ledger
(module_admin.managed_objects). The key alone is enough to render the drop statement, so objects
removed from the declaration can be dropped without the old declaration.
"""

import re

IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_$]{0,126}$")
# Role names may also be system roles (sys:superuser) or Identity Center roles (awsidc:Group Name)
ROLE_RE = re.compile(r"^[A-Za-z0-9_$:.@+\- ]{1,127}$")
SEP = "|"

# Creation order; drops run in reverse. Grants come last because they may reference any object.
ORDER = [
    "idc_provider",
    "role",
    "idc_role",
    "role_membership",
    "user",
    "user_role",
    "group",
    "group_member",
    "s3t_schema",
    "datashare",
    "datashare_schema",
    "datashare_table",
    "datashare_all",
    "datashare_consumer",
    "consume_db",
    "s3t_usage",
    "grant",
]

# Statements Redshift refuses inside a transaction block; they run on their own
NON_TRANSACTIONAL = {"idc_provider", "consume_db", "s3t_schema"}


class InvalidIdentifier(ValueError):
    pass


def ident(name):
    """Quote a validated identifier."""
    if not isinstance(name, str) or not IDENT_RE.match(name):
        raise InvalidIdentifier(f"invalid identifier: {name!r}")
    return f'"{name}"'


def role_ident(name):
    if not isinstance(name, str) or not ROLE_RE.match(name):
        raise InvalidIdentifier(f"invalid role name: {name!r}")
    return '"' + name.replace('"', '""') + '"'


def qualified(name):
    """Quote schema.table (or a single identifier)."""
    return ".".join(ident(part) for part in name.split("."))


def literal(value):
    if not isinstance(value, str) or "\x00" in value:
        raise InvalidIdentifier(f"invalid literal: {value!r}")
    return "'" + value.replace("'", "''") + "'"


def redact(sql):
    """Replace every string literal, so errors and logs never carry values such as passwords."""
    return re.sub(r"'(?:[^']|'')*'", "'***'", sql)


def make_key(kind, *parts):
    for part in parts:
        if SEP in str(part):
            raise InvalidIdentifier(f"{SEP!r} is not allowed in {part!r}")
    return SEP.join([kind, *[str(p) for p in parts]])


def split_key(key):
    kind, *parts = key.split(SEP)
    return kind, parts


# ----
# Grants
# ----

_GRANT_TARGETS = {
    "schema": lambda name: f"SCHEMA {qualified(name)}",
    "table": lambda name: f"TABLE {qualified(name)}",
    "all_tables_in_schema": lambda name: f"ALL TABLES IN SCHEMA {qualified(name)}",
    "database": lambda name: f"DATABASE {qualified(name)}",
    "datashare": lambda name: f"DATASHARE {qualified(name)}",
}
_PRIVILEGE_RE = re.compile(r"^[A-Z][A-Z ]{1,40}$")


def _privilege(priv):
    priv = priv.strip().upper()
    if not _PRIVILEGE_RE.match(priv):
        raise InvalidIdentifier(f"invalid privilege: {priv!r}")
    return priv


def _grant_target(object_type, object_name):
    if object_type not in _GRANT_TARGETS:
        raise InvalidIdentifier(f"invalid object_type: {object_type!r}")
    return _GRANT_TARGETS[object_type](object_name)


# ----
# Create and drop SQL from a key
# ----


def create_sql(key, attrs=None):
    attrs = attrs or {}
    kind, p = split_key(key)
    if kind == "idc_provider":
        return (
            f"CREATE IDENTITY PROVIDER {ident(p[0])} TYPE AWSIDC NAMESPACE {literal(attrs['namespace'])} "
            f"APPLICATION_ARN {literal(attrs['application_arn'])} IAM_ROLE {literal(attrs['iam_role_arn'])}"
        )
    if kind in ("role", "idc_role"):
        return f"CREATE ROLE {role_ident(p[0])}"
    if kind == "role_membership":
        return f"GRANT ROLE {role_ident(p[1])} TO ROLE {role_ident(p[0])}"
    if kind == "user":
        sql = f"CREATE USER {ident(p[0])} PASSWORD DISABLE"
        if attrs.get("connection_limit") is not None:
            sql += f" CONNECTION LIMIT {int(attrs['connection_limit'])}"
        return sql
    if kind == "user_role":
        return f"GRANT ROLE {role_ident(p[1])} TO {ident(p[0])}"
    if kind == "group":
        return f"CREATE GROUP {ident(p[0])}"
    if kind == "group_member":
        return f"ALTER GROUP {ident(p[0])} ADD USER {ident(p[1])}"
    if kind == "s3t_schema":
        return (
            f"CREATE EXTERNAL SCHEMA {ident(p[0])} FROM DATA CATALOG DATABASE {literal(attrs['link_database'])} "
            f"IAM_ROLE default REGION {literal(attrs['region'])} CATALOG_ID {literal(attrs['catalog_id'])}"
        )
    if kind == "s3t_usage":
        return f"GRANT USAGE ON SCHEMA {ident(p[0])} TO ROLE {role_ident(p[1])}"
    if kind == "datashare":
        return f"CREATE DATASHARE {ident(p[0])}"
    if kind == "datashare_schema":
        return f"ALTER DATASHARE {ident(p[0])} ADD SCHEMA {ident(p[1])}"
    if kind == "datashare_table":
        return f"ALTER DATASHARE {ident(p[0])} ADD TABLE {qualified(p[1])}"
    if kind == "datashare_all":
        return f"ALTER DATASHARE {ident(p[0])} ADD ALL TABLES IN SCHEMA {ident(p[1])}"
    if kind == "datashare_consumer":
        return f"GRANT USAGE ON DATASHARE {ident(p[0])} TO {_consumer(p[1], p[2])}"
    if kind == "consume_db":
        account = f" ACCOUNT {literal(attrs['producer_account'])}" if attrs.get("producer_account") else ""
        return (
            f"CREATE DATABASE {ident(p[0])} FROM DATASHARE {ident(attrs['share_name'])} OF{account} "
            f"NAMESPACE {literal(attrs['producer_namespace'])}"
        )
    if kind == "grant":
        return f"GRANT {_privilege(p[3])} ON {_grant_target(p[1], p[2])} TO ROLE {role_ident(p[0])}"
    raise ValueError(f"unknown object kind {kind!r}")


def drop_sql(key):
    kind, p = split_key(key)
    if kind == "idc_provider":
        return f"DROP IDENTITY PROVIDER {ident(p[0])} CASCADE"
    if kind in ("role", "idc_role"):
        return f"DROP ROLE {role_ident(p[0])} FORCE"
    if kind == "role_membership":
        return f"REVOKE ROLE {role_ident(p[1])} FROM ROLE {role_ident(p[0])}"
    if kind == "user":
        return f"DROP USER {ident(p[0])}"
    if kind == "user_role":
        return f"REVOKE ROLE {role_ident(p[1])} FROM {ident(p[0])}"
    if kind == "group":
        return f"DROP GROUP {ident(p[0])}"
    if kind == "group_member":
        return f"ALTER GROUP {ident(p[0])} DROP USER {ident(p[1])}"
    if kind == "s3t_schema":
        return f"DROP SCHEMA {ident(p[0])}"
    if kind == "s3t_usage":
        return f"REVOKE USAGE ON SCHEMA {ident(p[0])} FROM ROLE {role_ident(p[1])}"
    if kind == "datashare":
        return f"DROP DATASHARE {ident(p[0])}"
    if kind == "datashare_schema":
        return f"ALTER DATASHARE {ident(p[0])} REMOVE SCHEMA {ident(p[1])}"
    if kind == "datashare_table":
        return f"ALTER DATASHARE {ident(p[0])} REMOVE TABLE {qualified(p[1])}"
    if kind == "datashare_all":
        return f"ALTER DATASHARE {ident(p[0])} REMOVE ALL TABLES IN SCHEMA {ident(p[1])}"
    if kind == "datashare_consumer":
        return f"REVOKE USAGE ON DATASHARE {ident(p[0])} FROM {_consumer(p[1], p[2])}"
    if kind == "consume_db":
        return f"DROP DATABASE {ident(p[0])}"
    if kind == "grant":
        return f"REVOKE {_privilege(p[3])} ON {_grant_target(p[1], p[2])} FROM ROLE {role_ident(p[0])}"
    raise ValueError(f"unknown object kind {kind!r}")


def _consumer(kind, value):
    if kind == "namespace":
        return f"NAMESPACE {literal(value)}"
    if kind == "account":
        return f"ACCOUNT {literal(value)}"
    raise InvalidIdentifier(f"invalid consumer kind {kind!r}")


def is_transactional(key):
    return split_key(key)[0] not in NON_TRANSACTIONAL


def order_index(key):
    return ORDER.index(split_key(key)[0])


# ----
# Declaration → desired objects
# ----


def _parse_datashare_arn(arn):
    # arn:aws:redshift:<region>:<account>:datashare:<producer-namespace-id>/<share-name>
    match = re.match(r"^arn:[^:]+:redshift:[^:]*:(\d{12}):datashare:([^/]+)/(.+)$", arn or "")
    if not match:
        raise InvalidIdentifier(f"invalid datashare ARN: {arn!r}")
    return match.group(1), match.group(2), match.group(3)


def desired_objects(declaration, idc=None, account_id=None):
    """Return {key: attrs} for everything the declaration asks for, validating every name."""
    objects = {}
    declaration = declaration or {}
    idc = idc or {}

    def add(kind, *parts, **attrs):
        key = make_key(kind, *parts)
        create_sql(key, attrs)  # validates names now, before anything runs
        objects[key] = attrs

    if idc.get("enabled"):
        add("idc_provider", idc["provider_name"], namespace=idc["namespace"],
            application_arn=idc["application_arn"], iam_role_arn=idc["iam_role_arn"])
        for group, roles in (idc.get("group_role_mappings") or {}).items():
            idc_role = f"{idc['namespace']}:{group}"
            add("idc_role", idc_role)
            for role in roles:
                add("role_membership", idc_role, role)

    for role, spec in (declaration.get("roles") or {}).items():
        add("role", role)
        for parent in spec.get("member_of") or []:
            add("role_membership", role, parent)
        for grant in spec.get("grants") or []:
            for priv in grant["privileges"]:
                add("grant", role, grant["object_type"], grant["object_name"], _privilege(priv))

    for user, spec in (declaration.get("users") or {}).items():
        add("user", user, connection_limit=spec.get("connection_limit"))
        for role in spec.get("roles") or []:
            add("user_role", user, role)

    for group, members in (declaration.get("groups") or {}).items():
        add("group", group)
        for member in members:
            add("group_member", group, member)

    shares = declaration.get("datashares") or {}
    for share, spec in (shares.get("produce") or {}).items():
        add("datashare", share)
        for schema in spec["schemas"]:
            add("datashare_schema", share, schema)
            if spec.get("tables") is None:
                add("datashare_all", share, schema)
        for table in spec.get("tables") or []:
            add("datashare_table", share, table)
        for consumer in spec.get("consumers") or []:
            if consumer.get("namespace_id"):
                add("datashare_consumer", share, "namespace", consumer["namespace_id"])
            else:
                add("datashare_consumer", share, "account", consumer["account_id"])

    for database, spec in (shares.get("consume") or {}).items():
        account, namespace, share = _parse_datashare_arn(spec["producer_arn"])
        add("consume_db", spec["database_name"] if spec.get("database_name") else database,
            share_name=share, producer_namespace=namespace,
            producer_account=account if account != account_id else None)

    for schema in declaration.get("s3tables_schemas") or []:
        add("s3t_schema", schema["schema"], link_database=schema["link_database"],
            region=schema["region"], catalog_id=schema.get("catalog_id") or account_id)
        for role in schema.get("grant_to_roles") or []:
            add("s3t_usage", schema["schema"], role)

    return objects
