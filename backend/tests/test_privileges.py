"""F7.1: the application role holds exactly the privileges the code uses (migration 0011).

Needs a real PostgreSQL. The matrix test pins every table grant of `bahisaathi_app`, so a
new table, or a widened grant on an old one, fails until this file is changed on purpose.
The refusal tests prove the database itself says no -- each statement carries `WHERE
false`, so even if a grant came back no row could be touched by running the test.
"""

from __future__ import annotations

import pytest
from sqlalchemy import text
from sqlalchemy.exc import ProgrammingError

from bahisaathi.db.session import tenant_session
from tests.test_sales import q

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

RO = "INSERT,SELECT"  # append-only: the ledger, its extensions, the logs
RW = "INSERT,SELECT,UPDATE"  # updated (or row-locked) by the code, never deleted

EXPECTED = {
    # Ledger and its 1:1 / 1:n extensions: append-only (CLAUDE.md rule 3).
    "txn": RO, "ledger_line": RO, "sale": RO, "sale_line": RO, "payment": RO,
    "stock_movement": RO, "purchase": RO, "purchase_line": RO, "supplier_payment": RO,
    "expense": RO, "shop_profile": RO, "audit_log": RO, "change_log": RO,
    # Voice usage (0013): START and SETTLE rows, appended, never rewritten.
    "voice_usage": RO,
    # Fingerprint public keys (0017, D-065): turning off is a new row, never an edit.
    "biometric_key": RO,
    # No table-wide UPDATE since 0011 (one column of the first two: COLUMN_GRANTS).
    "customer": RO, "supplier": RO, "expense_category": RO, "phone_directory": RO,
    "assertion_nonce": RO,
    # The idempotency record: append-only too, so a stored content hash cannot be rewritten.
    "sync_envelope": RO,
    # Updated: PIN state, device binding, OTP attempts, token rotation, the shop name,
    # item edits and weighted-average cost.
    "app_user": RW, "device": RW, "otp_request": RW, "google_identity": RW,
    "refresh_token": RW, "shop": RW,
    "product": RW, "product_cost_state": RW,
}

NO_DELETE = ("app_user", "assertion_nonce", "customer", "device", "otp_request",
             "google_identity", "phone_directory", "refresh_token", "shop", "sync_envelope",
             "biometric_key")
NO_UPDATE = ("customer", "supplier", "expense_category", "phone_directory", "assertion_nonce",
             "sync_envelope", "biometric_key")


def _refused(tenant_id, statement):
    with pytest.raises(ProgrammingError) as exc_info:
        with tenant_session(tenant_id) as db:
            db.execute(text(statement))
    assert "permission denied" in str(exc_info.value).lower(), statement


# EFFECTIVE privileges (has_table_privilege): whoever granted them, PUBLIC included --
# not information_schema, which hides other grantors' grants (independent review, F7.1).
_EFFECTIVE = """
    SELECT c.relname, string_agg(p.priv, ',' ORDER BY p.priv)
    FROM pg_class c
    CROSS JOIN (VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE'),
                       ('REFERENCES'), ('TRIGGER')) AS p(priv)
    WHERE c.relnamespace = 'bahi'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
      AND has_table_privilege('bahisaathi_app', c.oid, p.priv)
    GROUP BY c.relname
"""


def test_the_app_role_holds_exactly_the_expected_table_privileges(admin_session):
    assert dict(admin_session.execute(text(_EFFECTIVE)).all()) == EXPECTED


def test_the_app_role_can_delete_or_truncate_nothing(admin_session):
    held = {
        t: privs for t, privs in admin_session.execute(text(_EFFECTIVE)).all()
        if {"DELETE", "TRUNCATE", "TRIGGER", "REFERENCES"} & set(privs.split(","))
    }
    assert held == {}


# Taking a party off the list (0018, D-072): this column and no other.
COLUMN_GRANTS = ["customer.archived_at:UPDATE", "supplier.archived_at:UPDATE"]


def test_only_the_declared_column_level_grants_exist(admin_session):
    """Column grants are invisible to the table matrix: `GRANT UPDATE (name) ON customer`
    would otherwise pass every other test here."""
    columns = admin_session.execute(text(
        "SELECT c.relname || '.' || a.attname || ':' || x.privilege_type "
        "FROM pg_attribute a "
        "JOIN pg_class c ON c.oid = a.attrelid "
        "CROSS JOIN LATERAL aclexplode(a.attacl) AS x "
        "WHERE c.relnamespace = 'bahi'::regnamespace AND a.attacl IS NOT NULL "
        "AND x.grantee IN (0, 'bahisaathi_app'::regrole)"
    )).scalars().all()
    assert sorted(columns) == COLUMN_GRANTS


@pytest.mark.parametrize("table", ["customer", "supplier"])
@pytest.mark.parametrize("column", ["name", "name_normalised", "phone_bidx"])
def test_a_partys_details_still_cannot_be_changed(make_shop, table, column):
    tenant_id, _, _ = make_shop()
    _refused(tenant_id, f"UPDATE {q(table)} SET {column} = NULL WHERE false")


def test_the_app_role_belongs_to_no_role_and_bypasses_nothing(admin_session):
    """A membership would let it SET ROLE into another role's privileges, even NOINHERIT."""
    memberships = admin_session.execute(text(
        "SELECT count(*) FROM pg_auth_members WHERE member = 'bahisaathi_app'::regrole"
    )).scalar_one()
    attrs = admin_session.execute(text(
        "SELECT rolsuper, rolbypassrls, rolcreaterole, rolcreatedb FROM pg_roles "
        "WHERE rolname = 'bahisaathi_app'"
    )).one()
    assert memberships == 0
    assert tuple(attrs) == (False, False, False, False)


@pytest.mark.parametrize("table", NO_DELETE)
def test_delete_is_refused_by_the_database(make_shop, table):
    tenant_id, _, _ = make_shop()
    _refused(tenant_id, f"DELETE FROM {q(table)} WHERE false")


@pytest.mark.parametrize("table", NO_UPDATE)
def test_update_is_refused_where_nothing_updates(make_shop, table):
    tenant_id, _, _ = make_shop()
    _refused(tenant_id, f"UPDATE {q(table)} SET tenant_id = tenant_id WHERE false")


@pytest.mark.parametrize("table", sorted(EXPECTED))
def test_truncate_is_refused_on_every_table(make_shop, table):
    tenant_id, _, _ = make_shop()
    _refused(tenant_id, f"TRUNCATE {q(table)}")
