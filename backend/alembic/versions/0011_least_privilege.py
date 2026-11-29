"""Least privilege for the application role (F7.1).

Revision ID: 0011_least_privilege
Revises: 0010_business_profile
Create Date: 2026-11-30

Migrations 0002/0003 granted SELECT, INSERT, UPDATE, DELETE on every mutable table. No
code deletes from any table, and five of them are never updated, so the application role
held rights it never used -- rights an injection or a logic bug could use to destroy a
shop's records (owner decision D-053, F7.1).

* **DELETE revoked** on all nine tables that had it: app_user, assertion_nonce, customer,
  device, otp_request, phone_directory, refresh_token, shop, sync_envelope. After this the
  role holds DELETE on no table at all (`tests/test_privileges.py` pins the whole matrix).
* **UPDATE revoked** where nothing updates or row-locks: customer, supplier,
  expense_category, phone_directory, assertion_nonce -- and sync_envelope, whose only
  use of it was a redundant `FOR UPDATE` in the idempotency check (removed; the per-key
  advisory lock serialises same-key requests), so envelopes are now append-only and a
  bug cannot rewrite a stored content hash (owner decision on review finding LOW-3).
  (`SELECT ... FOR UPDATE` needs the UPDATE privilege, which is why otp_request,
  refresh_token, app_user, product and product_cost_state keep it; device and shop are
  updated directly.)

A future feature that edits customers, suppliers or categories re-grants UPDATE in its own
migration, deliberately. Retention clean-up of nonces and OTP requests, when it is built,
runs as a maintenance role, not as the request-serving role. Privilege changes only: no
table, column, row or policy is touched.
"""

from __future__ import annotations

from collections.abc import Sequence

from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0011_least_privilege"
down_revision: str | None = "0010_business_profile"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"

NO_DELETE = (
    "app_user",
    "assertion_nonce",
    "customer",
    "device",
    "otp_request",
    "phone_directory",
    "refresh_token",
    "shop",
    "sync_envelope",
)
NO_UPDATE = (
    "customer",
    "supplier",
    "expense_category",
    "phone_directory",
    "assertion_nonce",
    "sync_envelope",
)


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    for table in NO_DELETE:
        op.execute(f"REVOKE DELETE ON {q(table)} FROM {APP_ROLE}")
    for table in NO_UPDATE:
        op.execute(f"REVOKE UPDATE ON {q(table)} FROM {APP_ROLE}")
    # Fail the migration, rather than finish, if the role can still do any of this. Checked
    # with has_table_privilege -- the EFFECTIVE privilege, whoever granted it, PUBLIC
    # included -- not information_schema, which hides grants made by other grantors
    # (independent review, F7.1). A REVOKE by this role cannot remove another grantor's
    # grant, so such a grant must stop the migration, not pass silently.
    no_update = ", ".join(f"'{t}'" for t in NO_UPDATE)
    op.execute(
        f"""
        DO $$
        DECLARE leftover text;
        BEGIN
            SELECT string_agg(c.relname || ':' || p.priv, ', ') INTO leftover
            FROM pg_class c
            CROSS JOIN (VALUES ('DELETE'), ('TRUNCATE'), ('TRIGGER'), ('REFERENCES'),
                               ('UPDATE')) AS p(priv)
            WHERE c.relnamespace = '{SCHEMA}'::regnamespace
              AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
              AND (p.priv <> 'UPDATE' OR c.relname IN ({no_update}))
              AND has_table_privilege('{APP_ROLE}', c.oid, p.priv);
            IF leftover IS NOT NULL THEN
                RAISE EXCEPTION '0011: {APP_ROLE} still holds %', leftover;
            END IF;

            -- Column-level grants are invisible to the table checks above.
            SELECT string_agg(c.relname || '.' || a.attname, ', ') INTO leftover
            FROM pg_attribute a
            JOIN pg_class c ON c.oid = a.attrelid
            CROSS JOIN LATERAL aclexplode(a.attacl) AS x
            WHERE c.relnamespace = '{SCHEMA}'::regnamespace AND a.attacl IS NOT NULL
              AND x.grantee IN (0, '{APP_ROLE}'::regrole);
            IF leftover IS NOT NULL THEN
                RAISE EXCEPTION '0011: column grants to {APP_ROLE} or PUBLIC on %', leftover;
            END IF;

            -- A membership would let the role SET ROLE into another role's privileges.
            IF EXISTS (SELECT 1 FROM pg_auth_members
                       WHERE member = '{APP_ROLE}'::regrole) THEN
                RAISE EXCEPTION '0011: {APP_ROLE} is a member of another role';
            END IF;
        END $$
        """
    )


def downgrade() -> None:
    # Restores the pre-F7 grants exactly. Dev only.
    for table in NO_UPDATE:
        op.execute(f"GRANT UPDATE ON {q(table)} TO {APP_ROLE}")
    for table in NO_DELETE:
        op.execute(f"GRANT DELETE ON {q(table)} TO {APP_ROLE}")
