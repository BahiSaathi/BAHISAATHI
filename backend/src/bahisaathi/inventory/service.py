"""Items and stock (F3). The only code that writes `product` or `stock_movement`.

Stock on hand is always `SUM(stock_movement.qty_base)` -- read, never stored -- so the
DATA_MODEL invariant "stock from movements equals the cached stock" holds trivially:
there is no cache to drift. Every change to stock is a new signed movement inside its
own `STOCK` txn (no money lines; costing is F4's, D-049), so it is attributable, dated,
idempotent and never edited.

Who may do what (owner decision D-049) is enforced in `api/routes_inventory.py`:
both roles create and view items; only the owner edits or archives an item, or records a
DAMAGE / CORRECTION adjustment.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import re
import uuid
from decimal import Decimal
from typing import Any

from sqlalchemy import func, select, text
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from bahisaathi.audit import service as audit
from bahisaathi.audit.models import AuditAction
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.core.money import MoneyError, ensure_paise
from bahisaathi.core.quantity import QuantityError, ensure_quantity
from bahisaathi.db.base import utcnow
from bahisaathi.inventory import costing
from bahisaathi.inventory.models import (
    UNITS,
    Product,
    ProductCostState,
    StockMovement,
    StockReason,
)
from bahisaathi.ledger.models import AccountKind, LedgerLine, Txn, TxnKind, TxnSource

# Shared with the ledger so every write path has one idempotency mechanism.
from bahisaathi.ledger.service import _add_txn, _check_idempotency, _record_envelope

__all__ = [
    "adjust_stock",
    "create_product",
    "get_product",
    "import_products",
    "list_movements",
    "list_products",
    "normalise_name",
    "stock_of",
    "update_product",
]

MAX_NAME = 120
_ADJUST_LOCK_NAMESPACE = 0x5354_4F43  # "STOC"
_UNSET: Any = object()


def normalise_name(name: str) -> str:
    """What makes two item names "the same": case and spacing do not count."""
    return re.sub(r"\s+", " ", name.strip()).casefold()


def _clean_name(name: object) -> str:
    cleaned = re.sub(r"\s+", " ", str(name or "").strip())
    if not cleaned or len(cleaned) > MAX_NAME:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "name"})
    return cleaned


def _paise(value: object, *, field: str, allow_none: bool = False) -> int | None:
    if value is None and allow_none:
        return None
    try:
        amount = ensure_paise(value, field=field)
    except MoneyError as exc:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": field}) from exc
    if amount < 0:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": field})
    return amount


def _qty(value: object, *, field: str, allow_none: bool = False) -> Decimal | None:
    if value is None and allow_none:
        return None
    try:
        qty = ensure_quantity(value, field=field)
    except QuantityError as exc:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": field}) from exc
    if qty < 0:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": field})
    return qty


def _unit(value: object) -> str:
    unit = str(value or "").strip()
    if unit not in UNITS:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "unit"})
    return unit


def stock_of(session: Session, *, tenant_id: uuid.UUID, product_id: uuid.UUID) -> Decimal:
    total = session.execute(
        select(func.coalesce(func.sum(StockMovement.qty_base), 0)).where(
            StockMovement.tenant_id == tenant_id, StockMovement.product_id == product_id
        )
    ).scalar_one()
    return Decimal(total)


def _barcode(value: object) -> str | None:
    """A scanned code: trimmed, 1-64 printable characters; empty means none."""
    if value is None:
        return None
    if not isinstance(value, str):
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "barcode"})
    code = value.strip()
    if not code:
        return None
    if len(code) > 64 or not code.isprintable():
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "barcode"})
    return code


def _duplicate(exc: IntegrityError) -> AppError:
    field = "barcode" if "uq_product_active_barcode" in str(exc.orig) else "name"
    return AppError(
        ErrorCode.VALIDATION_FAILED, details={"field": field, "reason": "duplicate"}
    )


def _product_dict(product: Product, stock: Decimal) -> dict[str, Any]:
    return {
        "id": product.id,
        "name": product.name,
        "unit": product.unit,
        "sale_price_paise": product.sale_price_paise,
        "purchase_price_paise": product.purchase_price_paise,
        "low_stock_qty": product.low_stock_qty,
        "barcode": product.barcode,
        "stock_qty": stock,
        "is_negative": stock < 0,
        "is_low": product.low_stock_qty is not None and stock <= product.low_stock_qty,
        "archived": product.archived_at is not None,
        "created_at": product.created_at,
        "updated_at": product.updated_at,
    }


def _require_product(session: Session, tenant_id: uuid.UUID, product_id: uuid.UUID) -> Product:
    product = session.get(Product, (tenant_id, product_id))
    if product is None:
        # Another shop's item is simply not found (RLS), never "forbidden".
        raise AppError(ErrorCode.NOT_FOUND, details={"field": "product_id"})
    return product


def get_product(
    session: Session, *, tenant_id: uuid.UUID, product_id: uuid.UUID
) -> dict[str, Any]:
    product = _require_product(session, tenant_id, product_id)
    return _product_dict(
        product, stock_of(session, tenant_id=tenant_id, product_id=product_id)
    )


def list_products(
    session: Session, *, tenant_id: uuid.UUID, include_archived: bool = False
) -> list[dict[str, Any]]:
    stock = (
        select(
            StockMovement.product_id.label("product_id"),
            func.sum(StockMovement.qty_base).label("qty"),
        )
        .where(StockMovement.tenant_id == tenant_id)
        .group_by(StockMovement.product_id)
        .subquery()
    )
    query = (
        select(Product, func.coalesce(stock.c.qty, 0))
        .outerjoin(stock, stock.c.product_id == Product.id)
        .where(Product.tenant_id == tenant_id)
    )
    if not include_archived:
        query = query.where(Product.archived_at.is_(None))
    rows = session.execute(query.order_by(Product.name_normalised, Product.id)).all()
    return [_product_dict(product, Decimal(qty)) for product, qty in rows]


def _stock_txn(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    note: str | None,
    occurred_at: dt.datetime,
    business_date: dt.date,
    digest: bytes,
) -> uuid.UUID:
    txn_id = uuid7()
    _add_txn(
        session,
        Txn(
            tenant_id=tenant_id,
            id=txn_id,
            kind=TxnKind.STOCK,
            occurred_at=occurred_at,
            business_date=business_date,
            actor_user_id=actor_user_id,
            actor_device_id=actor_device_id,
            source=TxnSource.MANUAL,
            note=note,
            content_hash=digest,
        ),
    )
    return txn_id


def create_product(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    name: str,
    unit: str,
    sale_price_paise: int,
    purchase_price_paise: int | None,
    low_stock_qty: object,
    opening_stock_qty: object,
    occurred_at: dt.datetime,
    business_date: dt.date,
    idempotency_key: uuid.UUID,
    barcode: object = None,
) -> dict[str, Any]:
    """Add an item, optionally with opening stock (an OPENING movement in a STOCK txn).

    Idempotent like `create_customer`: the envelope carries `product_id`, so a replay of
    an item created with no opening stock -- and so no txn -- still finds it.
    """
    clean = _clean_name(name)
    unit_value = _unit(unit)
    sale_price = _paise(sale_price_paise, field="sale_price_paise")
    if not sale_price:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "sale_price_paise"})
    purchase_price = _paise(
        purchase_price_paise, field="purchase_price_paise", allow_none=True
    )
    low_stock = _qty(low_stock_qty, field="low_stock_qty", allow_none=True)
    opening = _qty(opening_stock_qty, field="opening_stock_qty", allow_none=True) or Decimal(0)
    code = _barcode(barcode)

    hashed: dict[str, Any] = {
        "op": "CREATE_PRODUCT",
        "name": clean,
        "unit": unit_value,
        "sale_price_paise": sale_price,
        "purchase_price_paise": purchase_price,
        "low_stock_qty": str(low_stock) if low_stock is not None else None,
        "opening_stock_qty": str(opening),
        "occurred_at": occurred_at.isoformat(),
        "business_date": business_date.isoformat(),
    }
    if code is not None:
        # Only when present, so items created before barcodes keep their content hash.
        hashed["barcode"] = code
    digest = security.content_hash(hashed)
    existing = _check_idempotency(
        session, tenant_id=tenant_id, idempotency_key=idempotency_key, digest=digest
    )
    if existing is not None:
        return get_product(session, tenant_id=tenant_id, product_id=existing.product_id)

    product_id = uuid7()
    session.add(
        Product(
            tenant_id=tenant_id,
            id=product_id,
            name=clean,
            name_normalised=normalise_name(clean),
            unit=unit_value,
            sale_price_paise=sale_price,
            purchase_price_paise=purchase_price,
            low_stock_qty=low_stock,
            barcode=code,
            created_by=actor_user_id,
        )
    )
    try:
        session.flush()
    except IntegrityError as exc:
        # uq_product_active_name / uq_product_active_barcode: the check-free path, so two
        # concurrent creates of the same name or code cannot both succeed.
        raise _duplicate(exc) from exc
    # Opening stock has no purchase behind it, so no known cost (D-050): it is uncosted.
    session.add(
        ProductCostState(
            tenant_id=tenant_id,
            product_id=product_id,
            costed_qty=Decimal(0),
            costed_total_paise=0,
            uncosted_qty=opening,
        )
    )
    session.flush()

    txn_id = None
    if opening > 0:
        txn_id = _stock_txn(
            session,
            tenant_id=tenant_id,
            actor_user_id=actor_user_id,
            actor_device_id=actor_device_id,
            note="Opening stock",
            occurred_at=occurred_at,
            business_date=business_date,
            digest=digest,
        )
        session.add(
            StockMovement(
                tenant_id=tenant_id,
                id=uuid7(),
                txn_id=txn_id,
                product_id=product_id,
                qty_base=opening,
                reason=StockReason.OPENING,
                # Kept for F4's weighted average; posts nothing now (D-049).
                unit_cost_paise=purchase_price,
            )
        )
        session.flush()

    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.PRODUCT_CREATED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="product",
        target_id=str(product_id),
        detail={
            "name": clean,
            "unit": unit_value,
            "sale_price_paise": sale_price,
            "opening_stock_qty": str(opening),
        },
    )
    if actor_device_id is not None:
        _record_envelope(
            session,
            tenant_id=tenant_id,
            idempotency_key=idempotency_key,
            device_id=actor_device_id,
            envelope_type="CREATE_PRODUCT",
            digest=digest,
            txn_id=txn_id,
            product_id=product_id,
        )
    return get_product(session, tenant_id=tenant_id, product_id=product_id)


def import_products(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    items: list[dict[str, Any]],
    occurred_at: dt.datetime,
    business_date: dt.date,
    idempotency_key: uuid.UUID,
) -> list[uuid.UUID]:
    """Add the items the owner checked on the import screen (D-075): all of them or none.

    Each one goes through `create_product` under its own key, derived from the request's
    key and its position, so a resend after a lost answer adds nothing twice. A refused
    row is named by its position.
    """
    ids: list[uuid.UUID] = []
    for index, item in enumerate(items):
        try:
            product = create_product(
                session,
                tenant_id=tenant_id,
                actor_user_id=actor_user_id,
                actor_device_id=actor_device_id,
                name=item["name"],
                unit=item["unit"],
                sale_price_paise=item["sale_price_paise"],
                purchase_price_paise=item["purchase_price_paise"],
                low_stock_qty=None,
                opening_stock_qty=item["opening_stock_qty"],
                occurred_at=occurred_at,
                business_date=business_date,
                idempotency_key=uuid.uuid5(idempotency_key, str(index)),
            )
        except AppError as exc:
            raise AppError(exc.code, details={**exc.details, "row": index}) from exc
        ids.append(product["id"])
    return ids


def update_product(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    product_id: uuid.UUID,
    name: Any = _UNSET,
    unit: Any = _UNSET,
    sale_price_paise: Any = _UNSET,
    purchase_price_paise: Any = _UNSET,
    low_stock_qty: Any = _UNSET,
    archived: Any = _UNSET,
    barcode: Any = _UNSET,
) -> dict[str, Any]:
    """Change an item's details. Owner only (checked by the route). Audited field by field.

    Stock is not a field here: it changes only through movements (`adjust_stock`). The unit
    cannot change once any movement exists, because it would silently re-mean every
    quantity already recorded ("10" kg becoming "10" g).
    """
    product = session.get(Product, (tenant_id, product_id), with_for_update=True)
    if product is None:
        raise AppError(ErrorCode.NOT_FOUND, details={"field": "product_id"})

    changes: dict[str, tuple[Any, Any]] = {}

    def change(field: str, old: Any, new: Any) -> None:
        if old != new:
            changes[field] = (old, new)

    if name is not _UNSET:
        clean = _clean_name(name)
        change("name", product.name, clean)
        product.name = clean
        product.name_normalised = normalise_name(clean)
    if unit is not _UNSET:
        unit_value = _unit(unit)
        if unit_value != product.unit:
            has_movements = session.execute(
                select(func.count())
                .select_from(StockMovement)
                .where(
                    StockMovement.tenant_id == tenant_id,
                    StockMovement.product_id == product_id,
                )
            ).scalar_one()
            if has_movements:
                raise AppError(
                    ErrorCode.VALIDATION_FAILED,
                    details={"field": "unit", "reason": "has_stock"},
                )
            change("unit", product.unit, unit_value)
            product.unit = unit_value
    if sale_price_paise is not _UNSET:
        price = _paise(sale_price_paise, field="sale_price_paise")
        if not price:
            raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "sale_price_paise"})
        change("sale_price_paise", product.sale_price_paise, price)
        product.sale_price_paise = price
    if purchase_price_paise is not _UNSET:
        cost = _paise(purchase_price_paise, field="purchase_price_paise", allow_none=True)
        change("purchase_price_paise", product.purchase_price_paise, cost)
        product.purchase_price_paise = cost
    if low_stock_qty is not _UNSET:
        low = _qty(low_stock_qty, field="low_stock_qty", allow_none=True)
        old_low = product.low_stock_qty
        change(
            "low_stock_qty",
            str(old_low) if old_low is not None else None,
            str(low) if low is not None else None,
        )
        product.low_stock_qty = low
    if barcode is not _UNSET:
        code = _barcode(barcode)
        change("barcode", product.barcode, code)
        product.barcode = code
    if archived is not _UNSET:
        if not isinstance(archived, bool):
            raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "archived"})
        was = product.archived_at is not None
        if archived != was:
            changes["archived"] = (was, archived)
            product.archived_at = utcnow() if archived else None

    if not changes:
        return get_product(session, tenant_id=tenant_id, product_id=product_id)

    product.updated_at = utcnow()
    try:
        session.flush()
    except IntegrityError as exc:
        # Renaming (or un-archiving) onto another active item's name or barcode.
        raise _duplicate(exc) from exc

    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.PRODUCT_UPDATED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="product",
        target_id=str(product_id),
        detail={field: {"from": old, "to": new} for field, (old, new) in changes.items()},
    )
    return get_product(session, tenant_id=tenant_id, product_id=product_id)


def _lock_product_stock(session: Session, tenant_id: uuid.UUID, product_id: uuid.UUID) -> None:
    """Serialise stock corrections per item, so two counts never share a stale base."""
    folded = hashlib.sha256(tenant_id.bytes + product_id.bytes).digest()
    key = int.from_bytes(folded[:4], "big") & 0x7FFF_FFFF
    session.execute(
        text("SELECT pg_advisory_xact_lock(:ns, :key)"),
        {"ns": _ADJUST_LOCK_NAMESPACE, "key": key},
    )


def _movement_dict(movement: StockMovement, txn: Txn) -> dict[str, Any]:
    return {
        "id": movement.id,
        "txn_id": movement.txn_id,
        "reason": movement.reason,
        "qty_base": movement.qty_base,
        "unit_cost_paise": movement.unit_cost_paise,
        "note": txn.note,
        "business_date": txn.business_date,
        "occurred_at": txn.occurred_at,
        "recorded_at": txn.recorded_at,
        "actor_user_id": txn.actor_user_id,
    }


def adjust_stock(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    product_id: uuid.UUID,
    reason: str,
    qty: object = None,
    counted_qty: object = None,
    note: str | None,
    occurred_at: dt.datetime,
    business_date: dt.date,
    idempotency_key: uuid.UUID,
) -> dict[str, Any]:
    """Record a DAMAGE (qty lost) or a CORRECTION (a physical count). Owner only (route).

    A CORRECTION takes what was counted, not a difference: the server computes
    `counted - on_hand` under a per-item lock, so two people counting at once cannot both
    apply a difference worked out from the same old number. The idempotency hash covers
    the count, not the computed difference, so a replay returns the stored movement
    rather than recomputing against stock that has since moved.
    """
    if reason not in (StockReason.DAMAGE, StockReason.CORRECTION):
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "reason"})
    if reason == StockReason.DAMAGE:
        if counted_qty is not None:
            raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "counted_qty"})
        amount = _qty(qty, field="qty")
        if not amount:
            raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "qty"})
        hashed_qty = str(amount)
    else:
        if qty is not None:
            raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "qty"})
        amount = _qty(counted_qty, field="counted_qty")
        hashed_qty = str(amount)
    if note is not None:
        note = note.strip() or None

    digest = security.content_hash(
        {
            "op": "ADJUST_STOCK",
            "product_id": str(product_id),
            "reason": reason,
            "qty": hashed_qty,
            "note": note,
            "occurred_at": occurred_at.isoformat(),
            "business_date": business_date.isoformat(),
        }
    )
    existing = _check_idempotency(
        session, tenant_id=tenant_id, idempotency_key=idempotency_key, digest=digest
    )
    if existing is not None:
        movement, txn = session.execute(
            select(StockMovement, Txn)
            .join(
                Txn,
                (Txn.tenant_id == StockMovement.tenant_id) & (Txn.id == StockMovement.txn_id),
            )
            .where(
                StockMovement.tenant_id == tenant_id, StockMovement.txn_id == existing.txn_id
            )
        ).one()
        return {
            "movement": _movement_dict(movement, txn),
            "product": get_product(session, tenant_id=tenant_id, product_id=product_id),
        }

    product = _require_product(session, tenant_id, product_id)
    if product.archived_at is not None:
        raise AppError(
            ErrorCode.VALIDATION_FAILED, details={"field": "product_id", "reason": "archived"}
        )

    _lock_product_stock(session, tenant_id, product_id)
    # Also the row every sale of this item locks, so a count cannot interleave with one.
    state = costing.lock_states(session, tenant_id=tenant_id, product_ids=[product_id])[
        product_id
    ]
    if reason == StockReason.DAMAGE:
        delta = -amount
    else:
        delta = amount - stock_of(session, tenant_id=tenant_id, product_id=product_id)
        if delta == 0:
            raise AppError(
                ErrorCode.VALIDATION_FAILED,
                details={"field": "counted_qty", "reason": "matches_stock"},
            )

    txn_id = _stock_txn(
        session,
        tenant_id=tenant_id,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        note=note,
        occurred_at=occurred_at,
        business_date=business_date,
        digest=digest,
    )
    movement = StockMovement(
        tenant_id=tenant_id,
        id=uuid7(),
        txn_id=txn_id,
        product_id=product_id,
        qty_base=delta,
        reason=reason,
    )
    session.add(movement)
    # Value it (F4, D-050): units lost leave the weighted-average pool at its cost --
    # uncosted units first, so a loss of pre-F4 stock posts nothing; units found have no
    # known cost and join the uncosted stock.
    value = 0
    if delta < 0:
        value = costing.issue(state, -delta).cogs_paise
        if value:
            for seq, (account, amount) in enumerate(
                ((AccountKind.STOCK_ADJUSTMENT, value), (AccountKind.INVENTORY, -value)),
                start=1,
            ):
                session.add(
                    LedgerLine(
                        tenant_id=tenant_id,
                        txn_id=txn_id,
                        seq=seq,
                        account_kind=account,
                        amount_paise=amount,
                    )
                )
    else:
        costing.receive_uncosted(state, delta)
    session.flush()

    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.STOCK_ADJUSTED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="product",
        target_id=str(product_id),
        detail={
            "reason": reason,
            "qty_change": str(delta),
            "value_paise": value,
            "counted_qty": (hashed_qty if reason == StockReason.CORRECTION else None),
        },
    )
    if actor_device_id is not None:
        _record_envelope(
            session,
            tenant_id=tenant_id,
            idempotency_key=idempotency_key,
            device_id=actor_device_id,
            envelope_type="ADJUST_STOCK",
            digest=digest,
            txn_id=txn_id,
            product_id=product_id,
        )
    txn = session.get(Txn, (tenant_id, txn_id))
    return {
        "movement": _movement_dict(movement, txn),
        "product": get_product(session, tenant_id=tenant_id, product_id=product_id),
    }


def list_movements(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    product_id: uuid.UUID,
    limit: int = 100,
    actor_user_id: uuid.UUID | None = None,
    business_date: dt.date | None = None,
) -> list[dict[str, Any]]:
    """An item's stock history, newest first: every receipt, sale, damage and count.

    `actor_user_id` / `business_date` narrow it to one person's entries of one day -- a
    helper's counter view (F7.4).
    """
    _require_product(session, tenant_id, product_id)
    query = (
        select(StockMovement, Txn)
        .join(
            Txn, (Txn.tenant_id == StockMovement.tenant_id) & (Txn.id == StockMovement.txn_id)
        )
        .where(StockMovement.tenant_id == tenant_id, StockMovement.product_id == product_id)
    )
    if actor_user_id is not None:
        query = query.where(Txn.actor_user_id == actor_user_id)
    if business_date is not None:
        query = query.where(Txn.business_date == business_date)
    rows = session.execute(
        query.order_by(Txn.recorded_at.desc(), StockMovement.id.desc()).limit(
            max(1, min(limit, 500))
        )
    ).all()
    return [_movement_dict(movement, txn) for movement, txn in rows]
