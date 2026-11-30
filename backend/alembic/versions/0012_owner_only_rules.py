"""Owner-only writes enforced by the database (F7.4).

Revision ID: 0012_owner_only_rules
Revises: 0011_least_privilege
Create Date: 2026-11-30

Until now only the API refused a helper on owner-only actions. The owner decided (D-053)
that the database must refuse them too, so a missing or buggy API check cannot let a
helper record an expense or revoke a device.

The backend now sets the caller's server-verified role per transaction, exactly like the
shop: `set_config('app.role', <role>, true)`, transaction-local (`db.session.set_role`).
With no role set, every owner-only write below is refused -- fail closed.

* **Inserts** -- RESTRICTIVE policies, so they AND with the tenant policy:
  expense, expense_category, supplier_payment (Payment Out), shop_profile (business
  details), app_user (adding a user); txn rows of kind EXPENSE or PAYMENT_OUT; and
  stock_movement rows with reason DAMAGE or CORRECTION (stock corrections).
* **Updates** -- BEFORE UPDATE triggers, not UPDATE policies: Postgres applies UPDATE
  policies to `SELECT ... FOR UPDATE` row locks as well, so a policy would also hide
  rows from a helper's ordinary sale. A trigger fires only on a real change:
  any change to a product (item edits), a change to device.revoked_at /
  revoked_by_user_id (revocation), a change to app_user.role / status.

Reads are unchanged: aggregate and counter-view limits stay API-enforced (D-053),
because a helper's own sales read the same ledger rows.

* **Recovery code** (F7.4 review, owner decision): `shop.recovery_salt` and
  `shop.recovery_hash` (PBKDF2, like OTP codes). The code shown at shop creation was never
  stored before, so existing shops have NULL here until the owner makes a new one; with
  it, an owner who forgot the PIN can reset it. Changing it is owner-only (trigger).

The update triggers apply to every database role, the migration owner included: a future
data fix or admin script that updates product, device revocation, a user's role/status or
the recovery code must `SET LOCAL app.role = 'OWNER'` first (F7.4 review LOW-5).
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0012_owner_only_rules"
down_revision: str | None = "0011_least_privilege"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"
IS_OWNER = "current_setting('app.role', true) IS NOT DISTINCT FROM 'OWNER'"

# (policy name, table, WITH CHECK expression)
INSERT_RULES: tuple[tuple[str, str, str], ...] = (
    ("expense_owner_insert", "expense", IS_OWNER),
    ("expense_category_owner_insert", "expense_category", IS_OWNER),
    ("supplier_payment_owner_insert", "supplier_payment", IS_OWNER),
    ("shop_profile_owner_insert", "shop_profile", IS_OWNER),
    ("app_user_owner_insert", "app_user", IS_OWNER),
    ("txn_owner_kinds_insert", "txn", f"kind NOT IN ('EXPENSE','PAYMENT_OUT') OR {IS_OWNER}"),
    (
        "stock_movement_owner_reasons_insert",
        "stock_movement",
        f"reason NOT IN ('DAMAGE','CORRECTION') OR {IS_OWNER}",
    ),
)

# (trigger name, table, WHEN condition)
UPDATE_RULES: tuple[tuple[str, str, str], ...] = (
    ("product_owner_update", "product", "true"),
    (
        "device_revoke_owner_update",
        "device",
        "NEW.revoked_at IS DISTINCT FROM OLD.revoked_at"
        " OR NEW.revoked_by_user_id IS DISTINCT FROM OLD.revoked_by_user_id",
    ),
    (
        "app_user_role_owner_update",
        "app_user",
        "NEW.role IS DISTINCT FROM OLD.role OR NEW.status IS DISTINCT FROM OLD.status"
        " OR NEW.pin_reset_requested_at IS DISTINCT FROM OLD.pin_reset_requested_at",
    ),
    (
        "shop_recovery_owner_update",
        "shop",
        "NEW.recovery_hash IS DISTINCT FROM OLD.recovery_hash"
        " OR NEW.recovery_salt IS DISTINCT FROM OLD.recovery_salt",
    ),
)


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    op.add_column("shop", sa.Column("recovery_salt", sa.LargeBinary(), nullable=True), schema=SCHEMA)
    op.add_column("shop", sa.Column("recovery_hash", sa.LargeBinary(), nullable=True), schema=SCHEMA)
    # Re-review (owner decisions): counters that keep one person's wrong attempts from
    # locking another, and the owner's slow, visible no-code PIN reset.
    op.add_column("device", sa.Column("switch_fail_count", sa.SmallInteger(), nullable=False,
                                      server_default=sa.text("0")), schema=SCHEMA)
    op.add_column("device", sa.Column("switch_locked_until", sa.DateTime(timezone=True)),
                  schema=SCHEMA)
    op.add_column("app_user", sa.Column("recovery_fail_count", sa.SmallInteger(),
                                        nullable=False, server_default=sa.text("0")),
                  schema=SCHEMA)
    op.add_column("app_user", sa.Column("recovery_locked_until", sa.DateTime(timezone=True)),
                  schema=SCHEMA)
    op.add_column("app_user", sa.Column("pin_reset_requested_at", sa.DateTime(timezone=True)),
                  schema=SCHEMA)
    for name, table, check in INSERT_RULES:
        op.execute(
            f"CREATE POLICY {name} ON {q(table)} AS RESTRICTIVE FOR INSERT TO {APP_ROLE}"
            f" WITH CHECK ({check})"
        )

    # SQLSTATE 42501 (insufficient_privilege), the same as a policy refusal.
    op.execute(
        f"""
        CREATE FUNCTION {q('refuse_unless_owner')}() RETURNS trigger
        LANGUAGE plpgsql SET search_path = pg_catalog AS $$
        BEGIN
            IF current_setting('app.role', true) IS DISTINCT FROM 'OWNER' THEN
                RAISE EXCEPTION 'owner only: update of %', TG_TABLE_NAME
                    USING ERRCODE = '42501';
            END IF;
            RETURN NEW;
        END
        $$
        """
    )
    for name, table, when in UPDATE_RULES:
        op.execute(
            f"CREATE TRIGGER {name} BEFORE UPDATE ON {q(table)} FOR EACH ROW"
            f" WHEN ({when}) EXECUTE FUNCTION {q('refuse_unless_owner')}()"
        )


def downgrade() -> None:
    for name, table, _ in UPDATE_RULES:
        op.execute(f"DROP TRIGGER IF EXISTS {name} ON {q(table)}")
    op.execute(f"DROP FUNCTION IF EXISTS {q('refuse_unless_owner')}()")
    for name, table, _ in INSERT_RULES:
        op.execute(f"DROP POLICY IF EXISTS {name} ON {q(table)}")
    for table, column in (("app_user", "pin_reset_requested_at"),
                          ("app_user", "recovery_locked_until"),
                          ("app_user", "recovery_fail_count"),
                          ("device", "switch_locked_until"),
                          ("device", "switch_fail_count")):
        op.drop_column(table, column, schema=SCHEMA)
    op.drop_column("shop", "recovery_hash", schema=SCHEMA)
    op.drop_column("shop", "recovery_salt", schema=SCHEMA)
