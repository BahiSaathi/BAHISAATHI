"""Expenses (F5, migration 0009, decision D-051).

`expense_category` is per-shop master data (SELECT, INSERT, UPDATE; no DELETE): ten
built-ins seeded for every shop, plus any the owner adds. `expense` is the 1:1 extension
of an EXPENSE txn and append-only like every ledger table (CLAUDE.md rule 3).
"""

from __future__ import annotations

import datetime as dt
import uuid

from sqlalchemy import (
    BigInteger,
    CheckConstraint,
    ForeignKeyConstraint,
    Index,
    String,
    text,
)
from sqlalchemy.dialects.postgresql import UUID as PgUUID
from sqlalchemy.orm import Mapped, mapped_column

from bahisaathi.db.base import Base, TZDateTime

__all__ = ["BUILTIN_CATEGORIES", "Expense", "ExpenseCategory", "ExpenseMethod"]

# (code, name). Migration 0009 seeds existing shops from its own copy of this list;
# `create_shop_with_owner` seeds new shops from this one.
BUILTIN_CATEGORIES = (
    ("RENT", "Rent"),
    ("ELECTRICITY", "Electricity"),
    ("WATER", "Water"),
    ("SALARY", "Salary"),
    ("TRANSPORT", "Transport"),
    ("DELIVERY", "Delivery"),
    ("PACKAGING", "Packaging"),
    ("MAINTENANCE", "Maintenance"),
    ("PHONE_INTERNET", "Phone / Internet"),
    ("MISC", "Miscellaneous"),
)


class ExpenseMethod:
    # Paid when recorded, from the till or by UPI/bank -- never on credit (D-051).
    CASH = "CASH"
    DIGITAL = "DIGITAL"
    ALL = (CASH, DIGITAL)


class ExpenseCategory(Base):
    __tablename__ = "expense_category"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_expense_category_shop"),
        Index("uq_expense_category_name", "tenant_id", "name_normalised", unique=True),
        Index(
            "uq_expense_category_builtin",
            "tenant_id",
            "builtin_code",
            unique=True,
            postgresql_where=text("builtin_code IS NOT NULL"),
        ),
        {"comment": "Per-shop master data. App role has SELECT, INSERT, UPDATE; no DELETE."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    name: Mapped[str] = mapped_column(String(60), nullable=False)
    name_normalised: Mapped[str] = mapped_column(String(60), nullable=False)
    builtin_code: Mapped[str | None] = mapped_column(String(24))
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


class Expense(Base):
    """1:1 extension of an EXPENSE txn. The description is the txn's `note`."""

    __tablename__ = "expense"
    __table_args__ = (
        ForeignKeyConstraint(
            ["tenant_id", "txn_id"], ["txn.tenant_id", "txn.id"], name="fk_expense_txn"
        ),
        ForeignKeyConstraint(
            ["tenant_id", "category_id"],
            ["expense_category.tenant_id", "expense_category.id"],
            name="fk_expense_category",
        ),
        CheckConstraint("amount_paise > 0", name="ck_expense_amount_positive"),
        CheckConstraint("method IN ('CASH','DIGITAL')", name="ck_expense_method"),
        Index("ix_expense_category", "tenant_id", "category_id"),
        {"comment": "Append-only. App role has SELECT, INSERT only."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    txn_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    category_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    amount_paise: Mapped[int] = mapped_column(BigInteger, nullable=False)
    method: Mapped[str] = mapped_column(String(16), nullable=False)
    reference: Mapped[str | None] = mapped_column(String(60))
