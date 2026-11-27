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
from bahisaathi.db.session import app_engine, system_session, tenant_session

# Tables that must never leak across tenants.
TENANT_TABLES = [
    "shop",
    "app_user",
    "device",
    "assertion_nonce",
    "refresh_token",
    "audit_log",
    "change_log",
    "sync_envelope",
]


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
            text(
                """
                SELECT relname, relrowsecurity, relforcerowsecurity
                FROM pg_class
                WHERE relkind = 'r' AND relnamespace = 'public'::regnamespace
                """
            )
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
        shops = db.execute(text("SELECT id FROM shop")).scalars().all()
        assert shops == [tenant_a]
        users = db.execute(text("SELECT tenant_id FROM app_user")).scalars().all()
        assert set(users) == {tenant_a}

    with tenant_session(tenant_b) as db:
        shops = db.execute(text("SELECT id FROM shop")).scalars().all()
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
                text(f"SELECT count(*) FROM {table} WHERE tenant_id = :t"),
                {"t": tenant_b},
            ).scalar_one()
            assert count == 0, f"{table}: shop A could count shop B's rows"

        assert (
            db.execute(
                text("SELECT count(*) FROM shop WHERE id = :t"), {"t": tenant_b}
            ).scalar_one()
            == 0
        )
        assert (
            db.execute(
                text("SELECT count(*) FROM app_user WHERE id = :u"), {"u": owner_b}
            ).scalar_one()
            == 0
        )


def test_cannot_update_another_tenants_rows(two_shops):
    """An UPDATE aimed at the other shop must affect zero rows."""
    (tenant_a, _, _), (tenant_b, owner_b, _) = two_shops

    with tenant_session(tenant_a) as db:
        result = db.execute(
            text("UPDATE app_user SET display_name = 'hacked' WHERE id = :u"),
            {"u": owner_b},
        )
        assert result.rowcount == 0
        result = db.execute(text("UPDATE shop SET name = 'hacked'"))
        assert result.rowcount == 1  # its own row only

    with tenant_session(tenant_b) as db:
        name = db.execute(
            text("SELECT display_name FROM app_user WHERE id = :u"), {"u": owner_b}
        ).scalar_one()
        assert name == "Owner", "shop B's user was modified by shop A"
        shop_name = db.execute(text("SELECT name FROM shop")).scalar_one()
        assert shop_name == "Shop B"


def test_cannot_delete_another_tenants_rows(two_shops):
    (tenant_a, _, _), (tenant_b, owner_b, _) = two_shops

    with tenant_session(tenant_a) as db:
        result = db.execute(
            text("DELETE FROM app_user WHERE id = :u"), {"u": owner_b}
        )
        assert result.rowcount == 0

    with tenant_session(tenant_b) as db:
        assert (
            db.execute(text("SELECT count(*) FROM app_user")).scalar_one() == 1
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
                    """
                    INSERT INTO app_user (tenant_id, id, role, display_name, status)
                    VALUES (:t, :i, 'HELPER', 'injected', 'ACTIVE')
                    """
                ),
                {"t": tenant_b, "i": uuid.uuid4()},
            )
    assert "row-level security" in str(exc_info.value).lower()

    with tenant_session(tenant_b) as db:
        assert db.execute(text("SELECT count(*) FROM app_user")).scalar_one() == 1


def test_session_without_tenant_sees_nothing(two_shops):
    """Forgetting to set the tenant must fail closed.

    `current_setting('app.tenant_id', true)` is NULL when unset, and `tenant_id = NULL`
    is NULL rather than true, so every policy denies. A session that forgot the GUC
    sees zero rows instead of every shop.
    """
    with system_session() as db:
        for table in TENANT_TABLES:
            count = db.execute(text(f"SELECT count(*) FROM {table}")).scalar_one()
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
                  AND relnamespace = 'public'::regnamespace
                  AND NOT relrowsecurity
                """
            )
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
        assert db.execute(text("SELECT count(*) FROM shop")).scalar_one() == 1

    # A fresh session on the same pool must start with no tenant.
    with system_session() as db:
        leaked = db.execute(
            text("SELECT current_setting('app.tenant_id', true)")
        ).scalar()
        assert not leaked, f"tenant id leaked onto a pooled connection: {leaked}"
        assert db.execute(text("SELECT count(*) FROM shop")).scalar_one() == 0


def test_app_role_cannot_write_append_only_tables(two_shops):
    """CLAUDE.md rule 3: no UPDATE or DELETE privilege on the audit log.

    The enforcement is the absence of the grant, so the error is a permission failure
    rather than a policy miss.
    """
    (tenant_a, _, _), _ = two_shops

    with tenant_session(tenant_a) as db:
        assert db.execute(text("SELECT count(*) FROM audit_log")).scalar_one() > 0

    for statement in (
        "UPDATE audit_log SET action = 'TAMPERED'",
        "DELETE FROM audit_log",
    ):
        with pytest.raises(ProgrammingError) as exc_info:
            with tenant_session(tenant_a) as db:
                db.execute(text(statement))
        assert "permission denied" in str(exc_info.value).lower(), statement


def test_app_role_cannot_read_or_write_alembic_version():
    """A role that can rewrite alembic_version can lie about which migrations ran."""
    with pytest.raises(ProgrammingError):
        with system_session() as db:
            db.execute(text("SELECT * FROM alembic_version"))


def test_app_role_cannot_create_tables():
    """No CREATE on the schema: the app must not be able to add an unprotected table."""
    with pytest.raises(ProgrammingError) as exc_info:
        with system_session() as db:
            db.execute(text("CREATE TABLE sneaky (id int)"))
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
                    """
                    INSERT INTO device
                      (tenant_id, id, user_id, public_key_der, seq_prefix, kind)
                    VALUES (:t, :i, :u, '\\x00'::bytea, 'Z', 'PERSONAL')
                    """
                ),
                {"t": tenant_a, "i": uuid.uuid4(), "u": owner_b},
            )
