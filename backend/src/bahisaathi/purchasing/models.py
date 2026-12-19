"""Suppliers, purchases and Payment Out (F4, migration 0008, decision D-050).

`supplier` is mutable party master data, like `customer`. `purchase`, `purchase_line`
and `supplier_payment` are 1:1 / 1:n extensions of a PURCHASE / PAYMENT_OUT txn and are
append-only like every ledger table (CLAUDE.md rule 3): SELECT, INSERT grants only.
"""

from __future__ import annotations

import datetime as dt
import uuid
from decimal import Decimal

from sqlalchemy import (
    BigInteger,
    CheckConstraint,
    ForeignKeyConstraint,
    LargeBinary,
    Numeric,
    SmallInteger,
    String,
    text,
)
from sqlalchemy.dialects.postgresql import UUID as PgUUID
from sqlalchemy.orm import Mapped, mapped_column

from bahisaathi.db.base import Base, TZDateTime

__all__ = ["Purchase", "PurchaseLine", "Supplier", "SupplierPayment"]


class Supplier(Base):
    __tablename__ = "supplier"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_supplier_shop"),
        {"comment": "Mutable party master data. App role has SELECT, INSERT, UPDATE."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    name: Mapped[str] = mapped_column(String(120), nullable=False)
    name_normalised: Mapped[str] = mapped_column(String(120), nullable=False)
    phone_bidx: Mapped[bytes | None] = mapped_column(LargeBinary)
    # Taken off the list by the owner (0018, D-072). The only column the app role may UPDATE.
    archived_at: Mapped[dt.datetime | None] = mapped_column(TZDateTime)
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


class Purchase(Base):
    """1:1 extension of a PURCHASE txn: who it was bought from and how it was settled."""

    __tablename__ = "purchase"
    __table_args__ = (
        ForeignKeyConstraint(
            ["tenant_id", "txn_id"], ["txn.tenant_id", "txn.id"], name="fk_purchase_txn"
        ),
        ForeignKeyConstraint(
            ["tenant_id", "supplier_id"],
            ["supplier.tenant_id", "supplier.id"],
            name="fk_purchase_supplier",
        ),
        CheckConstraint("total_paise > 0", name="ck_purchase_total_positive"),
        CheckConstraint(
            "cash_paise >= 0 AND digital_paise >= 0 AND credit_paise >= 0",
            name="ck_purchase_parts_nonneg",
        ),
        CheckConstraint(
            "cash_paise + digital_paise + credit_paise = total_paise",
            name="ck_purchase_parts_sum",
        ),
        CheckConstraint(
            "credit_paise = 0 OR supplier_id IS NOT NULL", name="ck_purchase_credit_supplier"
        ),
        {"comment": "Append-only. App role has SELECT, INSERT only."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    txn_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    supplier_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    supplier_bill_no: Mapped[str | None] = mapped_column(String(40))
    total_paise: Mapped[int] = mapped_column(BigInteger, nullable=False)
    cash_paise: Mapped[int] = mapped_column(
        BigInteger, nullable=False, server_default=text("0")
    )
    digital_paise: Mapped[int] = mapped_column(
        BigInteger, nullable=False, server_default=text("0")
    )
    credit_paise: Mapped[int] = mapped_column(
        BigInteger, nullable=False, server_default=text("0")
    )


class PurchaseLine(Base):
    __tablename__ = "purchase_line"
    __table_args__ = (
        ForeignKeyConstraint(
            ["tenant_id", "txn_id"],
            ["purchase.tenant_id", "purchase.txn_id"],
            name="fk_purchase_line_purchase",
        ),
        ForeignKeyConstraint(
            ["tenant_id", "product_id"],
            ["product.tenant_id", "product.id"],
            name="fk_purchase_line_product",
        ),
        CheckConstraint("seq >= 1", name="ck_purchase_line_seq_positive"),
        CheckConstraint("qty_base > 0", name="ck_purchase_line_qty_positive"),
        CheckConstraint("unit_cost_paise >= 0", name="ck_purchase_line_cost_nonneg"),
        CheckConstraint("line_total_paise >= 0", name="ck_purchase_line_total_nonneg"),
        {"comment": "Append-only. App role has SELECT, INSERT only."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    txn_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    seq: Mapped[int] = mapped_column(SmallInteger, primary_key=True)
    product_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    qty_base: Mapped[Decimal] = mapped_column(Numeric(18, 3), nullable=False)
    unit_cost_paise: Mapped[int] = mapped_column(BigInteger, nullable=False)
    line_total_paise: Mapped[int] = mapped_column(BigInteger, nullable=False)


class SupplierPayment(Base):
    """1:1 extension of a PAYMENT_OUT txn: paying a supplier's dues. Owner only (D-050)."""

    __tablename__ = "supplier_payment"
    __table_args__ = (
        ForeignKeyConstraint(
            ["tenant_id", "txn_id"],
            ["txn.tenant_id", "txn.id"],
            name="fk_supplier_payment_txn",
        ),
        ForeignKeyConstraint(
            ["tenant_id", "supplier_id"],
            ["supplier.tenant_id", "supplier.id"],
            name="fk_supplier_payment_supplier",
        ),
        CheckConstraint("amount_paise > 0", name="ck_supplier_payment_amount_positive"),
        CheckConstraint("method IN ('CASH','DIGITAL')", name="ck_supplier_payment_method"),
        {"comment": "Append-only. App role has SELECT, INSERT only."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    txn_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    supplier_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    amount_paise: Mapped[int] = mapped_column(BigInteger, nullable=False)
    method: Mapped[str] = mapped_column(String(16), nullable=False)
