"""Customers and the double-entry ledger -- the narrowed Milestone 3 slice.

The model never touches this module (CLAUDE.md rule 1): every function here is the
*only* validated path that writes a `txn`/`ledger_line`/`sale`/`payment` row. Nothing
upstream computes an amount or emits SQL; it proposes typed arguments, and this module
is what turns them into a balanced, append-only transaction.

Idempotency follows the `sync_envelope` pattern already built in Milestone 2 (decision
D-009 / D-031): same `idempotency_key` and the same `content_hash` returns the stored
result rather than posting twice; the same key with a *different* hash is a 409
(`IDEMPOTENCY_CONFLICT`), never a silent choice between two versions of a money record.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import uuid
from dataclasses import dataclass, field
from decimal import ROUND_HALF_UP, Decimal, localcontext
from typing import Any
from zoneinfo import ZoneInfo

from sqlalchemy import (
    ColumnElement,
    Integer,
    and_,
    cast,
    exists,
    func,
    or_,
    select,
    text,
    true,
)
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session, aliased

from bahisaathi.audit import service as audit
from bahisaathi.audit.models import AuditAction
from bahisaathi.config import Settings
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.core.money import MAX_PAISE, MoneyError, ensure_paise, format_rupees
from bahisaathi.core.quantity import QuantityError, ensure_quantity
from bahisaathi.db.base import utcnow
from bahisaathi.expenses.models import Expense, ExpenseCategory
from bahisaathi.inventory import costing
from bahisaathi.inventory.models import Product, StockMovement, StockReason
from bahisaathi.ledger.models import (
    AccountKind,
    CostBasis,
    Customer,
    LedgerLine,
    PartyType,
    Payment,
    PaymentDirection,
    PaymentMethod,
    Sale,
    SaleLine,
    SaleSettlement,
    Txn,
    TxnKind,
    TxnSource,
)
from bahisaathi.purchasing.models import Purchase, Supplier, SupplierPayment
from bahisaathi.sync.models import EnvelopeResult, SyncEnvelope
from bahisaathi.tenancy import profile as shop_profile
from bahisaathi.tenancy.models import AppUser, Device, Shop

__all__ = [
    "archive_customers",
    "create_customer",
    "create_sale",
    "customer_ledger",
    "daily_briefing",
    "dashboard_summary",
    "dues_ageing",
    "fifo_open",
    "get_customer",
    "get_sale",
    "line_total_paise",
    "list_customers",
    "list_sales",
    "list_transactions",
    "record_payment",
    "record_udhaar",
    "reminder_text",
    "reverse_entries",
    "set_archived",
    "shop_date",
    "weekly_briefing",
]

_IST = ZoneInfo("Asia/Kolkata")


def shop_date(when: dt.datetime) -> dt.date:
    """The shop's calendar date for a server timestamp (docs/DATA_MODEL.md: business_date
    is always Asia/Kolkata). `when.date()` on a UTC time is the previous day between
    00:00 and 05:30 IST -- an opening balance once landed on yesterday's Daybook."""
    return when.astimezone(_IST).date()


# ------------------------------------------------------------------ transactions


def _add_txn(session: Session, txn: Txn) -> Txn:
    """Add a `txn` row and flush it **before** anything that references it.

    Use this in every write path rather than a bare `session.add(Txn(...))`. The flush
    is not a stylistic choice, and getting it wrong does not fail subtly:

    `ledger_line`, `sale` and `payment` all carry a composite foreign key
    `(tenant_id, txn_id) -> txn(tenant_id, id)`, and that FK is **not** deferrable --
    it is checked by PostgreSQL the instant the referencing row is inserted. Only the
    *balance* trigger (`ledger_balances`) is `DEFERRABLE INITIALLY DEFERRED`, which is
    what permits a transaction to be momentarily unbalanced; it says nothing about
    insert order.

    Ordering those INSERTs is therefore the application's job, and SQLAlchemy will not
    do it for us here. The unit of work derives its insert ordering from `relationship()`
    dependency processors, not from table-level `ForeignKeyConstraint`s, and
    `ledger/models.py` declares no relationships at all. With no dependency edge
    between the mappers, the unit of work falls back to the mapper sort key -- under
    which `LedgerLine` sorts before `Txn` -- so adding the txn and its lines and
    flushing *once* at the end deterministically inserts the lines first and trips
    `fk_ledger_line_txn` with "Key is not present in table txn". Note that
    `Base.metadata.sorted_tables` *is* correct (`txn` before `ledger_line`); that
    governs DDL, not the unit of work, so it is no help and no warning.

    Flushing the txn on its own is safe in both directions: no `ledger_line` row exists
    yet, so the deferred balance trigger has nothing queued and still fires only at
    commit, by which time the balancing lines are in.
    """
    session.add(txn)
    session.flush()
    return txn


# --------------------------------------------------------------------- customers


def _customer_balance(session: Session, tenant_id: uuid.UUID, customer_id: uuid.UUID) -> int:
    """A customer's outstanding balance, straight off the ledger.

    No cached column to drift: `SUM(amount_paise) WHERE account_kind='AR'` is the
    balance, same as docs/DATA_MODEL.md section 2.

    The `int()` is load-bearing. `SUM(bigint)` is `numeric` in PostgreSQL and
    SQLAlchemy applies no result processor for `BigInteger`, so this returns a
    `Decimal` without it -- which then reached the response models and only became an
    integer because Pydantic coerced it. Exact either way, never a float, so no money
    was ever at risk; but the money boundary should hold because this function returns
    what it says it returns, not because a downstream validator cleans up after it.
    """
    total = session.execute(
        select(func.coalesce(func.sum(LedgerLine.amount_paise), 0)).where(
            LedgerLine.tenant_id == tenant_id,
            LedgerLine.account_kind == AccountKind.AR,
            LedgerLine.party_id == customer_id,
        )
    ).scalar_one()
    return int(total)


def _require_customer(
    session: Session, tenant_id: uuid.UUID, customer_id: uuid.UUID
) -> Customer:
    customer = session.get(Customer, (tenant_id, customer_id))
    if customer is None:
        raise AppError(ErrorCode.NOT_FOUND, details={"field": "customer_id"})
    return customer


def _customer_dict(customer: Customer, balance_paise: int) -> dict[str, Any]:
    return {
        "id": customer.id,
        "name": customer.name,
        "credit_limit_paise": customer.credit_limit_paise,
        "balance_paise": balance_paise,
        "created_at": customer.created_at,
        "archived": customer.archived_at is not None,
    }


def create_customer(
    session: Session,
    settings: Settings,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None = None,
    name: str,
    phone: str | None = None,
    credit_limit_paise: int = 0,
    opening_balance_paise: int = 0,
    idempotency_key: uuid.UUID | None = None,
) -> Customer:
    """Add a customer, optionally with a starting udhaar balance.

    A positive `opening_balance_paise` means the customer owes the shop more --
    "You'll Get" -- which is a debit (+AR). The balancing leg is `OWNER_EQUITY`, the
    account the data model designs for opening balances (D-043). It used to be `SALES`,
    which made money owed from before the app existed count as that day's sales.

    Idempotency reuses `_check_idempotency`/`_record_envelope` -- the same helpers and
    the same advisory-lock pattern `record_udhaar`/`record_payment` use -- and now runs
    unconditionally, same as those two, rather than only when `opening_balance_paise !=
    0`. That used to be the one exception: a customer created with no opening balance
    posted no `txn`, and the only replay-recovery mechanism that existed (reading the
    customer back off the opening txn's AR line) had nothing to read, so a retry after
    a lost response just created a second customer with the same name every time.
    `sync_envelope.customer_id` (migration 0005) closes that gap -- it is set on every
    `CREATE_CUSTOMER` envelope, whether or not a txn was posted, and is the one
    mechanism this function uses to recover the customer a replay already created. A
    replay with the same key and the same content returns that customer rather than
    creating a second row *and*, when there is an opening balance, a second txn -- one
    check for both, because here they are one unit of work, not two.
    """
    name = name.strip()
    if not name:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "name"})

    credit_limit = ensure_paise(credit_limit_paise, field="credit_limit_paise")
    if credit_limit < 0:
        raise AppError(
            ErrorCode.VALIDATION_FAILED, details={"field": "credit_limit_paise"}
        )
    opening_balance = ensure_paise(opening_balance_paise, field="opening_balance_paise")

    phone_bidx = None
    if phone:
        try:
            normalised = security.normalise_phone(phone)
        except ValueError as exc:
            raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "phone"}) from exc
        phone_bidx = security.blind_index(normalised, settings.blind_index_key)

    if idempotency_key is None:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "idempotency_key"})
    digest = security.content_hash(
        {
            "op": "CREATE_CUSTOMER",
            "name": name,
            "phone_bidx": phone_bidx.hex() if phone_bidx else None,
            "credit_limit_paise": credit_limit,
            "opening_balance_paise": opening_balance,
        }
    )
    existing = _check_idempotency(
        session, tenant_id=tenant_id, idempotency_key=idempotency_key, digest=digest
    )
    if existing is not None:
        # existing.customer_id is always set for this envelope_type (see above),
        # whether or not an opening balance -- and therefore a txn -- was posted.
        return _require_customer(session, tenant_id, existing.customer_id)

    customer_id = uuid7()
    customer = Customer(
        tenant_id=tenant_id,
        id=customer_id,
        name=name,
        name_normalised=name.casefold(),
        phone_bidx=phone_bidx,
        credit_limit_paise=credit_limit,
    )
    session.add(customer)
    session.flush()

    txn_id: uuid.UUID | None = None
    if opening_balance != 0:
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
        session.add(
            LedgerLine(
                tenant_id=tenant_id,
                txn_id=txn_id,
                seq=1,
                account_kind=AccountKind.AR,
                party_id=customer_id,
                amount_paise=opening_balance,
            )
        )
        session.add(
            LedgerLine(
                tenant_id=tenant_id,
                txn_id=txn_id,
                seq=2,
                account_kind=AccountKind.OWNER_EQUITY,
                party_id=None,
                amount_paise=-opening_balance,
            )
        )
        session.flush()

    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.CUSTOMER_CREATED,
        actor_user_id=actor_user_id,
        target_type="customer",
        target_id=str(customer_id),
        detail={"name": name, "opening_balance_paise": opening_balance},
    )

    if actor_device_id is not None:
        _record_envelope(
            session,
            tenant_id=tenant_id,
            idempotency_key=idempotency_key,
            device_id=actor_device_id,
            envelope_type="CREATE_CUSTOMER",
            digest=digest,
            txn_id=txn_id,
            customer_id=customer_id,
        )

    return customer


def list_customers(
    session: Session, *, tenant_id: uuid.UUID, include_archived: bool = False
) -> list[dict[str, Any]]:
    """Every customer plus their live balance, in one query.

    A customer the owner took off the list (D-072) is left out only while their balance
    is zero: if an offline udhaar arrives later they are shown again, so money owed can
    never sit on a hidden khata.

    A LEFT JOIN against a per-customer balance subquery rather than one balance query
    per customer -- a kirana shop's customer list is small, but N+1 is N+1 regardless.
    """
    balances = (
        select(
            LedgerLine.party_id.label("party_id"),
            func.sum(LedgerLine.amount_paise).label("balance_paise"),
        )
        .where(
            LedgerLine.tenant_id == tenant_id,
            LedgerLine.account_kind == AccountKind.AR,
        )
        .group_by(LedgerLine.party_id)
        .subquery()
    )
    balance = func.coalesce(balances.c.balance_paise, 0)
    query = (
        select(Customer, balance)
        .outerjoin(balances, balances.c.party_id == Customer.id)
        .where(Customer.tenant_id == tenant_id)
        .order_by(Customer.name_normalised)
    )
    if not include_archived:
        query = query.where(or_(Customer.archived_at.is_(None), balance != 0))
    return [_customer_dict(customer, paise) for customer, paise in session.execute(query)]


def set_archived(
    session: Session,
    *,
    parties: list[Any],
    balances: dict[uuid.UUID, int],
    archived: bool,
    action: str,
    target_type: str,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
) -> None:
    """Take parties off their list or bring them back -- all or none (D-072). Nothing is
    deleted. Setting what is already so changes nothing, so a retry is harmless."""
    if archived:
        due = [str(p.id) for p in parties if balances[p.id] != 0]
        if due:
            raise AppError(
                ErrorCode.VALIDATION_FAILED,
                details={"field": "ids", "reason": "balance_not_zero", "ids": due},
            )
    for party in parties:
        if (party.archived_at is not None) == archived:
            continue
        party.archived_at = utcnow() if archived else None
        session.flush()
        audit.record(
            session,
            tenant_id=party.tenant_id,
            action=action,
            actor_user_id=actor_user_id,
            actor_device_id=actor_device_id,
            target_type=target_type,
            target_id=str(party.id),
            detail={"name": party.name, "archived": archived},
        )


def archive_customers(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    customer_ids: list[uuid.UUID],
    archived: bool,
) -> None:
    customers = [
        _require_customer(session, tenant_id, cid) for cid in dict.fromkeys(customer_ids)
    ]
    set_archived(
        session,
        parties=customers,
        balances={c.id: _customer_balance(session, tenant_id, c.id) for c in customers},
        archived=archived,
        action=AuditAction.CUSTOMER_ARCHIVED,
        target_type="customer",
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
    )


def get_customer(
    session: Session, *, tenant_id: uuid.UUID, customer_id: uuid.UUID
) -> dict[str, Any]:
    customer = _require_customer(session, tenant_id, customer_id)
    return _customer_dict(customer, _customer_balance(session, tenant_id, customer_id))


def fifo_open(amounts: list[int]) -> list[int]:
    """What is left of each AR amount once payments settle udhaar, oldest first (D-067).

    `amounts` are signed and oldest first: debits (+) are what the customer took, credits
    (-) what they paid. The same total comes off both sides, so the result always sums to
    the balance; a credit left over is an advance. Integer paise only.
    """
    to_settle = min(sum(a for a in amounts if a > 0), -sum(a for a in amounts if a < 0))
    left = {1: to_settle, -1: to_settle}
    result = []
    for amount in amounts:
        sign = 1 if amount > 0 else -1
        settled = min(left[sign], abs(amount))
        left[sign] -= settled
        result.append(amount - sign * settled)
    return result


def customer_ledger(
    session: Session, *, tenant_id: uuid.UUID, customer_id: uuid.UUID
) -> list[dict[str, Any]]:
    """Every txn touching this customer's AR line, oldest first, with a running total.

    Reversals (F7.6, D-064) are listed too, so the history stays complete: an entry that
    was taken back carries who took it back, when and why, and its reversal names the
    entry it reverses. `reversible` says whether the owner may still take an entry back.
    The app hides both by default; the balance is the ledger's either way.

    `open_paise` is what is still unsettled of an entry (FIFO, as in `dues_ageing`), and
    `settled` is true once nothing is left of it: the app then hides the entry too
    (D-073). The open parts always sum to the balance.
    """
    _require_customer(session, tenant_id, customer_id)

    rows = session.execute(
        select(
            Txn.id,
            Txn.kind,
            Txn.note,
            Txn.occurred_at,
            Txn.recorded_at,
            Txn.business_date,
            Txn.reverses_txn_id,
            Txn.actor_user_id,
            LedgerLine.amount_paise,
        )
        .join(
            Txn,
            (Txn.tenant_id == LedgerLine.tenant_id) & (Txn.id == LedgerLine.txn_id),
        )
        .where(
            LedgerLine.tenant_id == tenant_id,
            LedgerLine.account_kind == AccountKind.AR,
            LedgerLine.party_id == customer_id,
        )
        .order_by(Txn.recorded_at)
    ).all()

    facts = _reversal_facts(session, tenant_id, list({row.id for row in rows}))
    reversal_of = {row.reverses_txn_id: row for row in rows if row.reverses_txn_id}
    actor_ids = {row.actor_user_id for row in reversal_of.values()}
    names: dict[uuid.UUID, str] = dict(
        session.execute(
            select(AppUser.id, AppUser.display_name).where(
                AppUser.tenant_id == tenant_id, AppUser.id.in_(actor_ids)
            )
        ).all()
    ) if actor_ids else {}

    # Taken-back entries and their reversals net to nothing and settle nothing.
    standing = sorted(
        (r for r in rows if r.reverses_txn_id is None and r.id not in reversal_of),
        key=lambda r: (r.business_date, r.recorded_at, r.id),
    )
    still_open = fifo_open([int(r.amount_paise) for r in standing])
    open_by_txn = {r.id: left for r, left in zip(standing, still_open, strict=True)}

    running = 0
    entries: list[dict[str, Any]] = []
    for row in rows:
        running += row.amount_paise
        reversal = reversal_of.get(row.id)
        entries.append(
            {
                "txn_id": row.id,
                "kind": row.kind,
                "amount_paise": row.amount_paise,
                "note": row.note,
                "occurred_at": row.occurred_at,
                "recorded_at": row.recorded_at,
                "running_balance_paise": running,
                "open_paise": open_by_txn.get(row.id, 0),
                "settled": open_by_txn.get(row.id) == 0,
                "reverses_txn_id": row.reverses_txn_id,
                "reversed_by_txn_id": reversal.id if reversal else None,
                "reversed_at": reversal.recorded_at if reversal else None,
                "reversed_by_name": names.get(reversal.actor_user_id) if reversal else None,
                "reversal_reason": reversal.note if reversal else None,
                "reversible": reversal is None
                and row.id not in facts.reversed_by
                and _why_not_reversible(row.id, row.kind, customer_id, facts) is None,
            }
        )
    return entries


# ------------------------------------------------------------------- idempotency

# Arbitrary but fixed, and deliberately *not* audit/service.py's `_LOCK_NAMESPACE`:
# a two-argument advisory lock is identified by the (namespace, key) pair, so a
# separate namespace is what stops a folded idempotency key colliding with a folded
# tenant id and serialising two unrelated things against each other.
_IDEMPOTENCY_LOCK_NAMESPACE = 0x4C45_4447  # "LEDG"


def _lock_idempotency_key(
    session: Session, *, tenant_id: uuid.UUID, idempotency_key: uuid.UUID
) -> None:
    """Serialise everything this transaction does under one (tenant, key) pair.

    Advisory locks take int4/int8, so the two uuids are folded down with SHA-256
    (cheap, and it mixes both uuids' bits -- slicing the key's own bytes would make
    two keys sharing a prefix collide needlessly). A collision between two genuinely
    different keys would only mean they briefly serialise against each other, never a
    correctness problem -- the same trade `audit/service.py:_lock_tenant` makes.
    """
    folded = hashlib.sha256(tenant_id.bytes + idempotency_key.bytes).digest()
    key = int.from_bytes(folded[:4], "big") & 0x7FFF_FFFF
    session.execute(
        text("SELECT pg_advisory_xact_lock(:ns, :key)"),
        {"ns": _IDEMPOTENCY_LOCK_NAMESPACE, "key": key},
    )


def _check_idempotency(
    session: Session, *, tenant_id: uuid.UUID, idempotency_key: uuid.UUID, digest: bytes
) -> SyncEnvelope | None:
    """Look up a previous attempt with this key, under a lock on that key.

    Returns the stored envelope on an exact replay (caller returns its result without
    writing anything new); raises IDEMPOTENCY_CONFLICT on a divergent one; returns None
    when this is genuinely new -- and in that last case the caller goes on to post a
    whole `txn` + `sale`/`payment` + `ledger_line` set and only then insert the
    envelope. That gap is why this function takes a lock at all.

    **The race.** Unlocked, this was a check-then-insert: two requests carrying the
    same `idempotency_key` could both read "no envelope", both post a complete
    transaction, and collide only at the very end on `sync_envelope`'s primary key.
    The loser's whole transaction did roll back on that IntegrityError, so the money
    was *probably* still right -- but by accident, and the shopkeeper got an unhandled
    database error instead of a clean 409. Measured, the accident has a name: the
    per-tenant advisory lock `audit.record()` takes for the audit chain happens to
    serialise the two transactions' tails, so the loser reliably reached the envelope
    insert only after the winner had committed. That is a lock taken for an unrelated
    reason, by a module this one merely calls; relying on it would mean the ledger's
    idempotency silently breaks the day the audit chain stops needing a lock.

    **Why a `FOR UPDATE` alone is not the fix here**, although it is exactly the fix
    in `auth/service.py:refresh_tokens()` and `verify_otp()`: those two contend over a
    row that already exists (the presented refresh token, the issued OTP request), so
    `SELECT ... FOR UPDATE` has something to lock. Here, on the first attempt, the
    `sync_envelope` row does not exist yet. PostgreSQL has no predicate or gap locking
    under READ COMMITTED, so a locking read that matches no row locks nothing and
    blocks nobody: both requests would still sail past "no envelope". The lock has to
    be on the *key*, not on a row.

    **Why this lock is correct under READ COMMITTED.** `pg_advisory_xact_lock` is held
    on the (namespace, key) pair whether or not any row exists, and is released
    automatically when this transaction commits or rolls back -- there is no unlock
    path to forget on an error. The second request therefore blocks *inside* this
    function, before it has written anything. When the first transaction ends and the
    second unblocks, the `SELECT` below runs as a new statement, and READ COMMITTED
    gives every statement a fresh snapshot -- so the second request reads the first
    one's *committed* envelope, not the snapshot its own transaction began with. That
    is the same property `refresh_tokens()` relies on, and it is what makes the two
    outcomes exactly right: if the winner committed, the loser finds the envelope and
    returns the stored result (or 409 on a divergent hash) without posting anything;
    if the winner rolled back, there is genuinely no envelope and nothing was
    recorded, so the loser posts normally.

    No row lock on the envelope (F7.1, D-054): an envelope is append-only -- the
    application role has SELECT and INSERT on `sync_envelope` and nothing else -- so the
    `content_hash` we compare and the `txn_id` we return cannot change underneath us
    once read. The advisory lock above is what serialises two requests with the same
    key. (A `FOR UPDATE` here once did this job; it needed the UPDATE privilege, which
    would also have let a bug rewrite an envelope's hash.)

    **Lock ordering.** `record_udhaar`/`record_payment` take this lock here, before
    their first `audit.record()` call takes `audit/service.py`'s per-tenant lock, and
    nothing anywhere takes those two in the opposite order -- so the pair cannot
    deadlock.

    One honest limit, unchanged by this fix: an envelope is only written when the
    caller passes an `actor_device_id` (`sync_envelope.device_id` is NOT NULL), so a
    device-less server-side call records no idempotency key and has nothing to replay
    against. It still takes the lock; there is simply nothing for it to find.
    """
    _lock_idempotency_key(session, tenant_id=tenant_id, idempotency_key=idempotency_key)

    existing = session.get(SyncEnvelope, (tenant_id, idempotency_key))
    if existing is None:
        return None
    if existing.content_hash != digest:
        raise AppError(ErrorCode.IDEMPOTENCY_CONFLICT)
    return existing


def _record_envelope(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    idempotency_key: uuid.UUID,
    device_id: uuid.UUID,
    envelope_type: str,
    digest: bytes,
    txn_id: uuid.UUID | None,
    customer_id: uuid.UUID | None = None,
    product_id: uuid.UUID | None = None,
    supplier_id: uuid.UUID | None = None,
) -> None:
    """Record that this key has been handled. The last line of defence, not the first.

    `_check_idempotency`'s lock is what actually prevents two concurrent requests
    reaching this insert with the same key. If one ever does anyway -- a key written by
    some future code path that does not take that lock -- the primary key still stops
    it, and this turns the resulting `IntegrityError` into a clean
    `IDEMPOTENCY_CONFLICT` (409) instead of the unhandled database error the caller
    used to get. The failed flush poisons the transaction, so nothing more is attempted
    on this session: the caller's session wrapper rolls the whole thing back, which is
    precisely the outcome we want -- not one paisa of this duplicate posting survives.

    `txn_id` is `None` for a zero-opening-balance `create_customer` call -- no txn is
    posted, so there is nothing to record. `customer_id` is set only by
    `create_customer`; `record_udhaar`/`record_payment` post against a customer that
    already exists and leave it `None`.
    """
    session.add(
        SyncEnvelope(
            tenant_id=tenant_id,
            idempotency_key=idempotency_key,
            device_id=device_id,
            envelope_type=envelope_type,
            content_hash=digest,
            result=EnvelopeResult.ACCEPTED,
            txn_id=txn_id,
            customer_id=customer_id,
            product_id=product_id,
            supplier_id=supplier_id,
        )
    )
    try:
        session.flush()
    except IntegrityError as exc:
        raise AppError(ErrorCode.IDEMPOTENCY_CONFLICT) from exc


# -------------------------------------------------------------------- postings


def record_udhaar(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    customer_id: uuid.UUID,
    amount_paise: int,
    note: str | None,
    occurred_at: dt.datetime,
    business_date: dt.date,
    idempotency_key: uuid.UUID,
) -> dict[str, Any]:
    """Record udhaar (credit sale) against a customer.

    Postings: `+AR(customer)`, `-SALES`. `occurred_at`/`business_date` are taken from
    the client as given and never recomputed or rejected server-side -- CLAUDE.md's
    hard-won detail on device time.
    """
    amount = ensure_paise(amount_paise, field="amount_paise")
    if amount <= 0:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "amount_paise"})

    _require_customer(session, tenant_id, customer_id)

    digest = security.content_hash(
        {
            "op": "RECORD_UDHAAR",
            "customer_id": str(customer_id),
            "amount_paise": amount,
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
            "new_balance_paise": _customer_balance(session, tenant_id, customer_id),
        }

    txn_id = uuid7()
    _add_txn(
        session,
        Txn(
            tenant_id=tenant_id,
            id=txn_id,
            kind=TxnKind.SALE,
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
        Sale(
            tenant_id=tenant_id,
            txn_id=txn_id,
            customer_id=customer_id,
            total_paise=amount,
            settlement=SaleSettlement.CREDIT,
            cash_paise=0,
            digital_paise=0,
            credit_paise=amount,
            profile_version=shop_profile.current_version(session, tenant_id=tenant_id),
        )
    )
    session.add(
        LedgerLine(
            tenant_id=tenant_id,
            txn_id=txn_id,
            seq=1,
            account_kind=AccountKind.AR,
            party_id=customer_id,
            amount_paise=amount,
        )
    )
    session.add(
        LedgerLine(
            tenant_id=tenant_id,
            txn_id=txn_id,
            seq=2,
            account_kind=AccountKind.SALES,
            party_id=None,
            amount_paise=-amount,
        )
    )
    session.flush()

    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.UDHAAR_RECORDED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="txn",
        target_id=str(txn_id),
        detail={"customer_id": str(customer_id), "amount_paise": amount},
    )

    if actor_device_id is not None:
        _record_envelope(
            session,
            tenant_id=tenant_id,
            idempotency_key=idempotency_key,
            device_id=actor_device_id,
            envelope_type="UDHAAR",
            digest=digest,
            txn_id=txn_id,
        )

    return {
        "txn_id": txn_id,
        "new_balance_paise": _customer_balance(session, tenant_id, customer_id),
    }


def record_payment(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    customer_id: uuid.UUID,
    amount_paise: int,
    method: str,
    note: str | None,
    occurred_at: dt.datetime,
    business_date: dt.date,
    idempotency_key: uuid.UUID,
) -> dict[str, Any]:
    """Record a payment received from a customer, reducing their AR balance.

    Postings: `+CASH` or `+DIGITAL` (per `method`), `-AR(customer)`. Allocation to a
    specific sale is out of scope for this slice (decision D-034 is about *which* bill
    a payment settles; this slice has no `payment_allocation` table at all) -- the
    whole amount simply reduces the customer's running balance.
    """
    amount = ensure_paise(amount_paise, field="amount_paise")
    if amount <= 0:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "amount_paise"})
    if method not in PaymentMethod.ALL:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "method"})

    _require_customer(session, tenant_id, customer_id)

    digest = security.content_hash(
        {
            "op": "RECORD_PAYMENT",
            "customer_id": str(customer_id),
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
            "new_balance_paise": _customer_balance(session, tenant_id, customer_id),
        }

    txn_id = uuid7()
    _add_txn(
        session,
        Txn(
            tenant_id=tenant_id,
            id=txn_id,
            kind=TxnKind.PAYMENT_IN,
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
        Payment(
            tenant_id=tenant_id,
            txn_id=txn_id,
            party_type=PartyType.CUSTOMER,
            party_id=customer_id,
            direction=PaymentDirection.IN,
            amount_paise=amount,
            method=method,
        )
    )
    session.add(
        LedgerLine(
            tenant_id=tenant_id,
            txn_id=txn_id,
            seq=1,
            account_kind=(
                AccountKind.CASH if method == PaymentMethod.CASH else AccountKind.DIGITAL
            ),
            party_id=None,
            amount_paise=amount,
        )
    )
    session.add(
        LedgerLine(
            tenant_id=tenant_id,
            txn_id=txn_id,
            seq=2,
            account_kind=AccountKind.AR,
            party_id=customer_id,
            amount_paise=-amount,
        )
    )
    session.flush()

    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.PAYMENT_RECORDED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="txn",
        target_id=str(txn_id),
        detail={"customer_id": str(customer_id), "amount_paise": amount, "method": method},
    )

    if actor_device_id is not None:
        _record_envelope(
            session,
            tenant_id=tenant_id,
            idempotency_key=idempotency_key,
            device_id=actor_device_id,
            envelope_type="PAYMENT_IN",
            digest=digest,
            txn_id=txn_id,
        )

    return {
        "txn_id": txn_id,
        "new_balance_paise": _customer_balance(session, tenant_id, customer_id),
    }


# --------------------------------------------------------------- reversals (F7.6)

MAX_REVERSALS = 50
MAX_REVERSAL_REASON = 200

# Separate from the idempotency, bill and audit namespaces. Lock order on this path is
# idempotency -> each entry (sorted) -> audit, and nothing takes them in another order.
_REVERSAL_LOCK_NAMESPACE = 0x5245_5653  # "REVS"

# The khata entries the owner may take back (D-064), by the accounts their lines may
# touch: plain udhaar, a payment received, a customer's opening balance. An itemised bill
# moves stock and is undone by a return (F8), never here.
_REVERSIBLE_ACCOUNTS: dict[str, frozenset[str]] = {
    TxnKind.SALE: frozenset({AccountKind.AR, AccountKind.SALES}),
    TxnKind.PAYMENT_IN: frozenset({AccountKind.AR, AccountKind.CASH, AccountKind.DIGITAL}),
    TxnKind.OPENING: frozenset({AccountKind.AR, AccountKind.OWNER_EQUITY}),
}


@dataclass
class _ReversalFacts:
    lines: dict[uuid.UUID, list[LedgerLine]] = field(default_factory=dict)
    sales: dict[uuid.UUID, Sale] = field(default_factory=dict)
    payments: dict[uuid.UUID, Payment] = field(default_factory=dict)
    itemised: set[uuid.UUID] = field(default_factory=set)
    moved_stock: set[uuid.UUID] = field(default_factory=set)
    # original txn id -> the id of the REVERSAL that takes it back
    reversed_by: dict[uuid.UUID, uuid.UUID] = field(default_factory=dict)


def _reversal_facts(
    session: Session, tenant_id: uuid.UUID, txn_ids: list[uuid.UUID]
) -> _ReversalFacts:
    """Everything needed to judge whether these entries can be taken back, in a fixed
    handful of queries however many entries there are."""
    facts = _ReversalFacts(lines={i: [] for i in txn_ids})
    if not txn_ids:
        return facts
    for line in session.execute(
        select(LedgerLine)
        .where(LedgerLine.tenant_id == tenant_id, LedgerLine.txn_id.in_(txn_ids))
        .order_by(LedgerLine.txn_id, LedgerLine.seq)
    ).scalars():
        facts.lines[line.txn_id].append(line)
    facts.sales = {
        s.txn_id: s
        for s in session.execute(
            select(Sale).where(Sale.tenant_id == tenant_id, Sale.txn_id.in_(txn_ids))
        ).scalars()
    }
    facts.payments = {
        p.txn_id: p
        for p in session.execute(
            select(Payment).where(Payment.tenant_id == tenant_id, Payment.txn_id.in_(txn_ids))
        ).scalars()
    }
    facts.itemised = set(
        session.execute(
            select(SaleLine.txn_id).where(
                SaleLine.tenant_id == tenant_id, SaleLine.txn_id.in_(txn_ids)
            )
        ).scalars()
    )
    facts.moved_stock = set(
        session.execute(
            select(StockMovement.txn_id).where(
                StockMovement.tenant_id == tenant_id, StockMovement.txn_id.in_(txn_ids)
            )
        ).scalars()
    )
    facts.reversed_by = {
        original: reversal
        for reversal, original in session.execute(
            select(Txn.id, Txn.reverses_txn_id).where(
                Txn.tenant_id == tenant_id, Txn.reverses_txn_id.in_(txn_ids)
            )
        ).all()
    }
    return facts


def _why_not_reversible(
    txn_id: uuid.UUID, kind: str, customer_id: uuid.UUID, facts: _ReversalFacts
) -> str | None:
    """None when the owner may take this entry back from this customer's khata; else a
    short reason code. "Already taken back" is checked separately (ALREADY_REVERSED)."""
    allowed = _REVERSIBLE_ACCOUNTS.get(kind)
    if allowed is None:
        return "kind"
    lines = facts.lines.get(txn_id, [])
    ar = [ln for ln in lines if ln.account_kind == AccountKind.AR]
    if not ar or any(ln.party_id != customer_id for ln in ar):
        return "other_customer"
    if any(ln.account_kind not in allowed for ln in lines):
        return "accounts"
    if kind == TxnKind.SALE:
        sale = facts.sales.get(txn_id)
        if sale is None or sale.customer_id != customer_id:
            return "other_customer"
        if (
            sale.has_lines
            or sale.bill_number is not None
            or txn_id in facts.itemised
            or txn_id in facts.moved_stock
            or sale.cash_paise
            or sale.digital_paise
            or sale.discount_paise
        ):
            return "itemised_bill"
    if kind == TxnKind.PAYMENT_IN:
        payment = facts.payments.get(txn_id)
        if payment is None or payment.party_id != customer_id:
            return "other_customer"
    return None


def _lock_entry(session: Session, *, tenant_id: uuid.UUID, txn_id: uuid.UUID) -> None:
    """Serialise everything that would take back this one entry.

    The app role cannot `SELECT ... FOR UPDATE` an append-only `txn` row (that needs the
    UPDATE grant it deliberately lacks, F7.1), so the lock is on the entry's id, as for
    idempotency keys. The second of two concurrent requests waits here, then reads the
    first one's committed reversal and gets ALREADY_REVERSED; `uq_txn_reverses` is the
    last line of defence behind this.
    """
    folded = hashlib.sha256(tenant_id.bytes + txn_id.bytes).digest()
    key = int.from_bytes(folded[:4], "big") & 0x7FFF_FFFF
    session.execute(
        text("SELECT pg_advisory_xact_lock(:ns, :key)"),
        {"ns": _REVERSAL_LOCK_NAMESPACE, "key": key},
    )


def _reversal_result(
    session: Session, *, tenant_id: uuid.UUID, customer_id: uuid.UUID, txn_ids: list[uuid.UUID]
) -> dict[str, Any]:
    reversed_by = _reversal_facts(session, tenant_id, txn_ids).reversed_by
    return {
        "reversals": [
            {"txn_id": i, "reversal_txn_id": reversed_by[i]}
            for i in txn_ids
            if i in reversed_by
        ],
        "new_balance_paise": _customer_balance(session, tenant_id, customer_id),
    }


def reverse_entries(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    customer_id: uuid.UUID,
    txn_ids: list[uuid.UUID],
    reason: str | None,
    occurred_at: dt.datetime,
    business_date: dt.date,
    idempotency_key: uuid.UUID,
) -> dict[str, Any]:
    """Take back one or more of a customer's khata entries (F7.6, owner, D-064).

    Nothing is edited or deleted (rule 3). Each entry gets a new `REVERSAL` txn linked by
    `reverses_txn_id` whose lines are its lines with the sign flipped, so every balance
    -- the customer's khata, cash, sales -- returns exactly to what it was without it.
    The database checks that mirror, one reversal per entry, and the owner role
    (migration 0016); this function checks which entries may be taken back at all.

    All or nothing: one entry that is missing, already taken back, someone else's or not
    a plain khata entry refuses the whole request and nothing is written.
    """
    if not 1 <= len(txn_ids) <= MAX_REVERSALS or len(set(txn_ids)) != len(txn_ids):
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "txn_ids"})
    reason = (reason or "").strip() or None
    if reason is not None and len(reason) > MAX_REVERSAL_REASON:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "reason"})

    _require_customer(session, tenant_id, customer_id)

    digest = security.content_hash(
        {
            "op": "REVERSE_ENTRIES",
            "customer_id": str(customer_id),
            "txn_ids": sorted(str(i) for i in txn_ids),
            "reason": reason,
            "occurred_at": occurred_at.isoformat(),
            "business_date": business_date.isoformat(),
        }
    )
    existing = _check_idempotency(
        session, tenant_id=tenant_id, idempotency_key=idempotency_key, digest=digest
    )
    if existing is not None:
        return _reversal_result(
            session, tenant_id=tenant_id, customer_id=customer_id, txn_ids=txn_ids
        )

    # Sorted, so two overlapping requests take their locks in the same order.
    for txn_id in sorted(txn_ids):
        _lock_entry(session, tenant_id=tenant_id, txn_id=txn_id)

    txns = {
        t.id: t
        for t in session.execute(
            select(Txn).where(Txn.tenant_id == tenant_id, Txn.id.in_(txn_ids))
        ).scalars()
    }
    missing = [str(i) for i in txn_ids if i not in txns]
    if missing:
        raise AppError(ErrorCode.NOT_FOUND, details={"field": "txn_ids", "txn_ids": missing})
    facts = _reversal_facts(session, tenant_id, txn_ids)
    already = [str(i) for i in txn_ids if i in facts.reversed_by]
    if already:
        raise AppError(ErrorCode.ALREADY_REVERSED, details={"txn_ids": already})
    for txn_id in txn_ids:
        why = _why_not_reversible(txn_id, txns[txn_id].kind, customer_id, facts)
        if why is not None:
            raise AppError(
                ErrorCode.VALIDATION_FAILED,
                details={"reason": "not_reversible", "txn_id": str(txn_id), "why": why},
            )

    results: list[dict[str, uuid.UUID]] = []
    for txn_id in txn_ids:
        original = txns[txn_id]
        reversal_id = uuid7()
        try:
            _add_txn(
                session,
                Txn(
                    tenant_id=tenant_id,
                    id=reversal_id,
                    kind=TxnKind.REVERSAL,
                    occurred_at=occurred_at,
                    business_date=business_date,
                    actor_user_id=actor_user_id,
                    actor_device_id=actor_device_id,
                    source=TxnSource.MANUAL,
                    reverses_txn_id=txn_id,
                    note=reason,
                    content_hash=security.content_hash(
                        {"op": "REVERSAL", "of": str(txn_id), "request": digest.hex()}
                    ),
                ),
            )
        except IntegrityError as exc:  # uq_txn_reverses: taken back meanwhile
            raise AppError(
                ErrorCode.ALREADY_REVERSED, details={"txn_ids": [str(txn_id)]}
            ) from exc
        for seq, line in enumerate(facts.lines[txn_id], start=1):
            session.add(
                LedgerLine(
                    tenant_id=tenant_id,
                    txn_id=reversal_id,
                    seq=seq,
                    account_kind=line.account_kind,
                    party_id=line.party_id,
                    supplier_id=line.supplier_id,
                    amount_paise=-line.amount_paise,
                )
            )
        session.flush()
        audit.record(
            session,
            tenant_id=tenant_id,
            action=AuditAction.ENTRY_REVERSED,
            actor_user_id=actor_user_id,
            actor_device_id=actor_device_id,
            target_type="txn",
            target_id=str(txn_id),
            detail={
                "reversal_txn_id": str(reversal_id),
                "customer_id": str(customer_id),
                "kind": original.kind,
                "amount_paise": sum(
                    ln.amount_paise
                    for ln in facts.lines[txn_id]
                    if ln.account_kind == AccountKind.AR
                ),
                "reason": reason,
            },
        )
        results.append({"txn_id": txn_id, "reversal_txn_id": reversal_id})

    if actor_device_id is not None:
        _record_envelope(
            session,
            tenant_id=tenant_id,
            idempotency_key=idempotency_key,
            device_id=actor_device_id,
            envelope_type="REVERSAL",
            digest=digest,
            txn_id=results[0]["reversal_txn_id"],
            customer_id=customer_id,
        )

    return {
        "reversals": results,
        "new_balance_paise": _customer_balance(session, tenant_id, customer_id),
    }


def _counts_in_day_views() -> ColumnElement[bool]:
    """A `txn` that day views (Daybook, sales list, dashboard) show: not a reversal, and
    not taken back (D-064). The owner chose that a taken-back entry disappears as if it
    had never been written; the pair stays in the ledger, in the customer's khata (behind
    "Hatayi gayi entries dikhayein") and in the audit log."""
    reversal = aliased(Txn)
    return and_(
        Txn.kind != TxnKind.REVERSAL,
        ~exists().where(
            reversal.tenant_id == Txn.tenant_id, reversal.reverses_txn_id == Txn.id
        ),
    )


# ------------------------------------------------------------------------- sales

# Bill numbers are allocated under their own advisory lock, in a namespace separate
# from the idempotency and audit locks. Lock order on the sale path is always
# idempotency -> bill -> audit, and nothing takes them in another order.
_BILL_LOCK_NAMESPACE = 0x4249_4C4C  # "BILL"

MAX_SALE_LINES = 100
MAX_DESCRIPTION = 200
MAX_UNIT = 16


def line_total_paise(qty_base: Decimal, unit_price_paise: int) -> int:
    """`qty x unit price`, rounded half-up to the paisa at the line.

    docs/DATA_MODEL.md: "Half-up, at the line ... in integer arithmetic." `qty_base`
    has at most three decimal places, so the product is exact before the single
    rounding step; no float is ever involved.
    """
    with localcontext() as ctx:
        ctx.prec = 40
        exact = qty_base * Decimal(unit_price_paise)
        return int(exact.quantize(Decimal(1), rounding=ROUND_HALF_UP))


def _sale_paise(value: object, *, field: str) -> int:
    """A non-negative integer paise amount on the sale path, or a clean 422.

    `ensure_paise` raises `MoneyError`, which is not an `AppError`: let through, a
    float or an out-of-range value from a non-HTTP caller would surface as a 500
    rather than as the validation failure it is.
    """
    try:
        amount = ensure_paise(value, field=field)
    except MoneyError as exc:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": field}) from exc
    if amount < 0:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": field})
    return amount


def _normalise_lines(lines: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Validate client lines and compute each line total on the server."""
    if not lines:
        raise AppError(
            ErrorCode.VALIDATION_FAILED, details={"field": "lines", "reason": "empty"}
        )
    if len(lines) > MAX_SALE_LINES:
        raise AppError(
            ErrorCode.VALIDATION_FAILED, details={"field": "lines", "reason": "too_many"}
        )

    normalised: list[dict[str, Any]] = []
    for index, line in enumerate(lines):
        description = str(line.get("description") or "").strip()
        if not description or len(description) > MAX_DESCRIPTION:
            raise AppError(
                ErrorCode.VALIDATION_FAILED, details={"field": f"lines[{index}].description"}
            )
        try:
            qty = ensure_quantity(line.get("qty_base"), field=f"lines[{index}].qty_base")
        except QuantityError as exc:
            raise AppError(
                ErrorCode.VALIDATION_FAILED, details={"field": f"lines[{index}].qty_base"}
            ) from exc
        if qty <= 0:
            raise AppError(
                ErrorCode.VALIDATION_FAILED, details={"field": f"lines[{index}].qty_base"}
            )
        unit = line.get("unit")
        unit = str(unit).strip() if unit else None
        if unit and len(unit) > MAX_UNIT:
            raise AppError(
                ErrorCode.VALIDATION_FAILED, details={"field": f"lines[{index}].unit"}
            )
        price_field = f"lines[{index}].unit_price_paise"
        price = _sale_paise(line.get("unit_price_paise"), field=price_field)
        total = line_total_paise(qty, price)
        if total > MAX_PAISE:
            # qty x price can exceed BIGINT even when both inputs are in range.
            raise AppError(
                ErrorCode.VALIDATION_FAILED,
                details={"field": f"lines[{index}]", "reason": "line_total_out_of_range"},
            )
        product_id = line.get("product_id")
        if product_id is not None and not isinstance(product_id, uuid.UUID):
            try:
                product_id = uuid.UUID(str(product_id))
            except ValueError as exc:
                raise AppError(
                    ErrorCode.VALIDATION_FAILED,
                    details={"field": f"lines[{index}].product_id"},
                ) from exc
        normalised.append(
            {
                "description": description,
                "qty_base": qty,
                "unit": unit or None,
                "unit_price_paise": price,
                "line_total_paise": total,
                "product_id": product_id,
            }
        )
    return normalised


def _resolve_sale_products(
    session: Session, *, tenant_id: uuid.UUID, lines: list[dict[str, Any]]
) -> None:
    """Check each item-linked line against its item, and take the item's unit.

    Runs after the idempotency check, so a retry of a sale that already committed replays
    even if the item was archived since. The quantity is in the item's own unit (D-049), so
    a line that names a different unit is refused rather than silently re-meant.
    """
    for index, line in enumerate(lines):
        if line["product_id"] is None:
            continue
        product = session.get(Product, (tenant_id, line["product_id"]))
        if product is None:
            # Another shop's item is simply not found (RLS).
            raise AppError(
                ErrorCode.NOT_FOUND, details={"field": f"lines[{index}].product_id"}
            )
        if product.archived_at is not None:
            raise AppError(
                ErrorCode.VALIDATION_FAILED,
                details={"field": f"lines[{index}].product_id", "reason": "archived"},
            )
        if line["unit"] is not None and line["unit"] != (product.unit or None):
            raise AppError(
                ErrorCode.VALIDATION_FAILED,
                details={"field": f"lines[{index}].unit", "reason": "unit_mismatch"},
            )
        line["unit"] = product.unit or None


def _next_bill_number(session: Session, *, tenant_id: uuid.UUID, prefix: str) -> str:
    """The next `"<prefix>-<n>"` for this shop, serialised per (shop, prefix).

    Without the lock, two concurrent sales from the same device would both read the
    same maximum and collide on `uq_sale_bill_number` -- an unhandled error instead of
    two bills. The lock is transaction-scoped, so it is released at commit or rollback
    with no unlock path to forget.
    """
    folded = hashlib.sha256(tenant_id.bytes + prefix.encode("utf-8")).digest()
    key = int.from_bytes(folded[:4], "big") & 0x7FFF_FFFF
    session.execute(
        text("SELECT pg_advisory_xact_lock(:ns, :key)"),
        {"ns": _BILL_LOCK_NAMESPACE, "key": key},
    )
    highest = session.execute(
        select(
            func.max(
                cast(func.split_part(Sale.bill_number, "-", 2), Integer)
            )
        ).where(
            Sale.tenant_id == tenant_id,
            Sale.bill_number.like(f"{prefix}-%"),
        )
    ).scalar_one()
    return f"{prefix}-{int(highest or 0) + 1}"


def _settlement(cash: int, digital: int, credit: int) -> str:
    parts = [
        kind
        for kind, amount in (
            (SaleSettlement.CASH, cash),
            (SaleSettlement.DIGITAL, digital),
            (SaleSettlement.CREDIT, credit),
        )
        if amount > 0
    ]
    return parts[0] if len(parts) == 1 else SaleSettlement.SPLIT


def create_sale(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    customer_id: uuid.UUID | None,
    lines: list[dict[str, Any]],
    discount_paise: int,
    cash_paise: int,
    digital_paise: int,
    note: str | None,
    occurred_at: dt.datetime,
    business_date: dt.date,
    idempotency_key: uuid.UUID,
) -> dict[str, Any]:
    """Record an itemised bill as ONE `SALE` txn with a split settlement (D-043).

    Every amount is computed here from the client's quantities and unit prices -- line
    totals (half-up at the line), subtotal, total, and the credit part (`total -
    received`). The client proposes; it never supplies a total this function trusts.

    Postings (debits positive, credits negative, summing to zero):
    `+CASH cash`, `+DIGITAL digital`, `+AR(customer) credit`, `+DISCOUNT discount`,
    `-SALES subtotal`. So SALES carries the gross value sold and DISCOUNT the contra,
    and the deferred `ledger_balances` trigger still proves it balances at commit.
    """
    discount = _sale_paise(discount_paise, field="discount_paise")
    cash = _sale_paise(cash_paise, field="cash_paise")
    digital = _sale_paise(digital_paise, field="digital_paise")
    if note is not None:
        note = note.strip() or None

    normalised = _normalise_lines(lines)
    subtotal = sum(line["line_total_paise"] for line in normalised)
    if subtotal > MAX_PAISE:
        raise AppError(
            ErrorCode.VALIDATION_FAILED,
            details={"field": "lines", "reason": "subtotal_out_of_range"},
        )
    if discount > subtotal:
        raise AppError(
            ErrorCode.VALIDATION_FAILED,
            details={"field": "discount_paise", "reason": "exceeds_subtotal"},
        )
    total = subtotal - discount
    if total <= 0:
        raise AppError(
            ErrorCode.VALIDATION_FAILED, details={"field": "lines", "reason": "zero_total"}
        )
    if cash + digital > total:
        raise AppError(
            ErrorCode.VALIDATION_FAILED,
            details={"field": "cash_paise", "reason": "received_exceeds_total"},
        )
    credit = total - cash - digital

    if customer_id is not None:
        _require_customer(session, tenant_id, customer_id)
    elif credit > 0:
        # Udhaar with nobody to owe it is not a sale the ledger can represent.
        raise AppError(
            ErrorCode.VALIDATION_FAILED,
            details={"field": "customer_id", "reason": "credit_requires_customer"},
        )
    if actor_device_id is None:
        # The bill number is the device's prefix plus a counter, so a bill needs one.
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "device"})

    digest = security.content_hash(
        {
            "op": "CREATE_SALE",
            "customer_id": str(customer_id) if customer_id else None,
            "lines": [
                {
                    "description": line["description"],
                    "qty_base": str(line["qty_base"]),
                    "unit": line["unit"],
                    "unit_price_paise": line["unit_price_paise"],
                    # Only when present, so a line without an item hashes exactly as it
                    # did before F3 and an older request still replays.
                    **(
                        {"product_id": str(line["product_id"])}
                        if line["product_id"] is not None
                        else {}
                    ),
                }
                for line in normalised
            ],
            "discount_paise": discount,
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
        return get_sale(session, tenant_id=tenant_id, txn_id=existing.txn_id)

    _resolve_sale_products(session, tenant_id=tenant_id, lines=normalised)

    device = session.get(Device, (tenant_id, actor_device_id))
    if device is None:
        raise AppError(ErrorCode.DEVICE_UNKNOWN)
    bill_number = _next_bill_number(session, tenant_id=tenant_id, prefix=device.seq_prefix)

    txn_id = uuid7()
    _add_txn(
        session,
        Txn(
            tenant_id=tenant_id,
            id=txn_id,
            kind=TxnKind.SALE,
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
        Sale(
            tenant_id=tenant_id,
            txn_id=txn_id,
            customer_id=customer_id,
            total_paise=total,
            settlement=_settlement(cash, digital, credit),
            cash_paise=cash,
            digital_paise=digital,
            credit_paise=credit,
            discount_paise=discount,
            bill_number=bill_number,
            has_lines=True,
            # The business details this bill is issued under, frozen with it (F6, D-052).
            profile_version=shop_profile.current_version(session, tenant_id=tenant_id),
        )
    )
    # `sale` must exist before its lines (non-deferrable FK), same reason as _add_txn.
    session.flush()

    # Cost each item-linked line at weighted average (F4, D-050) -- before its row is
    # written, because sale_line is append-only. Uncosted units go first; a line that
    # draws on any of them keeps cost UNKNOWN (out of profit coverage), and COGS is posted
    # only for units drawn from the costed pool, so INVENTORY always equals the pool.
    states = costing.lock_states(
        session,
        tenant_id=tenant_id,
        product_ids=[ln["product_id"] for ln in normalised if ln["product_id"] is not None],
    )
    total_cogs = 0
    for line in normalised:
        line["cogs_paise"] = None
        line["cost_basis"] = CostBasis.UNKNOWN
        if line["product_id"] is None:
            continue
        issued = costing.issue(states[line["product_id"]], line["qty_base"])
        total_cogs += issued.cogs_paise
        if issued.fully_costed:
            line["cogs_paise"] = issued.cogs_paise
            line["cost_basis"] = CostBasis.WAC
        elif issued.cogs_paise:
            # Partly from the pool: its real cost is posted, but the line is not
            # fully costed, so it stays out of profit coverage.
            line["cogs_paise"] = issued.cogs_paise

    for seq, line in enumerate(normalised, start=1):
        session.add(
            SaleLine(
                tenant_id=tenant_id,
                txn_id=txn_id,
                seq=seq,
                description=line["description"],
                qty_base=line["qty_base"],
                product_id=line["product_id"],
                unit=line["unit"],
                unit_price_paise=line["unit_price_paise"],
                line_total_paise=line["line_total_paise"],
                cogs_paise=line["cogs_paise"],
                cost_basis=line["cost_basis"],
            )
        )
    # An item sold leaves stock in the same transaction as the sale -- all or nothing.
    # Stock may go negative: allowed, and flagged on the item (DATA_MODEL).
    for line in normalised:
        if line["product_id"] is not None:
            session.add(
                StockMovement(
                    tenant_id=tenant_id,
                    id=uuid7(),
                    txn_id=txn_id,
                    product_id=line["product_id"],
                    qty_base=-line["qty_base"],
                    reason=StockReason.SALE,
                )
            )

    postings: list[tuple[str, uuid.UUID | None, int]] = []
    if cash:
        postings.append((AccountKind.CASH, None, cash))
    if digital:
        postings.append((AccountKind.DIGITAL, None, digital))
    if credit:
        postings.append((AccountKind.AR, customer_id, credit))
    if discount:
        postings.append((AccountKind.DISCOUNT, None, discount))
    postings.append((AccountKind.SALES, None, -subtotal))
    # Appended after the F1 lines, which keep exactly their order and amounts (D-050).
    if total_cogs:
        postings.append((AccountKind.COGS, None, total_cogs))
        postings.append((AccountKind.INVENTORY, None, -total_cogs))
    for seq, (account_kind, party_id, amount) in enumerate(postings, start=1):
        session.add(
            LedgerLine(
                tenant_id=tenant_id,
                txn_id=txn_id,
                seq=seq,
                account_kind=account_kind,
                party_id=party_id,
                amount_paise=amount,
            )
        )
    session.flush()

    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.SALE_RECORDED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="txn",
        target_id=str(txn_id),
        detail={
            "bill_number": bill_number,
            "customer_id": str(customer_id) if customer_id else None,
            "total_paise": total,
            "credit_paise": credit,
        },
    )

    _record_envelope(
        session,
        tenant_id=tenant_id,
        idempotency_key=idempotency_key,
        device_id=actor_device_id,
        envelope_type="SALE",
        digest=digest,
        txn_id=txn_id,
    )

    return get_sale(session, tenant_id=tenant_id, txn_id=txn_id)


def _sale_summary(sale: Sale, txn: Txn, customer: Customer | None) -> dict[str, Any]:
    return {
        "txn_id": sale.txn_id,
        "bill_number": sale.bill_number,
        "customer_id": sale.customer_id,
        "customer_name": customer.name if customer else None,
        "total_paise": sale.total_paise,
        "discount_paise": sale.discount_paise,
        "cash_paise": sale.cash_paise,
        "digital_paise": sale.digital_paise,
        "credit_paise": sale.credit_paise,
        "settlement": sale.settlement,
        "has_lines": sale.has_lines,
        "note": txn.note,
        "occurred_at": txn.occurred_at,
        "business_date": txn.business_date,
        "recorded_at": txn.recorded_at,
    }


def get_sale(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    txn_id: uuid.UUID,
    actor_user_id: uuid.UUID | None = None,
) -> dict[str, Any]:
    """One sale with its lines. A sale from another shop is simply not found (RLS)."""
    row = session.execute(
        select(Sale, Txn, Customer)
        .join(Txn, (Txn.tenant_id == Sale.tenant_id) & (Txn.id == Sale.txn_id))
        .outerjoin(
            Customer,
            (Customer.tenant_id == Sale.tenant_id) & (Customer.id == Sale.customer_id),
        )
        .where(Sale.tenant_id == tenant_id, Sale.txn_id == txn_id)
        # A helper sees only their own bills (counter view, F7.4); anyone else's reads as
        # not found, so a helper cannot even learn that it exists.
        .where(true() if actor_user_id is None else Txn.actor_user_id == actor_user_id)
    ).one_or_none()
    if row is None:
        raise AppError(ErrorCode.NOT_FOUND, details={"field": "txn_id"})
    sale, txn, customer = row

    lines = session.execute(
        select(SaleLine)
        .where(SaleLine.tenant_id == tenant_id, SaleLine.txn_id == txn_id)
        .order_by(SaleLine.seq)
    ).scalars().all()

    result = _sale_summary(sale, txn, customer)
    result["lines"] = [
        {
            "seq": line.seq,
            "product_id": line.product_id,
            "description": line.description,
            "qty_base": line.qty_base,
            "unit": line.unit,
            "unit_price_paise": line.unit_price_paise,
            "line_total_paise": line.line_total_paise,
        }
        for line in lines
    ]
    result["customer_balance_paise"] = (
        _customer_balance(session, tenant_id, sale.customer_id) if sale.customer_id else None
    )
    # The details the bill was issued under; a sale from before F6 shows version 1.
    result["business"] = shop_profile.profile_dict(
        shop_profile.profile_version(
            session, tenant_id=tenant_id, version=sale.profile_version or 1
        )
    )
    return result


def list_sales(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    date_from: dt.date | None = None,
    date_to: dt.date | None = None,
    customer_id: uuid.UUID | None = None,
    limit: int = 200,
    actor_user_id: uuid.UUID | None = None,
) -> list[dict[str, Any]]:
    """Sales newest first, optionally filtered by business date range and customer.

    Includes plain udhaar entries recorded before itemised bills (no lines, no bill
    number) -- they are sales too, and leaving them out would understate the report.
    An udhaar the owner took back is left out (D-064).
    """
    query = (
        select(Sale, Txn, Customer)
        .join(Txn, (Txn.tenant_id == Sale.tenant_id) & (Txn.id == Sale.txn_id))
        .outerjoin(
            Customer,
            (Customer.tenant_id == Sale.tenant_id) & (Customer.id == Sale.customer_id),
        )
        .where(Sale.tenant_id == tenant_id, _counts_in_day_views())
    )
    if date_from is not None:
        query = query.where(Txn.business_date >= date_from)
    if date_to is not None:
        query = query.where(Txn.business_date <= date_to)
    if customer_id is not None:
        query = query.where(Sale.customer_id == customer_id)
    if actor_user_id is not None:  # counter view: one person's own entries (F7.4)
        query = query.where(Txn.actor_user_id == actor_user_id)
    rows = session.execute(
        query.order_by(Txn.recorded_at.desc()).limit(max(1, min(limit, 500)))
    ).all()
    return [_sale_summary(sale, txn, customer) for sale, txn, customer in rows]


# ------------------------------------------------------------------- daybook (F2)

_MONEY_ACCOUNTS = (AccountKind.CASH, AccountKind.DIGITAL)


def list_transactions(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    date_from: dt.date | None = None,
    date_to: dt.date | None = None,
    limit: int = 200,
    include_expenses: bool = False,
    actor_user_id: uuid.UUID | None = None,
) -> list[dict[str, Any]]:
    """Every transaction (sale, udhaar, payment, opening balance), newest first.

    The Daybook and Bills read this instead of a list kept on the device. Each entry's
    money figures are taken from its own ledger lines -- `money_in_paise` /
    `money_out_paise` are its positive / negative CASH and DIGITAL lines, exactly the
    lines `dashboard_summary` sums -- so a day's entries always add up to that day's
    header totals, and nothing here is recomputed from client-supplied figures.

    `udhaar_change_paise` is the signed sum of the entry's AR lines: what it added to
    (+) or took off (-) customers' khata. `total_paise` is the bill total for a sale,
    the amount for a payment, and the opening balance for an `OPENING` entry (signed:
    negative when the shop owes the customer).

    Expenses are owner-only (D-051), so they are left out unless the caller passes
    `include_expenses=True` -- deny by default -- and left out in the query itself, so they
    never use up the `limit`.

    An entry the owner took back, and its reversal, are left out (D-064): the day reads
    as if the entry had never been written.
    """
    # STOCK txns move no money; an item's stock history is its own list (F3, D-049).
    query = select(Txn).where(
        Txn.tenant_id == tenant_id, Txn.kind != TxnKind.STOCK, _counts_in_day_views()
    )
    if actor_user_id is not None:  # counter view: one person's own entries (F7.4)
        query = query.where(Txn.actor_user_id == actor_user_id)
    if not include_expenses:
        query = query.where(Txn.kind != TxnKind.EXPENSE)
    if date_from is not None:
        query = query.where(Txn.business_date >= date_from)
    if date_to is not None:
        query = query.where(Txn.business_date <= date_to)
    txns = session.execute(
        query.order_by(Txn.recorded_at.desc(), Txn.id.desc()).limit(max(1, min(limit, 500)))
    ).scalars().all()
    if not txns:
        return []
    ids = [t.id for t in txns]

    lines: dict[uuid.UUID, list[LedgerLine]] = {i: [] for i in ids}
    for line in session.execute(
        select(LedgerLine).where(LedgerLine.tenant_id == tenant_id, LedgerLine.txn_id.in_(ids))
    ).scalars():
        lines[line.txn_id].append(line)
    sales = {
        s.txn_id: s
        for s in session.execute(
            select(Sale).where(Sale.tenant_id == tenant_id, Sale.txn_id.in_(ids))
        ).scalars()
    }
    payments = {
        p.txn_id: p
        for p in session.execute(
            select(Payment).where(Payment.tenant_id == tenant_id, Payment.txn_id.in_(ids))
        ).scalars()
    }
    purchases = {
        p.txn_id: p
        for p in session.execute(
            select(Purchase).where(Purchase.tenant_id == tenant_id, Purchase.txn_id.in_(ids))
        ).scalars()
    }
    payments_out = {
        p.txn_id: p
        for p in session.execute(
            select(SupplierPayment).where(
                SupplierPayment.tenant_id == tenant_id, SupplierPayment.txn_id.in_(ids)
            )
        ).scalars()
    }

    expenses = {
        e.txn_id: (e, name)
        for e, name in session.execute(
            select(Expense, ExpenseCategory.name)
            .join(
                ExpenseCategory,
                (ExpenseCategory.tenant_id == Expense.tenant_id)
                & (ExpenseCategory.id == Expense.category_id),
            )
            .where(Expense.tenant_id == tenant_id, Expense.txn_id.in_(ids))
        ).all()
    }

    def party_of(txn: Txn) -> tuple[str, uuid.UUID] | None:
        """('CUSTOMER' | 'SUPPLIER', id) for the entry's party, if it has one."""
        if txn.id in sales:
            sale_customer = sales[txn.id].customer_id
            return ("CUSTOMER", sale_customer) if sale_customer else None
        if txn.id in payments:
            return ("CUSTOMER", payments[txn.id].party_id)
        if txn.id in purchases:
            supplier = purchases[txn.id].supplier_id
            return ("SUPPLIER", supplier) if supplier else None
        if txn.id in payments_out:
            return ("SUPPLIER", payments_out[txn.id].supplier_id)
        for ln in lines[txn.id]:
            if ln.account_kind == AccountKind.AR:
                return ("CUSTOMER", ln.party_id)
            if ln.account_kind == AccountKind.AP:
                return ("SUPPLIER", ln.supplier_id)
        return None

    parties = {t.id: party_of(t) for t in txns}
    customer_ids = {p[1] for p in parties.values() if p and p[0] == "CUSTOMER"}
    supplier_ids = {p[1] for p in parties.values() if p and p[0] == "SUPPLIER"}
    names: dict[uuid.UUID, str] = {}
    if customer_ids:
        names.update(
            session.execute(
                select(Customer.id, Customer.name).where(
                    Customer.tenant_id == tenant_id, Customer.id.in_(customer_ids)
                )
            ).all()
        )
    if supplier_ids:
        names.update(
            session.execute(
                select(Supplier.id, Supplier.name).where(
                    Supplier.tenant_id == tenant_id, Supplier.id.in_(supplier_ids)
                )
            ).all()
        )

    entries: list[dict[str, Any]] = []
    for txn in txns:
        own = lines[txn.id]
        money = [ln.amount_paise for ln in own if ln.account_kind in _MONEY_ACCOUNTS]
        udhaar = sum(ln.amount_paise for ln in own if ln.account_kind == AccountKind.AR)
        # What the shop owes suppliers: AP is a credit (negative), so dues = -AP.
        dues = -sum(ln.amount_paise for ln in own if ln.account_kind == AccountKind.AP)
        sale = sales.get(txn.id)
        payment = payments.get(txn.id)
        purchase = purchases.get(txn.id)
        payment_out = payments_out.get(txn.id)
        expense, expense_category = expenses.get(txn.id, (None, None))
        if sale is not None:
            total = sale.total_paise
        elif payment is not None:
            total = payment.amount_paise
        elif purchase is not None:
            total = purchase.total_paise
        elif payment_out is not None:
            total = payment_out.amount_paise
        elif expense is not None:
            total = expense.amount_paise
        elif txn.kind == TxnKind.OPENING:
            total = udhaar if udhaar else dues
        else:
            # A kind with no extension row yet (e.g. a future REVERSAL): its debit side.
            total = sum(ln.amount_paise for ln in own if ln.amount_paise > 0)
        party = parties[txn.id]
        party_id = party[1] if party else None
        entries.append(
            {
                "txn_id": txn.id,
                "kind": txn.kind,
                "business_date": txn.business_date,
                "occurred_at": txn.occurred_at,
                "recorded_at": txn.recorded_at,
                "party_id": party_id,
                "party_name": names.get(party_id) if party_id else None,
                "party_kind": party[0] if party else None,
                "bill_number": sale.bill_number if sale else None,
                "has_lines": bool(sale and sale.has_lines),
                "settlement": sale.settlement if sale else None,
                "method": (
                    payment.method
                    if payment
                    else payment_out.method
                    if payment_out
                    else (expense.method if expense else None)
                ),
                "total_paise": total,
                "money_in_paise": sum(a for a in money if a > 0),
                "money_out_paise": sum(-a for a in money if a < 0),
                "udhaar_change_paise": udhaar,
                "supplier_due_change_paise": dues,
                "supplier_bill_no": purchase.supplier_bill_no if purchase else None,
                "expense_category": expense_category,
                "note": txn.note,
            }
        )
    return entries


# --------------------------------------------------------------------- dashboard


def dashboard_summary(
    session: Session, *, tenant_id: uuid.UUID, business_date: dt.date
) -> dict[str, Any]:
    """One business day's figures, reconcilable straight off `ledger_line`.

    `total_paise` is **net sales** (owner decision D-043): the SALES credit minus the
    DISCOUNT debit of that day's `SALE` transactions, and nothing else -- not payments
    received against older udhaar, not opening balances. It used to be every positive
    CASH/DIGITAL/AR line, which counted a paid sale twice (once as AR, once as CASH).

    `money_in_paise` / `money_out_paise`: the positive / negative CASH and DIGITAL lines
    of every transaction that day -- money that actually changed hands.

    An entry the owner took back and its reversal both drop out (D-064), so the totals
    are those of the Daybook rows shown for the same day.
    """
    sales_lines = session.execute(
        select(func.coalesce(func.sum(LedgerLine.amount_paise), 0))
        .join(Txn, (Txn.tenant_id == LedgerLine.tenant_id) & (Txn.id == LedgerLine.txn_id))
        .where(
            LedgerLine.tenant_id == tenant_id,
            Txn.business_date == business_date,
            Txn.kind == TxnKind.SALE,
            LedgerLine.account_kind.in_((AccountKind.SALES, AccountKind.DISCOUNT)),
            _counts_in_day_views(),
        )
    ).scalar_one()

    cash_rows = session.execute(
        select(LedgerLine.amount_paise)
        .join(Txn, (Txn.tenant_id == LedgerLine.tenant_id) & (Txn.id == LedgerLine.txn_id))
        .where(
            LedgerLine.tenant_id == tenant_id,
            Txn.business_date == business_date,
            LedgerLine.account_kind.in_((AccountKind.CASH, AccountKind.DIGITAL)),
            _counts_in_day_views(),
        )
    ).scalars().all()

    return {
        "business_date": business_date,
        # SALES lines are credits (negative); DISCOUNT debits (positive) reduce them.
        "total_paise": -int(sales_lines),
        "money_in_paise": sum(amount for amount in cash_rows if amount > 0),
        "money_out_paise": sum(-amount for amount in cash_rows if amount < 0),
    }


# ---------------------------------------------------------- spoken summary (C1)

BRIEFING_TOP_DUES = 3
BRIEFING_DAYS = ("TODAY", "YESTERDAY")


def briefing_day(day: str, *, now: dt.datetime | None = None) -> tuple[dt.date, str]:
    """("TODAY" | "YESTERDAY") -> (the shop's calendar date, "Aaj" | "Kal").

    The shop's day in Asia/Kolkata on the server's clock, as the dashboard route takes
    it (owner decision for C1): a phone with a wrong clock still hears the right day.
    """
    today = shop_date(now or dt.datetime.now(dt.UTC))
    if day == "YESTERDAY":
        return today - dt.timedelta(days=1), "Kal"
    if day == "TODAY":
        return today, "Aaj"
    raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "day"})


def _spoken_rupees(paise: int) -> str:
    """"₹1300" / "₹12.50": display only, never fed back into a calculation."""
    with_paise = format_rupees(paise)
    return "₹" + (with_paise[:-3] if with_paise.endswith(".00") else with_paise)


def _top_dues(session: Session, *, tenant_id: uuid.UUID) -> list[dict[str, Any]]:
    """The customers who owe most now, from their live balances."""
    return sorted(
        (c for c in list_customers(session, tenant_id=tenant_id) if c["balance_paise"] > 0),
        key=lambda c: (-c["balance_paise"], c["name"]),
    )[:BRIEFING_TOP_DUES]


def _dues_words(dues: list[dict[str, Any]]) -> str:
    if not dues:
        return "Abhi kisi ka udhaar baaki nahi."
    listed = ", ".join(f"{c['name']} {_spoken_rupees(c['balance_paise'])}" for c in dues)
    return f"Abhi sabse zyada baaki: {listed}."


def daily_briefing(
    session: Session, *, tenant_id: uuid.UUID, business_date: dt.date, label: str
) -> dict[str, Any]:
    """The day's hisaab as one sentence to show and speak (Charan C, owner only).

    Every figure is computed here from the ledger -- the day's numbers are exactly
    `dashboard_summary`'s (so taken-back entries are left out the same way), and the
    largest dues are the customers' live balances. No model writes any amount
    (rule 1); the voice model only says which day was asked for. `label` is "Aaj" or
    "Kal".
    """
    day = dashboard_summary(session, tenant_id=tenant_id, business_date=business_date)
    dues = _top_dues(session, tenant_id=tenant_id)

    sales, money_in, money_out = (
        day["total_paise"], day["money_in_paise"], day["money_out_paise"]
    )
    if sales == 0 and money_in == 0 and money_out == 0:
        text = f"{label} koi bikri ya len-den nahi hua."
    else:
        text = (f"{label} ki bikri {_spoken_rupees(sales)}. Paise aaye "
                f"{_spoken_rupees(money_in)}, gaye {_spoken_rupees(money_out)}.")
    text += " " + _dues_words(dues)
    return {
        **day,
        "text": text,
        "top_dues": [
            {"customer_id": c["id"], "name": c["name"], "balance_paise": c["balance_paise"]}
            for c in dues
        ],
    }


# ------------------------------------------------------- the week, spoken (D-076)

BRIEFING_WEEKS = ("WEEK", "LAST_WEEK")
WEEK_DAYS = 7
WEEK_TOP_ITEMS = 3
_WEEKDAYS = ("Somvaar", "Mangalvaar", "Budhvaar", "Guruvaar", "Shukravaar", "Shanivaar",
             "Ravivaar")


def _day_words(first: dt.date, last: dt.date) -> str:
    """"14 Dec se 20 Dec"; strftime's month is the server's locale, so not used."""
    months = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov",
              "Dec")
    return (f"{first.day} {months[first.month - 1]} se "
            f"{last.day} {months[last.month - 1]}")


def _period_figures(
    session: Session, *, tenant_id: uuid.UUID, first: dt.date, last: dt.date
) -> dict[str, Any]:
    """Figures for `first`..`last` (both included), straight off `ledger_line` with the
    same meaning as `dashboard_summary`, so a week is exactly the sum of its days."""
    amount = LedgerLine.amount_paise
    rows = session.execute(
        select(
            Txn.business_date, Txn.kind, LedgerLine.account_kind,
            func.coalesce(func.sum(amount).filter(amount > 0), 0),
            func.coalesce(func.sum(amount).filter(amount < 0), 0),
        )
        .join(Txn, (Txn.tenant_id == LedgerLine.tenant_id) & (Txn.id == LedgerLine.txn_id))
        .where(
            LedgerLine.tenant_id == tenant_id,
            Txn.business_date.between(first, last),
            LedgerLine.account_kind.in_((
                AccountKind.SALES, AccountKind.DISCOUNT, AccountKind.CASH,
                AccountKind.DIGITAL, AccountKind.AR,
            )),
            _counts_in_day_views(),
        )
        .group_by(Txn.business_date, Txn.kind, LedgerLine.account_kind)
    ).all()
    out: dict[str, Any] = {
        "days": {first + dt.timedelta(days=i): 0 for i in range((last - first).days + 1)},
        "cash_in": 0, "digital_in": 0, "money_out": 0, "expenses": 0, "suppliers": 0,
        "udhaar_given": 0, "udhaar_received": 0,
    }
    for day, kind, account, plus, minus in rows:
        plus, minus = int(plus), int(minus)
        if account in (AccountKind.SALES, AccountKind.DISCOUNT):
            if kind == TxnKind.SALE:
                out["days"][day] -= plus + minus
        elif account == AccountKind.AR:
            if kind == TxnKind.SALE:
                out["udhaar_given"] += plus + minus
            elif kind == TxnKind.PAYMENT_IN:
                out["udhaar_received"] -= plus + minus
        else:
            out["cash_in" if account == AccountKind.CASH else "digital_in"] += plus
            out["money_out"] -= minus
            if kind == TxnKind.EXPENSE:
                out["expenses"] -= minus
            elif kind in (TxnKind.PURCHASE, TxnKind.PAYMENT_OUT):
                out["suppliers"] -= minus
    out["sales"] = sum(out["days"].values())
    return out


def weekly_briefing(
    session: Session, *, tenant_id: uuid.UUID, week: str, now: dt.datetime | None = None
) -> dict[str, Any]:
    """The week's hisaab in detail, to show and speak (D-076, owner only).

    WEEK is the last 7 days with today, the same days as Home's "This week"; LAST_WEEK
    the 7 before them. Every figure is computed here from the ledger (rule 1): no model
    writes any amount, it only says which week was asked for. Parts that are zero are
    left out, so a quiet week is short.
    """
    if week not in BRIEFING_WEEKS:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "week"})
    today = shop_date(now or dt.datetime.now(dt.UTC))
    last = today if week == "WEEK" else today - dt.timedelta(days=WEEK_DAYS)
    first = last - dt.timedelta(days=WEEK_DAYS - 1)
    f = _period_figures(session, tenant_id=tenant_id, first=first, last=last)
    before = _period_figures(
        session, tenant_id=tenant_id,
        first=first - dt.timedelta(days=WEEK_DAYS), last=first - dt.timedelta(days=1),
    )["sales"]
    items = session.execute(
        select(SaleLine.description, func.sum(SaleLine.line_total_paise))
        .join(Txn, (Txn.tenant_id == SaleLine.tenant_id) & (Txn.id == SaleLine.txn_id))
        .where(
            SaleLine.tenant_id == tenant_id,
            Txn.business_date.between(first, last),
            _counts_in_day_views(),
        )
        .group_by(SaleLine.description)
        .order_by(func.sum(SaleLine.line_total_paise).desc(), SaleLine.description)
        .limit(WEEK_TOP_ITEMS)
    ).all()
    dues = _top_dues(session, tenant_id=tenant_id)

    rs = _spoken_rupees
    label = "Is hafte" if week == "WEEK" else "Pichhle hafte"
    sales, money_in = f["sales"], f["cash_in"] + f["digital_in"]
    parts: list[str] = []
    if not (sales or money_in or f["money_out"]):
        parts.append(f"{label}, {_day_words(first, last)}, koi bikri ya len-den nahi hua.")
    else:
        parts.append(f"{label}, {_day_words(first, last)}, kul bikri {rs(sales)}.")
        if sales and before:
            gap = sales - before
            parts.append(
                "Usse pehle ke hafte ke barabar." if gap == 0 else
                f"Usse pehle ke hafte se {rs(abs(gap))} {'zyada' if gap > 0 else 'kam'}.")
        sold = [(day, paise) for day, paise in f["days"].items() if paise]
        if sold:
            listed = ", ".join(f"{_WEEKDAYS[d.weekday()]} {rs(p)}" for d, p in sold)
            parts.append(f"Din ke hisaab se: {listed}.")
            if len(sold) < WEEK_DAYS:
                parts.append("Baaki din bikri nahi hui.")
            if len(sold) > 1:
                best = max(sold, key=lambda s: s[1])[0]
                parts.append(f"Sabse achha din {_WEEKDAYS[best.weekday()]}.")
        if items:
            listed = ", ".join(f"{name} {rs(int(total))}" for name, total in items)
            parts.append(f"Sabse zyada bika: {listed}.")
        split = (f", cash {rs(f['cash_in'])} aur online {rs(f['digital_in'])}"
                 if f["cash_in"] and f["digital_in"] else "")
        parts.append(f"Paise aaye {rs(money_in)}{split}.")
        why = [f"{words} {rs(paise)}" for words, paise in (
            ("kharcha", f["expenses"]), ("supplier ko", f["suppliers"])) if paise]
        parts.append(f"Paise gaye {rs(f['money_out'])}"
                     f"{', ' + ' aur '.join(why) if why else ''}.")
        if f["udhaar_given"]:
            parts.append(f"Naya udhaar diya {rs(f['udhaar_given'])}.")
        if f["udhaar_received"]:
            parts.append(f"Purana udhaar wapas mila {rs(f['udhaar_received'])}.")
    parts.append(_dues_words(dues))
    return {
        "first": first,
        "business_date": last,
        "total_paise": sales,
        "money_in_paise": money_in,
        "money_out_paise": f["money_out"],
        "text": " ".join(parts),
        "top_dues": [{"customer_id": c["id"], "name": c["name"],
                      "balance_paise": c["balance_paise"]} for c in dues],
    }


# -------------------------------------------------- udhaar ageing (C2, D-067)

AGEING_BUCKETS = ((30, "d0_30"), (60, "d31_60"))  # older than 60 days: "d61_plus"


def dues_ageing(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    today: dt.date,
    customer_id: uuid.UUID | None = None,
) -> list[dict[str, Any]]:
    """How old each customer's unpaid udhaar is (owner decision: FIFO, D-067).

    A customer's AR debits (udhaar, credit sales, opening balances) are taken oldest
    first by business date; everything they paid (AR credits) settles the oldest
    debits first. What is left is what they owe, and its oldest part says how long it
    has been unpaid. Taken-back entries and their reversals are left out, as in every
    day view -- a pair nets to nothing anyway.

    Read-only, integer paise only. Customers who owe nothing are not listed. Largest
    dues first.
    """
    query = (
        select(LedgerLine.party_id, LedgerLine.amount_paise, Txn.business_date)
        .join(Txn, (Txn.tenant_id == LedgerLine.tenant_id) & (Txn.id == LedgerLine.txn_id))
        .where(
            LedgerLine.tenant_id == tenant_id,
            LedgerLine.account_kind == AccountKind.AR,
            _counts_in_day_views(),
        )
        .order_by(LedgerLine.party_id, Txn.business_date, Txn.recorded_at, Txn.id)
    )
    if customer_id is not None:
        query = query.where(LedgerLine.party_id == customer_id)

    entries: dict[uuid.UUID, list[tuple[dt.date, int]]] = {}
    for party_id, amount, business_date in session.execute(query).all():
        entries.setdefault(party_id, []).append((business_date, int(amount)))

    names = dict(
        session.execute(
            select(Customer.id, Customer.name).where(Customer.tenant_id == tenant_id)
        ).all()
    ) if entries else {}

    result: list[dict[str, Any]] = []
    for party_id, owed in entries.items():
        left = fifo_open([amt for _, amt in owed])
        open_debits = [(d, amt) for (d, _), amt in zip(owed, left, strict=True) if amt > 0]
        balance = sum(amt for _, amt in open_debits)
        if balance <= 0:
            continue
        buckets = {"d0_30": 0, "d31_60": 0, "d61_plus": 0}
        for business_date, amount in open_debits:
            age = (today - business_date).days
            key = next((k for limit, k in AGEING_BUCKETS if age <= limit), "d61_plus")
            buckets[key] += amount
        oldest = open_debits[0][0]
        result.append({
            "customer_id": party_id,
            "name": names.get(party_id, ""),
            "balance_paise": balance,
            "oldest_date": oldest,
            "days": max(0, (today - oldest).days),
            **buckets,
        })
    result.sort(key=lambda r: (-r["balance_paise"], r["name"]))
    return result


def reminder_text(
    session: Session, *, tenant_id: uuid.UUID, customer_id: uuid.UUID, today: dt.date
) -> dict[str, Any]:
    """The udhaar reminder for one customer (C2, D-067): a draft the owner reads and then
    sends from their own phone (WhatsApp / SMS). Nothing is sent from here; no phone
    number is stored or used. `text` is None when the customer owes nothing."""
    customer = _require_customer(session, tenant_id, customer_id)
    ageing = dues_ageing(session, tenant_id=tenant_id, today=today, customer_id=customer_id)
    out: dict[str, Any] = {
        "customer_id": customer.id, "name": customer.name, "balance_paise": 0,
        "oldest_date": None, "days": None, "text": None,
    }
    if not ageing:
        return out
    due = ageing[0]
    shop = session.get(Shop, tenant_id)
    shop_name = shop.name if shop is not None and shop.name else "hamari dukaan"
    since = "aaj se" if due["days"] == 0 else f"{due['days']} din se"
    out.update(
        balance_paise=due["balance_paise"], oldest_date=due["oldest_date"], days=due["days"],
        text=(f"Namaste {customer.name} ji, {shop_name} mein aapka "
              f"{_spoken_rupees(due['balance_paise'])} baaki hai ({since}). "
              "Suvidha ho to jama kar dijiye. Dhanyavaad."),
    )
    return out
