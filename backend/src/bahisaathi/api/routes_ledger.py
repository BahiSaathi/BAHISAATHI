"""Customers, udhaar, payments and the daily dashboard summary.

Every mutating route here goes through `bahisaathi.ledger.service`, which is the only
code allowed to write a `txn`/`ledger_line`/`sale`/`payment` row (CLAUDE.md rule 1).
None of these actions are owner-only: a HELPER recording a sale or a payment is exactly
what selling requires, so plain role-checking (`require_owner`) is not what gates them.

They are the only routes that write real money into the ledger, though, so a bearer
token alone must not be enough (`api/deps.py`'s own contract). `create_customer`,
`record_udhaar` and `record_payment` all take `verify_request_assertion` rather than
`current_caller` for exactly that reason -- it wraps `current_caller` and additionally
requires a hardware-signed assertion over the exact request, same as `/v1/auth/pin/set`.
The read-only routes below them keep plain `current_caller`: they write nothing.
"""

from __future__ import annotations

import datetime as dt
import uuid
from zoneinfo import ZoneInfo

from fastapi import APIRouter, Depends, Query

from bahisaathi.api import schemas as s
from bahisaathi.api.deps import (
    Caller,
    current_caller,
    get_settings_dep,
    verify_request_assertion,
)
from bahisaathi.config import Settings
from bahisaathi.ledger import service as ledger_service

router = APIRouter(prefix="/v1", tags=["ledger"])

# docs/DATA_MODEL.md: business_date is always computed in Asia/Kolkata.
_IST = ZoneInfo("Asia/Kolkata")


def _customer_out(customer: dict) -> s.CustomerOut:
    return s.CustomerOut(
        id=customer["id"],
        name=customer["name"],
        credit_limit_paise=customer["credit_limit_paise"],
        balance_paise=customer["balance_paise"],
        created_at=customer["created_at"].isoformat(),
    )


@router.post("/customers", response_model=s.CustomerOut, status_code=201)
def create_customer(
    payload: s.CreateCustomerIn,
    caller: Caller = Depends(verify_request_assertion),
    settings: Settings = Depends(get_settings_dep),
) -> s.CustomerOut:
    customer = ledger_service.create_customer(
        caller.session,
        settings,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        name=payload.name,
        phone=payload.phone,
        credit_limit_paise=payload.credit_limit_paise,
        opening_balance_paise=payload.opening_balance_paise,
        idempotency_key=payload.idempotency_key,
    )
    return _customer_out(
        ledger_service.get_customer(
            caller.session, tenant_id=caller.tenant_id, customer_id=customer.id
        )
    )


@router.get("/customers", response_model=list[s.CustomerOut])
def list_customers(caller: Caller = Depends(current_caller)) -> list[s.CustomerOut]:
    customers = ledger_service.list_customers(caller.session, tenant_id=caller.tenant_id)
    return [_customer_out(c) for c in customers]


@router.get("/customers/{customer_id}", response_model=s.CustomerOut)
def get_customer(
    customer_id: uuid.UUID, caller: Caller = Depends(current_caller)
) -> s.CustomerOut:
    customer = ledger_service.get_customer(
        caller.session, tenant_id=caller.tenant_id, customer_id=customer_id
    )
    return _customer_out(customer)


@router.get("/customers/{customer_id}/ledger", response_model=list[s.CustomerLedgerEntryOut])
def get_customer_ledger(
    customer_id: uuid.UUID, caller: Caller = Depends(current_caller)
) -> list[s.CustomerLedgerEntryOut]:
    entries = ledger_service.customer_ledger(
        caller.session, tenant_id=caller.tenant_id, customer_id=customer_id
    )
    return [
        s.CustomerLedgerEntryOut(
            txn_id=e["txn_id"],
            kind=e["kind"],
            amount_paise=e["amount_paise"],
            note=e["note"],
            occurred_at=e["occurred_at"].isoformat(),
            recorded_at=e["recorded_at"].isoformat(),
            running_balance_paise=e["running_balance_paise"],
        )
        for e in entries
    ]


@router.post(
    "/customers/{customer_id}/udhaar", response_model=s.RecordUdhaarOut, status_code=201
)
def record_udhaar(
    customer_id: uuid.UUID,
    payload: s.RecordUdhaarIn,
    caller: Caller = Depends(verify_request_assertion),
) -> s.RecordUdhaarOut:
    result = ledger_service.record_udhaar(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        customer_id=customer_id,
        amount_paise=payload.amount_paise,
        note=payload.note,
        occurred_at=payload.occurred_at,
        business_date=payload.business_date,
        idempotency_key=payload.idempotency_key,
    )
    return s.RecordUdhaarOut(
        txn_id=result["txn_id"], new_balance_paise=result["new_balance_paise"]
    )


@router.post(
    "/customers/{customer_id}/payments", response_model=s.RecordPaymentOut, status_code=201
)
def record_payment(
    customer_id: uuid.UUID,
    payload: s.RecordPaymentIn,
    caller: Caller = Depends(verify_request_assertion),
) -> s.RecordPaymentOut:
    result = ledger_service.record_payment(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        customer_id=customer_id,
        amount_paise=payload.amount_paise,
        method=payload.method,
        note=payload.note,
        occurred_at=payload.occurred_at,
        business_date=payload.business_date,
        idempotency_key=payload.idempotency_key,
    )
    return s.RecordPaymentOut(
        txn_id=result["txn_id"], new_balance_paise=result["new_balance_paise"]
    )


def _sale_summary_out(sale: dict) -> dict:
    return {
        "txn_id": sale["txn_id"],
        "bill_number": sale["bill_number"],
        "customer_id": sale["customer_id"],
        "customer_name": sale["customer_name"],
        "total_paise": sale["total_paise"],
        "discount_paise": sale["discount_paise"],
        "cash_paise": sale["cash_paise"],
        "digital_paise": sale["digital_paise"],
        "credit_paise": sale["credit_paise"],
        "settlement": sale["settlement"],
        "has_lines": sale["has_lines"],
        "note": sale["note"],
        "occurred_at": sale["occurred_at"].isoformat(),
        "business_date": sale["business_date"],
        "recorded_at": sale["recorded_at"].isoformat(),
    }


def _sale_out(sale: dict) -> s.SaleOut:
    return s.SaleOut(
        **_sale_summary_out(sale),
        lines=[
            s.SaleLineOut(
                seq=line["seq"],
                product_id=line["product_id"],
                description=line["description"],
                # Decimal -> string, never float (docs/API.md quantity convention).
                qty_base=str(line["qty_base"]),
                unit=line["unit"],
                unit_price_paise=line["unit_price_paise"],
                line_total_paise=line["line_total_paise"],
            )
            for line in sale["lines"]
        ],
        customer_balance_paise=sale["customer_balance_paise"],
        business=s.BusinessProfileOut(
            **{**sale["business"], "updated_at": sale["business"]["updated_at"].isoformat()}
        ),
    )


@router.post("/sales", response_model=s.SaleOut, status_code=201)
def create_sale(
    payload: s.CreateSaleIn,
    caller: Caller = Depends(verify_request_assertion),
) -> s.SaleOut:
    sale = ledger_service.create_sale(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        customer_id=payload.customer_id,
        lines=[line.model_dump() for line in payload.lines],
        discount_paise=payload.discount_paise,
        cash_paise=payload.cash_paise,
        digital_paise=payload.digital_paise,
        note=payload.note,
        occurred_at=payload.occurred_at,
        business_date=payload.business_date,
        idempotency_key=payload.idempotency_key,
    )
    return _sale_out(sale)


@router.get("/sales", response_model=list[s.SaleSummaryOut])
def list_sales(
    date_from: dt.date | None = Query(default=None, alias="from"),
    date_to: dt.date | None = Query(default=None, alias="to"),
    customer_id: uuid.UUID | None = Query(default=None),
    limit: int = Query(default=200, ge=1, le=500),
    caller: Caller = Depends(current_caller),
) -> list[s.SaleSummaryOut]:
    sales = ledger_service.list_sales(
        caller.session,
        tenant_id=caller.tenant_id,
        date_from=date_from,
        date_to=date_to,
        customer_id=customer_id,
        limit=limit,
    )
    return [s.SaleSummaryOut(**_sale_summary_out(sale)) for sale in sales]


@router.get("/sales/{txn_id}", response_model=s.SaleOut)
def get_sale(txn_id: uuid.UUID, caller: Caller = Depends(current_caller)) -> s.SaleOut:
    sale = ledger_service.get_sale(caller.session, tenant_id=caller.tenant_id, txn_id=txn_id)
    return _sale_out(sale)


@router.get("/transactions", response_model=list[s.TransactionOut])
def list_transactions(
    date_from: dt.date | None = Query(default=None, alias="from"),
    date_to: dt.date | None = Query(default=None, alias="to"),
    limit: int = Query(default=200, ge=1, le=500),
    caller: Caller = Depends(current_caller),
) -> list[s.TransactionOut]:
    """The Daybook: every transaction, newest first, by business date (F2).

    Read-only, so `current_caller`, like `/sales` and the dashboard. Helper scoping of
    these reads is F7's, applied to all of them together (owner decision, 29 Nov 2026) --
    except expenses, which a helper's Daybook already leaves out (owner decision D-051).
    """
    entries = ledger_service.list_transactions(
        caller.session,
        tenant_id=caller.tenant_id,
        date_from=date_from,
        date_to=date_to,
        limit=limit,
        include_expenses=caller.is_owner,
    )
    return [
        s.TransactionOut(
            **{
                **e,
                "occurred_at": e["occurred_at"].isoformat(),
                "recorded_at": e["recorded_at"].isoformat(),
            }
        )
        for e in entries
    ]


@router.get("/dashboard/summary", response_model=s.DashboardSummaryOut)
def dashboard_summary(
    business_date: dt.date | None = Query(default=None),
    caller: Caller = Depends(current_caller),
) -> s.DashboardSummaryOut:
    target_date = business_date or dt.datetime.now(_IST).date()
    summary = ledger_service.dashboard_summary(
        caller.session, tenant_id=caller.tenant_id, business_date=target_date
    )
    return s.DashboardSummaryOut(**summary)
