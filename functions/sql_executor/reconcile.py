"""Compute the statements that bring the warehouse in line with the declaration.

Only objects in the declaration or the ledger are ever considered (spec Clarifications Q2,
FR-022). Objects created by hand that the module never declared are invisible to it.

    create  declared, not present in the warehouse        -> create statement, add to ledger
    adopt   declared, already present, not in the ledger  -> add to ledger only
    repair  declared and in the ledger, but missing or drifted in the warehouse, or a ledger-trusted
            grant whose parent object is (re)created in this run -> recreate or alter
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
# is harmless because GRANT is idempotent in Redshift. (IdC roles are ordinary roles in svv_roles,
# so their presence is read.)
LEDGER_TRUSTED = {"grant", "s3t_usage", "datashare_all"}

# Kinds whose attributes the reconciler re-checks itself (users: CONNECTION LIMIT drift)
ATTRIBUTES_REPAIRED = {"user"}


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


def _parents(key):
    """Keys whose (re)creation silently discards this ledger-trusted object."""
    kind, *p = key.split("|")
    if kind == "grant":
        parents = [f"role|{p[0]}", f"idc_role|{p[0]}"]
        if p[1] == "datashare":
            parents.append(f"datashare|{p[2]}")
        elif p[1] in ("schema", "all_tables_in_schema"):
            parents.append(f"s3t_schema|{p[2]}")
        return parents
    if kind == "s3t_usage":
        return [f"s3t_schema|{p[0]}", f"role|{p[1]}", f"idc_role|{p[1]}"]
    if kind == "datashare_all":
        return [f"datashare|{p[0]}", f"datashare_schema|{p[0]}|{p[1]}"]
    return []


def _table_schema(key):
    """datashare_table|share|schema.table -> (share, schema)."""
    _, share, table = key.split("|", 2)
    return share, table.split(".", 1)[0]


def changed_attributes(previous, desired, ledger):
    """Ledger keys declared before and now whose attributes changed, which no statement can apply."""
    return sorted(
        key for key in desired.keys() & previous.keys() & ledger
        if _kind(key) not in ATTRIBUTES_REPAIRED and previous[key] != desired[key]
    )


def plan(desired, ledger, present, user_limits):
    """desired: {key: attrs}; ledger: {key}; present: {key}; user_limits: {user: limit}."""
    result = Plan()
    rebuilt = set()  # keys (re)created in this run

    # Switching a share's schema from ALL TABLES to listed tables: REMOVE ALL TABLES (in the drop
    # pass) would also remove the listed tables, so they are added after it instead
    all_dropped = {tuple(k.split("|")[1:]) for k in ledger - desired.keys() if _kind(k) == "datashare_all"}
    deferred = {}  # (share, schema) -> [datashare_table keys]

    def create(key, sql):
        in_ledger = key in ledger
        result.statements.append((key, sql, "repair" if in_ledger else "create"))
        rebuilt.add(key)
        if in_ledger:
            result.repaired += 1
        else:
            result.created += 1
            result.ledger_add.append(key)

    for key in sorted(desired, key=lambda k: (order_index(k), k)):
        attrs = desired[key]
        if _kind(key) == "datashare_table" and _table_schema(key) in all_dropped:
            deferred.setdefault(_table_schema(key), []).append(key)
            continue
        if not _is_present(key, present, ledger):
            create(key, create_sql(key, attrs))
            continue
        if _kind(key) in LEDGER_TRUSTED and rebuilt.intersection(_parents(key)):
            # the ledger row predates a parent recreated just now, which took this object with it
            create(key, create_sql(key, attrs))
            continue
        if key not in ledger:
            result.ledger_add.append(key)  # adopt: declared and already there
        if _kind(key) == "user":
            user = key.split("|", 1)[1]
            want = attrs.get("connection_limit")
            if user_limits.get(user) != want:
                limit = "UNLIMITED" if want is None else str(int(want))
                result.statements.append((key, f"ALTER USER {ident(user)} CONNECTION LIMIT {limit}", "repair"))
                result.repaired += 1

    for key in sorted(ledger - desired.keys(), key=lambda k: (-order_index(k), k)):
        kind = _kind(key)
        covered = kind == "datashare_table" and make_key("datashare_all", *_table_schema(key)) in desired
        if covered:
            pass  # switched to ALL TABLES: REMOVE TABLE would take it out of the share again
        elif _is_present(key, present, ledger):
            result.statements.append((key, drop_sql(key), "drop"))
            result.dropped += 1
        result.ledger_remove.append(key)
        if kind == "datashare_all":
            for table in deferred.pop(tuple(key.split("|")[1:]), []):
                create(table, create_sql(table, desired[table]))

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
