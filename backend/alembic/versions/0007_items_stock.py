"""Items and stock on the server: product, stock_movement (F3).

Revision ID: 0007_items_stock
Revises: 0006_sales
Create Date: 2026-11-29

Owner decisions of 29 November 2026 (D-049):

* **Quantities now, costing in F4.** Stock is tracked as signed movements; no
  `product_cost_state`, no COGS/INVENTORY postings yet. Opening-stock receipts keep their
  unit cost on the movement so F4's weighted average has it.
* **Each item has its own unit** (kg, l, pcs, dozen, ...), not DATA_MODEL's
  GRAM/MILLILITRE/PIECE base units: an integer paise price per gram cannot represent
  Rs 45.50/kg. Quantities are NUMERIC(18,3) in the item's unit.
* **Helpers add items; only the owner edits them or corrects stock** (enforced in the API).

What this migration adds:

* `product` -- mutable master data (SELECT, INSERT, UPDATE; never DELETE: an item that is
  no longer sold is archived, because movements and sale lines reference it). Active
  names are unique per shop, case-insensitively.
* `stock_movement` -- append-only, RLS forced, SELECT/INSERT only. Stock on hand is
  SUM(qty_base). The sign is tied to the reason by a CHECK: SALE/DAMAGE issue (< 0),
  PURCHASE/OPENING receive (> 0), CORRECTION either way, never zero.
* `txn.kind` gains `STOCK` (an adjustment with no money lines); `sync_envelope` gains
  `product_id` so an item created with no opening stock -- and so no txn -- still replays.
* `sale_line.product_id` gets its foreign key, now that `product` exists.
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0007_items_stock"
down_revision: str | None = "0006_sales"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"
UNITS = "('', 'pcs', 'kg', 'g', 'l', 'ml', 'dozen', 'packet', 'box')"
TENANT = "NULLIF(current_setting('app.tenant_id', true), '')::uuid"


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    op.drop_constraint("ck_txn_kind", "txn", schema=SCHEMA)
    op.create_check_constraint(
        "ck_txn_kind",
        "txn",
        "kind IN ('SALE','PAYMENT_IN','OPENING','REVERSAL','STOCK')",
        schema=SCHEMA,
    )
    op.add_column(
        "sync_envelope", sa.Column("product_id", sa.UUID(), nullable=True), schema=SCHEMA
    )

    op.create_table(
        "product",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("name", sa.String(length=120), nullable=False),
        sa.Column("name_normalised", sa.String(length=120), nullable=False),
        sa.Column("unit", sa.String(length=16), server_default=sa.text("''"), nullable=False),
        sa.Column("sale_price_paise", sa.BigInteger(), nullable=False),
        # Reference only until F4's costing; NULL means unknown, never zero.
        sa.Column("purchase_price_paise", sa.BigInteger(), nullable=True),
        sa.Column("low_stock_qty", sa.Numeric(18, 3), nullable=True),
        sa.Column("archived_at", sa.DateTime(timezone=True), nullable=True),
        sa.Column("created_by", sa.UUID(), nullable=False),
        sa.Column(
            "created_at",
            sa.DateTime(timezone=True),
            server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.Column(
            "updated_at",
            sa.DateTime(timezone=True),
            server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.CheckConstraint(f"unit IN {UNITS}", name="ck_product_unit"),
        sa.CheckConstraint("sale_price_paise >= 0", name="ck_product_sale_price_nonneg"),
        sa.CheckConstraint(
            "purchase_price_paise IS NULL OR purchase_price_paise >= 0",
            name="ck_product_purchase_price_nonneg",
        ),
        sa.CheckConstraint(
            "low_stock_qty IS NULL OR low_stock_qty >= 0", name="ck_product_low_stock_nonneg"
        ),
        sa.ForeignKeyConstraint(["tenant_id"], ["bahi.shop.id"], name="fk_product_shop"),
        sa.ForeignKeyConstraint(
            ["tenant_id", "created_by"],
            ["bahi.app_user.tenant_id", "bahi.app_user.id"],
            name="fk_product_created_by",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "id"),
        comment="Mutable master data. App role has SELECT, INSERT, UPDATE; archived, never deleted.",
        schema=SCHEMA,
    )
    op.create_index(
        "uq_product_active_name",
        "product",
        ["tenant_id", "name_normalised"],
        unique=True,
        schema=SCHEMA,
        postgresql_where=sa.text("archived_at IS NULL"),
    )

    op.create_table(
        "stock_movement",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("txn_id", sa.UUID(), nullable=False),
        sa.Column("product_id", sa.UUID(), nullable=False),
        sa.Column("qty_base", sa.Numeric(18, 3), nullable=False),
        sa.Column("reason", sa.String(length=16), nullable=False),
        sa.Column("unit_cost_paise", sa.BigInteger(), nullable=True),
        sa.CheckConstraint(
            "reason IN ('SALE','PURCHASE','OPENING','DAMAGE','CORRECTION')",
            name="ck_stock_movement_reason",
        ),
        sa.CheckConstraint(
            "(reason IN ('SALE','DAMAGE') AND qty_base < 0)"
            " OR (reason IN ('PURCHASE','OPENING') AND qty_base > 0)"
            " OR (reason = 'CORRECTION' AND qty_base <> 0)",
            name="ck_stock_movement_sign",
        ),
        sa.CheckConstraint(
            "unit_cost_paise IS NULL OR unit_cost_paise >= 0",
            name="ck_stock_movement_cost_nonneg",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "txn_id"],
            ["bahi.txn.tenant_id", "bahi.txn.id"],
            name="fk_stock_movement_txn",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "product_id"],
            ["bahi.product.tenant_id", "bahi.product.id"],
            name="fk_stock_movement_product",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "id"),
        comment="Append-only. App role has SELECT, INSERT only. Stock = SUM(qty_base).",
        schema=SCHEMA,
    )
    op.create_index(
        "ix_stock_movement_product",
        "stock_movement",
        ["tenant_id", "product_id"],
        schema=SCHEMA,
    )

    op.create_foreign_key(
        "fk_sale_line_product",
        "sale_line",
        "product",
        ["tenant_id", "product_id"],
        ["tenant_id", "id"],
        source_schema=SCHEMA,
        referent_schema=SCHEMA,
    )

    # --- RLS and grants -----------------------------------------------------------
    for table in ("product", "stock_movement"):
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
    op.execute(
        f"CREATE POLICY product_tenant_update ON {q('product')} FOR UPDATE TO {APP_ROLE}"
        f" USING (tenant_id = {TENANT}) WITH CHECK (tenant_id = {TENANT})"
    )
    # No DELETE on either: products are archived, movements are append-only.
    op.execute(f"GRANT SELECT, INSERT, UPDATE ON {q('product')} TO {APP_ROLE}")
    op.execute(f"GRANT SELECT, INSERT ON {q('stock_movement')} TO {APP_ROLE}")


def downgrade() -> None:
    op.drop_constraint("fk_sale_line_product", "sale_line", schema=SCHEMA)
    for table in ("stock_movement", "product"):
        for suffix in ("select", "insert", "update"):
            op.execute(f"DROP POLICY IF EXISTS {table}_tenant_{suffix} ON {q(table)}")
    op.drop_index("ix_stock_movement_product", table_name="stock_movement", schema=SCHEMA)
    op.drop_table("stock_movement", schema=SCHEMA)
    op.drop_index("uq_product_active_name", table_name="product", schema=SCHEMA)
    op.drop_table("product", schema=SCHEMA)
    op.drop_column("sync_envelope", "product_id", schema=SCHEMA)
    op.drop_constraint("ck_txn_kind", "txn", schema=SCHEMA)
    op.create_check_constraint(
        "ck_txn_kind",
        "txn",
        "kind IN ('SALE','PAYMENT_IN','OPENING','REVERSAL')",
        schema=SCHEMA,
    )
