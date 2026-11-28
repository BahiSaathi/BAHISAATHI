"""Customers, the double-entry ledger, sales and payments.

Revision ID: 0003_ledger
Revises: 0002_rls_and_grants
Create Date: 2026-11-28

A deliberately narrowed slice of the full Milestone 3 design in docs/DATA_MODEL.md --
see docs/DECISIONS.md for the scoping rationale. Six tables:

* `customer` -- the one mutable table here.
* `txn`, `ledger_line`, `sale`, `payment` -- all append-only, same `SELECT, INSERT`-only
  pattern as `audit_log`/`change_log` in 0002. The absence of the UPDATE/DELETE grant is
  the enforcement, not application code.

Per decision D-007, the balance invariant is a deferrable constraint trigger
(`assert_txn_balances`), built in this same migration, before any service code posts
through it. It raises unless `SUM(amount_paise) = 0` for the just-inserted row's
`txn_id` -- deferred to commit, so a single transaction can insert an unbalanced line
and then a balancing one without ever seeing an intermediate failure, but still rejects
a transaction that commits while unbalanced.
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0003_ledger"
down_revision: str | None = "0002_rls_and_grants"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


# Tenant-scoped tables this migration adds, all scoping on tenant_id.
TENANT_TABLES: dict[str, str] = {
    "customer": "tenant_id",
    "txn": "tenant_id",
    "ledger_line": "tenant_id",
    "sale": "tenant_id",
    "payment": "tenant_id",
}

# Append-only (CLAUDE.md rule 3). `customer` is deliberately NOT here -- renaming a
# customer or changing their credit limit is an ordinary UPDATE.
APPEND_ONLY = ("txn", "ledger_line", "sale", "payment")


def upgrade() -> None:
    # --- tables, in dependency order -------------------------------------------
    op.create_table(
        "customer",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("name", sa.String(length=120), nullable=False),
        sa.Column("name_normalised", sa.String(length=120), nullable=False),
        sa.Column("phone_enc", sa.LargeBinary(), nullable=True),
        sa.Column("phone_bidx", sa.LargeBinary(), nullable=True),
        sa.Column(
            "credit_limit_paise", sa.BigInteger(), server_default=sa.text("0"), nullable=False
        ),
        sa.Column("merged_into_id", sa.UUID(), nullable=True),
        sa.Column(
            "created_at",
            sa.DateTime(timezone=True),
            server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.CheckConstraint("credit_limit_paise >= 0", name="ck_customer_credit_limit_nonneg"),
        sa.ForeignKeyConstraint(["tenant_id"], ["bahi.shop.id"], name="fk_customer_shop"),
        sa.PrimaryKeyConstraint("tenant_id", "id"),
        schema=SCHEMA,
    )

    op.create_table(
        "txn",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("kind", sa.String(length=16), nullable=False),
        sa.Column("occurred_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("business_date", sa.Date(), nullable=False),
        sa.Column(
            "recorded_at",
            sa.DateTime(timezone=True),
            server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.Column("actor_user_id", sa.UUID(), nullable=False),
        sa.Column("actor_device_id", sa.UUID(), nullable=True),
        sa.Column("source", sa.String(length=16), nullable=False),
        sa.Column("reverses_txn_id", sa.UUID(), nullable=True),
        sa.Column("note", sa.Text(), nullable=True),
        sa.Column("content_hash", sa.LargeBinary(), nullable=False),
        sa.CheckConstraint(
            "kind IN ('SALE','PAYMENT_IN','OPENING','REVERSAL')", name="ck_txn_kind"
        ),
        sa.CheckConstraint("source IN ('MANUAL','VOICE','CSV_IMPORT')", name="ck_txn_source"),
        sa.ForeignKeyConstraint(["tenant_id"], ["bahi.shop.id"], name="fk_txn_shop"),
        sa.ForeignKeyConstraint(
            ["tenant_id", "actor_user_id"],
            ["bahi.app_user.tenant_id", "bahi.app_user.id"],
            name="fk_txn_actor_user",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "actor_device_id"],
            ["bahi.device.tenant_id", "bahi.device.id"],
            name="fk_txn_actor_device",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "reverses_txn_id"],
            ["bahi.txn.tenant_id", "bahi.txn.id"],
            name="fk_txn_reverses",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "id"),
        comment=(
            "Append-only. App role has SELECT, INSERT only. A correction is a new "
            "reversing txn, never an edit."
        ),
        schema=SCHEMA,
    )
    op.create_index(
        "ix_txn_tenant_business_date", "txn", ["tenant_id", "business_date"],
        unique=False, schema=SCHEMA,
    )
    op.create_index(
        "ix_txn_tenant_recorded_at", "txn", ["tenant_id", "recorded_at"],
        unique=False, schema=SCHEMA,
    )
    op.create_index(
        "ix_txn_tenant_reverses", "txn", ["tenant_id", "reverses_txn_id"],
        unique=False, schema=SCHEMA,
    )

    op.create_table(
        "ledger_line",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("txn_id", sa.UUID(), nullable=False),
        sa.Column("seq", sa.SmallInteger(), nullable=False),
        sa.Column("account_kind", sa.String(length=16), nullable=False),
        sa.Column("party_id", sa.UUID(), nullable=True),
        sa.Column("amount_paise", sa.BigInteger(), nullable=False),
        sa.CheckConstraint(
            "account_kind IN ('CASH','DIGITAL','AR','SALES')",
            name="ck_ledger_line_account_kind",
        ),
        sa.CheckConstraint(
            "(account_kind = 'AR') = (party_id IS NOT NULL)",
            name="ck_ledger_line_party_match",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "txn_id"], ["bahi.txn.tenant_id", "bahi.txn.id"],
            name="fk_ledger_line_txn",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "party_id"],
            ["bahi.customer.tenant_id", "bahi.customer.id"],
            name="fk_ledger_line_party",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "txn_id", "seq"),
        comment="Append-only. App role has SELECT, INSERT only.",
        schema=SCHEMA,
    )
    op.create_index(
        "ix_ledger_line_account_party", "ledger_line",
        ["tenant_id", "account_kind", "party_id"], unique=False, schema=SCHEMA,
    )

    op.create_table(
        "sale",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("txn_id", sa.UUID(), nullable=False),
        sa.Column("customer_id", sa.UUID(), nullable=True),
        sa.Column("total_paise", sa.BigInteger(), nullable=False),
        sa.Column("settlement", sa.String(length=16), nullable=False),
        sa.Column(
            "cash_paise", sa.BigInteger(), server_default=sa.text("0"), nullable=False
        ),
        sa.Column(
            "digital_paise", sa.BigInteger(), server_default=sa.text("0"), nullable=False
        ),
        sa.Column(
            "credit_paise", sa.BigInteger(), server_default=sa.text("0"), nullable=False
        ),
        sa.CheckConstraint("total_paise >= 0", name="ck_sale_total_nonneg"),
        sa.CheckConstraint(
            "settlement IN ('CASH','CREDIT','DIGITAL')", name="ck_sale_settlement"
        ),
        sa.CheckConstraint(
            "cash_paise + digital_paise + credit_paise = total_paise",
            name="ck_sale_amounts_sum_to_total",
        ),
        sa.CheckConstraint(
            "credit_paise = 0 OR customer_id IS NOT NULL",
            name="ck_sale_credit_requires_customer",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "txn_id"], ["bahi.txn.tenant_id", "bahi.txn.id"], name="fk_sale_txn"
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "customer_id"],
            ["bahi.customer.tenant_id", "bahi.customer.id"],
            name="fk_sale_customer",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "txn_id"),
        comment="Append-only. App role has SELECT, INSERT only.",
        schema=SCHEMA,
    )

    op.create_table(
        "payment",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("txn_id", sa.UUID(), nullable=False),
        sa.Column("party_type", sa.String(length=16), nullable=False),
        sa.Column("party_id", sa.UUID(), nullable=False),
        sa.Column("direction", sa.String(length=8), nullable=False),
        sa.Column("amount_paise", sa.BigInteger(), nullable=False),
        sa.Column("method", sa.String(length=16), nullable=False),
        sa.CheckConstraint("party_type IN ('CUSTOMER')", name="ck_payment_party_type"),
        sa.CheckConstraint("direction IN ('IN')", name="ck_payment_direction"),
        sa.CheckConstraint("amount_paise > 0", name="ck_payment_amount_positive"),
        sa.CheckConstraint("method IN ('CASH','DIGITAL')", name="ck_payment_method"),
        sa.ForeignKeyConstraint(
            ["tenant_id", "txn_id"], ["bahi.txn.tenant_id", "bahi.txn.id"],
            name="fk_payment_txn",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "party_id"],
            ["bahi.customer.tenant_id", "bahi.customer.id"],
            name="fk_payment_party",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "txn_id"),
        comment="Append-only. App role has SELECT, INSERT only.",
        schema=SCHEMA,
    )

    # --- the balance invariant (decision D-007), built before any posting code ---
    op.execute(
        f"""
        CREATE FUNCTION {q('assert_txn_balances')}() RETURNS trigger AS $$
        DECLARE
            running_total bigint;
        BEGIN
            SELECT COALESCE(SUM(amount_paise), 0) INTO running_total
            FROM {q('ledger_line')}
            WHERE tenant_id = NEW.tenant_id AND txn_id = NEW.txn_id;

            IF running_total <> 0 THEN
                RAISE EXCEPTION
                    'txn % does not balance: ledger_line rows sum to % paise, not 0',
                    NEW.txn_id, running_total;
            END IF;
            RETURN NULL;
        END;
        $$ LANGUAGE plpgsql
        """
    )
    op.execute(
        f"""
        CREATE CONSTRAINT TRIGGER ledger_balances
        AFTER INSERT ON {q('ledger_line')}
        DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW EXECUTE FUNCTION {q('assert_txn_balances')}()
        """
    )

    # --- row-level security -----------------------------------------------------
    for table, column in TENANT_TABLES.items():
        op.execute(f"ALTER TABLE {q(table)} ENABLE ROW LEVEL SECURITY")
        op.execute(f"ALTER TABLE {q(table)} FORCE ROW LEVEL SECURITY")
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

    # --- grants ------------------------------------------------------------------
    for table in TENANT_TABLES:
        if table in APPEND_ONLY:
            op.execute(f"GRANT SELECT, INSERT ON {q(table)} TO {APP_ROLE}")
        else:
            op.execute(
                f"GRANT SELECT, INSERT, UPDATE, DELETE ON {q(table)} TO {APP_ROLE}"
            )


def downgrade() -> None:
    for table in TENANT_TABLES:
        for suffix in ("select", "insert", "update", "delete"):
            op.execute(f"DROP POLICY IF EXISTS {table}_tenant_{suffix} ON {q(table)}")
        op.execute(f"ALTER TABLE {q(table)} NO FORCE ROW LEVEL SECURITY")
        op.execute(f"ALTER TABLE {q(table)} DISABLE ROW LEVEL SECURITY")
        op.execute(f"REVOKE ALL ON {q(table)} FROM {APP_ROLE}")

    op.execute(f"DROP TRIGGER IF EXISTS ledger_balances ON {q('ledger_line')}")
    op.execute(f"DROP FUNCTION IF EXISTS {q('assert_txn_balances')}()")

    op.drop_table("payment", schema=SCHEMA)
    op.drop_table("sale", schema=SCHEMA)
    op.drop_index("ix_ledger_line_account_party", table_name="ledger_line", schema=SCHEMA)
    op.drop_table("ledger_line", schema=SCHEMA)
    op.drop_index("ix_txn_tenant_reverses", table_name="txn", schema=SCHEMA)
    op.drop_index("ix_txn_tenant_recorded_at", table_name="txn", schema=SCHEMA)
    op.drop_index("ix_txn_tenant_business_date", table_name="txn", schema=SCHEMA)
    op.drop_table("txn", schema=SCHEMA)
    op.drop_table("customer", schema=SCHEMA)
