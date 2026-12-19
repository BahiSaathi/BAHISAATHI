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
    counter_scope,
    current_caller,
    get_settings_dep,
    require_owner,
    require_owner_reauth_signed,
    verify_request_assertion,
)
from bahisaathi.config import Settings
from bahisaathi.ledger import service as ledger_service

router = APIRouter(prefix="/v1", tags=["ledger"])

# docs/DATA_MODEL.md: business_date is always computed in Asia/Kolkata.
_IST = ZoneInfo("Asia/Kolkata")


def _customer_out(customer: dict, *, with_balance: bool = True) -> s.CustomerOut:
    return s.CustomerOut(
        id=customer["id"],
        name=customer["name"],
        credit_limit_paise=customer["credit_limit_paise"],
        balance_paise=customer["balance_paise"] if with_balance else None,
        created_at=customer["created_at"].isoformat(),
        archived=customer["archived"],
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
def list_customers(
    include_archived: bool = Query(default=False),
    caller: Caller = Depends(current_caller),
) -> list[s.CustomerOut]:
    customers = ledger_service.list_customers(
        caller.session,
        tenant_id=caller.tenant_id,
        # Only the owner can bring one back, so only the owner sees who was taken off.
        include_archived=include_archived and caller.is_owner,
    )
    # The all-customer dues list is the owner's (counter view, D-053): a helper can find a
    # customer by name, then sees that one customer's balance on `GET /customers/{id}`.
    return [_customer_out(c, with_balance=caller.is_owner) for c in customers]


@router.post("/customers/archive", response_model=s.ArchivePartiesOut)
def archive_customers(
    payload: s.ArchivePartiesIn,
    caller: Caller = Depends(require_owner_reauth_signed),
) -> s.ArchivePartiesOut:
    """D-072: off the list, or back on it. Owner, fresh PIN, this phone. Refused for a
    customer whose hisaab is not zero; the khata itself is never touched."""
    ledger_service.archive_customers(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        customer_ids=payload.ids,
        archived=payload.archived,
    )
    return s.ArchivePartiesOut(ids=payload.ids, archived=payload.archived)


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
    customer_id: uuid.UUID, caller: Caller = Depends(require_owner)
) -> list[s.CustomerLedgerEntryOut]:
    """Owner only: a helper sees a customer's balance, not their history (D-058)."""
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
            reverses_txn_id=e["reverses_txn_id"],
            reversed_by_txn_id=e["reversed_by_txn_id"],
            reversed_at=e["reversed_at"].isoformat() if e["reversed_at"] else None,
            reversed_by_name=e["reversed_by_name"],
            reversal_reason=e["reversal_reason"],
            reversible=e["reversible"],
            open_paise=e["open_paise"],
            settled=e["settled"],
        )
        for e in entries
    ]


@router.post(
    "/customers/{customer_id}/reversals",
    response_model=s.ReverseEntriesOut,
    status_code=201,
)
def reverse_entries(
    customer_id: uuid.UUID,
    payload: s.ReverseEntriesIn,
    caller: Caller = Depends(require_owner_reauth_signed),
) -> s.ReverseEntriesOut:
    """F7.6 (D-064): the owner takes back wrong khata entries -- owner only, the PIN
    re-entered within the re-check window, and signed by this phone. Never by voice.
    Each entry gets a linked reversing entry; nothing is edited or deleted (rule 3)."""
    result = ledger_service.reverse_entries(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        customer_id=customer_id,
        txn_ids=payload.txn_ids,
        reason=payload.reason,
        occurred_at=payload.occurred_at,
        business_date=payload.business_date,
        idempotency_key=payload.idempotency_key,
    )
    return s.ReverseEntriesOut(
        reversals=[s.ReversalOut(**r) for r in result["reversals"]],
        new_balance_paise=result["new_balance_paise"],
    )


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
    scope = counter_scope(caller, date_from, date_to)
    sales = ledger_service.list_sales(
        caller.session,
        tenant_id=caller.tenant_id,
        date_from=scope.date_from,
        date_to=scope.date_to,
        customer_id=customer_id,
        limit=limit,
        actor_user_id=scope.actor_user_id,
    )
    return [s.SaleSummaryOut(**_sale_summary_out(sale)) for sale in sales]


@router.get("/sales/{txn_id}", response_model=s.SaleOut)
def get_sale(txn_id: uuid.UUID, caller: Caller = Depends(current_caller)) -> s.SaleOut:
    sale = ledger_service.get_sale(
        caller.session,
        tenant_id=caller.tenant_id,
        txn_id=txn_id,
        # A helper reprints their own bills only (counter view, D-053).
        actor_user_id=None if caller.is_owner else caller.user_id,
    )
    return _sale_out(sale)


@router.get("/transactions", response_model=list[s.TransactionOut])
def list_transactions(
    date_from: dt.date | None = Query(default=None, alias="from"),
    date_to: dt.date | None = Query(default=None, alias="to"),
    limit: int = Query(default=200, ge=1, le=500),
    caller: Caller = Depends(current_caller),
) -> list[s.TransactionOut]:
    """The Daybook: every transaction, newest first, by business date (F2).

    Read-only, so `current_caller`. A helper sees only their own entries of today
    (counter view, D-053) and never expenses (D-051).
    """
    scope = counter_scope(caller, date_from, date_to)
    entries = ledger_service.list_transactions(
        caller.session,
        tenant_id=caller.tenant_id,
        date_from=scope.date_from,
        date_to=scope.date_to,
        limit=limit,
        include_expenses=caller.is_owner,
        actor_user_id=scope.actor_user_id,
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


@router.get("/dashboard/briefing", response_model=s.BriefingOut)
def dashboard_briefing(
    day: str = Query(default="today", pattern="^(today|yesterday|week)$"),
    caller: Caller = Depends(require_owner),
) -> s.BriefingOut:
    """The day's hisaab (Charan C), or the last 7 days' in detail (D-076), as text to
    show and speak. Owner only, like the dashboard: shop totals and the dues list are the
    owner's (D-053)."""
    if day == "week":
        briefing = ledger_service.weekly_briefing(
            caller.session, tenant_id=caller.tenant_id, week="WEEK"
        )
    else:
        business_date, label = ledger_service.briefing_day(day.upper())
        briefing = ledger_service.daily_briefing(
            caller.session, tenant_id=caller.tenant_id, business_date=business_date,
            label=label,
        )
    return s.BriefingOut(
        business_date=briefing["business_date"],
        text=briefing["text"],
        total_paise=briefing["total_paise"],
        money_in_paise=briefing["money_in_paise"],
        money_out_paise=briefing["money_out_paise"],
        top_dues=[s.BriefingDueOut(**d) for d in briefing["top_dues"]],
    )


@router.get("/dues-ageing", response_model=list[s.DueAgeingOut])
def dues_ageing(caller: Caller = Depends(require_owner)) -> list[s.DueAgeingOut]:
    """C2 (D-067): every customer who owes, with how old their unpaid udhaar is (FIFO).
    Owner only: the all-customer dues list is the owner's (D-053). Read-only."""
    today, _ = ledger_service.briefing_day("TODAY")
    return [
        s.DueAgeingOut(
            customer_id=d["customer_id"], name=d["name"], balance_paise=d["balance_paise"],
            oldest_date=d["oldest_date"], days=d["days"], d0_30_paise=d["d0_30"],
            d31_60_paise=d["d31_60"], d61_plus_paise=d["d61_plus"],
        )
        for d in ledger_service.dues_ageing(
            caller.session, tenant_id=caller.tenant_id, today=today
        )
    ]


@router.get("/customers/{customer_id}/reminder", response_model=s.ReminderOut)
def customer_reminder(
    customer_id: uuid.UUID, caller: Caller = Depends(require_owner)
) -> s.ReminderOut:
    """C2 (D-067): the reminder draft for one customer. Nothing is sent from the server;
    the owner reads it and sends it from their own phone. Owner only (sending a
    reminder is the owner's, docs/PERMISSIONS.md)."""
    today, _ = ledger_service.briefing_day("TODAY")
    return s.ReminderOut(**ledger_service.reminder_text(
        caller.session, tenant_id=caller.tenant_id, customer_id=customer_id, today=today
    ))


@router.get("/dashboard/summary", response_model=s.DashboardSummaryOut)
def dashboard_summary(
    business_date: dt.date | None = Query(default=None),
    caller: Caller = Depends(require_owner),
) -> s.DashboardSummaryOut:
    """Shop totals are the owner's (counter view, D-053)."""
    target_date = business_date or dt.datetime.now(_IST).date()
    summary = ledger_service.dashboard_summary(
        caller.session, tenant_id=caller.tenant_id, business_date=target_date
    )
    return s.DashboardSummaryOut(**summary)
