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


def _actions(result):
    return [(k, a) for k, _, a in result.statements]


def test_idc_role_presence_is_read_not_trusted_from_the_ledger():
    want = render.desired_objects({}, idc={"enabled": True, "provider_name": "idc", "namespace": "awsidc",
                                           "application_arn": "arn:app", "iam_role_arn": "arn:role",
                                           "group_role_mappings": {"Analysts": []}})
    # dropped by hand while in the ledger: recreated
    result = reconcile.plan(want, ledger=set(want), present={"idc_provider|idc"}, user_limits={})
    assert _actions(result) == [("idc_role|awsidc:Analysts", "repair")]
    # already there but not in the ledger: adopted, not created again
    present = {"idc_provider|idc", "idc_role|awsidc:Analysts", "role|awsidc:Analysts"}
    result = reconcile.plan(want, ledger={"idc_provider|idc"}, present=present, user_limits={})
    assert result.statements == [] and result.ledger_add == ["idc_role|awsidc:Analysts"]


def test_recreated_role_reissues_its_ledger_trusted_grants():
    want = desired()
    grant = "grant|analyst|all_tables_in_schema|sales|SELECT"
    present = {"user|alice"}  # role dropped by hand (FORCE also revoked it from alice)
    result = reconcile.plan(want, ledger=set(want), present=present, user_limits={"alice": None})
    assert _actions(result) == [("role|analyst", "repair"), ("user_role|alice|analyst", "repair"),
                                (grant, "repair")]
    assert result.ledger_add == []


def test_recreated_parents_reissue_s3t_usage_and_datashare_all():
    want = render.desired_objects({
        "roles": {"analyst": {}},
        "s3tables_schemas": [{"schema": "lake", "link_database": "db", "region": "us-east-1",
                              "catalog_id": "111122223333", "grant_to_roles": ["analyst"]}],
        "datashares": {"produce": {"s1": {"schemas": ["sales"], "tables": None, "consumers": []}}},
    })
    present = {"role|analyst", "idc_role|analyst"}  # schema and share dropped by hand
    result = reconcile.plan(want, ledger=set(want), present=present, user_limits={})
    assert {k for k, _, a in result.statements if a == "repair"} == {
        "s3t_schema|lake", "s3t_usage|lake|analyst", "datashare|s1", "datashare_schema|s1|sales",
        "datashare_all|s1|sales"}
    # nothing recreated: the ledger-trusted objects are left alone
    present = set(want) - {"s3t_usage|lake|analyst", "datashare_all|s1|sales"} | {"idc_role|analyst"}
    assert reconcile.plan(want, ledger=set(want), present=present, user_limits={}).statements == []


def test_changed_attributes_ignores_users_and_unmanaged_keys():
    prev = {"s3t_schema|lake": {"region": "us-east-1"}, "user|alice": {"connection_limit": None},
            "consume_db|c": {"share_name": "a"}}
    now = {"s3t_schema|lake": {"region": "us-west-2"}, "user|alice": {"connection_limit": 3},
           "consume_db|c": {"share_name": "b"}}
    assert reconcile.changed_attributes(prev, now, ledger={"s3t_schema|lake", "user|alice"}) == ["s3t_schema|lake"]


def _share(tables):
    return render.desired_objects({"datashares": {"produce": {"s1": {
        "schemas": ["sales"], "tables": tables, "consumers": []}}}})


def test_switching_share_from_all_tables_to_listed_tables_keeps_the_listed_tables():
    before, after = _share(None), _share(["sales.orders"])
    # svv_datashare_objects lists every table while ALL TABLES is on
    present = {"datashare|s1", "datashare_schema|s1|sales", "datashare_table|s1|sales.orders",
               "datashare_table|s1|sales.items"}
    result = reconcile.plan(after, ledger=set(before), present=present, user_limits={})
    assert [sql for _, sql, _ in result.statements] == [
        'ALTER DATASHARE "s1" REMOVE ALL TABLES IN SCHEMA "sales"',
        'ALTER DATASHARE "s1" ADD TABLE "sales"."orders"']
    assert _actions(result)[1] == ("datashare_table|s1|sales.orders", "create")
    assert result.ledger_add == ["datashare_table|s1|sales.orders"]
    assert result.ledger_remove == ["datashare_all|s1|sales"]


def test_switching_share_from_listed_tables_to_all_tables_keeps_every_table():
    before, after = _share(["sales.orders"]), _share(None)
    present = {"datashare|s1", "datashare_schema|s1|sales", "datashare_table|s1|sales.orders"}
    result = reconcile.plan(after, ledger=set(before), present=present, user_limits={})
    assert [sql for _, sql, _ in result.statements] == [
        'ALTER DATASHARE "s1" ADD ALL TABLES IN SCHEMA "sales"']
    assert result.ledger_remove == ["datashare_table|s1|sales.orders"] and result.dropped == 0
