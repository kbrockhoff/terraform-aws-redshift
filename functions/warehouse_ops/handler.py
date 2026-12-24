"""Warehouse operations for a Redshift Serverless namespace.

Invoked by Terraform's aws_lambda_invocation with lifecycle_scope = "CRUD". The event is the
module's input plus {"tf": {"action": "create" | "update" | "delete", "prev_input": {...}}}.

create  restore from a snapshot or recovery point (creation only), then create snapshot schedules
        and register the namespace in the Glue Data Catalog when enabled. A retry after a timed-out
        restore resumes it instead of restoring again (see restore()).
update  reconcile schedules and catalog registration; restore_from is ignored.
delete  refuse while deletion protection is on; otherwise take the final snapshot, then remove the
        schedules and the catalog registration.

Any failure raises, which fails the Terraform operation. Results never contain secrets.
"""

import json
import logging
import os
import re
import time
from datetime import datetime, timezone

import boto3
from botocore.exceptions import ClientError

LOG = logging.getLogger()
LOG.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

RESTORE_TIMEOUT_SECONDS = int(os.environ.get("RESTORE_TIMEOUT_SECONDS", "840"))
SNAPSHOT_TIMEOUT_SECONDS = int(os.environ.get("SNAPSHOT_TIMEOUT_SECONDS", "840"))
POLL_SECONDS = float(os.environ.get("POLL_SECONDS", "15"))

MANAGED_BY = "kbrockhoff/redshift/aws"


class DeletionProtected(Exception):
    """Raised when a protected namespace would be destroyed or replaced."""


class OperationTimeout(Exception):
    """Raised when AWS does not finish an operation within the Lambda's time budget."""


def _clients():
    return boto3.client("redshift-serverless"), boto3.client("redshift")


def _log(event, **fields):
    LOG.info(json.dumps({"event": event, **fields}, default=str))


# ----
# Waiting helpers
# ----

# Absolute time.monotonic() deadline for the current invocation, set by handler() from the Lambda's
# remaining time. Every wait stops at this deadline so a long sequence of waits fails with
# OperationTimeout and resume guidance instead of being killed by the 900 s Lambda timeout.
_INVOCATION_DEADLINE = None
BUDGET_MARGIN_SECONDS = 30  # one poll interval plus API latency


def _deadline(clock, timeout):
    """Return (deadline, limit description) for a wait of timeout seconds."""
    own = clock() + timeout
    if _INVOCATION_DEADLINE is not None and _INVOCATION_DEADLINE < own:
        return _INVOCATION_DEADLINE, "before the Lambda time limit"
    return own, f"after {timeout} s"


def _wait(describe, ready, timeout, what, sleep=time.sleep, clock=time.monotonic):
    deadline, limit = _deadline(clock, timeout)
    while True:
        status = describe()
        if ready(status):
            return status
        if clock() >= deadline:
            raise OperationTimeout(
                f"{what} still {status} {limit}. It continues in AWS; "
                "run terraform apply again once it finishes to resume."
            )
        sleep(POLL_SECONDS)


# Redshift refuses a second operation while one runs on the namespace (a scheduled snapshot,
# a role or log update just made by Terraform); these errors clear when it finishes
BUSY_CODES = {"ConflictException", "InvalidClusterState", "InvalidClusterStateFault"}
BUSY_TIMEOUT_SECONDS = 600


def _when_idle(call, what, sleep=time.sleep, clock=time.monotonic):
    deadline, limit = _deadline(clock, BUSY_TIMEOUT_SECONDS)
    while True:
        try:
            return call()
        except ClientError as err:
            code = err.response.get("Error", {}).get("Code")
            if code not in BUSY_CODES:
                raise
            if clock() >= deadline:
                raise OperationTimeout(
                    f"{what} still blocked by another operation {limit}. "
                    "Run terraform apply again once it finishes to resume."
                ) from err
            _log("namespace_busy_retry", operation=what, code=code)
            sleep(POLL_SECONDS)


def _namespace_status(rs, namespace):
    return rs.get_namespace(namespaceName=namespace)["namespace"]["status"]


def _workgroup_status(rs, workgroup):
    return rs.get_workgroup(workgroupName=workgroup)["workgroup"]["status"]


def _wait_available(rs, namespace, workgroup, timeout, sleep=time.sleep, clock=time.monotonic):
    _wait(lambda: _namespace_status(rs, namespace), lambda s: s == "AVAILABLE", timeout,
          f"Namespace {namespace}", sleep, clock)
    _wait(lambda: _workgroup_status(rs, workgroup), lambda s: s == "AVAILABLE", timeout,
          f"Workgroup {workgroup}", sleep, clock)


def _wait_settled(rs, namespace, workgroup, timeout, sleep=time.sleep, clock=time.monotonic):
    """Wait until namespace and workgroup read AVAILABLE on two consecutive polls.

    A usage limit created or deleted next to this invocation puts the workgroup in MODIFYING a
    few seconds after its call returns. This function sits between the usage limits and the
    other workgroup operations in the Terraform graph, so it absorbs that window in both apply
    and destroy order.
    """
    deadline, limit = _deadline(clock, timeout)
    stable = 0
    while True:
        ns, wg = _namespace_status(rs, namespace), _workgroup_status(rs, workgroup)
        stable = stable + 1 if ns == "AVAILABLE" and wg == "AVAILABLE" else 0
        if stable >= 2:
            return
        if clock() >= deadline:
            raise OperationTimeout(
                f"Namespace {namespace} ({ns}) and workgroup {workgroup} ({wg}) not AVAILABLE {limit}. "
                "It continues in AWS; run terraform apply again once it finishes to resume."
            )
        sleep(POLL_SECONDS)


# ----
# Restore (creation only, FR-027)
# ----


def restore(rs, inp, sleep=time.sleep, clock=time.monotonic, logs=None):
    """Restore into the new namespace, once.

    A previous attempt that timed out leaves its restore running, or finished after the Lambda
    gave up. Neither case may start a second restore: the restore_started log line this function
    writes (with the namespace ID, which changes when the namespace is replaced) is looked up in
    the function's own log group first. Terraform does not manage log events, so unlike a
    namespace tag the marker survives the refresh and plan of the retrying apply.
    """
    source = inp.get("restore_from")
    if not source:
        return None
    namespace, workgroup = inp["namespace_name"], inp["workgroup_name"]
    label = _source_label(source)
    ns = rs.get_namespace(namespaceName=namespace)["namespace"]

    if _restore_already_started(logs, ns, label):
        _log("restore_resume", namespace=namespace, status=ns.get("status"), source=label)
    else:
        _when_idle(lambda: _start_restore(rs, inp, source, ns.get("namespaceId")),
                   f"Restore of {namespace}", sleep, clock)
    _wait_available(rs, namespace, workgroup, RESTORE_TIMEOUT_SECONDS, sleep, clock)

    _reapply_expected(rs, inp, sleep, clock)
    _log("restored", namespace=namespace, source=label)
    return label


def _source_label(source):
    return source.get("snapshot_arn") or source.get("snapshot_name") or source.get("recovery_point_id")


def _log_group():
    group = os.environ.get("AWS_LAMBDA_LOG_GROUP_NAME")
    if group:
        return group
    function = os.environ.get("AWS_LAMBDA_FUNCTION_NAME")
    return f"/aws/lambda/{function}" if function else None


def _restore_already_started(logs, ns, label):
    """True when this function already started restoring label into this namespace instance."""
    group, namespace_id = _log_group(), ns.get("namespaceId")
    if logs is None or not group or not namespace_id:
        return False
    args = {"logGroupName": group, "filterPattern": f'"restore_started" "{namespace_id}"'}
    created = ns.get("creationDate")
    if isinstance(created, datetime):
        args["startTime"] = int(created.timestamp() * 1000)
    while True:
        page = logs.filter_log_events(**args)
        for log_event in page.get("events", []):
            message = log_event.get("message", "")
            if "restore_started" in message and namespace_id in message and label in message:
                return True
        if not page.get("nextToken"):
            return False
        args["nextToken"] = page["nextToken"]


def _start_restore(rs, inp, source, namespace_id=None):
    namespace, workgroup = inp["namespace_name"], inp["workgroup_name"]
    if source.get("recovery_point_id"):
        rs.restore_from_recovery_point(
            namespaceName=namespace, workgroupName=workgroup,
            recoveryPointId=source["recovery_point_id"],
        )
    else:
        args = {"namespaceName": namespace, "workgroupName": workgroup}
        if source.get("snapshot_arn"):
            args["snapshotArn"] = source["snapshot_arn"]
        else:
            args["snapshotName"] = source["snapshot_name"]
        if source.get("owner_account"):
            args["ownerAccount"] = source["owner_account"]
        if inp.get("manage_admin_password", True):
            args["manageAdminPassword"] = True
            if inp.get("admin_secret_kms_key_id"):
                args["adminPasswordSecretKmsKeyId"] = inp["admin_secret_kms_key_id"]
        rs.restore_from_snapshot(**args)
    # This line is the marker restore() looks for on a retry: keep the event name and fields
    _log("restore_started", namespace=namespace, namespace_id=namespace_id, source=_source_label(source))
    return _source_label(source)


def _reapply_expected(rs, inp, sleep=time.sleep, clock=time.monotonic):
    """A restore can bring back the source's key, roles or log exports: put the module's back.

    UpdateNamespace refuses several kinds of change in one request (for example kmsKeyId with
    logExports), so roles, key and log exports go in separate calls, each after the namespace
    is AVAILABLE again.
    """
    expected = inp.get("expected") or {}
    if not expected:
        return
    namespace = inp["namespace_name"]
    ns = rs.get_namespace(namespaceName=namespace)["namespace"]
    updates = []
    actual_roles = sorted(_role_arn(r) for r in ns.get("iamRoles", []))
    roles_differ = expected.get("iam_roles") is not None and actual_roles != sorted(expected["iam_roles"])
    default_differs = bool(expected.get("default_iam_role_arn")) and (
        ns.get("defaultIamRoleArn") != expected["default_iam_role_arn"])
    if roles_differ or default_differs:
        # iamRoles and defaultIamRoleArn must be sent together
        roles = {"iamRoles": expected["iam_roles"] if expected.get("iam_roles") is not None else actual_roles}
        if expected.get("default_iam_role_arn"):
            roles["defaultIamRoleArn"] = expected["default_iam_role_arn"]
        updates.append(roles)
    if expected.get("kms_key_arn") and not _same_key(ns.get("kmsKeyId"), expected["kms_key_arn"]):
        updates.append({"kmsKeyId": expected["kms_key_arn"]})
    if expected.get("log_exports") is not None and sorted(ns.get("logExports", [])) != sorted(expected["log_exports"]):
        updates.append({"logExports": expected["log_exports"]})

    for changes in updates:
        _when_idle(lambda: rs.update_namespace(namespaceName=namespace, **changes),
                   f"Namespace {namespace} update", sleep, clock)
        _log("expected_reapplied", namespace=namespace, fields=sorted(changes))
        _wait(lambda: _namespace_status(rs, namespace), lambda s: s == "AVAILABLE",
              RESTORE_TIMEOUT_SECONDS, f"Namespace {namespace}", sleep, clock)


def _same_key(actual, expected):
    if not actual:
        return False
    # AWS may report a key ID or a key ARN
    return actual == expected or expected.endswith("/" + actual) or actual.endswith("/" + expected.split("/")[-1])


def _role_arn(role):
    # iamRoles entries come back as "IamRole(applyStatus=in-sync, iamRoleArn=arn:...)"
    if isinstance(role, str) and "iamRoleArn=" in role:
        return role.split("iamRoleArn=")[1].rstrip(")").split(",")[0].strip()
    return role


# ----
# Snapshot schedules (FR-026)
# ----


def schedule_name(namespace, label):
    return f"{namespace}-{label}"[:60].rstrip("-")


def _schedule_args(inp, sched):
    target = {
        "createSnapshot": {
            "namespaceName": inp["namespace_name"],
            "snapshotNamePrefix": schedule_name(inp["namespace_name"], sched["label"])[:40].rstrip("-"),
            "retentionPeriod": int(sched["retention_days"]),
        }
    }
    return {
        "schedule": {"cron": f"({sched['cron']})"},
        "targetAction": target,
        "roleArn": inp["scheduler_role_arn"],
        "enabled": True,
        "scheduledActionDescription": f"Managed by {MANAGED_BY}: {sched['label']} snapshot",
    }


def reconcile_schedules(rs, inp, prev, sleep=time.sleep, clock=time.monotonic):
    wanted = {s["label"]: s for s in (inp.get("schedules") or [])}
    previous = {s["label"]: s for s in ((prev or {}).get("schedules") or [])}
    namespace = inp["namespace_name"]

    # Truncation and trailing hyphens can map two labels to one action name; never let one
    # schedule silently overwrite or delete another
    by_name = {}
    for label in wanted:
        name = schedule_name(namespace, label)
        if name in by_name:
            raise ValueError(
                f"Snapshot schedules {by_name[name]!r} and {label!r} both map to the scheduled "
                f"action name {name!r}; give them labels that differ within the first "
                f"{60 - len(namespace) - 1} characters."
            )
        by_name[name] = label

    for name, label in by_name.items():
        sched = wanted[label]
        args = _schedule_args(inp, sched)
        if label in previous:
            if previous[label] != sched or (prev or {}).get("scheduler_role_arn") != inp.get("scheduler_role_arn"):
                _when_idle(lambda: rs.update_scheduled_action(scheduledActionName=name, **args),
                           f"Schedule {name}", sleep, clock)
                _log("schedule_updated", name=name)
        elif _scheduled_action_exists(rs, name):
            # Left by an earlier attempt or made by hand: adopt it
            _when_idle(lambda: rs.update_scheduled_action(scheduledActionName=name, **args),
                       f"Schedule {name}", sleep, clock)
            _log("schedule_adopted", name=name)
        else:
            _when_idle(lambda: rs.create_scheduled_action(scheduledActionName=name, namespaceName=namespace, **args),
                       f"Schedule {name}", sleep, clock)
            _log("schedule_created", name=name)

    for label in previous.keys() - wanted.keys():
        name = schedule_name((prev or {}).get("namespace_name", namespace), label)
        if name not in by_name:
            _delete_schedule(rs, name)
    return sorted(by_name)


def _scheduled_action_exists(rs, name):
    try:
        rs.get_scheduled_action(scheduledActionName=name)
        return True
    except ClientError as err:
        if err.response["Error"]["Code"] != "ResourceNotFoundException":
            raise
        return False


def _delete_schedule(rs, name):
    try:
        _when_idle(lambda: rs.delete_scheduled_action(scheduledActionName=name), f"Schedule {name}")
        _log("schedule_deleted", name=name)
    except ClientError as err:
        if err.response["Error"]["Code"] != "ResourceNotFoundException":
            raise


# ----
# Catalog registration (FR-020)
# ----


def _catalog_args(inp):
    catalog = inp.get("catalog") or {}
    return {
        "NamespaceIdentifier": {
            "ServerlessIdentifier": {
                "NamespaceIdentifier": inp["namespace_name"],
                "WorkgroupIdentifier": inp["workgroup_name"],
            }
        },
        "ConsumerIdentifiers": [catalog.get("consumer_account_id") or inp["account_id"]],
    }


def reconcile_catalog(redshift, inp, prev):
    enabled = bool((inp.get("catalog") or {}).get("enabled"))
    was_enabled = bool(((prev or {}).get("catalog") or {}).get("enabled"))
    consumer_changed = was_enabled and enabled and (prev.get("catalog") or {}).get("consumer_account_id") != (
        inp.get("catalog") or {}).get("consumer_account_id")

    if was_enabled and (not enabled or consumer_changed):
        _deregister(redshift, prev)
    if enabled and (not was_enabled or consumer_changed):
        status = _when_idle(lambda: redshift.register_namespace(**_catalog_args(inp)), "Catalog registration")["Status"]
        _log("catalog_registered", namespace=inp["namespace_name"], status=status)
        return status
    return "Registered" if enabled else "NotRegistered"


def _deregister(redshift, inp):
    try:
        _when_idle(lambda: redshift.deregister_namespace(**_catalog_args(inp)), "Catalog deregistration")
        _log("catalog_deregistered", namespace=inp["namespace_name"])
    except ClientError as err:
        if err.response["Error"]["Code"] not in ("ResourceNotFoundException", "InvalidNamespaceFault"):
            raise


# ----
# Final snapshot and deletion protection (FR-028, FR-029)
# ----


def final_snapshot_name(namespace, now=None):
    now = now or datetime.now(timezone.utc)
    return f"{namespace}-final-{now:%Y%m%d%H%M%S}"[:255]


def take_final_snapshot(rs, inp, now=None, sleep=time.sleep, clock=time.monotonic):
    namespace = inp["namespace_name"]
    # A previous attempt that timed out leaves its final snapshot CREATING: wait for that one
    # instead of creating a duplicate (final snapshots may be retained forever)
    name = _final_snapshot_in_progress(rs, namespace)
    if name:
        _log("final_snapshot_resume", snapshot=name)
    else:
        name = final_snapshot_name(namespace, now)
        _when_idle(lambda: rs.create_snapshot(
            namespaceName=namespace,
            snapshotName=name,
            retentionPeriod=int(inp.get("final_snapshot_retention_days") or -1),
            tags=[{"key": "ManagedBy", "value": MANAGED_BY}, {"key": "SnapshotType", "value": "final"}],
        ), f"Final snapshot {name}", sleep, clock)
        _log("final_snapshot_started", snapshot=name)
    status = _wait(
        lambda: rs.get_snapshot(snapshotName=name)["snapshot"]["status"],
        lambda s: s in ("AVAILABLE", "FAILED", "CANCELLED"),
        SNAPSHOT_TIMEOUT_SECONDS, f"Final snapshot {name}", sleep, clock,
    )
    if status != "AVAILABLE":
        raise RuntimeError(f"Final snapshot {name} ended {status}; the namespace was not destroyed.")
    _log("final_snapshot_available", snapshot=name)
    return name


def _final_snapshot_in_progress(rs, namespace):
    # Only names final_snapshot_name() makes: a schedule labelled "final" uses the same prefix
    pattern = re.compile(re.escape(f"{namespace}-final-") + r"\d{14}$")
    creating = []
    for page in rs.get_paginator("list_snapshots").paginate(namespaceName=namespace):
        for snap in page.get("snapshots", []):
            if snap.get("status") == "CREATING" and pattern.match(snap.get("snapshotName", "")):
                creating.append(snap["snapshotName"])
    return max(creating) if creating else None


# ----
# Entry point
# ----


def _refuse_protected(namespace):
    raise DeletionProtected(
        f"DeletionProtected: namespace {namespace} is protected. Set "
        "backup_config.deletion_protection = false and apply before destroying or replacing it."
    )


def handle(event, rs, redshift, now=None, sleep=time.sleep, clock=time.monotonic, logs=None):
    tf = event.get("tf") or {}
    action = tf.get("action", "create")
    prev = tf.get("prev_input")
    inp = {k: v for k, v in event.items() if k != "tf"}
    namespace = inp["namespace_name"]
    _log("start", action=action, namespace=namespace)

    if inp.get("guard"):
        # The protection guard is destroyed before every other module resource: it refuses while
        # protection is on, and otherwise takes the final snapshot while the warehouse is still
        # whole (before the SQL executor drops its objects). Create and update do nothing.
        if action != "delete":
            return {"guard": "passed"}
        if inp.get("deletion_protection"):
            _refuse_protected(namespace)
        snapshot = None
        if inp.get("final_snapshot"):
            _wait_settled(rs, namespace, inp["workgroup_name"], BUSY_TIMEOUT_SECONDS, sleep, clock)
            snapshot = take_final_snapshot(rs, inp, now, sleep, clock)
            _wait_settled(rs, namespace, inp["workgroup_name"], BUSY_TIMEOUT_SECONDS, sleep, clock)
        return {"guard": "passed", "final_snapshot_name": snapshot}

    if action == "delete":
        # On delete Terraform sends the last applied input
        if inp.get("deletion_protection"):
            _refuse_protected(namespace)
        _wait_settled(rs, namespace, inp["workgroup_name"], BUSY_TIMEOUT_SECONDS, sleep, clock)
        # The protection guard takes the final snapshot first when it exists
        take = inp.get("final_snapshot") and not inp.get("final_snapshot_by_guard")
        snapshot = take_final_snapshot(rs, inp, now, sleep, clock) if take else None
        for sched in inp.get("schedules") or []:
            _delete_schedule(rs, schedule_name(namespace, sched["label"]))
        if (inp.get("catalog") or {}).get("enabled"):
            _deregister(redshift, inp)
        # The final snapshot leaves the workgroup busy for a moment; settle again before
        # Terraform deletes endpoints and the workgroup
        _wait_settled(rs, namespace, inp["workgroup_name"], BUSY_TIMEOUT_SECONDS, sleep, clock)
        return {"restored_from": None, "schedules": [], "final_snapshot_name": snapshot,
                "catalog_status": "NotRegistered"}

    if action == "create" and inp.get("restore_from"):
        # No leading settle: the usage limits come after this invocation in apply order, and a
        # retry must reach restore() while a timed-out attempt's restore is still running.
        # restore() starts the restore through _when_idle and waits for AVAILABLE itself.
        restored = restore(rs, inp, sleep, clock, logs)
    else:
        _wait_settled(rs, namespace, inp["workgroup_name"], BUSY_TIMEOUT_SECONDS, sleep, clock)
        restored = None
    if action == "update" and prev and prev.get("restore_from") != inp.get("restore_from"):
        _log("restore_from_ignored", namespace=namespace)
    schedules = reconcile_schedules(rs, inp, prev if action == "update" else None, sleep, clock)
    catalog = reconcile_catalog(redshift, inp, prev if action == "update" else None)
    # Restores and schedule changes can leave the workgroup busy; settle before the usage limits
    _wait_settled(rs, namespace, inp["workgroup_name"], BUSY_TIMEOUT_SECONDS, sleep, clock)
    result = {"restored_from": restored, "schedules": schedules, "final_snapshot_name": None,
              "catalog_status": catalog}
    _log("done", action=action, namespace=namespace, result=result)
    return result


# A role policy created in the same apply can take a few seconds to reach IAM everywhere; the
# function is invoked right after, so access denied errors are retried for a short window.
ACCESS_DENIED_CODES = {"AccessDenied", "AccessDeniedException"}
PROPAGATION_WINDOW_SECONDS = 300
PROPAGATION_RETRY_SECONDS = 10


def with_propagation_retry(fn, sleep=time.sleep, clock=time.monotonic):
    started = clock()
    while True:
        try:
            return fn()
        except ClientError as err:
            code = err.response.get("Error", {}).get("Code")
            if code not in ACCESS_DENIED_CODES or clock() - started >= PROPAGATION_WINDOW_SECONDS:
                raise
            _log("access_denied_retry", code=code, message=str(err)[:300])
            sleep(PROPAGATION_RETRY_SECONDS)


def handler(event, context):
    global _INVOCATION_DEADLINE
    remaining = getattr(context, "get_remaining_time_in_millis", None)
    _INVOCATION_DEADLINE = (time.monotonic() + remaining() / 1000 - BUDGET_MARGIN_SECONDS) if remaining else None
    rs, redshift = _clients()
    logs = boto3.client("logs")
    return with_propagation_retry(lambda: handle(event, rs, redshift, logs=logs))
