"""Row-level security, grants and sequences.

Revision ID: 0002_rls_and_grants
Revises: 17cd065ff8c5
Create Date: 2026-11-27

This is the migration that makes shop isolation real (CLAUDE.md rule 8). Four things
matter and each is here for a reason:

1. **ENABLE plus FORCE.** `ENABLE ROW LEVEL SECURITY` alone leaves the *table owner*
   exempt from its own policies. The app role is not the owner, so enable would be
   sufficient today — but `FORCE` means an operator who runs a job as the owner, or a
   future migration that changes ownership, still cannot read across tenants by
   accident.

2. **Default deny, via `NULLIF(current_setting('app.tenant_id', true), '')`.** Each
   part earns its place. The `true` makes an unset GUC return NULL instead of raising.
   The `NULLIF` handles a case that is easy to miss and only appears under connection
   reuse: once a custom GUC has been set on a backend, `SET LOCAL` reverts it at commit
   to its reset value, which is the **empty string**, not NULL. Without the `NULLIF`,
   `''::uuid` then raises `invalid input syntax for type uuid` rather than evaluating
   false — still fail-closed, since the query returns nothing, but as a 500 on a reused
   pooled connection instead of a clean empty result. With it, both NULL and `''` give
   NULL, `tenant_id = NULL` is NULL, which is not true, and a session that forgot to
   set the tenant sees zero rows. The isolation suite is what surfaced this.

3. **No UPDATE or DELETE grant on append-only tables.** `audit_log` cannot be rewritten
   because the privilege to rewrite it does not exist, not because the code avoids it.

4. **Sequences for the two ordered feeds.** `audit_log.seq` and `change_log.server_seq`
   are part of composite primary keys, so they get no implicit sequence. `change_log`
   uses one cluster-wide sequence on purpose: the safe high-water mark in `/sync/pull`
   reasons about in-flight sequence values, which only works if there is a single
   allocator. `audit_log.seq` is per-tenant and assigned under an advisory lock,
   because each row's hash depends on its predecessor's.
"""

from __future__ import annotations

from collections.abc import Sequence

from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0002_rls_and_grants"
down_revision: str | None = "17cd065ff8c5"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"


def q(name: str) -> str:
    """Schema-qualify an identifier.

    Every identifier in this migration is qualified rather than left to the
    `search_path`. On Supabase the connection's search_path is not ours to assume,
    and an unqualified `ALTER TABLE shop` that silently resolved to another schema
    would enable RLS on the wrong table and report success.
    """
    return f"{SCHEMA}.{name}"

# Tenant-scoped tables and the column each one scopes on. `shop` scopes on its own id.
TENANT_TABLES: dict[str, str] = {
    "shop": "id",
    "app_user": "tenant_id",
    "device": "tenant_id",
    "assertion_nonce": "tenant_id",
    "refresh_token": "tenant_id",
    "audit_log": "tenant_id",
    "change_log": "tenant_id",
    "sync_envelope": "tenant_id",
}

# Deliberately outside RLS. Sign-in resolves a phone to a shop before any tenant is
# known, so these two cannot be tenant-scoped. See auth/models.py for what is stored.
# tests/test_rls_coverage.py pins this list, so a third exempt table fails the build.
EXEMPT_TABLES = ("phone_directory", "otp_request")

# Append-only (CLAUDE.md rule 3). The absence of the grant is the enforcement.
APPEND_ONLY = ("audit_log", "change_log")


def upgrade() -> None:
    # --- sequences -------------------------------------------------------------
    op.execute(f"CREATE SEQUENCE IF NOT EXISTS {q('change_log_server_seq')} AS BIGINT")
    op.execute(
        f"ALTER TABLE {q('change_log')} "
        f"ALTER COLUMN server_seq SET DEFAULT nextval('{q('change_log_server_seq')}')"
    )
    op.execute(f"CREATE SEQUENCE IF NOT EXISTS {q('audit_log_seq_fallback')} AS BIGINT")

    # --- row-level security ----------------------------------------------------
    for table, column in TENANT_TABLES.items():
        op.execute(f"ALTER TABLE {q(table)} ENABLE ROW LEVEL SECURITY")
        op.execute(f"ALTER TABLE {q(table)} FORCE ROW LEVEL SECURITY")
        # One policy for reads, a separate one for writes, so a row can never be
        # inserted into another tenant (USING governs visibility, WITH CHECK governs
        # what may be written).
        op.execute(
            f"""
            CREATE POLICY {table}_tenant_select ON {q(table)}
              FOR SELECT TO {APP_ROLE}
              USING ({column} = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
            """
        )
        op.execute(
            f"""
            CREATE POLICY {table}_tenant_insert ON {q(table)}
              FOR INSERT TO {APP_ROLE}
              WITH CHECK ({column} = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
            """
        )
        if table not in APPEND_ONLY:
            op.execute(
                f"""
                CREATE POLICY {table}_tenant_update ON {q(table)}
                  FOR UPDATE TO {APP_ROLE}
                  USING ({column} = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
                  WITH CHECK ({column} = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
                """
            )
            op.execute(
                f"""
                CREATE POLICY {table}_tenant_delete ON {q(table)}
                  FOR DELETE TO {APP_ROLE}
                  USING ({column} = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
                """
            )

    # --- grants ----------------------------------------------------------------
    for table in TENANT_TABLES:
        if table in APPEND_ONLY:
            op.execute(f"GRANT SELECT, INSERT ON {q(table)} TO {APP_ROLE}")
        else:
            op.execute(
                f"GRANT SELECT, INSERT, UPDATE, DELETE ON {q(table)} TO {APP_ROLE}"
            )

    for table in EXEMPT_TABLES:
        op.execute(f"GRANT SELECT, INSERT, UPDATE, DELETE ON {q(table)} TO {APP_ROLE}")

    op.execute(f"GRANT USAGE, SELECT ON SEQUENCE {q('change_log_server_seq')} TO {APP_ROLE}")
    op.execute(f"GRANT USAGE, SELECT ON SEQUENCE {q('audit_log_seq_fallback')} TO {APP_ROLE}")

    # Alembic's own table must stay unreachable from the app role: a role that can
    # rewrite alembic_version can lie about which migrations have run.
    op.execute(f"REVOKE ALL ON {q('alembic_version')} FROM {APP_ROLE}")


def downgrade() -> None:
    for table in TENANT_TABLES:
        for suffix in ("select", "insert", "update", "delete"):
            op.execute(f"DROP POLICY IF EXISTS {table}_tenant_{suffix} ON {q(table)}")
        op.execute(f"ALTER TABLE {q(table)} NO FORCE ROW LEVEL SECURITY")
        op.execute(f"ALTER TABLE {q(table)} DISABLE ROW LEVEL SECURITY")
        op.execute(f"REVOKE ALL ON {q(table)} FROM {APP_ROLE}")
    for table in EXEMPT_TABLES:
        op.execute(f"REVOKE ALL ON {q(table)} FROM {APP_ROLE}")
    op.execute(f"ALTER TABLE {q('change_log')} ALTER COLUMN server_seq DROP DEFAULT")
    op.execute(f"DROP SEQUENCE IF EXISTS {q('change_log_server_seq')}")
    op.execute(f"DROP SEQUENCE IF EXISTS {q('audit_log_seq_fallback')}")
