"""Compute the statements that bring the warehouse in line with the declaration.

Only objects in the declaration or the ledger are ever considered (spec Clarifications Q2,
FR-022). Objects created by hand that the module never declared are invisible to it.

    create  declared, not present in the warehouse        -> create statement, add to ledger
    adopt   declared, already present, not in the ledger  -> add to ledger only
    repair  declared and in the ledger, but missing or drifted in the warehouse -> recreate or alter
    drop    in the ledger, no longer declared              -> drop statement (if present), remove
"""

from dataclasses import dataclass, field

from render import create_sql, drop_sql, ident, make_key, order_index

# Queries that list what exists, per object kind. Each returns rows of strings.
STATE_QUERIES = {
    "role": "select role_name from svv_roles",
    "user": "select usename, useconnlimit from pg_user_info",
    "user_role": "select user_name, role_name from svv_user_grants",
    "role_membership": "select role_name, granted_role_name from svv_role_grants",
    "group": "select groname from pg_group",
    "group_member": (
        "select g.groname, u.usename from pg_group g join pg_user u on u.usesysid = any(g.grolist)"
    ),
    "datashare": "select share_name from svv_datashares where share_type = 'OUTBOUND'",
    "datashare_object": (
        "select share_name, object_type, object_name from svv_datashare_objects where share_type = 'OUTBOUND'"
    ),
    "datashare_consumer": (
        "select share_name, consumer_account, consumer_namespace from svv_datashare_consumers"
    ),
    "consume_db": "select database_name from svv_redshift_databases where database_type = 'shared'",
    "s3t_schema": "select schemaname from svv_external_schemas",
    "idc_provider": "select name from svv_identity_providers",
}

# Kinds whose presence cannot be read cheaply. They are trusted while in the ledger; re-granting
# is harmless because GRANT is idempotent in Redshift.
LEDGER_TRUSTED = {"grant", "s3t_usage", "datashare_all", "idc_role"}


@dataclass
class Plan:
    statements: list = field(default_factory=list)  # [(key, sql, action)]
    ledger_add: list = field(default_factory=list)
    ledger_remove: list = field(default_factory=list)
    created: int = 0
    repaired: int = 0
    dropped: int = 0


def present_keys(query):
    """Read the warehouse and return ({key}, {user: connection_limit})."""
    keys, user_limits = set(), {}

    def rows(kind):
        return query(STATE_QUERIES[kind])

    for (name,) in rows("role"):
        keys.add(make_key("role", name))
        keys.add(make_key("idc_role", name))
    for name, limit in rows("user"):
        keys.add(make_key("user", name))
        user_limits[name] = None if limit in (None, "", "UNLIMITED") else int(limit)
    for user, role in rows("user_role"):
        keys.add(make_key("user_role", user, role))
    for role, granted in rows("role_membership"):
        keys.add(make_key("role_membership", role, granted))
    for (name,) in rows("group"):
        keys.add(make_key("group", name))
    for group, user in rows("group_member"):
        keys.add(make_key("group_member", group, user))
    for (name,) in rows("datashare"):
        keys.add(make_key("datashare", name))
    for share, obj_type, obj_name in rows("datashare_object"):
        if obj_type == "schema":
            keys.add(make_key("datashare_schema", share, obj_name))
        elif obj_type == "table":
            keys.add(make_key("datashare_table", share, obj_name))
    for share, account, namespace in rows("datashare_consumer"):
        if namespace:
            keys.add(make_key("datashare_consumer", share, "namespace", namespace))
        if account:
            keys.add(make_key("datashare_consumer", share, "account", account))
    for (name,) in rows("consume_db"):
        keys.add(make_key("consume_db", name))
    for (name,) in rows("s3t_schema"):
        keys.add(make_key("s3t_schema", name))
    for (name,) in rows("idc_provider"):
        keys.add(make_key("idc_provider", name))
    return keys, user_limits


def _kind(key):
    return key.split("|", 1)[0]


def _is_present(key, present, ledger):
    if _kind(key) in LEDGER_TRUSTED:
        return key in ledger
    return key in present


def plan(desired, ledger, present, user_limits):
    """desired: {key: attrs}; ledger: {key}; present: {key}; user_limits: {user: limit}."""
    result = Plan()

    for key in sorted(desired, key=lambda k: (order_index(k), k)):
        attrs = desired[key]
        in_ledger = key in ledger
        if not _is_present(key, present, ledger):
            result.statements.append((key, create_sql(key, attrs), "repair" if in_ledger else "create"))
            if in_ledger:
                result.repaired += 1
            else:
                result.created += 1
                result.ledger_add.append(key)
            continue
        if not in_ledger:
            result.ledger_add.append(key)  # adopt: declared and already there
        if _kind(key) == "user":
            user = key.split("|", 1)[1]
            want = attrs.get("connection_limit")
            if user_limits.get(user) != want:
                limit = "UNLIMITED" if want is None else str(int(want))
                result.statements.append((key, f"ALTER USER {ident(user)} CONNECTION LIMIT {limit}", "repair"))
                result.repaired += 1

    for key in sorted(ledger - desired.keys(), key=lambda k: (-order_index(k), k)):
        if _is_present(key, present, ledger):
            result.statements.append((key, drop_sql(key), "drop"))
            result.dropped += 1
        result.ledger_remove.append(key)

    return result


def plan_delete(ledger, present):
    """Drop everything the module owns, in reverse dependency order."""
    result = Plan()
    for key in sorted(ledger, key=lambda k: (-order_index(k), k)):
        if _is_present(key, present, ledger):
            result.statements.append((key, drop_sql(key), "drop"))
            result.dropped += 1
        result.ledger_remove.append(key)
    return result
