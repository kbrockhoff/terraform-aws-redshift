import reconcile
import render

DECLARATION = {
    "roles": {"analyst": {"member_of": [], "grants": [
        {"privileges": ["SELECT"], "object_type": "all_tables_in_schema", "object_name": "sales"}]}},
    "users": {"alice": {"roles": ["analyst"], "connection_limit": None}},
    "groups": {},
    "datashares": {},
}


def desired(declaration=DECLARATION):
    return render.desired_objects(declaration)


def test_fresh_warehouse_creates_everything_in_dependency_order():
    result = reconcile.plan(desired(), ledger=set(), present=set(), user_limits={})
    kinds = [key.split("|")[0] for key, _, _ in result.statements]
    assert kinds == ["role", "user", "user_role", "grant"]
    assert result.created == 4 and result.repaired == 0 and result.dropped == 0
    assert set(result.ledger_add) == set(desired())


def test_converged_warehouse_runs_nothing():
    want = desired()
    present = set(want) - {"grant|analyst|all_tables_in_schema|sales|SELECT"}
    result = reconcile.plan(want, ledger=set(want), present=present, user_limits={"alice": None})
    assert result.statements == []
    assert result.ledger_add == [] and result.ledger_remove == []


def test_declared_object_removed_by_hand_is_repaired():
    want = desired()
    present = {"role|analyst", "user|alice"}  # someone revoked alice's role
    result = reconcile.plan(want, ledger=set(want), present=present, user_limits={"alice": None})
    assert [(k, a) for k, _, a in result.statements] == [("user_role|alice|analyst", "repair")]
    assert result.repaired == 1


def test_connection_limit_drift_is_repaired():
    want = desired({"users": {"alice": {"roles": [], "connection_limit": 5}}})
    result = reconcile.plan(want, ledger=set(want), present=set(want), user_limits={"alice": None})
    assert [sql for _, sql, _ in result.statements] == ['ALTER USER "alice" CONNECTION LIMIT 5']


def test_objects_removed_from_declaration_are_dropped_in_reverse_order():
    ledger = set(desired())
    present = ledger | {"user|bob", "role|hand_made"}
    result = reconcile.plan({}, ledger=ledger, present=present, user_limits={})
    kinds = [key.split("|")[0] for key, _, _ in result.statements]
    assert kinds == ["grant", "user_role", "user", "role"]
    assert result.dropped == 4


def test_undeclared_objects_are_never_touched():
    present = {"user|bob", "role|hand_made", "user_role|bob|hand_made"}
    result = reconcile.plan(desired(), ledger=set(), present=present, user_limits={"bob": 3})
    touched = {key for key, _, _ in result.statements} | set(result.ledger_remove)
    assert not touched & present


def test_existing_declared_object_is_adopted_without_recreating():
    result = reconcile.plan(desired(), ledger=set(), present={"role|analyst"}, user_limits={})
    assert "role|analyst" in result.ledger_add
    assert "role|analyst" not in {key for key, _, _ in result.statements}


def test_delete_drops_ledger_objects_only():
    ledger = set(desired())
    result = reconcile.plan_delete(ledger, present=ledger | {"user|bob"})
    assert {key for key, _, _ in result.statements} == ledger
    assert result.statements[-1][0] == "role|analyst"


def test_present_keys_maps_system_views():
    answers = {
        "role": [["analyst"]], "user": [["alice", "UNLIMITED"], ["bob", "3"]],
        "user_role": [["alice", "analyst"]], "role_membership": [], "group": [["etl"]],
        "group_member": [["etl", "alice"]], "datashare": [["s1"]],
        "datashare_object": [["s1", "schema", "sales"], ["s1", "table", "sales.orders"]],
        "datashare_consumer": [["s1", "444455556666", None]], "consume_db": [], "s3t_schema": [["lake"]],
        "idc_provider": [],
    }
    by_sql = {sql: answers[kind] for kind, sql in reconcile.STATE_QUERIES.items()}
    keys, limits = reconcile.present_keys(lambda sql: by_sql[sql])
    assert {"user|alice", "user_role|alice|analyst", "group_member|etl|alice", "datashare_schema|s1|sales",
            "datashare_table|s1|sales.orders", "datashare_consumer|s1|account|444455556666",
            "s3t_schema|lake"} <= keys
    assert limits == {"alice": None, "bob": 3}


def test_scale_500_users_200_roles_50_shares_reconciles_in_one_pass():
    roles = {f"role_{i}": {"member_of": [], "grants": [
        {"privileges": ["SELECT"], "object_type": "schema", "object_name": f"s{i % 10}"}]} for i in range(200)}
    users = {f"user_{i}": {"roles": [f"role_{i % 200}"], "connection_limit": None} for i in range(500)}
    shares = {f"share_{i}": {"schemas": [f"s{i % 10}"], "tables": None,
                             "consumers": [{"account_id": "444455556666"}]} for i in range(50)}
    want = desired({"roles": roles, "users": users, "datashares": {"produce": shares}})

    result = reconcile.plan(want, ledger=set(), present=set(), user_limits={})

    keys = [key for key, _, _ in result.statements]
    assert len(keys) == len(set(keys)) == len(want)
    positions = [render.order_index(k) for k in keys]
    assert positions == sorted(positions)
    assert result.created == len(want)
