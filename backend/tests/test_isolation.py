"""Shop isolation — the Milestone 2 gate.

The gate: "One shop cannot read or change another's data in tests."

These tests attack isolation at the layer that actually has to hold. Testing only
through the API would prove that the current handlers filter correctly, which is a
statement about today's code rather than about the system; the first handler that
forgets a WHERE clause would pass such a suite and leak. So the attacks here run as the
application database role directly, with raw SQL, deliberately omitting any tenant
filter — which is exactly what a SQL-injection or a buggy query would do.
"""

from __future__ import annotations

import uuid

import pytest
from sqlalchemy import text
from sqlalchemy.exc import DBAPIError, ProgrammingError

from bahisaathi.auth.models import RLS_EXEMPT_TABLES
from bahisaathi.db.base import SCHEMA
from bahisaathi.db.session import app_engine, system_session, tenant_session

# Needs a real PostgreSQL -- see conftest.py's `database` fixture and
# `pytest_collection_modifyitems` for what gates this (skipped by default; opt in with
# --run-db-tests or BAHI_RUN_DB_TESTS=1, which still requires BAHI_TEST_DATABASE_URL,
# a recognised-local host and BAHI_ALLOW_TEST_DB_RESET=1 before anything is dropped).
pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

# Tables that must never leak across tenants. Bare names, deliberately: these are
# compared against `pg_class.relname`, which is never schema-qualified regardless of
# which schema the table actually lives in. Use q() below to build a qualified
# reference for an actual DML/DDL statement against one of these tables.
TENANT_TABLES = [
    "shop",
    "app_user",
    "device",
    "assertion_nonce",
    "refresh_token",
    "audit_log",
    "change_log",
    "sync_envelope",
    "customer",
    "txn",
    "ledger_line",
    "sale",
    "payment",
    "sale_line",
    "product",
    "stock_movement",
    "supplier",
    "purchase",
    "purchase_line",
    "supplier_payment",
    "product_cost_state",
    "expense_category",
    "expense",
    "shop_profile",
    "voice_usage",
]


def q(table: str) -> str:
    """Schema-qualify a table name for use inside raw SQL text.

    Every table here lives in `bahi`, not `public` -- the default `search_path` is
    `"$user", public`, and nothing in this project sets it to include `bahi`. An
    unqualified reference does not resolve to the wrong table; it resolves to no
    table at all, raising "relation does not exist" rather than quietly testing
    nothing. A few tests below were written before the `bahi` schema existed and
    went undetected in exactly that way until this review.
    """
    return f"{SCHEMA}.{table}"


@pytest.fixture
def two_shops(make_shop):
    a = make_shop("Shop A")
    b = make_shop("Shop B")
    return a, b


def test_app_role_is_not_superuser_and_cannot_bypass_rls():
    """If the role could bypass RLS, every other test in this file would pass vacuously.

    This is the assertion that makes the rest meaningful, so it runs first.
    """
    with app_engine().connect() as conn:
        row = conn.execute(
            text(
                "SELECT rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user"
            )
        ).one()
    assert row.rolsuper is False, "application role must not be superuser"
    assert row.rolbypassrls is False, "application role must not have BYPASSRLS"


def test_rls_is_enabled_and_forced_on_every_tenant_table():
    with app_engine().connect() as conn:
        rows = conn.execute(
            # CAST(:schema AS regnamespace), not :schema::regnamespace. SQLAlchemy's
            # text() bind scanner will not treat :name as a parameter when '::'
            # follows it, so the literal string ':schema' reached PostgreSQL and this
            # test -- the one pinning CLAUDE.md rule 8 -- died on a syntax error
            # before asserting anything, in every environment, since it was written.
            text(
                """
                SELECT relname, relrowsecurity, relforcerowsecurity
                FROM pg_class
                WHERE relkind = 'r' AND relnamespace = CAST(:schema AS regnamespace)
                """
            ),
            {"schema": SCHEMA},
        ).all()
    status = {r.relname: (r.relrowsecurity, r.relforcerowsecurity) for r in rows}
    for table in TENANT_TABLES:
        enabled, forced = status[table]
        assert enabled, f"{table}: row level security is not enabled"
        assert forced, f"{table}: row level security is not FORCEd"


def test_select_without_tenant_filter_returns_only_own_rows(two_shops):
    """The core of the gate.

    A query with no WHERE clause at all must still see only one shop's rows.
    """
    (tenant_a, _, _), (tenant_b, _, _) = two_shops

    with tenant_session(tenant_a) as db:
        shops = db.execute(text(f"SELECT id FROM {q('shop')}")).scalars().all()
        assert shops == [tenant_a]
        users = db.execute(text(f"SELECT tenant_id FROM {q('app_user')}")).scalars().all()
        assert set(users) == {tenant_a}

    with tenant_session(tenant_b) as db:
        shops = db.execute(text(f"SELECT id FROM {q('shop')}")).scalars().all()
        assert shops == [tenant_b]


def test_targeted_select_for_another_tenant_returns_nothing(two_shops):
    """Asking for the other shop by its exact id yields nothing, not an error.

    Returning zero rows rather than "forbidden" also means this cannot be used to
    confirm that a given tenant id exists.
    """
    (tenant_a, _, _), (tenant_b, owner_b, _) = two_shops

    with tenant_session(tenant_a) as db:
        for table in ("app_user", "device", "audit_log", "change_log", "sync_envelope"):
            count = db.execute(
                text(f"SELECT count(*) FROM {q(table)} WHERE tenant_id = :t"),
                {"t": tenant_b},
            ).scalar_one()
            assert count == 0, f"{table}: shop A could count shop B's rows"

        assert (
            db.execute(
                text(f"SELECT count(*) FROM {q('shop')} WHERE id = :t"), {"t": tenant_b}
            ).scalar_one()
            == 0
        )
        assert (
            db.execute(
                text(f"SELECT count(*) FROM {q('app_user')} WHERE id = :u"),
                {"u": owner_b},
            ).scalar_one()
            == 0
        )


def test_cannot_update_another_tenants_rows(two_shops):
    """An UPDATE aimed at the other shop must affect zero rows."""
    (tenant_a, _, _), (tenant_b, owner_b, _) = two_shops

    with tenant_session(tenant_a) as db:
        result = db.execute(
            text(f"UPDATE {q('app_user')} SET display_name = 'hacked' WHERE id = :u"),
            {"u": owner_b},
        )
        assert result.rowcount == 0
        result = db.execute(text(f"UPDATE {q('shop')} SET name = 'hacked'"))
        assert result.rowcount == 1  # its own row only

    with tenant_session(tenant_b) as db:
        name = db.execute(
            text(f"SELECT display_name FROM {q('app_user')} WHERE id = :u"),
            {"u": owner_b},
        ).scalar_one()
        assert name == "Owner", "shop B's user was modified by shop A"
        shop_name = db.execute(text(f"SELECT name FROM {q('shop')}")).scalar_one()
        assert shop_name == "Shop B"


def test_cannot_delete_another_tenants_rows(two_shops):
    """Since 0011 (F7.1) the app role may not DELETE at all, which is stronger than the
    tenant policy this test first exercised: the statement is refused outright, and shop
    B's row is still there either way."""
    (tenant_a, _, _), (tenant_b, owner_b, _) = two_shops

    with pytest.raises(ProgrammingError) as exc_info:
        with tenant_session(tenant_a) as db:
            db.execute(text(f"DELETE FROM {q('app_user')} WHERE id = :u"), {"u": owner_b})
    assert "permission denied" in str(exc_info.value).lower()

    with tenant_session(tenant_b) as db:
        assert (
            db.execute(text(f"SELECT count(*) FROM {q('app_user')}")).scalar_one() == 1
        ), "shop B's user was deleted by shop A"


def test_cannot_insert_a_row_belonging_to_another_tenant(two_shops):
    """WITH CHECK must stop a write that labels itself with another tenant's id.

    Without a separate INSERT policy, a USING-only setup would happily accept this and
    the row would simply become invisible to its author — a silent cross-tenant write.
    """
    (tenant_a, _, _), (tenant_b, _, _) = two_shops

    with pytest.raises(DBAPIError) as exc_info:
        with tenant_session(tenant_a) as db:
            db.execute(
                text(
                    f"""
                    INSERT INTO {q('app_user')} (tenant_id, id, role, display_name, status)
                    VALUES (:t, :i, 'HELPER', 'injected', 'ACTIVE')
                    """
                ),
                {"t": tenant_b, "i": uuid.uuid4()},
            )
    assert "row-level security" in str(exc_info.value).lower()

    with tenant_session(tenant_b) as db:
        assert db.execute(text(f"SELECT count(*) FROM {q('app_user')}")).scalar_one() == 1


def test_session_without_tenant_sees_nothing(two_shops):
    """Forgetting to set the tenant must fail closed.

    `current_setting('app.tenant_id', true)` is NULL when unset, and `tenant_id = NULL`
    is NULL rather than true, so every policy denies. A session that forgot the GUC
    sees zero rows instead of every shop.
    """
    with system_session() as db:
        for table in TENANT_TABLES:
            count = db.execute(text(f"SELECT count(*) FROM {q(table)}")).scalar_one()
            assert count == 0, f"{table}: visible without a tenant set"


def test_only_the_documented_tables_are_exempt_from_rls():
    """Pins the exemption list.

    A new table added without RLS fails here, which is the point: the exemption is a
    considered decision about two pre-auth tables, not a default for anything new.
    """
    with app_engine().connect() as conn:
        rows = conn.execute(
            text(
                """
                SELECT relname FROM pg_class
                WHERE relkind = 'r'
                  AND relnamespace = CAST(:schema AS regnamespace)
                  AND NOT relrowsecurity
                """
            ),
            {"schema": SCHEMA},
        ).scalars().all()
    unprotected = set(rows) - {"alembic_version"}
    assert unprotected == set(RLS_EXEMPT_TABLES), (
        f"unexpected tables without RLS: {unprotected - set(RLS_EXEMPT_TABLES)}; "
        f"missing from exemption list: {set(RLS_EXEMPT_TABLES) - unprotected}"
    )


def test_tenant_guc_does_not_survive_the_transaction(two_shops):
    """`SET LOCAL` must not leak through the connection pool.

    This is the classic way a pooled multi-tenant application leaks under load: a
    plain `SET` persists on the pooled connection and the next request inherits it.
    """
    (tenant_a, _, _), _ = two_shops

    with tenant_session(tenant_a) as db:
        assert db.execute(text(f"SELECT count(*) FROM {q('shop')}")).scalar_one() == 1

    # A fresh session on the same pool must start with no tenant.
    with system_session() as db:
        leaked = db.execute(
            text("SELECT current_setting('app.tenant_id', true)")
        ).scalar()
        assert not leaked, f"tenant id leaked onto a pooled connection: {leaked}"
        assert db.execute(text(f"SELECT count(*) FROM {q('shop')}")).scalar_one() == 0


def test_app_role_cannot_write_append_only_tables(two_shops):
    """CLAUDE.md rule 3: no UPDATE or DELETE privilege on the audit log.

    The enforcement is the absence of the grant, so the error is a permission failure
    rather than a policy miss -- the explicit "permission denied" assertion is what
    tells the two apart. A missing-relation error ("does not exist") would satisfy
    `pytest.raises(ProgrammingError)` just as well, so that bare check alone would
    pass whether or not the grant actually denies anything, which is why the message
    content is asserted too, and why `q()` is used rather than a bare table name.

    Checks the actual row content before and after, not only a row count: a count
    alone would not notice an UPDATE that changed a field without changing how many
    rows exist, which is exactly the shape of damage a real UPDATE grant would do.
    """
    (tenant_a, _, _), _ = two_shops

    with tenant_session(tenant_a) as db:
        before = db.execute(
            text(f"SELECT seq, action FROM {q('audit_log')} ORDER BY seq LIMIT 1")
        ).one_or_none()
        assert before is not None, "expected at least one real audit_log row from setup"

    for statement in (
        f"UPDATE {q('audit_log')} SET action = 'TAMPERED'",
        f"DELETE FROM {q('audit_log')}",
    ):
        with pytest.raises(ProgrammingError) as exc_info:
            with tenant_session(tenant_a) as db:
                db.execute(text(statement))
        assert "permission denied" in str(exc_info.value).lower(), statement

    with tenant_session(tenant_a) as db:
        after = db.execute(
            text(f"SELECT seq, action FROM {q('audit_log')} WHERE seq = :seq"),
            {"seq": before.seq},
        ).one_or_none()
        assert after is not None, "the row itself disappeared despite the denied DELETE"
        assert after.action == before.action, "content changed despite the denied UPDATE"


def test_app_role_cannot_write_change_log(two_shops):
    """The same append-only guarantee as audit_log, for change_log specifically.

    `change_log` is granted `SELECT, INSERT` only, same as `audit_log`, but nothing
    exercised that independently until now -- a future migration could grant it UPDATE
    or DELETE by accident and no existing test would notice. Both operations are
    tested independently, not just one standing in for the other, because a single
    shared GRANT statement for both verbs would otherwise only be half-checked.

    Checks the row's actual content before and after, identified by the specific
    `entity_id` this test inserted, not only a row count -- a count alone would not
    notice an UPDATE that changed `op` without changing how many rows exist.
    """
    (tenant_a, _, _), _ = two_shops
    row_id = uuid.uuid4()

    with tenant_session(tenant_a) as db:
        # Nothing in the application writes change_log yet -- sync/push is Milestone
        # 3 work, not built. So there is nothing to tamper with unless this test
        # creates a row itself, which it is entitled to do: the app role's own
        # SELECT, INSERT grant covers exactly this, the same grant real sync writes
        # will use once they exist.
        db.execute(
            text(
                f"""
                INSERT INTO {q('change_log')} (tenant_id, entity_type, entity_id, op, payload)
                VALUES (:t, 'test', :id, 'INSERT', '{{}}')
                """
            ),
            {"t": tenant_a, "id": row_id},
        )
        before = db.execute(
            text(f"SELECT op FROM {q('change_log')} WHERE entity_id = :id"),
            {"id": row_id},
        ).one_or_none()
        assert before is not None, "the row this test just inserted is missing"

    for statement in (
        f"UPDATE {q('change_log')} SET op = 'TAMPERED'",
        f"DELETE FROM {q('change_log')}",
    ):
        with pytest.raises(ProgrammingError) as exc_info:
            with tenant_session(tenant_a) as db:
                db.execute(text(statement))
        assert "permission denied" in str(exc_info.value).lower(), statement

    with tenant_session(tenant_a) as db:
        after = db.execute(
            text(f"SELECT op FROM {q('change_log')} WHERE entity_id = :id"),
            {"id": row_id},
        ).one_or_none()
        assert after is not None, "the row itself disappeared despite the denied DELETE"
        assert after.op == before.op, "the row's content changed despite the denied UPDATE"


def test_app_role_cannot_read_or_write_alembic_version():
    """A role that can rewrite alembic_version can lie about which migrations ran.

    Asserts the message, not just the exception type: `bahi.alembic_version` does
    exist (Alembic creates it), so a bare `pytest.raises(ProgrammingError)` here
    would also be satisfied by a missing-relation error -- which proves nothing
    about the `REVOKE ALL` grant this test exists to check, and would still pass if
    that revoke were ever accidentally dropped from the migration as long as the
    table also happened to be unreachable for some unrelated reason.
    """
    with pytest.raises(ProgrammingError) as exc_info:
        with system_session() as db:
            db.execute(text(f"SELECT * FROM {q('alembic_version')}"))
    assert "permission denied" in str(exc_info.value).lower()


def test_app_role_cannot_create_tables():
    """No CREATE on the `bahi` schema specifically.

    Targets `bahi.sneaky` explicitly rather than an unqualified name: an unqualified
    `CREATE TABLE sneaky (...)` would land wherever this session's default
    `search_path` resolves (typically `public`), which is a real check but not the
    one this test is meant to make -- it would pass or fail based on `public`'s own,
    unrelated default privileges rather than on the `REVOKE CREATE ON SCHEMA bahi`
    statement this test exists to verify.
    """
    with pytest.raises(ProgrammingError) as exc_info:
        with system_session() as db:
            db.execute(text(f"CREATE TABLE {q('sneaky')} (id int)"))
    assert "permission denied" in str(exc_info.value).lower()


def test_composite_foreign_key_blocks_cross_tenant_reference(two_shops):
    """A device must not be able to point at another shop's user.

    The FK includes `tenant_id`, so the reference cannot be forged even if a policy
    were somehow satisfied. RLS and referential integrity are independent defences and
    both are needed: a policy protects rows, a composite key protects relationships.
    """
    (tenant_a, _, _), (tenant_b, owner_b, _) = two_shops

    with pytest.raises(DBAPIError):
        with tenant_session(tenant_a) as db:
            db.execute(
                text(
                    f"""
                    INSERT INTO {q('device')}
                      (tenant_id, id, user_id, public_key_der, seq_prefix, kind)
                    VALUES (:t, :i, :u, '\\x00'::bytea, 'Z', 'PERSONAL')
                    """
                ),
                {"t": tenant_a, "i": uuid.uuid4(), "u": owner_b},
            )
