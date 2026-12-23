import pytest

import render
from render import InvalidIdentifier


def test_identifiers_are_quoted_and_validated():
    assert render.ident("analyst") == '"analyst"'
    assert render.qualified("sales.orders") == '"sales"."orders"'
    for bad in ['x"; DROP TABLE t; --', "1abc", "a b", "", "a" * 128, None]:
        with pytest.raises(InvalidIdentifier):
            render.ident(bad)


def test_role_names_allow_system_and_identity_center_roles():
    assert render.role_ident("sys:superuser") == '"sys:superuser"'
    assert render.role_ident("awsidc:Data Engineers") == '"awsidc:Data Engineers"'
    with pytest.raises(InvalidIdentifier):
        render.role_ident('evil"; drop')


def test_literals_escape_quotes_and_redaction_hides_them():
    assert render.literal("it's") == "'it''s'"
    sql = "CREATE USER x PASSWORD 'S3cret''s' CONNECTION LIMIT 5"
    assert render.redact(sql) == "CREATE USER x PASSWORD '***' CONNECTION LIMIT 5"


def test_keys_reject_the_separator():
    with pytest.raises(InvalidIdentifier):
        render.make_key("role", "a|b")


def test_users_have_no_password():
    sql = render.create_sql("user|alice", {"connection_limit": 10})
    assert sql == 'CREATE USER "alice" PASSWORD DISABLE CONNECTION LIMIT 10'


@pytest.mark.parametrize("key,create,drop", [
    ("role|analyst", 'CREATE ROLE "analyst"', 'DROP ROLE "analyst" FORCE'),
    ("role_membership|analyst|reader", 'GRANT ROLE "reader" TO ROLE "analyst"',
     'REVOKE ROLE "reader" FROM ROLE "analyst"'),
    ("user_role|alice|analyst", 'GRANT ROLE "analyst" TO "alice"', 'REVOKE ROLE "analyst" FROM "alice"'),
    ("group|etl", 'CREATE GROUP "etl"', 'DROP GROUP "etl"'),
    ("group_member|etl|alice", 'ALTER GROUP "etl" ADD USER "alice"', 'ALTER GROUP "etl" DROP USER "alice"'),
    ("grant|analyst|all_tables_in_schema|sales|SELECT",
     'GRANT SELECT ON ALL TABLES IN SCHEMA "sales" TO ROLE "analyst"',
     'REVOKE SELECT ON ALL TABLES IN SCHEMA "sales" FROM ROLE "analyst"'),
    ("datashare_schema|sales_share|sales", 'ALTER DATASHARE "sales_share" ADD SCHEMA "sales"',
     'ALTER DATASHARE "sales_share" REMOVE SCHEMA "sales"'),
    ("datashare_consumer|sales_share|account|444455556666",
     "GRANT USAGE ON DATASHARE \"sales_share\" TO ACCOUNT '444455556666'",
     "REVOKE USAGE ON DATASHARE \"sales_share\" FROM ACCOUNT '444455556666'"),
    ("s3t_usage|lake|analyst", 'GRANT USAGE ON SCHEMA "lake" TO ROLE "analyst"',
     'REVOKE USAGE ON SCHEMA "lake" FROM ROLE "analyst"'),
])
def test_create_and_drop(key, create, drop):
    assert render.create_sql(key) == create
    assert render.drop_sql(key) == drop


def test_identity_center_provider_and_group_roles():
    objects = render.desired_objects({}, {
        "enabled": True, "provider_name": "acme_idc", "namespace": "awsidc",
        "application_arn": "arn:aws:sso::111122223333:application/ssoins-1/apl-1",
        "iam_role_arn": "arn:aws:iam::111122223333:role/acme-idc",
        "group_role_mappings": {"Analysts": ["analyst"]},
    })
    assert "idc_role|awsidc:Analysts" in objects
    assert "role_membership|awsidc:Analysts|analyst" in objects
    sql = render.create_sql("idc_provider|acme_idc", objects["idc_provider|acme_idc"])
    assert sql.startswith('CREATE IDENTITY PROVIDER "acme_idc" TYPE AWSIDC NAMESPACE \'awsidc\'')
    assert not render.is_transactional("idc_provider|acme_idc")


def test_s3tables_schema_is_read_only_external_schema():
    objects = render.desired_objects(
        {"s3tables_schemas": [{"schema": "lake", "link_database": "acme_dev_sales", "region": "us-east-1",
                               "grant_to_roles": ["analyst"]}]},
        account_id="111122223333",
    )
    sql = render.create_sql("s3t_schema|lake", objects["s3t_schema|lake"])
    assert sql == ("CREATE EXTERNAL SCHEMA \"lake\" FROM DATA CATALOG DATABASE 'acme_dev_sales' "
                   "IAM_ROLE default REGION 'us-east-1' CATALOG_ID '111122223333'")
    assert "s3t_usage|lake|analyst" in objects


def test_consumed_share_from_another_account():
    objects = render.desired_objects({"datashares": {"consume": {"shared": {
        "producer_arn": "arn:aws:redshift:us-east-1:444455556666:datashare:ns-uuid/sales_share",
        "database_name": "sales_shared",
    }}}}, account_id="111122223333")
    sql = render.create_sql("consume_db|sales_shared", objects["consume_db|sales_shared"])
    assert sql == ("CREATE DATABASE \"sales_shared\" FROM DATASHARE \"sales_share\" OF ACCOUNT '444455556666' "
                   "NAMESPACE 'ns-uuid'")


def test_declaration_with_invalid_name_fails_before_running_anything():
    with pytest.raises(InvalidIdentifier):
        render.desired_objects({"roles": {"ok": {"grants": [
            {"privileges": ["SELECT"], "object_type": "table", "object_name": 'sales.x"; drop'}]}}})
    with pytest.raises(InvalidIdentifier):
        render.desired_objects({"roles": {"ok": {"grants": [
            {"privileges": ["SELECT; DROP"], "object_type": "table", "object_name": "sales.orders"}]}}})
