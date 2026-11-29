"""Expenses (F5).

Owner only, every route (spec: "Record expense -- Helper: No"; owner decision D-051).
Reads are owner-only too: expense totals are the aggregate figures D-024 keeps from
helpers. Writes are device-signed (`verify_request_assertion`), like every money route.
"""

from __future__ import annotations

import datetime as dt
import uuid
from typing import Any

from fastapi import APIRouter, Depends, Query, Response

from bahisaathi.api import schemas as s
from bahisaathi.api.deps import Caller, require_owner, verify_request_assertion
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.expenses import service as expenses
from bahisaathi.tenancy.models import Role

router = APIRouter(prefix="/v1", tags=["expenses"])


def _owner(caller: Caller) -> None:
    """For signed writes, where `verify_request_assertion` -- not `require_owner` -- is
    the dependency: the role is still checked before anything is read or written."""
    if not caller.is_owner:
        raise AppError(ErrorCode.FORBIDDEN, details={"required_role": Role.OWNER})


def _expense_out(e: dict[str, Any]) -> s.ExpenseOut:
    return s.ExpenseOut(
        **{
            **e,
            "occurred_at": e["occurred_at"].isoformat(),
            "recorded_at": e["recorded_at"].isoformat(),
        }
    )


@router.get("/expense-categories", response_model=list[s.ExpenseCategoryOut])
def list_categories(caller: Caller = Depends(require_owner)) -> list[s.ExpenseCategoryOut]:
    return [
        s.ExpenseCategoryOut(**c)
        for c in expenses.list_categories(caller.session, tenant_id=caller.tenant_id)
    ]


@router.post("/expense-categories", response_model=s.ExpenseCategoryOut, status_code=201)
def create_category(
    payload: s.CreateExpenseCategoryIn,
    response: Response,
    caller: Caller = Depends(verify_request_assertion),
) -> s.ExpenseCategoryOut:
    _owner(caller)
    category, created = expenses.create_category(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        name=payload.name,
    )
    if not created:
        response.status_code = 200  # the same name already exists: returned, not duplicated
    return s.ExpenseCategoryOut(**category)


@router.post("/expenses", response_model=s.ExpenseOut, status_code=201)
def create_expense(
    payload: s.CreateExpenseIn, caller: Caller = Depends(verify_request_assertion)
) -> s.ExpenseOut:
    _owner(caller)
    return _expense_out(
        expenses.create_expense(
            caller.session,
            tenant_id=caller.tenant_id,
            actor_user_id=caller.user_id,
            actor_device_id=caller.device_id,
            category_id=payload.category_id,
            amount_paise=payload.amount_paise,
            method=payload.method,
            note=payload.note,
            reference=payload.reference,
            occurred_at=payload.occurred_at,
            business_date=payload.business_date,
            idempotency_key=payload.idempotency_key,
        )
    )


@router.get("/expenses", response_model=s.ExpensePageOut)
def list_expenses(
    date_from: dt.date | None = Query(default=None, alias="from"),
    date_to: dt.date | None = Query(default=None, alias="to"),
    category_id: uuid.UUID | None = Query(default=None),
    method: str | None = Query(default=None),
    cursor: str | None = Query(default=None, max_length=200),
    limit: int = Query(default=50, ge=1, le=200),
    caller: Caller = Depends(require_owner),
) -> s.ExpensePageOut:
    page = expenses.list_expenses(
        caller.session,
        tenant_id=caller.tenant_id,
        date_from=date_from,
        date_to=date_to,
        category_id=category_id,
        method=method,
        cursor=cursor,
        limit=limit,
    )
    return s.ExpensePageOut(
        items=[_expense_out(e) for e in page["items"]],
        next_cursor=page["next_cursor"],
        summary=s.ExpenseSummaryOut(**page["summary"]),
    )


@router.get("/expenses/{txn_id}", response_model=s.ExpenseOut)
def get_expense(txn_id: uuid.UUID, caller: Caller = Depends(require_owner)) -> s.ExpenseOut:
    return _expense_out(
        expenses.get_expense(caller.session, tenant_id=caller.tenant_id, txn_id=txn_id)
    )
