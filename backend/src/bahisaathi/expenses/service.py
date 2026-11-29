"""Expenses (F5, decision D-051).

The only code that writes `expense_category` or `expense`. Owner-only is enforced in
`api/routes_expenses.py`. An expense is paid when it is recorded, so its postings are
always exactly two lines (debits positive, credits negative, summing to zero):

    +EXPENSE amount,  -CASH amount   (or -DIGITAL)

`list_expenses` pages through expenses, but its `summary` is aggregated over the whole
filter in SQL, never over the page, so a long list can never understate the total.
"""

from __future__ import annotations

import base64
import binascii
import datetime as dt
import uuid
from typing import Any

from sqlalchemy import func, select, tuple_
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.orm import Session

from bahisaathi.audit import service as audit
from bahisaathi.audit.models import AuditAction
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.core.money import MoneyError, ensure_paise
from bahisaathi.expenses.models import (
    BUILTIN_CATEGORIES,
    Expense,
    ExpenseCategory,
    ExpenseMethod,
)
from bahisaathi.ledger.models import AccountKind, LedgerLine, Txn, TxnKind, TxnSource
from bahisaathi.ledger.service import _add_txn, _check_idempotency, _record_envelope

__all__ = [
    "create_category",
    "create_expense",
    "get_expense",
    "list_categories",
    "list_expenses",
    "seed_builtin_categories",
]

MAX_CATEGORIES = 60
MAX_PAGE = 200
_BUILTIN_ORDER = {code: i for i, (code, _) in enumerate(BUILTIN_CATEGORIES)}


def _bad(field: str, reason: str | None = None) -> AppError:
    details = {"field": field}
    if reason:
        details["reason"] = reason
    return AppError(ErrorCode.VALIDATION_FAILED, details=details)


def _clean(text: str | None, *, field: str, max_len: int) -> str | None:
    if text is None:
        return None
    cleaned = " ".join(str(text).split())
    if len(cleaned) > max_len:
        raise _bad(field)
    return cleaned or None


# ------------------------------------------------------------------------ categories


def seed_builtin_categories(session: Session, *, tenant_id: uuid.UUID) -> None:
    """Give a new shop the ten built-in categories. Called by `create_shop_with_owner`."""
    for code, name in BUILTIN_CATEGORIES:
        session.add(
            ExpenseCategory(
                tenant_id=tenant_id,
                id=uuid7(),
                name=name,
                name_normalised=name.casefold(),
                builtin_code=code,
            )
        )
    session.flush()


def _category_dict(c: ExpenseCategory) -> dict[str, Any]:
    return {"id": c.id, "name": c.name, "builtin_code": c.builtin_code}


def list_categories(session: Session, *, tenant_id: uuid.UUID) -> list[dict[str, Any]]:
    """Built-ins in their fixed order (Miscellaneous last), then the owner's own by name."""
    rows = session.execute(
        select(ExpenseCategory).where(ExpenseCategory.tenant_id == tenant_id)
    ).scalars().all()
    rows = sorted(
        rows,
        key=lambda c: (
            c.builtin_code is None,
            _BUILTIN_ORDER.get(c.builtin_code or "", 0),
            c.name_normalised,
        ),
    )
    return [_category_dict(c) for c in rows]


def create_category(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    name: str,
) -> tuple[dict[str, Any], bool]:
    """Add an owner-named category, or return the existing one with the same name.

    Naturally idempotent: the name (case-insensitive) is unique per shop, so a retry or a
    second tap returns the same row and `created` is False. `INSERT ... ON CONFLICT DO
    NOTHING` makes two concurrent requests for one name end in one row and no error.
    """
    cleaned = _clean(name, field="name", max_len=60)
    if not cleaned:
        raise _bad("name")
    normalised = cleaned.casefold()
    if len(normalised) > 60:
        # Case-folding can lengthen a name ("ß" -> "ss"): refuse, not a database error.
        raise _bad("name")

    existing = session.execute(
        select(ExpenseCategory).where(
            ExpenseCategory.tenant_id == tenant_id,
            ExpenseCategory.name_normalised == normalised,
        )
    ).scalar_one_or_none()
    if existing is not None:
        return _category_dict(existing), False

    # A soft cap against runaway lists, not an invariant: two concurrent adds of different
    # names at 59 can end at 61. Accepted -- it touches no money (independent review, F5).
    count = session.execute(
        select(func.count()).where(ExpenseCategory.tenant_id == tenant_id)
    ).scalar_one()
    if count >= MAX_CATEGORIES:
        raise _bad("name", "too_many_categories")

    new_id = uuid7()
    inserted = session.execute(
        pg_insert(ExpenseCategory)
        .values(
            tenant_id=tenant_id,
            id=new_id,
            name=cleaned,
            name_normalised=normalised,
            builtin_code=None,
        )
        .on_conflict_do_nothing(index_elements=["tenant_id", "name_normalised"])
        .returning(ExpenseCategory.id)
    ).scalar_one_or_none()
    category = session.execute(
        select(ExpenseCategory).where(
            ExpenseCategory.tenant_id == tenant_id,
            ExpenseCategory.name_normalised == normalised,
        )
    ).scalar_one()
    if inserted is None:
        return _category_dict(category), False

    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.EXPENSE_CATEGORY_CREATED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="expense_category",
        target_id=str(new_id),
        detail={"name": cleaned},
    )
    return _category_dict(category), True


# -------------------------------------------------------------------------- expenses


def _expense_dict(expense: Expense, txn: Txn, category: ExpenseCategory) -> dict[str, Any]:
    return {
        "txn_id": txn.id,
        "category_id": category.id,
        "category_name": category.name,
        "amount_paise": expense.amount_paise,
        "method": expense.method,
        "reference": expense.reference,
        "note": txn.note,
        "occurred_at": txn.occurred_at,
        "business_date": txn.business_date,
        "recorded_at": txn.recorded_at,
    }


def _expense_query(tenant_id: uuid.UUID):
    return (
        select(Expense, Txn, ExpenseCategory)
        .join(Txn, (Txn.tenant_id == Expense.tenant_id) & (Txn.id == Expense.txn_id))
        .join(
            ExpenseCategory,
            (ExpenseCategory.tenant_id == Expense.tenant_id)
            & (ExpenseCategory.id == Expense.category_id),
        )
        .where(Expense.tenant_id == tenant_id)
    )


def get_expense(
    session: Session, *, tenant_id: uuid.UUID, txn_id: uuid.UUID
) -> dict[str, Any]:
    row = session.execute(_expense_query(tenant_id).where(Expense.txn_id == txn_id)).first()
    if row is None:
        # Another shop's expense, or a txn that is not an expense: simply not found.
        raise AppError(ErrorCode.NOT_FOUND, details={"field": "txn_id"})
    return _expense_dict(*row)


def create_expense(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    category_id: uuid.UUID,
    amount_paise: int,
    method: str,
    note: str | None,
    reference: str | None,
    occurred_at: dt.datetime,
    business_date: dt.date,
    idempotency_key: uuid.UUID,
) -> dict[str, Any]:
    """Record an expense paid now. Atomic: txn, expense row, two ledger lines, audit and
    the idempotency envelope commit together or not at all."""
    try:
        amount = ensure_paise(amount_paise, field="amount_paise")
    except MoneyError as exc:
        raise _bad("amount_paise") from exc
    if amount <= 0:
        raise _bad("amount_paise")
    if method not in ExpenseMethod.ALL:
        raise _bad("method")
    note = _clean(note, field="note", max_len=500)
    reference = _clean(reference, field="reference", max_len=60)

    digest = security.content_hash(
        {
            "op": "EXPENSE",
            "category_id": str(category_id),
            "amount_paise": amount,
            "method": method,
            "note": note,
            "reference": reference,
            "occurred_at": occurred_at.isoformat(),
            "business_date": business_date.isoformat(),
        }
    )
    existing = _check_idempotency(
        session, tenant_id=tenant_id, idempotency_key=idempotency_key, digest=digest
    )
    if existing is not None:
        return get_expense(session, tenant_id=tenant_id, txn_id=existing.txn_id)

    if session.get(ExpenseCategory, (tenant_id, category_id)) is None:
        # Another shop's category is simply not found (RLS).
        raise AppError(ErrorCode.NOT_FOUND, details={"field": "category_id"})

    txn_id = uuid7()
    _add_txn(
        session,
        Txn(
            tenant_id=tenant_id,
            id=txn_id,
            kind=TxnKind.EXPENSE,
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
        Expense(
            tenant_id=tenant_id,
            txn_id=txn_id,
            category_id=category_id,
            amount_paise=amount,
            method=method,
            reference=reference,
        )
    )
    money = AccountKind.CASH if method == ExpenseMethod.CASH else AccountKind.DIGITAL
    session.add_all(
        [
            LedgerLine(
                tenant_id=tenant_id, txn_id=txn_id, seq=1,
                account_kind=AccountKind.EXPENSE, amount_paise=amount,
            ),
            LedgerLine(
                tenant_id=tenant_id, txn_id=txn_id, seq=2,
                account_kind=money, amount_paise=-amount,
            ),
        ]
    )
    session.flush()
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.EXPENSE_RECORDED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="txn",
        target_id=str(txn_id),
        detail={"category_id": str(category_id), "amount_paise": amount, "method": method},
    )
    if actor_device_id is not None:
        _record_envelope(
            session,
            tenant_id=tenant_id,
            idempotency_key=idempotency_key,
            device_id=actor_device_id,
            envelope_type="EXPENSE",
            digest=digest,
            txn_id=txn_id,
        )
    return get_expense(session, tenant_id=tenant_id, txn_id=txn_id)


# ----------------------------------------------------------------------- list/report


def _encode_cursor(item: dict[str, Any]) -> str:
    raw = "|".join(
        (
            item["business_date"].isoformat(),
            item["recorded_at"].isoformat(),
            str(item["txn_id"]),
        )
    )
    return base64.urlsafe_b64encode(raw.encode()).decode()


def _decode_cursor(cursor: str) -> tuple[dt.date, dt.datetime, uuid.UUID]:
    try:
        day, recorded, txn_id = base64.urlsafe_b64decode(cursor.encode()).decode().split("|")
        parsed = (
            dt.date.fromisoformat(day),
            dt.datetime.fromisoformat(recorded),
            uuid.UUID(txn_id),
        )
    except (ValueError, binascii.Error, UnicodeDecodeError) as exc:
        raise _bad("cursor") from exc
    if parsed[1].tzinfo is None:
        raise _bad("cursor")
    return parsed


def list_expenses(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    date_from: dt.date | None = None,
    date_to: dt.date | None = None,
    category_id: uuid.UUID | None = None,
    method: str | None = None,
    cursor: str | None = None,
    limit: int = 50,
) -> dict[str, Any]:
    """One page of expenses, newest business date first, plus a summary of the whole filter.

    The page is keyset-paginated on (business_date, recorded_at, txn_id) so entries added
    while paging neither repeat nor vanish. `summary` ignores the cursor and the limit.
    """
    if method is not None and method not in ExpenseMethod.ALL:
        raise _bad("method")
    if date_from and date_to and date_from > date_to:
        raise _bad("from", "after_to")
    limit = max(1, min(limit, MAX_PAGE))

    conditions = [Expense.tenant_id == tenant_id]
    if date_from is not None:
        conditions.append(Txn.business_date >= date_from)
    if date_to is not None:
        conditions.append(Txn.business_date <= date_to)
    if category_id is not None:
        conditions.append(Expense.category_id == category_id)
    if method is not None:
        conditions.append(Expense.method == method)

    page_query = _expense_query(tenant_id).where(*conditions)
    if cursor:
        day, recorded, txn_id = _decode_cursor(cursor)
        page_query = page_query.where(
            tuple_(Txn.business_date, Txn.recorded_at, Txn.id) < tuple_(day, recorded, txn_id)
        )
    rows = session.execute(
        page_query.order_by(
            Txn.business_date.desc(), Txn.recorded_at.desc(), Txn.id.desc()
        ).limit(limit + 1)
    ).all()
    items = [_expense_dict(*row) for row in rows[:limit]]
    next_cursor = _encode_cursor(items[-1]) if len(rows) > limit else None

    # ONE statement, so one snapshot: the total, the cash/digital split and the per-category
    # figures always agree with each other, even while another device is recording
    # (independent review, F5). Everything else is derived from these rows in Python.
    grouped = session.execute(
        select(
            Expense.category_id,
            ExpenseCategory.name,
            Expense.method,
            func.sum(Expense.amount_paise),
            func.count(),
        )
        .select_from(Expense)
        .join(Txn, (Txn.tenant_id == Expense.tenant_id) & (Txn.id == Expense.txn_id))
        .join(
            ExpenseCategory,
            (ExpenseCategory.tenant_id == Expense.tenant_id)
            & (ExpenseCategory.id == Expense.category_id),
        )
        .where(*conditions)
        .group_by(Expense.category_id, ExpenseCategory.name, Expense.method)
    ).all()
    per_category: dict[uuid.UUID, dict[str, Any]] = {}
    by_method = {ExpenseMethod.CASH: 0, ExpenseMethod.DIGITAL: 0}
    for cid, name, row_method, total, n in grouped:
        entry = per_category.setdefault(
            cid, {"category_id": cid, "name": name, "total_paise": 0, "count": 0}
        )
        entry["total_paise"] += int(total)
        entry["count"] += int(n)
        by_method[row_method] += int(total)
    categories = sorted(
        per_category.values(), key=lambda c: (-c["total_paise"], c["name"])
    )
    return {
        "items": items,
        "next_cursor": next_cursor,
        "summary": {
            "total_paise": sum(c["total_paise"] for c in categories),
            "count": sum(c["count"] for c in categories),
            "cash_paise": by_method[ExpenseMethod.CASH],
            "digital_paise": by_method[ExpenseMethod.DIGITAL],
            "by_category": categories,
        },
    }
