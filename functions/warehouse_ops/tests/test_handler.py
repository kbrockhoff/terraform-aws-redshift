from datetime import datetime, timezone

import boto3
import pytest
from botocore.stub import ANY, Stubber

import handler

NS = "acme-dev"
WG = "acme-dev"
ROLE = "arn:aws:iam::111122223333:role/acme-dev-snapshot-scheduler"
KEY = "arn:aws:kms:us-east-1:111122223333:key/abcd"
WORKLOAD = "arn:aws:iam::111122223333:role/acme-dev-workload"
NOW = datetime(2026, 12, 22, 10, 30, 0, tzinfo=timezone.utc)
NS_ID = "0b6e1d2c-3f4a-4b5c-8d9e-0123456789ab"
NS_CREATED = datetime(2026, 12, 22, 10, 0, 0, tzinfo=timezone.utc)
LOG_GROUP = f"/aws/lambda/{NS}-warehouse-ops"


def no_sleep(_):
    return None


@pytest.fixture
def clients():
    rs = boto3.client("redshift-serverless", region_name="us-east-1")
    redshift = boto3.client("redshift", region_name="us-east-1")
    with Stubber(rs) as rs_stub, Stubber(redshift) as rd_stub:
        yield rs, rs_stub, redshift, rd_stub
        rs_stub.assert_no_pending_responses()
        rd_stub.assert_no_pending_responses()


@pytest.fixture
def logs_client(monkeypatch):
    monkeypatch.setenv("AWS_LAMBDA_LOG_GROUP_NAME", LOG_GROUP)
    logs = boto3.client("logs", region_name="us-east-1")
    with Stubber(logs) as stub:
        yield logs, stub
        stub.assert_no_pending_responses()


def expect_marker_lookup(logs_stub, messages=()):
    logs_stub.add_response("filter_log_events", {"events": [{"message": m} for m in messages]}, {
        "logGroupName": LOG_GROUP,
        "filterPattern": f'"restore_started" "{NS_ID}"',
        "startTime": int(NS_CREATED.timestamp() * 1000),
    })


def marker_message(source):
    return ('[INFO]\t2026-12-22T10:05:00.000Z\treq-1\t{"event": "restore_started", "namespace": "%s", '
            '"namespace_id": "%s", "source": "%s"}' % (NS, NS_ID, source))


def base_input(**overrides):
    inp = {
        "namespace_name": NS,
        "workgroup_name": WG,
        "account_id": "111122223333",
        "environment_type": "Development",
        "kms_key_arn": KEY,
        "scheduler_role_arn": ROLE,
        "restore_from": None,
        "schedules": [{"label": "daily", "cron": "0 3 * * ? *", "retention_days": 7}],
        "final_snapshot": True,
        "final_snapshot_retention_days": 7,
        "deletion_protection": False,
        "manage_admin_password": True,
        "admin_secret_kms_key_id": KEY,
        "catalog": {"enabled": False, "consumer_account_id": None},
        "expected": {
            "kms_key_arn": KEY,
            "iam_roles": [WORKLOAD],
            "default_iam_role_arn": WORKLOAD,
            "log_exports": ["connectionlog", "userlog", "useractivitylog"],
        },
    }
    inp.update(overrides)
    return inp


def event(action, inp, prev=None):
    return {**inp, "tf": {"action": action, "prev_input": prev}}


def namespace_response(status="AVAILABLE", **extra):
    ns = {"namespaceName": NS, "namespaceId": NS_ID, "creationDate": NS_CREATED, "status": status}
    ns.update(extra)
    return {"namespace": ns}


def workgroup_response(status="AVAILABLE"):
    return {"workgroup": {"workgroupName": WG, "status": status}}


def expect_settled(rs_stub):
    """Every action except a refused delete or a create with restore first waits for two AVAILABLE readings."""
    for _ in range(2):
        rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
        rs_stub.add_response("get_workgroup", workgroup_response(), {"workgroupName": WG})


def expect_create_schedule(rs_stub, label="daily", cron="0 3 * * ? *", retention=7):
    rs_stub.add_client_error("get_scheduled_action", "ResourceNotFoundException",
                             expected_params={"scheduledActionName": f"{NS}-{label}"})
    rs_stub.add_response("create_scheduled_action", {"scheduledAction": {}}, {
        "scheduledActionName": f"{NS}-{label}",
        "namespaceName": NS,
        "schedule": {"cron": f"({cron})"},
        "targetAction": {"createSnapshot": {
            "namespaceName": NS, "snapshotNamePrefix": f"{NS}-{label}", "retentionPeriod": retention,
        }},
        "roleArn": ROLE,
        "enabled": True,
        "scheduledActionDescription": ANY,
    })


def test_create_without_restore_creates_schedules(clients):
    rs, rs_stub, redshift, _ = clients
    expect_settled(rs_stub)
    expect_create_schedule(rs_stub)

    expect_settled(rs_stub)
    result = handler.handle(event("create", base_input()), rs, redshift, sleep=no_sleep)

    assert result == {"restored_from": None, "schedules": [f"{NS}-daily"],
                      "final_snapshot_name": None, "catalog_status": "NotRegistered"}


def test_create_with_snapshot_restores_waits_and_reapplies_expected(clients, logs_client):
    rs, rs_stub, redshift, _ = clients
    logs, logs_stub = logs_client
    snap = "acme-prod-final-20261201000000"
    inp = base_input(restore_from={"snapshot_name": snap}, schedules=[])
    # No leading settle: restore() runs first
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
    expect_marker_lookup(logs_stub)  # no earlier attempt
    rs_stub.add_response("restore_from_snapshot", {"namespace": {}}, {
        "namespaceName": NS, "workgroupName": WG, "snapshotName": snap,
        "manageAdminPassword": True, "adminPasswordSecretKmsKeyId": KEY,
    })
    rs_stub.add_response("get_namespace", namespace_response("MODIFYING"), {"namespaceName": NS})
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
    rs_stub.add_response("get_workgroup", workgroup_response(), {"workgroupName": WG})
    # The restore brought back the source's key, roles and log exports
    rs_stub.add_response("get_namespace", namespace_response(
        kmsKeyId="arn:aws:kms:us-east-1:111122223333:key/prod",
        iamRoles=["IamRole(applyStatus=in-sync, iamRoleArn=arn:aws:iam::111122223333:role/prod)"],
        defaultIamRoleArn="arn:aws:iam::111122223333:role/prod", logExports=["userlog"],
    ), {"namespaceName": NS})
    # One parameter group per UpdateNamespace call, each followed by a wait for AVAILABLE
    rs_stub.add_response("update_namespace", {"namespace": {}}, {
        "namespaceName": NS, "iamRoles": [WORKLOAD], "defaultIamRoleArn": WORKLOAD})
    rs_stub.add_response("get_namespace", namespace_response("MODIFYING"), {"namespaceName": NS})
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
    rs_stub.add_client_error("update_namespace", "ConflictException")  # busy: retried
    rs_stub.add_response("update_namespace", {"namespace": {}}, {"namespaceName": NS, "kmsKeyId": KEY})
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
    rs_stub.add_response("update_namespace", {"namespace": {}}, {
        "namespaceName": NS, "logExports": ["connectionlog", "userlog", "useractivitylog"]})
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})

    expect_settled(rs_stub)
    result = handler.handle(event("create", inp), rs, redshift, sleep=no_sleep, logs=logs)

    assert result["restored_from"] == snap


def test_reapply_expected_skips_settings_already_in_place(clients):
    rs, rs_stub, _, _ = clients
    rs_stub.add_response("get_namespace", namespace_response(
        kmsKeyId="abcd", iamRoles=[f"IamRole(applyStatus=in-sync, iamRoleArn={WORKLOAD})"],
        defaultIamRoleArn=WORKLOAD, logExports=["userlog", "connectionlog", "useractivitylog"],
    ), {"namespaceName": NS})

    handler._reapply_expected(rs, base_input(), sleep=no_sleep)  # no update_namespace stubbed


def test_create_resumes_a_restore_still_running(clients, logs_client):
    rs, rs_stub, redshift, _ = clients
    logs, logs_stub = logs_client
    inp = base_input(restore_from={"recovery_point_id": "rp-1"}, schedules=[], expected={})
    # A timed-out attempt left its restore running: no settle, no second restore
    rs_stub.add_response("get_namespace", namespace_response("MODIFYING"), {"namespaceName": NS})
    expect_marker_lookup(logs_stub, [marker_message("rp-1")])
    rs_stub.add_response("get_namespace", namespace_response("MODIFYING"), {"namespaceName": NS})
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
    rs_stub.add_response("get_workgroup", workgroup_response(), {"workgroupName": WG})

    expect_settled(rs_stub)
    result = handler.handle(event("create", inp), rs, redshift, sleep=no_sleep, logs=logs)

    assert result["restored_from"] == "rp-1"  # no restore call was stubbed


def test_create_does_not_restore_twice_after_a_restore_that_finished_late(clients, logs_client):
    rs, rs_stub, redshift, _ = clients
    logs, logs_stub = logs_client
    snap = "acme-prod-final-20261201000000"
    inp = base_input(restore_from={"snapshot_name": snap}, schedules=[], expected={})
    # The earlier attempt timed out, then its restore finished: the namespace is AVAILABLE again
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
    expect_marker_lookup(logs_stub, [marker_message(snap)])
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
    rs_stub.add_response("get_workgroup", workgroup_response(), {"workgroupName": WG})

    expect_settled(rs_stub)
    result = handler.handle(event("create", inp), rs, redshift, sleep=no_sleep, logs=logs)

    assert result["restored_from"] == snap  # no restore call was stubbed


def test_create_restores_when_the_marker_names_another_source(clients, logs_client):
    rs, rs_stub, redshift, _ = clients
    logs, logs_stub = logs_client
    inp = base_input(restore_from={"recovery_point_id": "rp-2"}, schedules=[], expected={})
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
    logs_stub.add_response("filter_log_events", {"events": [{"message": marker_message("rp-1")}], "nextToken": "t"},
                           {"logGroupName": LOG_GROUP, "filterPattern": ANY, "startTime": ANY})
    logs_stub.add_response("filter_log_events", {"events": []},
                           {"logGroupName": LOG_GROUP, "filterPattern": ANY, "startTime": ANY, "nextToken": "t"})
    rs_stub.add_response("restore_from_recovery_point", {}, {
        "namespaceName": NS, "workgroupName": WG, "recoveryPointId": "rp-2"})
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
    rs_stub.add_response("get_workgroup", workgroup_response(), {"workgroupName": WG})

    expect_settled(rs_stub)
    result = handler.handle(event("create", inp), rs, redshift, sleep=no_sleep, logs=logs)

    assert result["restored_from"] == "rp-2"


def test_restore_timeout_gives_resume_guidance(clients, logs_client):
    rs, rs_stub, redshift, _ = clients
    logs, logs_stub = logs_client
    inp = base_input(restore_from={"recovery_point_id": "rp-1"}, schedules=[])
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
    expect_marker_lookup(logs_stub)
    rs_stub.add_response("restore_from_recovery_point", {}, {
        "namespaceName": NS, "workgroupName": WG, "recoveryPointId": "rp-1"})
    rs_stub.add_response("get_namespace", namespace_response("MODIFYING"), {"namespaceName": NS})
    ticks = iter([0, 0, 10_000])  # restore start: deadline; restore wait: deadline, timeout

    with pytest.raises(handler.OperationTimeout, match="run terraform apply again"):
        handler.handle(event("create", inp), rs, redshift, sleep=no_sleep, clock=lambda: next(ticks), logs=logs)


def test_update_ignores_restore_from_and_diffs_schedules(clients):
    rs, rs_stub, redshift, _ = clients
    expect_settled(rs_stub)
    prev = base_input(schedules=[
        {"label": "daily", "cron": "0 3 * * ? *", "retention_days": 7},
        {"label": "old", "cron": "0 4 * * ? *", "retention_days": 7},
    ])
    inp = base_input(
        restore_from={"snapshot_name": "something-new"},
        schedules=[
            {"label": "daily", "cron": "0 3 * * ? *", "retention_days": 14},
            {"label": "hourly", "cron": "0 * * * ? *", "retention_days": 7},
        ],
    )
    rs_stub.add_response("update_scheduled_action", {"scheduledAction": {}}, {
        "scheduledActionName": f"{NS}-daily", "schedule": ANY, "targetAction": ANY,
        "roleArn": ROLE, "enabled": True, "scheduledActionDescription": ANY,
    })
    expect_create_schedule(rs_stub, "hourly", "0 * * * ? *", 7)
    rs_stub.add_response("delete_scheduled_action", {"scheduledAction": {}}, {"scheduledActionName": f"{NS}-old"})

    expect_settled(rs_stub)
    result = handler.handle(event("update", inp, prev), rs, redshift, sleep=no_sleep)

    assert result["restored_from"] is None
    assert result["schedules"] == [f"{NS}-daily", f"{NS}-hourly"]


def test_delete_refuses_when_protected(clients):
    rs, _, redshift, _ = clients
    with pytest.raises(handler.DeletionProtected, match="deletion_protection = false"):
        handler.handle(event("delete", base_input(deletion_protection=True)), rs, redshift)


def guard_input(protected):
    return {"guard": True, "namespace_name": NS, "workgroup_name": WG, "deletion_protection": protected}


def test_guard_refuses_delete_when_protected_without_aws_calls(clients):
    rs, _, redshift, _ = clients  # the Stubbers fail on any AWS call
    with pytest.raises(handler.DeletionProtected, match="deletion_protection = false"):
        handler.handle(event("delete", guard_input(True)), rs, redshift)


@pytest.mark.parametrize("action,protected", [("delete", False), ("create", True), ("update", True)])
def test_guard_passes_otherwise_without_aws_calls(clients, action, protected):
    rs, _, redshift, _ = clients
    assert handler.handle(event(action, guard_input(protected)), rs, redshift)["guard"] == "passed"


def expect_no_final_snapshot_in_progress(rs_stub):
    rs_stub.add_response("list_snapshots", {"snapshots": []}, {"namespaceName": NS})


def test_delete_takes_final_snapshot_then_removes_schedules(clients):
    rs, rs_stub, redshift, _ = clients
    expect_settled(rs_stub)
    name = f"{NS}-final-20261222103000"
    expect_no_final_snapshot_in_progress(rs_stub)
    rs_stub.add_response("create_snapshot", {"snapshot": {}}, {
        "namespaceName": NS, "snapshotName": name, "retentionPeriod": 7, "tags": ANY})
    rs_stub.add_response("get_snapshot", {"snapshot": {"status": "CREATING"}}, {"snapshotName": name})
    rs_stub.add_response("get_snapshot", {"snapshot": {"status": "AVAILABLE"}}, {"snapshotName": name})
    rs_stub.add_response("delete_scheduled_action", {"scheduledAction": {}}, {"scheduledActionName": f"{NS}-daily"})

    expect_settled(rs_stub)
    result = handler.handle(event("delete", base_input()), rs, redshift, now=NOW, sleep=no_sleep)

    assert result["final_snapshot_name"] == name


def test_guard_takes_final_snapshot_before_anything_else(clients):
    rs, rs_stub, redshift, _ = clients
    expect_settled(rs_stub)
    name = f"{NS}-final-20261222103000"
    expect_no_final_snapshot_in_progress(rs_stub)
    rs_stub.add_response("create_snapshot", {"snapshot": {}}, {
        "namespaceName": NS, "snapshotName": name, "retentionPeriod": 7, "tags": ANY})
    rs_stub.add_response("get_snapshot", {"snapshot": {"status": "AVAILABLE"}}, {"snapshotName": name})
    expect_settled(rs_stub)
    inp = dict(guard_input(False), final_snapshot=True, final_snapshot_retention_days=7)

    result = handler.handle(event("delete", inp), rs, redshift, now=NOW, sleep=no_sleep)

    assert result == {"guard": "passed", "final_snapshot_name": name}


def test_guard_waits_for_final_snapshot_left_creating_by_a_timed_out_attempt(clients):
    rs, rs_stub, redshift, _ = clients
    expect_settled(rs_stub)
    earlier = f"{NS}-final-20261222101500"
    rs_stub.add_response("list_snapshots", {"snapshots": [
        {"snapshotName": f"{NS}-final-20261101000000", "status": "AVAILABLE"},  # an older one
        {"snapshotName": f"{NS}-final-2026-12-22-10-20", "status": "CREATING"},  # a schedule labelled final
        {"snapshotName": earlier, "status": "CREATING"},
    ]}, {"namespaceName": NS})
    rs_stub.add_response("get_snapshot", {"snapshot": {"status": "CREATING"}}, {"snapshotName": earlier})
    rs_stub.add_response("get_snapshot", {"snapshot": {"status": "AVAILABLE"}}, {"snapshotName": earlier})
    expect_settled(rs_stub)
    inp = dict(guard_input(False), final_snapshot=True, final_snapshot_retention_days=7)

    result = handler.handle(event("delete", inp), rs, redshift, now=NOW, sleep=no_sleep)

    assert result == {"guard": "passed", "final_snapshot_name": earlier}  # no create_snapshot stubbed


def test_delete_leaves_final_snapshot_to_guard(clients):
    rs, rs_stub, redshift, _ = clients
    expect_settled(rs_stub)
    rs_stub.add_response("delete_scheduled_action", {"scheduledAction": {}}, {"scheduledActionName": f"{NS}-daily"})
    expect_settled(rs_stub)

    result = handler.handle(event("delete", base_input(final_snapshot_by_guard=True)), rs, redshift, now=NOW, sleep=no_sleep)

    assert result["final_snapshot_name"] is None


def test_delete_fails_when_final_snapshot_fails(clients):
    rs, rs_stub, redshift, _ = clients
    expect_settled(rs_stub)
    expect_no_final_snapshot_in_progress(rs_stub)
    rs_stub.add_response("create_snapshot", {"snapshot": {}}, None)
    rs_stub.add_response("get_snapshot", {"snapshot": {"status": "FAILED"}}, None)

    with pytest.raises(RuntimeError, match="not destroyed"):
        handler.handle(event("delete", base_input(schedules=[])), rs, redshift, now=NOW, sleep=no_sleep)


def test_ephemeral_delete_takes_no_final_snapshot(clients):
    rs, rs_stub, redshift, _ = clients
    expect_settled(rs_stub)
    inp = base_input(environment_type="Ephemeral", final_snapshot=False, schedules=[])

    expect_settled(rs_stub)
    result = handler.handle(event("delete", inp), rs, redshift, sleep=no_sleep)

    assert result["final_snapshot_name"] is None


def test_catalog_registration_on_create_and_deregistration_on_disable(clients):
    rs, rs_stub, redshift, rd_stub = clients
    for _ in range(4):  # before and after each of the two invocations
        expect_settled(rs_stub)
    ident = {"ServerlessIdentifier": {"NamespaceIdentifier": NS, "WorkgroupIdentifier": WG}}
    rd_stub.add_response("register_namespace", {"Status": "Registering"},
                         {"NamespaceIdentifier": ident, "ConsumerIdentifiers": ["111122223333"]})
    on = base_input(schedules=[], catalog={"enabled": True, "consumer_account_id": None})
    assert handler.handle(event("create", on), rs, redshift, sleep=no_sleep)["catalog_status"] == "Registering"

    rd_stub.add_response("deregister_namespace", {"Status": "Deregistering"},
                         {"NamespaceIdentifier": ident, "ConsumerIdentifiers": ["111122223333"]})
    off = base_input(schedules=[])
    assert handler.handle(event("update", off, on), rs, redshift, sleep=no_sleep)["catalog_status"] == "NotRegistered"


def test_create_adopts_an_existing_schedule(clients):
    rs, rs_stub, redshift, _ = clients
    expect_settled(rs_stub)
    rs_stub.add_response("get_scheduled_action", {"scheduledAction": {"scheduledActionName": f"{NS}-daily"}},
                         {"scheduledActionName": f"{NS}-daily"})
    rs_stub.add_response("update_scheduled_action", {"scheduledAction": {}}, {
        "scheduledActionName": f"{NS}-daily", "schedule": {"cron": "(0 3 * * ? *)"}, "targetAction": ANY,
        "roleArn": ROLE, "enabled": True, "scheduledActionDescription": ANY,
    })
    expect_settled(rs_stub)

    result = handler.handle(event("create", base_input()), rs, redshift, sleep=no_sleep)

    assert result["schedules"] == [f"{NS}-daily"]  # no create_scheduled_action stubbed


def test_schedules_mapping_to_one_name_are_refused_before_any_change(clients):
    rs, _, _, _ = clients  # the Stubber fails on any AWS call
    inp = base_input(schedules=[
        {"label": "daily", "cron": "0 3 * * ? *", "retention_days": 7},
        {"label": "daily-", "cron": "0 4 * * ? *", "retention_days": 7},
    ])

    with pytest.raises(ValueError, match="both map to the scheduled action name 'acme-dev-daily'"):
        handler.reconcile_schedules(rs, inp, None, sleep=no_sleep)


def test_renamed_label_with_the_same_action_name_is_not_deleted(clients):
    rs, rs_stub, _, _ = clients
    prev = base_input(schedules=[{"label": "daily-", "cron": "0 3 * * ? *", "retention_days": 7}])
    inp = base_input(schedules=[{"label": "daily", "cron": "0 3 * * ? *", "retention_days": 7}])
    rs_stub.add_response("get_scheduled_action", {"scheduledAction": {}}, {"scheduledActionName": f"{NS}-daily"})
    rs_stub.add_response("update_scheduled_action", {"scheduledAction": {}}, {
        "scheduledActionName": f"{NS}-daily", "schedule": ANY, "targetAction": ANY,
        "roleArn": ROLE, "enabled": True, "scheduledActionDescription": ANY,
    })

    assert handler.reconcile_schedules(rs, inp, prev, sleep=no_sleep) == [f"{NS}-daily"]  # no delete stubbed


def test_waits_stop_at_the_invocation_deadline(monkeypatch):
    monkeypatch.setattr(handler, "_INVOCATION_DEADLINE", 100)
    times = iter([0, 100]).__next__

    with pytest.raises(handler.OperationTimeout, match="before the Lambda time limit"):
        handler._wait(lambda: "MODIFYING", lambda s: s == "AVAILABLE", 840, "Namespace x",
                      sleep=no_sleep, clock=times)


def test_schedule_and_snapshot_names():
    assert handler.schedule_name("a" * 70, "daily") == "a" * 60
    assert handler.final_snapshot_name(NS, NOW) == f"{NS}-final-20261222103000"


def _denied(code="AccessDeniedException"):
    from botocore.exceptions import ClientError
    return ClientError({"Error": {"Code": code, "Message": "not authorized"}}, "Op")


def test_propagation_retry_recovers_from_access_denied():
    import handler as h
    calls, slept = [], []
    clock = iter([0, 5, 15]).__next__

    def fn():
        calls.append(1)
        if len(calls) < 3:
            raise _denied()
        return "ok"

    assert h.with_propagation_retry(fn, sleep=slept.append, clock=clock) == "ok"
    assert len(calls) == 3 and slept == [h.PROPAGATION_RETRY_SECONDS] * 2


def test_propagation_retry_gives_up_after_window():
    import pytest
    import handler as h
    times = iter([0, h.PROPAGATION_WINDOW_SECONDS + 1]).__next__

    def fn():
        raise _denied("AccessDenied")

    with pytest.raises(Exception, match="not authorized"):
        h.with_propagation_retry(fn, sleep=lambda s: None, clock=times)


def test_propagation_retry_does_not_retry_other_errors():
    import pytest
    import handler as h
    calls = []

    def fn():
        calls.append(1)
        raise _denied("ValidationException")

    with pytest.raises(Exception):
        h.with_propagation_retry(fn, sleep=lambda s: None, clock=lambda: 0)
    assert calls == [1]


def test_when_idle_retries_busy_namespace_then_succeeds():
    import handler as h
    calls, slept = [], []

    def call():
        calls.append(1)
        if len(calls) == 1:
            raise _denied("ConflictException")
        if len(calls) == 2:
            raise _denied("InvalidClusterStateFault")
        return {"ok": True}

    assert h._when_idle(call, "Final snapshot x", sleep=slept.append, clock=lambda: 0) == {"ok": True}
    assert len(calls) == 3 and len(slept) == 2


def test_when_idle_times_out_with_resume_message():
    import pytest
    import handler as h
    times = iter([0, h.BUSY_TIMEOUT_SECONDS + 1]).__next__

    def call():
        raise _denied("ConflictException")

    with pytest.raises(h.OperationTimeout, match="Run terraform apply again"):
        h._when_idle(call, "Final snapshot x", sleep=lambda s: None, clock=times)


def test_when_idle_raises_other_errors_at_once():
    import pytest
    import handler as h
    calls = []

    def call():
        calls.append(1)
        raise _denied("ValidationException")

    with pytest.raises(Exception):
        h._when_idle(call, "x", sleep=lambda s: None, clock=lambda: 0)
    assert calls == [1]


def test_settle_waits_for_two_available_readings(clients):
    rs, rs_stub, _, _ = clients
    for ns, wg in [("AVAILABLE", "MODIFYING"), ("AVAILABLE", "AVAILABLE"), ("AVAILABLE", "MODIFYING"),
                   ("AVAILABLE", "AVAILABLE"), ("AVAILABLE", "AVAILABLE")]:
        rs_stub.add_response("get_namespace", namespace_response(ns), {"namespaceName": NS})
        rs_stub.add_response("get_workgroup", workgroup_response(wg), {"workgroupName": WG})
    slept = []

    handler._wait_settled(rs, NS, WG, 600, sleep=slept.append, clock=lambda: 0)

    assert len(slept) == 4


def test_settle_timeout_gives_resume_guidance(clients):
    rs, rs_stub, _, _ = clients
    rs_stub.add_response("get_namespace", namespace_response(), {"namespaceName": NS})
    rs_stub.add_response("get_workgroup", workgroup_response("MODIFYING"), {"workgroupName": WG})
    ticks = iter([0, 10_000])

    with pytest.raises(handler.OperationTimeout, match="run terraform apply again"):
        handler._wait_settled(rs, NS, WG, 600, sleep=no_sleep, clock=lambda: next(ticks))
