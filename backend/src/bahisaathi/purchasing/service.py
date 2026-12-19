"""Suppliers, purchases and Payment Out (F4, decision D-050).

The only code that writes `supplier`, `purchase`, `purchase_line` or `supplier_payment`.
Every amount is computed and checked here; the client proposes quantities and unit costs,
never a total. Postings (debits positive, credits negative, summing to zero):

* purchase: `+INVENTORY` (cost joining the weighted-average pool), `+COGS` (cost of units
  already sold before they were recorded), `-CASH`, `-DIGITAL`, `-AP(supplier)` credit;
* Payment Out: `+AP(supplier)`, `-CASH` or `-DIGITAL`;
* supplier opening dues: `-AP(supplier)`, `+OWNER_EQUITY` (mirrors customer openings).

Who may do what is enforced in `api/routes_purchasing.py`: both roles add suppliers and
record purchases; only the owner records a Payment Out (D-050).
"""

from __future__ import annotations

import datetime as dt
import uuid
from typing import Any

from sqlalchemy import func, select, true
from sqlalchemy.orm import Session

from bahisaathi.audit import service as audit
from bahisaathi.audit.models import AuditAction
from bahisaathi.config import Settings
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.core.money import MAX_PAISE, MoneyError, ensure_paise
from bahisaathi.core.quantity import QuantityError, ensure_quantity
from bahisaathi.db.base import utcnow
from bahisaathi.inventory import costing
from bahisaathi.inventory.models import Product, StockMovement, StockReason
from bahisaathi.ledger.models import AccountKind, LedgerLine, Txn, TxnKind, TxnSource
from bahisaathi.ledger.service import (
    _add_txn,
    _check_idempotency,
    _record_envelope,
    line_total_paise,
    set_archived,
    shop_date,
)
from bahisaathi.purchasing.models import Purchase, PurchaseLine, Supplier, SupplierPayment

__all__ = [
    "archive_suppliers",
    "create_purchase",
    "create_supplier",
    "get_purchase",
    "get_supplier",
    "list_purchases",
    "list_suppliers",
    "record_payment_out",
    "supplier_balance",
]

MAX_LINES = 100


def _bad(field: str, reason: str | None = None) -> AppError:
    details = {"field": field}
    if reason:
        details["reason"] = reason
    return AppError(ErrorCode.VALIDATION_FAILED, details=details)


def _paise(value: object, *, field: str, positive: bool = False) -> int:
    try:
        amount = ensure_paise(value, field=field)
    except MoneyError as exc:
        raise _bad(field) from exc
    if amount < 0 or (positive and amount == 0):
        raise _bad(field)
    return amount


def _clean_note(note: str | None) -> str | None:
    return (note.strip() or None) if note is not None else None


def _post(session: Session, tenant_id: uuid.UUID, txn_id: uuid.UUID, postings) -> None:
    """`postings`: (account, supplier_id, amount) -- zero amounts are skipped."""
    seq = 0
    for account, supplier_id, amount in postings:
        if not amount:
            continue
        seq += 1
        session.add(
            LedgerLine(
                tenant_id=tenant_id,
                txn_id=txn_id,
                seq=seq,
                account_kind=account,
                supplier_id=supplier_id,
                amount_paise=amount,
            )
        )
    session.flush()


# ------------------------------------------------------------------------- suppliers


def supplier_balance(session: Session, *, tenant_id: uuid.UUID, supplier_id: uuid.UUID) -> int:
    """What the shop owes this supplier (positive) -- AP is a credit, so it is -SUM(AP)."""
    total = session.execute(
        select(func.coalesce(func.sum(LedgerLine.amount_paise), 0)).where(
            LedgerLine.tenant_id == tenant_id,
            LedgerLine.account_kind == AccountKind.AP,
            LedgerLine.supplier_id == supplier_id,
        )
    ).scalar_one()
    return -int(total)


def _require_supplier(
    session: Session, tenant_id: uuid.UUID, supplier_id: uuid.UUID
) -> Supplier:
    supplier = session.get(Supplier, (tenant_id, supplier_id))
    if supplier is None:
        # Another shop's supplier is simply not found (RLS).
        raise AppError(ErrorCode.NOT_FOUND, details={"field": "supplier_id"})
    return supplier


def _supplier_dict(session: Session, supplier: Supplier) -> dict[str, Any]:
    return {
        "id": supplier.id,
        "name": supplier.name,
        "balance_paise": supplier_balance(
            session, tenant_id=supplier.tenant_id, supplier_id=supplier.id
        ),
        "created_at": supplier.created_at,
        "archived": supplier.archived_at is not None,
    }


def get_supplier(
    session: Session, *, tenant_id: uuid.UUID, supplier_id: uuid.UUID
) -> dict[str, Any]:
    return _supplier_dict(session, _require_supplier(session, tenant_id, supplier_id))


def list_suppliers(
    session: Session, *, tenant_id: uuid.UUID, include_archived: bool = False
) -> list[dict[str, Any]]:
    """Suppliers with their dues. One taken off the list (D-072) is left out only while
    nothing is owed either way, like `ledger.list_customers`."""
    suppliers = session.execute(
        select(Supplier)
        .where(Supplier.tenant_id == tenant_id)
        .order_by(Supplier.name_normalised)
    ).scalars()
    rows = [_supplier_dict(session, s) for s in suppliers]
    if include_archived:
        return rows
    return [r for r in rows if not r["archived"] or r["balance_paise"] != 0]


def archive_suppliers(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    supplier_ids: list[uuid.UUID],
    archived: bool,
) -> None:
    suppliers = [
        _require_supplier(session, tenant_id, sid) for sid in dict.fromkeys(supplier_ids)
    ]
    set_archived(
        session,
        parties=suppliers,
        balances={
            s.id: supplier_balance(session, tenant_id=tenant_id, supplier_id=s.id)
            for s in suppliers
        },
        archived=archived,
        action=AuditAction.SUPPLIER_ARCHIVED,
        target_type="supplier",
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
    )


def create_supplier(
    session: Session,
    settings: Settings,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    name: str,
    phone: str | None,
    opening_balance_paise: int,
    idempotency_key: uuid.UUID,
) -> dict[str, Any]:
    """Add a supplier, optionally with dues from before (positive = the shop owes them).

    Idempotent like `create_customer`: the envelope carries `supplier_id`, so a supplier
    created with no opening dues -- and so no txn -- still replays.
    """
    name = " ".join(str(name or "").split())
    if not name or len(name) > 120:
        raise _bad("name")
    try:
        opening = ensure_paise(opening_balance_paise, field="opening_balance_paise")
    except MoneyError as exc:
        raise _bad("opening_balance_paise") from exc
    phone_bidx = None
    if phone:
        try:
            phone_bidx = security.blind_index(
                security.normalise_phone(phone), settings.blind_index_key
            )
        except ValueError as exc:
            raise _bad("phone") from exc

    digest = security.content_hash(
        {
            "op": "CREATE_SUPPLIER",
            "name": name,
            "phone_bidx": phone_bidx.hex() if phone_bidx else None,
            "opening_balance_paise": opening,
        }
    )
    existing = _check_idempotency(
        session, tenant_id=tenant_id, idempotency_key=idempotency_key, digest=digest
    )
    if existing is not None:
        return get_supplier(session, tenant_id=tenant_id, supplier_id=existing.supplier_id)

    supplier_id = uuid7()
    session.add(
        Supplier(
            tenant_id=tenant_id,
            id=supplier_id,
            name=name,
            name_normalised=name.casefold(),
            phone_bidx=phone_bidx,
        )
    )
    session.flush()

    txn_id = None
    if opening:
        txn_id = uuid7()
        when = utcnow()
        _add_txn(
            session,
            Txn(
                tenant_id=tenant_id,
                id=txn_id,
                kind=TxnKind.OPENING,
                occurred_at=when,
                business_date=shop_date(when),
                actor_user_id=actor_user_id,
                actor_device_id=actor_device_id,
                source=TxnSource.MANUAL,
                note="Opening balance",
                content_hash=digest,
            ),
        )
        # Owed to the supplier is a credit on AP; the balancing leg is owner's equity,
        # so dues from before the app are neither a purchase nor money paid (D-043).
        _post(
            session,
            tenant_id,
            txn_id,
            [
                (AccountKind.AP, supplier_id, -opening),
                (AccountKind.OWNER_EQUITY, None, opening),
            ],
        )

    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.SUPPLIER_CREATED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="supplier",
        target_id=str(supplier_id),
        detail={"name": name, "opening_balance_paise": opening},
    )
    if actor_device_id is not None:
        _record_envelope(
            session,
            tenant_id=tenant_id,
            idempotency_key=idempotency_key,
            device_id=actor_device_id,
            envelope_type="CREATE_SUPPLIER",
            digest=digest,
            txn_id=txn_id,
            supplier_id=supplier_id,
        )
    return get_supplier(session, tenant_id=tenant_id, supplier_id=supplier_id)


# ------------------------------------------------------------------------- purchases


def _normalise_purchase_lines(lines: list[dict[str, Any]]) -> list[dict[str, Any]]:
    if not lines:
        raise _bad("lines", "empty")
    if len(lines) > MAX_LINES:
        raise _bad("lines", "too_many")
    out = []
    for index, line in enumerate(lines):
        raw_id = line.get("product_id")
        if raw_id is None:
            # Purchase lines are items only (D-050): non-stock spending is an Expense.
            raise _bad(f"lines[{index}].product_id", "required")
        try:
            product_id = raw_id if isinstance(raw_id, uuid.UUID) else uuid.UUID(str(raw_id))
        except ValueError as exc:
            raise _bad(f"lines[{index}].product_id") from exc
        try:
            qty = ensure_quantity(line.get("qty_base"), field=f"lines[{index}].qty_base")
        except QuantityError as exc:
            raise _bad(f"lines[{index}].qty_base") from exc
        if qty <= 0:
            raise _bad(f"lines[{index}].qty_base")
        cost = _paise(line.get("unit_cost_paise"), field=f"lines[{index}].unit_cost_paise")
        total = line_total_paise(qty, cost)
        if total > MAX_PAISE:
            raise _bad(f"lines[{index}]", "line_total_out_of_range")
        out.append(
            {
                "product_id": product_id,
                "qty_base": qty,
                "unit_cost_paise": cost,
                "line_total_paise": total,
            }
        )
    return out


def _purchase_dict(session: Session, purchase: Purchase, txn: Txn) -> dict[str, Any]:
    supplier = (
        session.get(Supplier, (purchase.tenant_id, purchase.supplier_id))
        if purchase.supplier_id
        else None
    )
    return {
        "txn_id": purchase.txn_id,
        "supplier_id": purchase.supplier_id,
        "supplier_name": supplier.name if supplier else None,
        "supplier_bill_no": purchase.supplier_bill_no,
        "total_paise": purchase.total_paise,
        "cash_paise": purchase.cash_paise,
        "digital_paise": purchase.digital_paise,
        "credit_paise": purchase.credit_paise,
        "note": txn.note,
        "occurred_at": txn.occurred_at,
        "business_date": txn.business_date,
        "recorded_at": txn.recorded_at,
    }


def get_purchase(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    txn_id: uuid.UUID,
    actor_user_id: uuid.UUID | None = None,
) -> dict[str, Any]:
    row = session.execute(
        select(Purchase, Txn)
        .join(Txn, (Txn.tenant_id == Purchase.tenant_id) & (Txn.id == Purchase.txn_id))
        .where(Purchase.tenant_id == tenant_id, Purchase.txn_id == txn_id)
        # A helper sees only their own purchases (counter view, F7.4).
        .where(true() if actor_user_id is None else Txn.actor_user_id == actor_user_id)
    ).one_or_none()
    if row is None:
        raise AppError(ErrorCode.NOT_FOUND, details={"field": "txn_id"})
    purchase, txn = row
    result = _purchase_dict(session, purchase, txn)
    rows = session.execute(
        select(PurchaseLine, Product)
        .join(
            Product,
            (Product.tenant_id == PurchaseLine.tenant_id)
            & (Product.id == PurchaseLine.product_id),
        )
        .where(PurchaseLine.tenant_id == tenant_id, PurchaseLine.txn_id == txn_id)
        .order_by(PurchaseLine.seq)
    ).all()
    result["lines"] = [
        {
            "seq": line.seq,
            "product_id": line.product_id,
            "product_name": product.name,
            "unit": product.unit,
            "qty_base": line.qty_base,
            "unit_cost_paise": line.unit_cost_paise,
            "line_total_paise": line.line_total_paise,
        }
        for line, product in rows
    ]
    result["supplier_balance_paise"] = (
        supplier_balance(session, tenant_id=tenant_id, supplier_id=purchase.supplier_id)
        if purchase.supplier_id
        else None
    )
    return result


def list_purchases(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    date_from: dt.date | None = None,
    date_to: dt.date | None = None,
    supplier_id: uuid.UUID | None = None,
    limit: int = 200,
    actor_user_id: uuid.UUID | None = None,
) -> list[dict[str, Any]]:
    query = (
        select(Purchase, Txn)
        .join(Txn, (Txn.tenant_id == Purchase.tenant_id) & (Txn.id == Purchase.txn_id))
        .where(Purchase.tenant_id == tenant_id)
    )
    if date_from is not None:
        query = query.where(Txn.business_date >= date_from)
    if date_to is not None:
        query = query.where(Txn.business_date <= date_to)
    if supplier_id is not None:
        query = query.where(Purchase.supplier_id == supplier_id)
    if actor_user_id is not None:  # counter view: one person's own entries (F7.4)
        query = query.where(Txn.actor_user_id == actor_user_id)
    rows = session.execute(
        query.order_by(Txn.recorded_at.desc(), Txn.id.desc()).limit(max(1, min(limit, 500)))
    ).all()
    return [_purchase_dict(session, p, t) for p, t in rows]


def create_purchase(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    supplier_id: uuid.UUID | None,
    supplier_bill_no: str | None,
    lines: list[dict[str, Any]],
    cash_paise: int,
    digital_paise: int,
    note: str | None,
    occurred_at: dt.datetime,
    business_date: dt.date,
    idempotency_key: uuid.UUID,
) -> dict[str, Any]:
    """Record a purchase bill: ONE PURCHASE txn, all or nothing.

    Each line is a stock receipt (a PURCHASE movement with its real unit cost) that joins
    the item's weighted-average pool -- except units that fill negative stock (sold before
    they were recorded), whose cost is recognised as COGS now since those goods are gone.
    """
    cash = _paise(cash_paise, field="cash_paise")
    digital = _paise(digital_paise, field="digital_paise")
    note = _clean_note(note)
    bill_no = (supplier_bill_no or "").strip() or None
    if bill_no and len(bill_no) > 40:
        raise _bad("supplier_bill_no")
    normalised = _normalise_purchase_lines(lines)
    total = sum(line["line_total_paise"] for line in normalised)
    if total > MAX_PAISE:
        raise _bad("lines", "total_out_of_range")
    if total <= 0:
        raise _bad("lines", "zero_total")
    if cash + digital > total:
        raise _bad("cash_paise", "paid_exceeds_total")
    credit = total - cash - digital
    if supplier_id is None and credit > 0:
        # Owing money to nobody is not something the ledger can represent.
        raise _bad("supplier_id", "credit_requires_supplier")
    if actor_device_id is None:
        raise _bad("device")

    digest = security.content_hash(
        {
            "op": "CREATE_PURCHASE",
            "supplier_id": str(supplier_id) if supplier_id else None,
            "supplier_bill_no": bill_no,
            "lines": [
                {
                    "product_id": str(line["product_id"]),
                    "qty_base": str(line["qty_base"]),
                    "unit_cost_paise": line["unit_cost_paise"],
                }
                for line in normalised
            ],
            "cash_paise": cash,
            "digital_paise": digital,
            "note": note,
            "occurred_at": occurred_at.isoformat(),
            "business_date": business_date.isoformat(),
        }
    )
    existing = _check_idempotency(
        session, tenant_id=tenant_id, idempotency_key=idempotency_key, digest=digest
    )
    if existing is not None:
        return get_purchase(session, tenant_id=tenant_id, txn_id=existing.txn_id)

    if supplier_id is not None:
        _require_supplier(session, tenant_id, supplier_id)
    for index, line in enumerate(normalised):
        product = session.get(Product, (tenant_id, line["product_id"]))
        if product is None:
            raise AppError(
                ErrorCode.NOT_FOUND, details={"field": f"lines[{index}].product_id"}
            )
        if product.archived_at is not None:
            raise _bad(f"lines[{index}].product_id", "archived")

    txn_id = uuid7()
    _add_txn(
        session,
        Txn(
            tenant_id=tenant_id,
            id=txn_id,
            kind=TxnKind.PURCHASE,
            occurred_at=occurred_at,
            business_date=business_date,
            actor_user_id=actor_user_id,
            actor_device_id=actor_device_id,
            source=TxnSource.MANUAL,
            note=note,
            content_hash=digest,
        ),
    )
    session.add(
        Purchase(
            tenant_id=tenant_id,
            txn_id=txn_id,
            supplier_id=supplier_id,
            supplier_bill_no=bill_no,
            total_paise=total,
            cash_paise=cash,
            digital_paise=digital,
            credit_paise=credit,
        )
    )
    session.flush()  # purchase before its lines: non-deferrable FK

    states = costing.lock_states(
        session, tenant_id=tenant_id, product_ids=[ln["product_id"] for ln in normalised]
    )
    inventory = catch_up = 0
    for seq, line in enumerate(normalised, start=1):
        session.add(
            PurchaseLine(
                tenant_id=tenant_id,
                txn_id=txn_id,
                seq=seq,
                product_id=line["product_id"],
                qty_base=line["qty_base"],
                unit_cost_paise=line["unit_cost_paise"],
                line_total_paise=line["line_total_paise"],
            )
        )
        session.add(
            StockMovement(
                tenant_id=tenant_id,
                id=uuid7(),
                txn_id=txn_id,
                product_id=line["product_id"],
                qty_base=line["qty_base"],
                reason=StockReason.PURCHASE,
                unit_cost_paise=line["unit_cost_paise"],
            )
        )
        receipt = costing.receive(
            states[line["product_id"]], line["qty_base"], line["line_total_paise"]
        )
        inventory += receipt.inventory_paise
        catch_up += receipt.catch_up_cogs_paise

    _post(
        session,
        tenant_id,
        txn_id,
        [
            (AccountKind.INVENTORY, None, inventory),
            (AccountKind.COGS, None, catch_up),
            (AccountKind.CASH, None, -cash),
            (AccountKind.DIGITAL, None, -digital),
            (AccountKind.AP, supplier_id, -credit),
        ],
    )

    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.PURCHASE_RECORDED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="txn",
        target_id=str(txn_id),
        detail={
            "supplier_id": str(supplier_id) if supplier_id else None,
            "total_paise": total,
            "credit_paise": credit,
            "catch_up_cogs_paise": catch_up,
        },
    )
    _record_envelope(
        session,
        tenant_id=tenant_id,
        idempotency_key=idempotency_key,
        device_id=actor_device_id,
        envelope_type="CREATE_PURCHASE",
        digest=digest,
        txn_id=txn_id,
    )
    return get_purchase(session, tenant_id=tenant_id, txn_id=txn_id)


# ----------------------------------------------------------------------- Payment Out


def record_payment_out(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    supplier_id: uuid.UUID,
    amount_paise: int,
    method: str,
    note: str | None,
    occurred_at: dt.datetime,
    business_date: dt.date,
    idempotency_key: uuid.UUID,
) -> dict[str, Any]:
    """Pay a supplier's dues from the till. Owner only (route). Paying more than is owed is
    allowed and recorded as an advance (the balance goes below zero), never refused."""
    amount = _paise(amount_paise, field="amount_paise", positive=True)
    if method not in ("CASH", "DIGITAL"):
        raise _bad("method")
    note = _clean_note(note)

    digest = security.content_hash(
        {
            "op": "PAYMENT_OUT",
            "supplier_id": str(supplier_id),
            "amount_paise": amount,
            "method": method,
            "note": note,
            "occurred_at": occurred_at.isoformat(),
            "business_date": business_date.isoformat(),
        }
    )
    existing = _check_idempotency(
        session, tenant_id=tenant_id, idempotency_key=idempotency_key, digest=digest
    )
    if existing is not None:
        return {
            "txn_id": existing.txn_id,
            "new_balance_paise": supplier_balance(
                session, tenant_id=tenant_id, supplier_id=supplier_id
            ),
        }

    _require_supplier(session, tenant_id, supplier_id)
    txn_id = uuid7()
    _add_txn(
        session,
        Txn(
            tenant_id=tenant_id,
            id=txn_id,
            kind=TxnKind.PAYMENT_OUT,
            occurred_at=occurred_at,
            business_date=business_date,
            actor_user_id=actor_user_id,
            actor_device_id=actor_device_id,
            source=TxnSource.MANUAL,
            note=note,
            content_hash=digest,
        ),
    )
    session.add(
        SupplierPayment(
            tenant_id=tenant_id,
            txn_id=txn_id,
            supplier_id=supplier_id,
            amount_paise=amount,
            method=method,
        )
    )
    session.flush()
    money = AccountKind.CASH if method == "CASH" else AccountKind.DIGITAL
    _post(
        session,
        tenant_id,
        txn_id,
        [(AccountKind.AP, supplier_id, amount), (money, None, -amount)],
    )
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.PAYMENT_OUT_RECORDED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="supplier",
        target_id=str(supplier_id),
        detail={"txn_id": str(txn_id), "amount_paise": amount, "method": method},
    )
    if actor_device_id is not None:
        _record_envelope(
            session,
            tenant_id=tenant_id,
            idempotency_key=idempotency_key,
            device_id=actor_device_id,
            envelope_type="PAYMENT_OUT",
            digest=digest,
            txn_id=txn_id,
            supplier_id=supplier_id,
        )
    return {
        "txn_id": txn_id,
        "new_balance_paise": supplier_balance(
            session, tenant_id=tenant_id, supplier_id=supplier_id
        ),
    }
