"""Items and stock (F3, migration 0007).

`product` is mutable master data -- renaming an item or changing its price is an ordinary
UPDATE, audited -- but it is never deleted: an item no longer sold is archived, because
stock movements and sale lines reference it. `stock_movement` is append-only like every
ledger table (CLAUDE.md rule 3): stock on hand is the SUM of its signed `qty_base`, and a
wrong count is fixed by a new CORRECTION movement, never by editing an old one.

Costing (weighted average, COGS) is F4's (owner decision D-049): `unit_cost_paise` is kept
on receipts so F4 has it, but nothing here posts to the ledger.
"""

from __future__ import annotations

import datetime as dt
import uuid
from decimal import Decimal

from sqlalchemy import (
    BigInteger,
    CheckConstraint,
    ForeignKeyConstraint,
    Index,
    Numeric,
    String,
    text,
)
from sqlalchemy.dialects.postgresql import UUID as PgUUID
from sqlalchemy.orm import Mapped, mapped_column

from bahisaathi.db.base import Base, TZDateTime

__all__ = ["UNITS", "Product", "ProductCostState", "StockMovement", "StockReason"]

# The units an item can be counted in, exactly as the shop says them (D-049). '' = none.
UNITS: tuple[str, ...] = ("", "pcs", "kg", "g", "l", "ml", "dozen", "packet", "box")


class StockReason:
    SALE = "SALE"
    PURCHASE = "PURCHASE"
    OPENING = "OPENING"
    DAMAGE = "DAMAGE"
    CORRECTION = "CORRECTION"


class Product(Base):
    __tablename__ = "product"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_product_shop"),
        ForeignKeyConstraint(
            ["tenant_id", "created_by"],
            ["app_user.tenant_id", "app_user.id"],
            name="fk_product_created_by",
        ),
        CheckConstraint(
            "unit IN ('', 'pcs', 'kg', 'g', 'l', 'ml', 'dozen', 'packet', 'box')",
            name="ck_product_unit",
        ),
        CheckConstraint("sale_price_paise >= 0", name="ck_product_sale_price_nonneg"),
        CheckConstraint(
            "purchase_price_paise IS NULL OR purchase_price_paise >= 0",
            name="ck_product_purchase_price_nonneg",
        ),
        CheckConstraint(
            "low_stock_qty IS NULL OR low_stock_qty >= 0", name="ck_product_low_stock_nonneg"
        ),
        Index(
            "uq_product_active_name",
            "tenant_id",
            "name_normalised",
            unique=True,
            postgresql_where=text("archived_at IS NULL"),
        ),
        CheckConstraint(
            "barcode IS NULL OR "
            "(length(barcode) BETWEEN 1 AND 64 AND barcode = btrim(barcode))",
            name="ck_product_barcode",
        ),
        Index(
            "uq_product_active_barcode",
            "tenant_id",
            "barcode",
            unique=True,
            postgresql_where=text("archived_at IS NULL AND barcode IS NOT NULL"),
        ),
        {
            "comment": (
                "Mutable master data. App role has SELECT, INSERT, UPDATE; "
                "archived, never deleted."
            )
        },
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    name: Mapped[str] = mapped_column(String(120), nullable=False)
    name_normalised: Mapped[str] = mapped_column(String(120), nullable=False)
    unit: Mapped[str] = mapped_column(String(16), nullable=False, server_default=text("''"))
    sale_price_paise: Mapped[int] = mapped_column(BigInteger, nullable=False)
    purchase_price_paise: Mapped[int | None] = mapped_column(BigInteger)
    low_stock_qty: Mapped[Decimal | None] = mapped_column(Numeric(18, 3))
    # Printed code on the pack (EAN/UPC/QR text); unique among a shop's active items.
    barcode: Mapped[str | None] = mapped_column(String(64))
    archived_at: Mapped[dt.datetime | None] = mapped_column(TZDateTime)
    created_by: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )
    updated_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


class StockMovement(Base):
    __tablename__ = "stock_movement"
    __table_args__ = (
        ForeignKeyConstraint(
            ["tenant_id", "txn_id"], ["txn.tenant_id", "txn.id"], name="fk_stock_movement_txn"
        ),
        ForeignKeyConstraint(
            ["tenant_id", "product_id"],
            ["product.tenant_id", "product.id"],
            name="fk_stock_movement_product",
        ),
        CheckConstraint(
            "reason IN ('SALE','PURCHASE','OPENING','DAMAGE','CORRECTION')",
            name="ck_stock_movement_reason",
        ),
        CheckConstraint(
            "(reason IN ('SALE','DAMAGE') AND qty_base < 0)"
            " OR (reason IN ('PURCHASE','OPENING') AND qty_base > 0)"
            " OR (reason = 'CORRECTION' AND qty_base <> 0)",
            name="ck_stock_movement_sign",
        ),
        CheckConstraint(
            "unit_cost_paise IS NULL OR unit_cost_paise >= 0",
            name="ck_stock_movement_cost_nonneg",
        ),
        Index("ix_stock_movement_product", "tenant_id", "product_id"),
        {"comment": "Append-only. App role has SELECT, INSERT only. Stock = SUM(qty_base)."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    txn_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    product_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    # Signed, in the product's own unit: + receipt, - issue.
    qty_base: Mapped[Decimal] = mapped_column(Numeric(18, 3), nullable=False)
    reason: Mapped[str] = mapped_column(String(16), nullable=False)
    unit_cost_paise: Mapped[int | None] = mapped_column(BigInteger)


class ProductCostState(Base):
    """An item's running cost (migration 0008, F4, D-050). Rebuildable from movements.

    `costed_qty` / `costed_total_paise` are the weighted-average pool: units bought in F4+
    that are still on hand, and what they cost. `uncosted_qty` is stock with no known cost
    -- pre-F4 stock and counts that found more -- negative when more was sold than was
    ever recorded. Always `costed_qty + uncosted_qty = SUM(stock_movement.qty_base)`, and
    the INVENTORY ledger balance always equals the SUM of every item's `costed_total_paise`.
    """

    __tablename__ = "product_cost_state"
    __table_args__ = (
        ForeignKeyConstraint(
            ["tenant_id", "product_id"],
            ["product.tenant_id", "product.id"],
            name="fk_cost_state_product",
        ),
        CheckConstraint("costed_qty >= 0", name="ck_cost_state_qty_nonneg"),
        CheckConstraint("costed_total_paise >= 0", name="ck_cost_state_total_nonneg"),
        CheckConstraint(
            "costed_qty > 0 OR costed_total_paise = 0", name="ck_cost_state_empty_pool"
        ),
        {"comment": "Running cost state, rebuildable from movements. App role S/I/U."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    product_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    costed_qty: Mapped[Decimal] = mapped_column(
        Numeric(18, 3), nullable=False, server_default=text("0")
    )
    costed_total_paise: Mapped[int] = mapped_column(
        BigInteger, nullable=False, server_default=text("0")
    )
    uncosted_qty: Mapped[Decimal] = mapped_column(
        Numeric(18, 3), nullable=False, server_default=text("0")
    )
    updated_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )
