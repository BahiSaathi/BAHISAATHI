"""Suppliers, purchases, Payment Out and weighted-average costing (F4).

Revision ID: 0008_suppliers_purchases
Revises: 0007_items_stock
Create Date: 2026-11-29

Owner decisions of 29 November 2026 (D-050):

* **Pre-F4 stock is uncosted and sold first.** Nothing is posted for it retroactively; each
  item's cost state is seeded here with its current stock as `uncosted_qty`.
* **Purchase lines are items only**; non-stock spending is an Expense (F5).
* **Payment Out is owner-only** (enforced in the API).
* **Both roles add suppliers and see their dues.**

Additive except for three CHECK constraints widened to supersets (the 0006/0007 pattern):
`ledger_line.account_kind` (+ AP, INVENTORY, COGS, STOCK_ADJUSTMENT) and `txn.kind`
(+ PURCHASE, PAYMENT_OUT). Supplier parties get their own `ledger_line.supplier_id`, with a
new CHECK that AP lines -- and only AP lines -- carry one; the existing customer-party CHECK
is untouched, and the customer `payment` table is not changed at all (Payment Out has its own
`supplier_payment` table).
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0008_suppliers_purchases"
down_revision: str | None = "0007_items_stock"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"
TENANT = "NULLIF(current_setting('app.tenant_id', true), '')::uuid"
NEW_TABLES = (
    "supplier",
    "purchase",
    "purchase_line",
    "supplier_payment",
    "product_cost_state",
)
APPEND_ONLY = ("purchase", "purchase_line", "supplier_payment")


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def _now(name: str) -> sa.Column:
    return sa.Column(
        name, sa.DateTime(timezone=True), server_default=sa.text("now()"), nullable=False
    )


def upgrade() -> None:
    # --- vocabularies: widened to supersets ----------------------------------------
    op.drop_constraint("ck_ledger_line_account_kind", "ledger_line", schema=SCHEMA)
    op.create_check_constraint(
        "ck_ledger_line_account_kind",
        "ledger_line",
        "account_kind IN ('CASH','DIGITAL','AR','SALES','DISCOUNT','OWNER_EQUITY',"
        "'AP','INVENTORY','COGS','STOCK_ADJUSTMENT')",
        schema=SCHEMA,
    )
    op.drop_constraint("ck_txn_kind", "txn", schema=SCHEMA)
    op.create_check_constraint(
        "ck_txn_kind",
        "txn",
        "kind IN ('SALE','PAYMENT_IN','OPENING','REVERSAL','STOCK','PURCHASE','PAYMENT_OUT')",
        schema=SCHEMA,
    )

    # --- supplier --------------------------------------------------------------------
    op.create_table(
        "supplier",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("name", sa.String(length=120), nullable=False),
        sa.Column("name_normalised", sa.String(length=120), nullable=False),
        sa.Column("phone_bidx", sa.LargeBinary(), nullable=True),
        _now("created_at"),
        sa.ForeignKeyConstraint(["tenant_id"], ["bahi.shop.id"], name="fk_supplier_shop"),
        sa.PrimaryKeyConstraint("tenant_id", "id"),
        comment="Mutable party master data. App role has SELECT, INSERT, UPDATE.",
        schema=SCHEMA,
    )

    op.add_column(
        "ledger_line", sa.Column("supplier_id", sa.UUID(), nullable=True), schema=SCHEMA
    )
    op.create_foreign_key(
        "fk_ledger_line_supplier",
        "ledger_line",
        "supplier",
        ["tenant_id", "supplier_id"],
        ["tenant_id", "id"],
        source_schema=SCHEMA,
        referent_schema=SCHEMA,
    )
    op.create_check_constraint(
        "ck_ledger_line_supplier_match",
        "ledger_line",
        "(account_kind = 'AP') = (supplier_id IS NOT NULL)",
        schema=SCHEMA,
    )
    op.create_index(
        "ix_ledger_line_supplier", "ledger_line", ["tenant_id", "supplier_id"], schema=SCHEMA
    )
    op.add_column(
        "sync_envelope", sa.Column("supplier_id", sa.UUID(), nullable=True), schema=SCHEMA
    )

    # --- purchase, purchase_line ------------------------------------------------------
    op.create_table(
        "purchase",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("txn_id", sa.UUID(), nullable=False),
        sa.Column("supplier_id", sa.UUID(), nullable=True),
        sa.Column("supplier_bill_no", sa.String(length=40), nullable=True),
        sa.Column("total_paise", sa.BigInteger(), nullable=False),
        sa.Column("cash_paise", sa.BigInteger(), server_default=sa.text("0"), nullable=False),
        sa.Column(
            "digital_paise", sa.BigInteger(), server_default=sa.text("0"), nullable=False
        ),
        sa.Column(
            "credit_paise", sa.BigInteger(), server_default=sa.text("0"), nullable=False
        ),
        sa.CheckConstraint("total_paise > 0", name="ck_purchase_total_positive"),
        sa.CheckConstraint(
            "cash_paise >= 0 AND digital_paise >= 0 AND credit_paise >= 0",
            name="ck_purchase_parts_nonneg",
        ),
        sa.CheckConstraint(
            "cash_paise + digital_paise + credit_paise = total_paise",
            name="ck_purchase_parts_sum",
        ),
        sa.CheckConstraint(
            "credit_paise = 0 OR supplier_id IS NOT NULL", name="ck_purchase_credit_supplier"
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "txn_id"],
            ["bahi.txn.tenant_id", "bahi.txn.id"],
            name="fk_purchase_txn",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "supplier_id"],
            ["bahi.supplier.tenant_id", "bahi.supplier.id"],
            name="fk_purchase_supplier",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "txn_id"),
        comment="Append-only. App role has SELECT, INSERT only.",
        schema=SCHEMA,
    )
    op.create_table(
        "purchase_line",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("txn_id", sa.UUID(), nullable=False),
        sa.Column("seq", sa.SmallInteger(), nullable=False),
        sa.Column("product_id", sa.UUID(), nullable=False),
        sa.Column("qty_base", sa.Numeric(18, 3), nullable=False),
        sa.Column("unit_cost_paise", sa.BigInteger(), nullable=False),
        sa.Column("line_total_paise", sa.BigInteger(), nullable=False),
        sa.CheckConstraint("seq >= 1", name="ck_purchase_line_seq_positive"),
        sa.CheckConstraint("qty_base > 0", name="ck_purchase_line_qty_positive"),
        sa.CheckConstraint("unit_cost_paise >= 0", name="ck_purchase_line_cost_nonneg"),
        sa.CheckConstraint("line_total_paise >= 0", name="ck_purchase_line_total_nonneg"),
        sa.ForeignKeyConstraint(
            ["tenant_id", "txn_id"],
            ["bahi.purchase.tenant_id", "bahi.purchase.txn_id"],
            name="fk_purchase_line_purchase",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "product_id"],
            ["bahi.product.tenant_id", "bahi.product.id"],
            name="fk_purchase_line_product",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "txn_id", "seq"),
        comment="Append-only. App role has SELECT, INSERT only.",
        schema=SCHEMA,
    )
    op.execute(
        f"""
        CREATE FUNCTION {q('assert_purchase_lines_sum')}() RETURNS trigger AS $$
        DECLARE
            lines_total bigint;
            expected    bigint;
        BEGIN
            SELECT COALESCE(SUM(line_total_paise), 0) INTO lines_total
            FROM {q('purchase_line')}
            WHERE tenant_id = NEW.tenant_id AND txn_id = NEW.txn_id;

            SELECT total_paise INTO expected
            FROM {q('purchase')}
            WHERE tenant_id = NEW.tenant_id AND txn_id = NEW.txn_id;

            IF lines_total <> expected THEN
                RAISE EXCEPTION
                    'purchase % lines do not add up: lines sum to % paise, total is %',
                    NEW.txn_id, lines_total, expected;
            END IF;
            RETURN NULL;
        END;
        $$ LANGUAGE plpgsql
        """
    )
    op.execute(
        f"""
        CREATE CONSTRAINT TRIGGER purchase_lines_sum
        AFTER INSERT ON {q('purchase_line')}
        DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW EXECUTE FUNCTION {q('assert_purchase_lines_sum')}()
        """
    )

    # --- supplier_payment (Payment Out) ---------------------------------------------
    op.create_table(
        "supplier_payment",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("txn_id", sa.UUID(), nullable=False),
        sa.Column("supplier_id", sa.UUID(), nullable=False),
        sa.Column("amount_paise", sa.BigInteger(), nullable=False),
        sa.Column("method", sa.String(length=16), nullable=False),
        sa.CheckConstraint("amount_paise > 0", name="ck_supplier_payment_amount_positive"),
        sa.CheckConstraint("method IN ('CASH','DIGITAL')", name="ck_supplier_payment_method"),
        sa.ForeignKeyConstraint(
            ["tenant_id", "txn_id"],
            ["bahi.txn.tenant_id", "bahi.txn.id"],
            name="fk_supplier_payment_txn",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "supplier_id"],
            ["bahi.supplier.tenant_id", "bahi.supplier.id"],
            name="fk_supplier_payment_supplier",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "txn_id"),
        comment="Append-only. App role has SELECT, INSERT only.",
        schema=SCHEMA,
    )

    # --- product_cost_state (weighted average) ---------------------------------------
    op.create_table(
        "product_cost_state",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("product_id", sa.UUID(), nullable=False),
        # The weighted-average pool: units bought in F4+ and what they cost, still on hand.
        sa.Column(
            "costed_qty", sa.Numeric(18, 3), server_default=sa.text("0"), nullable=False
        ),
        sa.Column(
            "costed_total_paise", sa.BigInteger(), server_default=sa.text("0"), nullable=False
        ),
        # Units with no known cost (pre-F4 stock, counts that found more). Negative when
        # more was sold than was ever recorded. costed + uncosted = SUM(stock_movement).
        sa.Column(
            "uncosted_qty", sa.Numeric(18, 3), server_default=sa.text("0"), nullable=False
        ),
        _now("updated_at"),
        sa.CheckConstraint("costed_qty >= 0", name="ck_cost_state_qty_nonneg"),
        sa.CheckConstraint("costed_total_paise >= 0", name="ck_cost_state_total_nonneg"),
        sa.CheckConstraint(
            "costed_qty > 0 OR costed_total_paise = 0", name="ck_cost_state_empty_pool"
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "product_id"],
            ["bahi.product.tenant_id", "bahi.product.id"],
            name="fk_cost_state_product",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "product_id"),
        comment="Running cost state, rebuildable from movements. App role S/I/U.",
        schema=SCHEMA,
    )
    # Seed: every existing unit is pre-F4 stock with no known cost (owner decision D-050).
    op.execute(
        f"""
        INSERT INTO {q('product_cost_state')} (tenant_id, product_id, uncosted_qty)
        SELECT p.tenant_id, p.id, COALESCE(SUM(m.qty_base), 0)
        FROM {q('product')} p
        LEFT JOIN {q('stock_movement')} m
          ON m.tenant_id = p.tenant_id AND m.product_id = p.id
        GROUP BY p.tenant_id, p.id
        """
    )

    # --- RLS and grants ---------------------------------------------------------------
    for table in NEW_TABLES:
        op.execute(f"ALTER TABLE {q(table)} ENABLE ROW LEVEL SECURITY")
        op.execute(f"ALTER TABLE {q(table)} FORCE ROW LEVEL SECURITY")
        op.execute(
            f"CREATE POLICY {table}_tenant_select ON {q(table)} FOR SELECT TO {APP_ROLE}"
            f" USING (tenant_id = {TENANT})"
        )
        op.execute(
            f"CREATE POLICY {table}_tenant_insert ON {q(table)} FOR INSERT TO {APP_ROLE}"
            f" WITH CHECK (tenant_id = {TENANT})"
        )
        if table in APPEND_ONLY:
            op.execute(f"GRANT SELECT, INSERT ON {q(table)} TO {APP_ROLE}")
        else:
            op.execute(
                f"CREATE POLICY {table}_tenant_update ON {q(table)} FOR UPDATE TO {APP_ROLE}"
                f" USING (tenant_id = {TENANT}) WITH CHECK (tenant_id = {TENANT})"
            )
            op.execute(f"GRANT SELECT, INSERT, UPDATE ON {q(table)} TO {APP_ROLE}")


def downgrade() -> None:
    for table in reversed(NEW_TABLES):
        for suffix in ("select", "insert", "update"):
            op.execute(f"DROP POLICY IF EXISTS {table}_tenant_{suffix} ON {q(table)}")
    op.drop_table("product_cost_state", schema=SCHEMA)
    op.drop_table("supplier_payment", schema=SCHEMA)
    op.execute(f"DROP TRIGGER IF EXISTS purchase_lines_sum ON {q('purchase_line')}")
    op.execute(f"DROP FUNCTION IF EXISTS {q('assert_purchase_lines_sum')}()")
    op.drop_table("purchase_line", schema=SCHEMA)
    op.drop_table("purchase", schema=SCHEMA)
    op.drop_column("sync_envelope", "supplier_id", schema=SCHEMA)
    op.drop_index("ix_ledger_line_supplier", table_name="ledger_line", schema=SCHEMA)
    op.drop_constraint("ck_ledger_line_supplier_match", "ledger_line", schema=SCHEMA)
    op.drop_constraint("fk_ledger_line_supplier", "ledger_line", schema=SCHEMA)
    op.drop_column("ledger_line", "supplier_id", schema=SCHEMA)
    op.drop_table("supplier", schema=SCHEMA)
    op.drop_constraint("ck_txn_kind", "txn", schema=SCHEMA)
    op.create_check_constraint(
        "ck_txn_kind",
        "txn",
        "kind IN ('SALE','PAYMENT_IN','OPENING','REVERSAL','STOCK')",
        schema=SCHEMA,
    )
    op.drop_constraint("ck_ledger_line_account_kind", "ledger_line", schema=SCHEMA)
    op.create_check_constraint(
        "ck_ledger_line_account_kind",
        "ledger_line",
        "account_kind IN ('CASH','DIGITAL','AR','SALES','DISCOUNT','OWNER_EQUITY')",
        schema=SCHEMA,
    )
