import pytest

import handler
import reconcile

SECRET = "arn:aws:secretsmanager:us-east-1:111122223333:secret:redshift!acme-dev-admin-AbCdEf"


class FakeDataApi:
    """Stands in for the redshift-data client and records what ran, and with which credentials."""

    def __init__(self, ledger_exists=True, ledger=(), present=None, fail_on=None, module_admin=True):
        self.ledger_exists = ledger_exists
        self.ledger = list(ledger)
        self.present = present or {}
        self.fail_on = fail_on
        self.module_admin = module_admin
        self.ran = []  # (sqls, used_secret)
        self.results = {}
        self.counter = 0

    def _store(self, sqls, rows=None, error=None, sub=None):
        self.counter += 1
        sid = f"s{self.counter}"
        self.results[sid] = (rows, error, sub)
        return {"Id": sid}

    def _rows_for(self, sql):
        if sql == handler.LEDGER_EXISTS_SQL:
            return [[{"longValue": 1 if self.ledger_exists else 0}]]
        if "role_name = 'module_admin'" in sql:
            return [[{"longValue": 1 if self.module_admin else 0}]]
        if sql.startswith("select object_key"):
            return [[{"stringValue": k}] for k in self.ledger]
        for kind, query in reconcile.STATE_QUERIES.items():
            if sql == query:
                return [[{"stringValue": v} if v is not None else {"isNull": True} for v in row]
                        for row in self.present.get(kind, [])]
        return None

    def execute_statement(self, Sql, WorkgroupName, Database, SecretArn=None):
        rows = self._rows_for(Sql)
        if rows is None:
            self.ran.append(([Sql], SecretArn is not None))
            if self.fail_on and self.fail_on in Sql:
                return self._store([Sql], error="ERROR: permission denied")
        return self._store([Sql], rows=rows)

    def batch_execute_statement(self, Sqls, WorkgroupName, Database, SecretArn=None):
        self.ran.append((list(Sqls), SecretArn is not None))
        for i, sql in enumerate(Sqls):
            if self.fail_on and self.fail_on in sql:
                sub = [{"Status": "FINISHED"}] * i + [{"Status": "FAILED", "Error": "ERROR: role exists"}]
                return self._store(Sqls, error="batch failed", sub=sub)
        return self._store(Sqls)

    def describe_statement(self, Id):
        rows, error, sub = self.results[Id]
        if error:
            return {"Status": "FAILED", "Error": error, "SubStatements": sub or []}
        return {"Status": "FINISHED", "HasResultSet": rows is not None}

    def get_statement_result(self, Id, NextToken=None):
        return {"Records": self.results[Id][0]}

    def cancel_statement(self, Id):
        return {}

    def statements(self):
        return [sql for sqls, _ in self.ran for sql in sqls]


def event(action="create", declaration=None, **extra):
    inp = {
        "workgroup_name": "acme-dev", "database": "dev", "admin_secret_arn": SECRET, "auth": "iam",
        "account_id": "111122223333", "idc": {"enabled": False},
        "declaration": declaration if declaration is not None else {
            "roles": {"analyst": {"member_of": [], "grants": []}},
            "users": {"alice": {"roles": ["analyst"], "connection_limit": None}},
        },
        "declaration_hash": "abc123",
    }
    inp.update(extra)
    return {**inp, "tf": {"action": action, "prev_input": None}}


def no_sleep(_):
    return None


def test_first_run_bootstraps_with_the_secret_then_uses_iam():
    api = FakeDataApi(ledger_exists=False, module_admin=False)

    result = handler.handle(event(), api, sleep=no_sleep)

    bootstrap_sqls, used_secret = api.ran[0]
    assert used_secret
    assert bootstrap_sqls[:2] == ["CREATE ROLE module_admin", "GRANT ROLE sys:superuser TO ROLE module_admin"]
    assert all(not used for _, used in api.ran[1:])
    assert result == {"declaration_hash": "abc123", "created": 3, "repaired": 0, "dropped": 0,
                      "ledger_count": 3}


def test_bootstrap_runs_only_once():
    api = FakeDataApi(ledger_exists=True)
    handler.handle(event(), api, sleep=no_sleep)
    assert not any("module_admin" in sql and "CREATE ROLE" in sql for sql in api.statements())


def test_bootstrap_without_managed_secret_explains_the_alternative():
    api = FakeDataApi(ledger_exists=False)
    with pytest.raises(handler.ReconcileFailed, match='method = \\"none\\"|method = "none"'):
        handler.handle(event(admin_secret_arn=None), api, sleep=no_sleep)


def test_statements_and_their_ledger_rows_run_in_one_batch():
    api = FakeDataApi()
    handler.handle(event(), api, sleep=no_sleep)
    assert len(api.ran) == 1
    work = api.ran[0][0]
    assert work[:3] == ['CREATE ROLE "analyst"', 'CREATE USER "alice" PASSWORD DISABLE',
                        'GRANT ROLE "analyst" TO "alice"']
    assert work[3].startswith("INSERT INTO module_admin.managed_objects")
    assert all(f"'{k}'" in work[3] for k in ("role|analyst", "user|alice", "user_role|alice|analyst"))


def test_ledger_rows_commit_with_their_batch_before_a_later_failure():
    users = {f"user_{i:02}": {"roles": [], "connection_limit": None} for i in range(45)}
    api = FakeDataApi(fail_on='"user_44"')
    with pytest.raises(handler.ReconcileFailed) as err:
        handler.handle(event(declaration={"users": users}), api, sleep=no_sleep)
    first, second = api.ran[0][0], api.ran[1][0]
    assert len(first) == handler.BATCH_LIMIT and first[-1].startswith("INSERT INTO module_admin")
    assert "'user|user_00'" in first[-1] and "'user|user_38'" in first[-1] and "user_39" not in first[-1]
    assert second[0] == 'CREATE USER "user_39" PASSWORD DISABLE'
    assert len(api.ran) == 2  # nothing ran after the failure
    # the index counts object statements only, not the ledger INSERT of batch 1
    assert str(err.value).startswith('ReconcileFailed: statement #45 "CREATE USER "user_44"')


def test_non_transactional_create_is_journaled_right_after_it():
    declaration = {"s3tables_schemas": [{"schema": "lake", "link_database": "acme_dev_sales",
                                         "region": "us-east-1", "grant_to_roles": ["analyst"]}],
                   "roles": {"analyst": {}}}
    api = FakeDataApi(fail_on="GRANT USAGE")
    with pytest.raises(handler.ReconcileFailed, match="statement #3"):
        handler.handle(event(declaration=declaration), api, sleep=no_sleep)
    ran = [sqls for sqls, _ in api.ran]
    assert ran[0][0] == 'CREATE ROLE "analyst"' and "'role|analyst'" in ran[0][1]
    assert ran[1][0].startswith('CREATE EXTERNAL SCHEMA "lake"')
    assert ran[2] == ["INSERT INTO module_admin.managed_objects (object_key, object_type, declaration_hash) "
                      "VALUES ('s3t_schema|lake', 's3t_schema', 'abc123')"]


def test_failed_ledger_write_is_not_reported_as_an_object_statement():
    api = FakeDataApi(fail_on="INSERT INTO")
    with pytest.raises(handler.ReconcileFailed, match='^ReconcileFailed: ledger update "INSERT INTO'):
        handler.handle(event(), api, sleep=no_sleep)


def test_adopted_objects_are_recorded_after_the_statements():
    present = {"role": [["analyst"]]}
    api = FakeDataApi(present=present)
    handler.handle(event(), api, sleep=no_sleep)
    work, after = api.ran[0][0], api.ran[1][0]
    assert "'role|analyst'" not in work[-1]
    assert after == ["INSERT INTO module_admin.managed_objects (object_key, object_type, declaration_hash) "
                     "VALUES ('role|analyst', 'role', 'abc123')"]


def _update(declaration, prev_declaration, **extra):
    evt = event("update", declaration=declaration, **extra)
    prev = {k: v for k, v in evt.items() if k != "tf"}
    evt["tf"]["prev_input"] = {**prev, "declaration": prev_declaration}
    return evt


S3T = {"schema": "lake", "link_database": "acme_dev_sales", "region": "us-east-1", "grant_to_roles": []}


def test_changed_attributes_of_a_managed_object_are_refused():
    api = FakeDataApi(ledger=["s3t_schema|lake"], present={"s3t_schema": [["lake"]]})
    evt = _update({"s3tables_schemas": [{**S3T, "link_database": "other"}]}, {"s3tables_schemas": [S3T]})
    with pytest.raises(handler.ReconcileFailed, match="s3t_schema\\|lake.*new name.*next"):
        handler.handle(evt, api, sleep=no_sleep)
    assert api.ran == []


def test_unchanged_or_unmanaged_attributes_are_not_refused():
    present = {"s3t_schema": [["lake"]], "user": [["alice", "UNLIMITED"]]}
    # not in the ledger (never created by the module): nothing to refuse
    api = FakeDataApi(present=present)
    handler.handle(_update({"s3tables_schemas": [{**S3T, "region": "us-west-2"}]}, {"s3tables_schemas": [S3T]}),
                   api, sleep=no_sleep)
    # user connection limits are repaired, not refused
    users = {"alice": {"roles": [], "connection_limit": 5}}
    api = FakeDataApi(ledger=["user|alice"], present=present)
    handler.handle(_update({"users": users}, {"users": {"alice": {"roles": [], "connection_limit": None}}}),
                   api, sleep=no_sleep)
    assert 'ALTER USER "alice" CONNECTION LIMIT 5' in api.statements()


def test_failure_reports_statement_number_with_literals_redacted():
    api = FakeDataApi(fail_on="GRANT ROLE")
    with pytest.raises(handler.ReconcileFailed) as err:
        handler.handle(event(), api, sleep=no_sleep)
    assert str(err.value) == ('ReconcileFailed: statement #3 "GRANT ROLE "analyst" TO "alice"" failed: '
                              "ERROR: role exists")


def test_non_transactional_statements_run_on_their_own():
    declaration = {"s3tables_schemas": [{"schema": "lake", "link_database": "acme_dev_sales",
                                         "region": "us-east-1", "grant_to_roles": []}]}
    api = FakeDataApi()
    api.fail_on = "LITERAL-NEVER"
    handler.handle(event(declaration=declaration), api, sleep=no_sleep)
    first = api.ran[0][0]
    assert len(first) == 1 and first[0].startswith('CREATE EXTERNAL SCHEMA "lake"')
    assert "'***'" in handler.redact(first[0])


def test_delete_drops_ledger_objects_in_reverse_order():
    ledger = ["role|analyst", "user|alice", "user_role|alice|analyst"]
    present = {"role": [["analyst"]], "user": [["alice", "UNLIMITED"]], "user_role": [["alice", "analyst"]]}
    api = FakeDataApi(ledger=ledger, present=present)

    result = handler.handle(event("delete"), api, sleep=no_sleep)

    assert api.ran[0][0] == ['REVOKE ROLE "analyst" FROM "alice"', 'DROP USER "alice"', 'DROP ROLE "analyst" FORCE']
    assert result["dropped"] == 3 and result["ledger_count"] == 0


def test_delete_before_any_bootstrap_does_nothing():
    api = FakeDataApi(ledger_exists=False)
    assert handler.handle(event("delete"), api, sleep=no_sleep)["dropped"] == 0
    assert api.ran == []


def test_more_than_forty_statements_are_split_into_batches():
    users = {f"user_{i}": {"roles": [], "connection_limit": None} for i in range(85)}
    api = FakeDataApi()
    handler.handle(event(declaration={"users": users}), api, sleep=no_sleep)
    assert [len(sqls) for sqls, _ in api.ran[:3]] == [40, 40, 8]  # 39 creates + their ledger INSERT per batch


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


def _client_error(code, message):
    from botocore.exceptions import ClientError
    return ClientError({"Error": {"Code": code, "Message": message}}, "ExecuteStatement")


def test_submit_retries_while_workgroup_busy():
    calls, slept = [], []

    def execute_statement(**kwargs):
        calls.append(kwargs)
        if len(calls) < 3:
            raise _client_error("ValidationException", "Redshift endpoint is not available.")
        return {"Id": "s1"}

    api = handler.DataApi(None, "wg", "dev", SECRET, sleep=slept.append, clock=lambda: 0)
    assert api._submit(execute_statement, Sql="select 1") == "s1"
    assert len(calls) == 3 and slept == [handler.WORKGROUP_BUSY_RETRY_SECONDS] * 2
    assert calls[0]["WorkgroupName"] == "wg" and calls[0]["SecretArn"] == SECRET


def test_submit_gives_up_after_busy_window():
    times = iter([0, handler.WORKGROUP_BUSY_SECONDS + 1]).__next__

    def execute_statement(**kwargs):
        raise _client_error("ConflictException", "An operation is running on the serverless workgroup.")

    api = handler.DataApi(None, "wg", "dev", sleep=lambda s: None, clock=times)
    with pytest.raises(Exception, match="operation is running"):
        api._submit(execute_statement, Sql="select 1")


def test_submit_does_not_retry_other_validation_errors():
    def execute_statement(**kwargs):
        raise _client_error("ValidationException", "Database dev does not exist.")

    api = handler.DataApi(None, "wg", "dev", sleep=lambda s: pytest.fail("should not sleep"), clock=lambda: 0)
    with pytest.raises(Exception, match="does not exist"):
        api._submit(execute_statement, Sql="select 1")
