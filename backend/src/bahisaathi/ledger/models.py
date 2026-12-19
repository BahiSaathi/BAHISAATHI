"""Customers and the double-entry ledger.

Deliberately a narrowed slice of the full Milestone 3 design in docs/DATA_MODEL.md --
see docs/DECISIONS.md for the scoping decision. Six tables: `customer`, `txn`,
`ledger_line`, `sale`, `payment`. Everything else in the doc's "Sales, payments, stock"
section (`supplier`, `product`, `sale_line`, `stock_movement`, `product_cost_state`,
`payment_allocation`) is out of scope for this slice.

`customer` is the one mutable table here -- renaming a customer or changing their
credit limit is an ordinary UPDATE. `txn`, `ledger_line`, `sale` and `payment` are all
append-only (CLAUDE.md rule 3): the migration grants this role SELECT, INSERT only on
each, same pattern as `audit_log`. The absence of the grant is the enforcement, not
application code.
"""

from __future__ import annotations

import datetime as dt
import uuid
from decimal import Decimal

from sqlalchemy import (
    BigInteger,
    Boolean,
    CheckConstraint,
    Date,
    ForeignKeyConstraint,
    Index,
    Integer,
    LargeBinary,
    Numeric,
    SmallInteger,
    String,
    Text,
    text,
)
from sqlalchemy.dialects.postgresql import UUID as PgUUID
from sqlalchemy.orm import Mapped, mapped_column

from bahisaathi.db.base import Base, TZDateTime

__all__ = [
    "AccountKind",
    "CostBasis",
    "Customer",
    "LedgerLine",
    "PartyType",
    "Payment",
    "PaymentDirection",
    "PaymentMethod",
    "Sale",
    "SaleLine",
    "SaleSettlement",
    "Txn",
    "TxnKind",
    "TxnSource",
]


class TxnKind:
    # Narrower than docs/DATA_MODEL.md's full list (PURCHASE, EXPENSE, PAYMENT_OUT,
    # STOCK_ADJUST need supplier/product tables this slice does not have).
    SALE = "SALE"
    PAYMENT_IN = "PAYMENT_IN"
    OPENING = "OPENING"
    REVERSAL = "REVERSAL"
    # A stock adjustment: stock movements; value lines only once costing exists (0007/0008).
    STOCK = "STOCK"
    # Stock bought from a supplier, and a payment of supplier dues (migration 0008).
    PURCHASE = "PURCHASE"
    PAYMENT_OUT = "PAYMENT_OUT"
    # Shop running costs paid from the till (migration 0009, F5).
    EXPENSE = "EXPENSE"
    ALL = (SALE, PAYMENT_IN, OPENING, REVERSAL, STOCK, PURCHASE, PAYMENT_OUT, EXPENSE)


class TxnSource:
    MANUAL = "MANUAL"
    VOICE = "VOICE"
    CSV_IMPORT = "CSV_IMPORT"
    ALL = (MANUAL, VOICE, CSV_IMPORT)


class AccountKind:
    # Narrower than docs/DATA_MODEL.md's chart of accounts -- AP, INVENTORY, COGS,
    # EXPENSE, ROUNDING, STOCK_ADJUSTMENT are out of scope until the tables they depend
    # on exist. Default deny applies to vocabularies too.
    CASH = "CASH"
    DIGITAL = "DIGITAL"
    AR = "AR"
    SALES = "SALES"
    # Contra-income: a bill discount is a debit here, so SALES still carries the
    # gross value of what was sold (migration 0006).
    DISCOUNT = "DISCOUNT"
    # Where opening balances post, so they never count as sales (D-043).
    OWNER_EQUITY = "OWNER_EQUITY"
    # Migration 0008 (F4, D-050): what the shop owes suppliers, stock at cost, the cost
    # of what was sold, and stock lost or found (valued at weighted average).
    AP = "AP"
    INVENTORY = "INVENTORY"
    COGS = "COGS"
    STOCK_ADJUSTMENT = "STOCK_ADJUSTMENT"
    # Migration 0009 (F5, D-051): rent, electricity, salary... -- the category is on the
    # 1:1 `expense` row, not on the line.
    EXPENSE = "EXPENSE"
    ALL = (CASH, DIGITAL, AR, SALES, DISCOUNT, OWNER_EQUITY, AP, INVENTORY, COGS,
           STOCK_ADJUSTMENT, EXPENSE)


class SaleSettlement:
    CASH = "CASH"
    CREDIT = "CREDIT"
    DIGITAL = "DIGITAL"
    # More than one of cash / digital / credit is non-zero (migration 0006).
    SPLIT = "SPLIT"
    ALL = (CASH, CREDIT, DIGITAL, SPLIT)


class CostBasis:
    WAC = "WAC"
    LAST_KNOWN = "LAST_KNOWN"
    # The only value until products and purchases exist: cost is never assumed zero.
    UNKNOWN = "UNKNOWN"
    ALL = (WAC, LAST_KNOWN, UNKNOWN)


class PaymentMethod:
    CASH = "CASH"
    DIGITAL = "DIGITAL"
    ALL = (CASH, DIGITAL)


class PartyType:
    # SUPPLIER is out of scope -- no supplier table exists yet.
    CUSTOMER = "CUSTOMER"
    ALL = (CUSTOMER,)


class PaymentDirection:
    # OUT is out of scope -- payments out need a supplier table that doesn't exist yet.
    IN = "IN"
    ALL = (IN,)


class Customer(Base):
    """A shop's customer. The only mutable table in this module.

    `name_skeleton`, `distinguisher` and `created_by_device` from the full data model
    are deliberately omitted -- this slice has no voice-driven disambiguation flow to
    use them yet. `merged_into_id` is kept unused so a later merge feature needs no
    migration.
    """

    __tablename__ = "customer"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_customer_shop"),
        CheckConstraint(
            "credit_limit_paise >= 0", name="ck_customer_credit_limit_nonneg"
        ),
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    name: Mapped[str] = mapped_column(String(120), nullable=False)
    name_normalised: Mapped[str] = mapped_column(String(120), nullable=False)
    phone_enc: Mapped[bytes | None] = mapped_column(LargeBinary)
    phone_bidx: Mapped[bytes | None] = mapped_column(LargeBinary)
    credit_limit_paise: Mapped[int] = mapped_column(
        BigInteger, nullable=False, server_default=text("0")
    )
    # Duplicate-customer resolution, never deleted. Unused in this slice.
    merged_into_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    # Taken off the list by the owner (0018, D-072); the khata stays. The only column the
    # app role may UPDATE.
    archived_at: Mapped[dt.datetime | None] = mapped_column(TZDateTime)
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


class Txn(Base):
    """One ledger transaction. Append-only: SELECT, INSERT grant only.

    `occurred_at` is device time and untrusted; `business_date` is device-computed
    and never recomputed or rejected server-side; `recorded_at` is server time and
    authoritative for ordering (CLAUDE.md's hard-won detail on this).
    """

    __tablename__ = "txn"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_txn_shop"),
        ForeignKeyConstraint(
            ["tenant_id", "actor_user_id"],
            ["app_user.tenant_id", "app_user.id"],
            name="fk_txn_actor_user",
        ),
        ForeignKeyConstraint(
            ["tenant_id", "actor_device_id"],
            ["device.tenant_id", "device.id"],
            name="fk_txn_actor_device",
        ),
        # Self-referencing: a reversal points at the txn it reverses.
        ForeignKeyConstraint(
            ["tenant_id", "reverses_txn_id"],
            ["txn.tenant_id", "txn.id"],
            name="fk_txn_reverses",
        ),
        CheckConstraint(
            "kind IN ('SALE','PAYMENT_IN','OPENING','REVERSAL','STOCK',"
            "'PURCHASE','PAYMENT_OUT','EXPENSE')",
            name="ck_txn_kind"
        ),
        CheckConstraint(
            "source IN ('MANUAL','VOICE','CSV_IMPORT')", name="ck_txn_source"
        ),
        Index("ix_txn_tenant_business_date", "tenant_id", "business_date"),
        Index("ix_txn_tenant_recorded_at", "tenant_id", "recorded_at"),
        # One reversal per entry (migration 0016), even under concurrent requests.
        Index(
            "uq_txn_reverses",
            "tenant_id",
            "reverses_txn_id",
            unique=True,
            postgresql_where=text("reverses_txn_id IS NOT NULL"),
        ),
        CheckConstraint(
            "(kind = 'REVERSAL') = (reverses_txn_id IS NOT NULL)",
            name="ck_txn_reversal_link",
        ),
        {
            "comment": (
                "Append-only. App role has SELECT, INSERT only. A correction is a "
                "new reversing txn, never an edit."
            )
        },
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    kind: Mapped[str] = mapped_column(String(16), nullable=False)
    occurred_at: Mapped[dt.datetime] = mapped_column(TZDateTime, nullable=False)
    business_date: Mapped[dt.date] = mapped_column(Date, nullable=False)
    recorded_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )
    actor_user_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    # Nullable: a client without a device-assertion context (e.g. a future web/MVP
    # client) may have no device_id to attribute this to.
    actor_device_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    source: Mapped[str] = mapped_column(String(16), nullable=False)
    # Set on a REVERSAL only (F7.6, migration 0016): "is this entry live" is a NOT EXISTS
    # lookup on this column, never a denormalised pointer on an append-only table
    # (decision D-035). The database keeps it to one reversal per entry, owner-only, and
    # an exact mirror of the original's lines.
    reverses_txn_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    note: Mapped[str | None] = mapped_column(Text)
    content_hash: Mapped[bytes] = mapped_column(LargeBinary, nullable=False)


class LedgerLine(Base):
    """One double-entry line. Append-only: SELECT, INSERT grant only.

    Sign convention: debits positive, credits negative. Balance is enforced by the
    deferred constraint trigger `assert_txn_balances()` in the migration, not here.
    """

    __tablename__ = "ledger_line"
    __table_args__ = (
        ForeignKeyConstraint(
            ["tenant_id", "txn_id"], ["txn.tenant_id", "txn.id"], name="fk_ledger_line_txn"
        ),
        ForeignKeyConstraint(
            ["tenant_id", "party_id"],
            ["customer.tenant_id", "customer.id"],
            name="fk_ledger_line_party",
        ),
        ForeignKeyConstraint(
            ["tenant_id", "supplier_id"],
            ["supplier.tenant_id", "supplier.id"],
            name="fk_ledger_line_supplier",
        ),
        CheckConstraint(
            "account_kind IN ('CASH','DIGITAL','AR','SALES','DISCOUNT','OWNER_EQUITY',"
            "'AP','INVENTORY','COGS','STOCK_ADJUSTMENT','EXPENSE')",
            name="ck_ledger_line_account_kind",
        ),
        CheckConstraint(
            "(account_kind = 'AP') = (supplier_id IS NOT NULL)",
            name="ck_ledger_line_supplier_match",
        ),
        Index("ix_ledger_line_supplier", "tenant_id", "supplier_id"),
        CheckConstraint(
            "(account_kind = 'AR') = (party_id IS NOT NULL)",
            name="ck_ledger_line_party_match",
        ),
        Index("ix_ledger_line_account_party", "tenant_id", "account_kind", "party_id"),
        {"comment": "Append-only. App role has SELECT, INSERT only."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    txn_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    seq: Mapped[int] = mapped_column(SmallInteger, primary_key=True)
    account_kind: Mapped[str] = mapped_column(String(16), nullable=False)
    # Customer for AR. NULL for every other account_kind in this slice.
    party_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    # Supplier for AP (migration 0008); NULL for every other account_kind.
    supplier_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    amount_paise: Mapped[int] = mapped_column(BigInteger, nullable=False)


class Sale(Base):
    """1:1 extension of a SALE txn. Append-only per decision D-036."""

    __tablename__ = "sale"
    __table_args__ = (
        ForeignKeyConstraint(
            ["tenant_id", "txn_id"], ["txn.tenant_id", "txn.id"], name="fk_sale_txn"
        ),
        ForeignKeyConstraint(
            ["tenant_id", "customer_id"],
            ["customer.tenant_id", "customer.id"],
            name="fk_sale_customer",
        ),
        CheckConstraint("total_paise >= 0", name="ck_sale_total_nonneg"),
        CheckConstraint(
            "settlement IN ('CASH','CREDIT','DIGITAL','SPLIT')", name="ck_sale_settlement"
        ),
        CheckConstraint("discount_paise >= 0", name="ck_sale_discount_nonneg"),
        Index(
            "uq_sale_bill_number",
            "tenant_id",
            "bill_number",
            unique=True,
            postgresql_where=text("bill_number IS NOT NULL"),
        ),
        CheckConstraint(
            "cash_paise + digital_paise + credit_paise = total_paise",
            name="ck_sale_amounts_sum_to_total",
        ),
        CheckConstraint(
            "credit_paise = 0 OR customer_id IS NOT NULL",
            name="ck_sale_credit_requires_customer",
        ),
        ForeignKeyConstraint(
            ["tenant_id", "profile_version"],
            ["shop_profile.tenant_id", "shop_profile.version"],
            name="fk_sale_profile_version",
        ),
        {"comment": "Append-only. App role has SELECT, INSERT only."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    txn_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    # NULL means walk-in/cash -- no customer attached.
    customer_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    total_paise: Mapped[int] = mapped_column(BigInteger, nullable=False)
    settlement: Mapped[str] = mapped_column(String(16), nullable=False)
    cash_paise: Mapped[int] = mapped_column(
        BigInteger, nullable=False, server_default=text("0")
    )
    digital_paise: Mapped[int] = mapped_column(
        BigInteger, nullable=False, server_default=text("0")
    )
    credit_paise: Mapped[int] = mapped_column(
        BigInteger, nullable=False, server_default=text("0")
    )
    discount_paise: Mapped[int] = mapped_column(
        BigInteger, nullable=False, server_default=text("0")
    )
    # "A-12": the selling device's seq_prefix, then a per-prefix counter. Display
    # only; NULL on sales recorded before itemised bills existed (plain udhaar).
    bill_number: Mapped[str | None] = mapped_column(String(24))
    has_lines: Mapped[bool] = mapped_column(
        Boolean, nullable=False, server_default=text("false")
    )
    # The business-details version this bill was issued under (F6, D-052). NULL for a
    # sale from before F6: it shows version 1.
    profile_version: Mapped[int | None] = mapped_column(Integer)


class SaleLine(Base):
    """One line on an itemised bill. Append-only (migration 0006).

    `line_total_paise` is computed by `ledger.service` from `qty_base x
    unit_price_paise`, rounded half-up at the line (docs/DATA_MODEL.md) -- never taken
    from the client. A deferred trigger proves the lines add up to the sale.
    """

    __tablename__ = "sale_line"
    __table_args__ = (
        ForeignKeyConstraint(
            ["tenant_id", "txn_id"],
            ["sale.tenant_id", "sale.txn_id"],
            name="fk_sale_line_sale",
        ),
        ForeignKeyConstraint(
            ["tenant_id", "product_id"],
            ["product.tenant_id", "product.id"],
            name="fk_sale_line_product",
        ),
        CheckConstraint("seq >= 1", name="ck_sale_line_seq_positive"),
        CheckConstraint("qty_base > 0", name="ck_sale_line_qty_positive"),
        CheckConstraint("unit_price_paise >= 0", name="ck_sale_line_price_nonneg"),
        CheckConstraint("line_total_paise >= 0", name="ck_sale_line_total_nonneg"),
        CheckConstraint(
            "cost_basis IN ('WAC','LAST_KNOWN','UNKNOWN')", name="ck_sale_line_cost_basis"
        ),
        {"comment": "Append-only. App role has SELECT, INSERT only."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    txn_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    seq: Mapped[int] = mapped_column(SmallInteger, primary_key=True)
    product_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    description: Mapped[str] = mapped_column(String(200), nullable=False)
    qty_base: Mapped[Decimal] = mapped_column(Numeric(18, 3), nullable=False)
    unit: Mapped[str | None] = mapped_column(String(16))
    unit_price_paise: Mapped[int] = mapped_column(BigInteger, nullable=False)
    line_total_paise: Mapped[int] = mapped_column(BigInteger, nullable=False)
    cogs_paise: Mapped[int | None] = mapped_column(BigInteger)
    cost_basis: Mapped[str] = mapped_column(
        String(16), nullable=False, server_default=text("'UNKNOWN'")
    )


class Payment(Base):
    """1:1 extension of a PAYMENT_IN txn. Append-only per decision D-036.

    `party_type`/`direction` are each pinned to a single value by their CHECK --
    SUPPLIER and OUT are out of scope until a supplier table exists.
    """

    __tablename__ = "payment"
    __table_args__ = (
        ForeignKeyConstraint(
            ["tenant_id", "txn_id"], ["txn.tenant_id", "txn.id"], name="fk_payment_txn"
        ),
        ForeignKeyConstraint(
            ["tenant_id", "party_id"],
            ["customer.tenant_id", "customer.id"],
            name="fk_payment_party",
        ),
        CheckConstraint("party_type IN ('CUSTOMER')", name="ck_payment_party_type"),
        CheckConstraint("direction IN ('IN')", name="ck_payment_direction"),
        CheckConstraint("amount_paise > 0", name="ck_payment_amount_positive"),
        CheckConstraint("method IN ('CASH','DIGITAL')", name="ck_payment_method"),
        {"comment": "Append-only. App role has SELECT, INSERT only."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    txn_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    party_type: Mapped[str] = mapped_column(String(16), nullable=False)
    party_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    direction: Mapped[str] = mapped_column(String(8), nullable=False)
    amount_paise: Mapped[int] = mapped_column(BigInteger, nullable=False)
    method: Mapped[str] = mapped_column(String(16), nullable=False)
