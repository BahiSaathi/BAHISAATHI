"""Items and stock (F3).

Who may do what is the owner's decision D-049 and is enforced here, on the server -- not
only by hiding buttons in the app:

* both roles: list and view items and their stock, create a new item (needed at the
  counter), and sell items (through `POST /v1/sales`);
* owner only: change an item's details or price, archive it, and record a DAMAGE or
  CORRECTION adjustment -- price changes and shrinkage are where money quietly leaks.

Every write is device-signed (`verify_request_assertion`), like the money routes.
"""

from __future__ import annotations

import uuid
from typing import Any

from fastapi import APIRouter, Depends, Query

from bahisaathi.api import schemas as s
from bahisaathi.api.deps import (
    Caller,
    counter_scope,
    current_caller,
    get_settings_dep,
    require_owner,
    verify_request_assertion,
)
from bahisaathi.config import Settings
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.inventory import service as inventory
from bahisaathi.tenancy.models import Role

router = APIRouter(prefix="/v1", tags=["inventory"])


def _owner_only(caller: Caller) -> None:
    if not caller.is_owner:
        raise AppError(ErrorCode.FORBIDDEN, details={"required_role": Role.OWNER})


def _qty_str(value: Any) -> str | None:
    # Decimal -> string, never float (docs/API.md quantity convention).
    return None if value is None else str(value)


def _product_out(p: dict[str, Any], caller: Caller) -> s.ProductOut:
    return s.ProductOut(
        id=p["id"],
        name=p["name"],
        unit=p["unit"],
        sale_price_paise=p["sale_price_paise"],
        # Cost, and so the margin, is the owner's (F7.4 review LOW-3, owner decision).
        purchase_price_paise=p["purchase_price_paise"] if caller.is_owner else None,
        low_stock_qty=_qty_str(p["low_stock_qty"]),
        barcode=p.get("barcode"),
        stock_qty=str(p["stock_qty"]),
        is_negative=p["is_negative"],
        is_low=p["is_low"],
        archived=p["archived"],
        created_at=p["created_at"].isoformat(),
        updated_at=p["updated_at"].isoformat(),
    )


def _movement_out(m: dict[str, Any], caller: Caller) -> s.StockMovementOut:
    return s.StockMovementOut(
        id=m["id"],
        txn_id=m["txn_id"],
        reason=m["reason"],
        qty_base=str(m["qty_base"]),
        unit_cost_paise=m["unit_cost_paise"] if caller.is_owner else None,  # cost: owner
        note=m["note"],
        business_date=m["business_date"],
        occurred_at=m["occurred_at"].isoformat(),
        recorded_at=m["recorded_at"].isoformat(),
    )


@router.post("/products", response_model=s.ProductOut, status_code=201)
def create_product(
    payload: s.CreateProductIn, caller: Caller = Depends(verify_request_assertion)
) -> s.ProductOut:
    product = inventory.create_product(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        name=payload.name,
        unit=payload.unit,
        sale_price_paise=payload.sale_price_paise,
        purchase_price_paise=payload.purchase_price_paise,
        low_stock_qty=payload.low_stock_qty,
        opening_stock_qty=payload.opening_stock_qty,
        occurred_at=payload.occurred_at,
        business_date=payload.business_date,
        idempotency_key=payload.idempotency_key,
        barcode=payload.barcode,
    )
    return _product_out(product, caller)


@router.post("/products/import/read")
def read_items_pdf(
    payload: s.ReadItemsPdfIn,
    caller: Caller = Depends(require_owner),
    settings: Settings = Depends(get_settings_dep),
) -> dict[str, Any]:
    """D-075: a PDF item list -> rows for the owner to check. Read-only: nothing is saved
    and the PDF is not kept."""
    from bahisaathi.voice.interpret import read_items_pdf as read

    return read(
        caller.session, settings, tenant_id=caller.tenant_id, pdf_b64=payload.pdf_b64
    )


@router.post("/products/import", response_model=s.ImportItemsOut, status_code=201)
def import_products(
    payload: s.ImportItemsIn, caller: Caller = Depends(verify_request_assertion)
) -> s.ImportItemsOut:
    """D-075: the rows the owner checked and confirmed, all or none. Owner only: it sets
    many prices at once (D-049)."""
    _owner_only(caller)
    ids = inventory.import_products(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        items=[item.model_dump() for item in payload.items],
        occurred_at=payload.occurred_at,
        business_date=payload.business_date,
        idempotency_key=payload.idempotency_key,
    )
    return s.ImportItemsOut(count=len(ids), product_ids=ids)


@router.get("/products", response_model=list[s.ProductOut])
def list_products(
    include_archived: bool = Query(default=False),
    caller: Caller = Depends(current_caller),
) -> list[s.ProductOut]:
    products = inventory.list_products(
        caller.session, tenant_id=caller.tenant_id, include_archived=include_archived
    )
    return [_product_out(p, caller) for p in products]


@router.get("/products/{product_id}", response_model=s.ProductOut)
def get_product(
    product_id: uuid.UUID, caller: Caller = Depends(current_caller)
) -> s.ProductOut:
    return _product_out(
        inventory.get_product(
            caller.session, tenant_id=caller.tenant_id, product_id=product_id
        ),
        caller,
    )


@router.patch("/products/{product_id}", response_model=s.ProductOut)
def update_product(
    product_id: uuid.UUID,
    payload: s.UpdateProductIn,
    caller: Caller = Depends(verify_request_assertion),
) -> s.ProductOut:
    _owner_only(caller)
    # Only the fields the client actually sent; an explicit null clears an optional one.
    changes = {field: getattr(payload, field) for field in payload.model_fields_set}
    product = inventory.update_product(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        product_id=product_id,
        **changes,
    )
    return _product_out(product, caller)


@router.post(
    "/products/{product_id}/stock-adjustments",
    response_model=s.StockAdjustmentOut,
    status_code=201,
)
def adjust_stock(
    product_id: uuid.UUID,
    payload: s.StockAdjustmentIn,
    caller: Caller = Depends(verify_request_assertion),
) -> s.StockAdjustmentOut:
    _owner_only(caller)
    result = inventory.adjust_stock(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        product_id=product_id,
        reason=payload.reason,
        qty=payload.qty,
        counted_qty=payload.counted_qty,
        note=payload.note,
        occurred_at=payload.occurred_at,
        business_date=payload.business_date,
        idempotency_key=payload.idempotency_key,
    )
    return s.StockAdjustmentOut(
        movement=_movement_out(result["movement"], caller),
        product=_product_out(result["product"], caller),
    )


@router.get("/products/{product_id}/movements", response_model=list[s.StockMovementOut])
def list_movements(
    product_id: uuid.UUID,
    limit: int = Query(default=100, ge=1, le=500),
    caller: Caller = Depends(current_caller),
) -> list[s.StockMovementOut]:
    # A helper sees only their own movements of today (counter view; F7.4 review).
    scope = counter_scope(caller, None, None)
    movements = inventory.list_movements(
        caller.session,
        tenant_id=caller.tenant_id,
        product_id=product_id,
        limit=limit,
        actor_user_id=scope.actor_user_id,
        business_date=scope.date_from,
    )
    return [_movement_out(m, caller) for m in movements]
