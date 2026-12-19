"""Suppliers, purchases and Payment Out (F4).

Who may do what is the owner's decision D-050, enforced here on the server:

* both roles: add and view suppliers and their dues, record and view purchases (the
  permission matrix's "Record purchase / stock received", paying on delivery included);
* owner only: Payment Out -- settling a supplier's dues from the till.

Every write is device-signed (`verify_request_assertion`), like the money routes.
"""

from __future__ import annotations

import datetime as dt
import uuid
from typing import Any

from fastapi import APIRouter, Depends, Query

from bahisaathi.api import schemas as s
from bahisaathi.api.deps import (
    Caller,
    counter_scope,
    current_caller,
    get_settings_dep,
    require_owner_reauth_signed,
    verify_request_assertion,
)
from bahisaathi.config import Settings
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.purchasing import service as purchasing
from bahisaathi.tenancy.models import Role

router = APIRouter(prefix="/v1", tags=["purchasing"])


def _supplier_out(p: dict[str, Any], caller: Caller) -> s.SupplierOut:
    return s.SupplierOut(
        id=p["id"],
        name=p["name"],
        # Supplier dues are the owner's (counter view, D-053): a helper gets null.
        balance_paise=p["balance_paise"] if caller.is_owner else None,
        created_at=p["created_at"].isoformat(),
        archived=p["archived"],
    )


def _purchase_summary(p: dict[str, Any]) -> dict[str, Any]:
    return {
        "txn_id": p["txn_id"],
        "supplier_id": p["supplier_id"],
        "supplier_name": p["supplier_name"],
        "supplier_bill_no": p["supplier_bill_no"],
        "total_paise": p["total_paise"],
        "cash_paise": p["cash_paise"],
        "digital_paise": p["digital_paise"],
        "credit_paise": p["credit_paise"],
        "note": p["note"],
        "occurred_at": p["occurred_at"].isoformat(),
        "business_date": p["business_date"],
        "recorded_at": p["recorded_at"].isoformat(),
    }


def _purchase_out(p: dict[str, Any], caller: Caller) -> s.PurchaseOut:
    return s.PurchaseOut(
        **_purchase_summary(p),
        lines=[
            s.PurchaseLineOut(
                seq=line["seq"],
                product_id=line["product_id"],
                product_name=line["product_name"],
                unit=line["unit"],
                qty_base=str(line["qty_base"]),
                unit_cost_paise=line["unit_cost_paise"],
                line_total_paise=line["line_total_paise"],
            )
            for line in p["lines"]
        ],
        supplier_balance_paise=p["supplier_balance_paise"] if caller.is_owner else None,
    )


@router.post("/suppliers", response_model=s.SupplierOut, status_code=201)
def create_supplier(
    payload: s.CreateSupplierIn,
    caller: Caller = Depends(verify_request_assertion),
    settings: Settings = Depends(get_settings_dep),
) -> s.SupplierOut:
    return _supplier_out(
        purchasing.create_supplier(
            caller.session,
            settings,
            tenant_id=caller.tenant_id,
            actor_user_id=caller.user_id,
            actor_device_id=caller.device_id,
            name=payload.name,
            phone=payload.phone,
            opening_balance_paise=payload.opening_balance_paise,
            idempotency_key=payload.idempotency_key,
        ),
        caller,
    )


@router.get("/suppliers", response_model=list[s.SupplierOut])
def list_suppliers(
    include_archived: bool = Query(default=False),
    caller: Caller = Depends(current_caller),
) -> list[s.SupplierOut]:
    return [
        _supplier_out(p, caller)
        for p in purchasing.list_suppliers(
            caller.session,
            tenant_id=caller.tenant_id,
            include_archived=include_archived and caller.is_owner,
        )
    ]


@router.post("/suppliers/archive", response_model=s.ArchivePartiesOut)
def archive_suppliers(
    payload: s.ArchivePartiesIn,
    caller: Caller = Depends(require_owner_reauth_signed),
) -> s.ArchivePartiesOut:
    """D-072: the same as for customers -- owner, fresh PIN, nothing owed either way."""
    purchasing.archive_suppliers(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        supplier_ids=payload.ids,
        archived=payload.archived,
    )
    return s.ArchivePartiesOut(ids=payload.ids, archived=payload.archived)


@router.get("/suppliers/{supplier_id}", response_model=s.SupplierOut)
def get_supplier(
    supplier_id: uuid.UUID, caller: Caller = Depends(current_caller)
) -> s.SupplierOut:
    return _supplier_out(
        purchasing.get_supplier(
            caller.session, tenant_id=caller.tenant_id, supplier_id=supplier_id
        ),
        caller,
    )


@router.post(
    "/suppliers/{supplier_id}/payments", response_model=s.PaymentOutOut, status_code=201
)
def record_payment_out(
    supplier_id: uuid.UUID,
    payload: s.PaymentOutIn,
    caller: Caller = Depends(verify_request_assertion),
) -> s.PaymentOutOut:
    if not caller.is_owner:
        # Owner only (D-050): settling dues is money leaving with nothing coming in.
        raise AppError(ErrorCode.FORBIDDEN, details={"required_role": Role.OWNER})
    result = purchasing.record_payment_out(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        supplier_id=supplier_id,
        amount_paise=payload.amount_paise,
        method=payload.method,
        note=payload.note,
        occurred_at=payload.occurred_at,
        business_date=payload.business_date,
        idempotency_key=payload.idempotency_key,
    )
    return s.PaymentOutOut(**result)


@router.post("/purchases", response_model=s.PurchaseOut, status_code=201)
def create_purchase(
    payload: s.CreatePurchaseIn, caller: Caller = Depends(verify_request_assertion)
) -> s.PurchaseOut:
    return _purchase_out(
        purchasing.create_purchase(
            caller.session,
            tenant_id=caller.tenant_id,
            actor_user_id=caller.user_id,
            actor_device_id=caller.device_id,
            supplier_id=payload.supplier_id,
            supplier_bill_no=payload.supplier_bill_no,
            lines=[line.model_dump() for line in payload.lines],
            cash_paise=payload.cash_paise,
            digital_paise=payload.digital_paise,
            note=payload.note,
            occurred_at=payload.occurred_at,
            business_date=payload.business_date,
            idempotency_key=payload.idempotency_key,
        ),
        caller,
    )


@router.get("/purchases", response_model=list[s.PurchaseSummaryOut])
def list_purchases(
    date_from: dt.date | None = Query(default=None, alias="from"),
    date_to: dt.date | None = Query(default=None, alias="to"),
    supplier_id: uuid.UUID | None = Query(default=None),
    limit: int = Query(default=200, ge=1, le=500),
    caller: Caller = Depends(current_caller),
) -> list[s.PurchaseSummaryOut]:
    scope = counter_scope(caller, date_from, date_to)
    purchases = purchasing.list_purchases(
        caller.session,
        tenant_id=caller.tenant_id,
        date_from=scope.date_from,
        date_to=scope.date_to,
        supplier_id=supplier_id,
        limit=limit,
        actor_user_id=scope.actor_user_id,
    )
    return [s.PurchaseSummaryOut(**_purchase_summary(p)) for p in purchases]


@router.get("/purchases/{txn_id}", response_model=s.PurchaseOut)
def get_purchase(txn_id: uuid.UUID, caller: Caller = Depends(current_caller)) -> s.PurchaseOut:
    return _purchase_out(
        purchasing.get_purchase(
            caller.session,
            tenant_id=caller.tenant_id,
            txn_id=txn_id,
            actor_user_id=None if caller.is_owner else caller.user_id,
        ),
        caller,
    )
