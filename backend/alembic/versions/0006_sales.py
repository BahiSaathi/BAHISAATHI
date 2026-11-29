"""Itemised, split-settlement sales: sale_line, discounts, bill numbers.

Revision ID: 0006_sales
Revises: 0005_sync_envelope_customer_id
Create Date: 2026-11-29

Owner decisions of 29 November 2026 (D-043):

* **One sale is one `SALE` txn**, settled any mix of cash, digital and credit
  (`settlement = 'SPLIT'` when more than one is non-zero), exactly the shape
  docs/DATA_MODEL.md designs. A ₹760 bill with ₹500 cash received posts
  `+CASH 50000, +AR 26000, -SALES 76000` -- one entry, not a udhaar plus a payment.
* **"Sales" counts only `SALE` transactions.** Opening balances therefore move off
  `SALES` onto `OWNER_EQUITY`, the account the data model always designed for them.

What this migration adds:

* `ledger_line.account_kind` gains `DISCOUNT` (contra-income, data model section 2)
  and `OWNER_EQUITY`.
* `sale.settlement` gains `SPLIT`; `sale` gains `discount_paise`, `bill_number`
  (device-prefixed, unique per shop) and `has_lines`. Additive: existing rows take the
  defaults, nothing is rewritten.
* `sale_line` -- append-only, RLS-forced, `SELECT, INSERT` grant only, like every
  other ledger table. `qty_base` is NUMERIC(18,3) per decision D-006.
* A second deferred constraint trigger, built before any code posts through it (the
  D-007 order): when a sale has lines, `SUM(line_total_paise) - discount_paise` must
  equal `total_paise` at commit (data model invariant 2).
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0006_sales"
down_revision: str | None = "0005_sync_envelope_customer_id"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    # --- vocabularies (default deny applies to these too) -------------------------
    op.drop_constraint("ck_ledger_line_account_kind", "ledger_line", schema=SCHEMA)
    op.create_check_constraint(
        "ck_ledger_line_account_kind",
        "ledger_line",
        "account_kind IN ('CASH','DIGITAL','AR','SALES','DISCOUNT','OWNER_EQUITY')",
        schema=SCHEMA,
    )
    op.drop_constraint("ck_sale_settlement", "sale", schema=SCHEMA)
    op.create_check_constraint(
        "ck_sale_settlement",
        "sale",
        "settlement IN ('CASH','CREDIT','DIGITAL','SPLIT')",
        schema=SCHEMA,
    )

    # --- sale: discount, bill number, has_lines -----------------------------------
    op.add_column(
        "sale",
        sa.Column("discount_paise", sa.BigInteger(), server_default=sa.text("0"), nullable=False),
        schema=SCHEMA,
    )
    op.add_column("sale", sa.Column("bill_number", sa.String(length=24), nullable=True), schema=SCHEMA)
    op.add_column(
        "sale",
        sa.Column("has_lines", sa.Boolean(), server_default=sa.text("false"), nullable=False),
        schema=SCHEMA,
    )
    op.create_check_constraint(
        "ck_sale_discount_nonneg", "sale", "discount_paise >= 0", schema=SCHEMA
    )
    op.create_index(
        "uq_sale_bill_number",
        "sale",
        ["tenant_id", "bill_number"],
        unique=True,
        schema=SCHEMA,
        postgresql_where=sa.text("bill_number IS NOT NULL"),
    )

    # --- sale_line ----------------------------------------------------------------
    op.create_table(
        "sale_line",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("txn_id", sa.UUID(), nullable=False),
        sa.Column("seq", sa.SmallInteger(), nullable=False),
        # No product table yet (Items is a later feature); description is what was
        # sold, kept verbatim, as the data model specifies for amount-only lines.
        sa.Column("product_id", sa.UUID(), nullable=True),
        sa.Column("description", sa.String(length=200), nullable=False),
        sa.Column("qty_base", sa.Numeric(18, 3), nullable=False),
        sa.Column("unit", sa.String(length=16), nullable=True),
        sa.Column("unit_price_paise", sa.BigInteger(), nullable=False),
        sa.Column("line_total_paise", sa.BigInteger(), nullable=False),
        sa.Column("cogs_paise", sa.BigInteger(), nullable=True),
        sa.Column(
            "cost_basis", sa.String(length=16), server_default=sa.text("'UNKNOWN'"), nullable=False
        ),
        sa.CheckConstraint("seq >= 1", name="ck_sale_line_seq_positive"),
        sa.CheckConstraint("qty_base > 0", name="ck_sale_line_qty_positive"),
        sa.CheckConstraint("unit_price_paise >= 0", name="ck_sale_line_price_nonneg"),
        sa.CheckConstraint("line_total_paise >= 0", name="ck_sale_line_total_nonneg"),
        sa.CheckConstraint(
            "cost_basis IN ('WAC','LAST_KNOWN','UNKNOWN')", name="ck_sale_line_cost_basis"
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "txn_id"],
            ["bahi.sale.tenant_id", "bahi.sale.txn_id"],
            name="fk_sale_line_sale",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "txn_id", "seq"),
        comment="Append-only. App role has SELECT, INSERT only.",
        schema=SCHEMA,
    )

    # --- invariant 2, deferred, built before any posting code (D-007) -------------
    op.execute(
        f"""
        CREATE FUNCTION {q('assert_sale_lines_sum')}() RETURNS trigger AS $$
        DECLARE
            lines_total bigint;
            expected    bigint;
        BEGIN
            SELECT COALESCE(SUM(line_total_paise), 0) INTO lines_total
            FROM {q('sale_line')}
            WHERE tenant_id = NEW.tenant_id AND txn_id = NEW.txn_id;

            SELECT total_paise + discount_paise INTO expected
            FROM {q('sale')}
            WHERE tenant_id = NEW.tenant_id AND txn_id = NEW.txn_id;

            IF lines_total <> expected THEN
                RAISE EXCEPTION
                    'sale % lines do not add up: lines sum to % paise, total plus discount is %',
                    NEW.txn_id, lines_total, expected;
            END IF;
            RETURN NULL;
        END;
        $$ LANGUAGE plpgsql
        """
    )
    op.execute(
        f"""
        CREATE CONSTRAINT TRIGGER sale_lines_sum
        AFTER INSERT ON {q('sale_line')}
        DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW EXECUTE FUNCTION {q('assert_sale_lines_sum')}()
        """
    )

    # --- RLS and grants: append-only, exactly like 0003's ledger tables ------------
    op.execute(f"ALTER TABLE {q('sale_line')} ENABLE ROW LEVEL SECURITY")
    op.execute(f"ALTER TABLE {q('sale_line')} FORCE ROW LEVEL SECURITY")
    op.execute(
        f"""
        CREATE POLICY sale_line_tenant_select ON {q('sale_line')}
          FOR SELECT TO {APP_ROLE}
          USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
        """
    )
    op.execute(
        f"""
        CREATE POLICY sale_line_tenant_insert ON {q('sale_line')}
          FOR INSERT TO {APP_ROLE}
          WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::uuid)
        """
    )
    op.execute(f"GRANT SELECT, INSERT ON {q('sale_line')} TO {APP_ROLE}")


def downgrade() -> None:
    op.execute(f"DROP TRIGGER IF EXISTS sale_lines_sum ON {q('sale_line')}")
    op.execute(f"DROP FUNCTION IF EXISTS {q('assert_sale_lines_sum')}()")
    op.execute(f"DROP POLICY IF EXISTS sale_line_tenant_select ON {q('sale_line')}")
    op.execute(f"DROP POLICY IF EXISTS sale_line_tenant_insert ON {q('sale_line')}")
    op.drop_table("sale_line", schema=SCHEMA)

    op.drop_index("uq_sale_bill_number", table_name="sale", schema=SCHEMA)
    op.drop_constraint("ck_sale_discount_nonneg", "sale", schema=SCHEMA)
    op.drop_column("sale", "has_lines", schema=SCHEMA)
    op.drop_column("sale", "bill_number", schema=SCHEMA)
    op.drop_column("sale", "discount_paise", schema=SCHEMA)

    op.drop_constraint("ck_sale_settlement", "sale", schema=SCHEMA)
    op.create_check_constraint(
        "ck_sale_settlement", "sale", "settlement IN ('CASH','CREDIT','DIGITAL')", schema=SCHEMA
    )
    op.drop_constraint("ck_ledger_line_account_kind", "ledger_line", schema=SCHEMA)
    op.create_check_constraint(
        "ck_ledger_line_account_kind",
        "ledger_line",
        "account_kind IN ('CASH','DIGITAL','AR','SALES')",
        schema=SCHEMA,
    )
