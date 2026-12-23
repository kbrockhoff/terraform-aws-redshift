"""Reconcile declared database objects through the Redshift Data API.

Invoked by Terraform's aws_lambda_invocation with lifecycle_scope = "CRUD". The event is the
module's input plus {"tf": {"action": "create" | "update" | "delete", "prev_input": {...}}}.

First run: connects with the Redshift-managed admin secret to create the module_admin role (granted
sys:superuser), the module_admin schema and the ledger table (research.md R2). Afterwards it
connects with IAM temporary credentials; its function role is tagged RedshiftDbRoles=module_admin.

Any failure raises "ReconcileFailed: statement #i "<redacted SQL>" failed: <error>", which fails the
Terraform operation. Results never contain secrets.
"""

import json
import logging
import os
import time

import boto3
from botocore.exceptions import ClientError

import reconcile
from render import desired_objects, is_transactional, literal, redact

LOG = logging.getLogger()
LOG.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

POLL_SECONDS = float(os.environ.get("POLL_SECONDS", "1"))
STATEMENT_TIMEOUT_SECONDS = int(os.environ.get("STATEMENT_TIMEOUT_SECONDS", "600"))
BATCH_LIMIT = 40  # BatchExecuteStatement accepts at most 40 statements
# A usage limit created or deleted in the same apply leaves the workgroup MODIFYING for about a
# minute; the Data API rejects submissions meanwhile ("Redshift endpoint is not available")
WORKGROUP_BUSY_SECONDS = int(os.environ.get("WORKGROUP_BUSY_SECONDS", "600"))
WORKGROUP_BUSY_RETRY_SECONDS = 10

LEDGER = "module_admin.managed_objects"
LEDGER_EXISTS_SQL = (
    "select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace "
    "where n.nspname = 'module_admin' and c.relname = 'managed_objects'"
)
BOOTSTRAP_SQL = [
    "CREATE SCHEMA IF NOT EXISTS module_admin",
    "CREATE TABLE IF NOT EXISTS module_admin.managed_objects ("
    "object_key VARCHAR(2048) NOT NULL, object_type VARCHAR(64) NOT NULL, "
    "declaration_hash VARCHAR(64), recorded_at TIMESTAMP DEFAULT GETDATE(), PRIMARY KEY (object_key))",
]


class ReconcileFailed(Exception):
    pass


def _log(event, **fields):
    LOG.info(json.dumps({"event": event, **fields}, default=str))


class DataApi:
    """Minimal synchronous wrapper around the Redshift Data API."""

    def __init__(self, client, workgroup, database, secret_arn=None, sleep=time.sleep, clock=time.monotonic):
        self.client = client
        self.workgroup = workgroup
        self.database = database
        self.secret_arn = secret_arn
        self.sleep = sleep
        self.clock = clock
        self.executed = 0  # statements run, for the error index

    def _target(self):
        target = {"WorkgroupName": self.workgroup, "Database": self.database}
        if self.secret_arn:
            target["SecretArn"] = self.secret_arn
        return target

    def _submit(self, call, **kwargs):
        """Submit a statement, retrying while the workgroup is busy."""
        deadline = self.clock() + WORKGROUP_BUSY_SECONDS
        while True:
            try:
                return call(**kwargs, **self._target())["Id"]
            except ClientError as err:
                if not _workgroup_busy(err) or self.clock() >= deadline:
                    raise
                _log("workgroup_busy_retry", message=str(err)[:300])
                self.sleep(WORKGROUP_BUSY_RETRY_SECONDS)

    def _wait(self, statement_id):
        deadline = self.clock() + STATEMENT_TIMEOUT_SECONDS
        while True:
            desc = self.client.describe_statement(Id=statement_id)
            if desc["Status"] in ("FINISHED", "FAILED", "ABORTED"):
                return desc
            if self.clock() >= deadline:
                self.client.cancel_statement(Id=statement_id)
                return {**desc, "Status": "FAILED", "Error": f"timed out after {STATEMENT_TIMEOUT_SECONDS} s"}
            self.sleep(POLL_SECONDS)

    def query(self, sql):
        """Run one read statement and return its rows as lists of strings (None for NULL)."""
        statement_id = self._submit(self.client.execute_statement, Sql=sql)
        desc = self._wait(statement_id)
        if desc["Status"] != "FINISHED":
            raise ReconcileFailed(f'ReconcileFailed: query "{redact(sql)}" failed: {desc.get("Error")}')
        rows, token = [], None
        while desc.get("HasResultSet"):
            args = {"Id": statement_id, **({"NextToken": token} if token else {})}
            page = self.client.get_statement_result(**args)
            rows.extend([_field(f) for f in record] for record in page["Records"])
            token = page.get("NextToken")
            if not token:
                break
        return rows

    def run(self, statements):
        """Run statements in order: consecutive transactional ones as batches of up to 40."""
        for group, transactional in _groups(statements):
            if transactional:
                for start in range(0, len(group), BATCH_LIMIT):
                    self._run_batch(group[start:start + BATCH_LIMIT])
            else:
                for sql in group:
                    self._run_batch([sql])

    def _run_batch(self, sqls):
        if len(sqls) == 1:
            statement_id = self._submit(self.client.execute_statement, Sql=sqls[0])
        else:
            statement_id = self._submit(self.client.batch_execute_statement, Sqls=sqls)
        desc = self._wait(statement_id)
        if desc["Status"] == "FINISHED":
            self.executed += len(sqls)
            return
        failed, error = 0, desc.get("Error")
        for i, sub in enumerate(desc.get("SubStatements") or []):
            if sub.get("Status") in ("FAILED", "ABORTED") and sub.get("Error"):
                failed, error = i, sub["Error"]
                break
        index = self.executed + failed + 1
        raise ReconcileFailed(f'ReconcileFailed: statement #{index} "{redact(sqls[failed])}" failed: {error}')


def _workgroup_busy(err):
    code = err.response.get("Error", {}).get("Code")
    message = err.response.get("Error", {}).get("Message", "")
    return code == "ConflictException" or (code == "ValidationException" and "not available" in message)


def _field(field):
    if field.get("isNull"):
        return None
    for name in ("stringValue", "longValue", "doubleValue", "booleanValue"):
        if name in field:
            value = field[name]
            return value if isinstance(value, str) else str(value)
    return None


def _groups(statements):
    """[(sql, transactional)] -> [([sql...], transactional)], preserving order."""
    groups = []
    for sql, transactional in statements:
        if groups and groups[-1][1] == transactional and transactional:
            groups[-1][0].append(sql)
        else:
            groups.append(([sql], transactional))
    return groups


# ----
# Ledger and bootstrap
# ----


def ledger_exists(api):
    return int(api.query(LEDGER_EXISTS_SQL)[0][0]) > 0


def bootstrap(admin_api):
    roles = admin_api.query("select count(*) from svv_roles where role_name = 'module_admin'")
    statements = []
    if int(roles[0][0]) == 0:
        statements += ["CREATE ROLE module_admin", "GRANT ROLE sys:superuser TO ROLE module_admin"]
    statements += BOOTSTRAP_SQL
    admin_api.run([(sql, True) for sql in statements])
    _log("bootstrapped", statements=len(statements))
    return bool(statements)


def read_ledger(api):
    return {row[0] for row in api.query(f"select object_key from {LEDGER}")}


def ledger_statements(add, remove, declaration_hash):
    statements = []
    for start in range(0, len(remove), 100):
        keys = ", ".join(literal(k) for k in remove[start:start + 100])
        statements.append(f"DELETE FROM {LEDGER} WHERE object_key IN ({keys})")
    for start in range(0, len(add), 100):
        values = ", ".join(
            f"({literal(k)}, {literal(k.split('|', 1)[0])}, {literal(declaration_hash)})"
            for k in add[start:start + 100]
        )
        statements.append(f"INSERT INTO {LEDGER} (object_key, object_type, declaration_hash) VALUES {values}")
    return statements


# ----
# Entry point
# ----


def handle(event, data_client, sleep=time.sleep, clock=time.monotonic):
    tf = event.get("tf") or {}
    action = tf.get("action", "create")
    inp = {k: v for k, v in event.items() if k != "tf"}
    workgroup, database = inp["workgroup_name"], inp["database"]
    secret = inp.get("admin_secret_arn")
    _log("start", action=action, workgroup=workgroup)

    use_secret = inp.get("auth") == "secret"
    api = DataApi(data_client, workgroup, database, secret if use_secret else None, sleep, clock)

    if not ledger_exists(api):
        if action == "delete":
            return {"declaration_hash": inp.get("declaration_hash"), "created": 0, "repaired": 0,
                    "dropped": 0, "ledger_count": 0}
        if not secret:
            raise ReconcileFailed(
                "ReconcileFailed: the first run needs the Redshift-managed admin secret to create the "
                "module_admin role; set sql_execution_config.method = \"none\" when supplying admin_password."
            )
        bootstrap(DataApi(data_client, workgroup, database, secret, sleep, clock))

    ledger = read_ledger(api)
    present, user_limits = reconcile.present_keys(api.query)

    if action == "delete":
        result = reconcile.plan_delete(ledger, present)
    else:
        desired = desired_objects(inp.get("declaration"), inp.get("idc"), inp.get("account_id"))
        result = reconcile.plan(desired, ledger, present, user_limits)

    statements = [(sql, is_transactional(key)) for key, sql, _ in result.statements]
    _log("plan", action=action, created=result.created, repaired=result.repaired, dropped=result.dropped,
         statements=[redact(sql) for sql, _ in statements])
    api.run(statements)
    api.run([(sql, True) for sql in ledger_statements(result.ledger_add, result.ledger_remove,
                                                     inp.get("declaration_hash") or "")])

    ledger_count = len((ledger | set(result.ledger_add)) - set(result.ledger_remove))
    output = {"declaration_hash": inp.get("declaration_hash"), "created": result.created,
              "repaired": result.repaired, "dropped": result.dropped, "ledger_count": ledger_count}
    _log("done", action=action, **output)
    return output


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
    client = boto3.client("redshift-data")
    return with_propagation_retry(lambda: handle(event, client))
