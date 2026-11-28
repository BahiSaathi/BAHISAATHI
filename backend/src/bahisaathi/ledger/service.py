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
from typing import Any

from sqlalchemy import func, select, text
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from bahisaathi.audit import service as audit
from bahisaathi.audit.models import AuditAction
from bahisaathi.config import Settings
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.core.money import ensure_paise
from bahisaathi.db.base import utcnow
from bahisaathi.ledger.models import (
    AccountKind,
    Customer,
    LedgerLine,
    PartyType,
    Payment,
    PaymentDirection,
    PaymentMethod,
    Sale,
    SaleSettlement,
    Txn,
    TxnKind,
    TxnSource,
)
from bahisaathi.sync.models import EnvelopeResult, SyncEnvelope

__all__ = [
    "create_customer",
    "customer_ledger",
    "dashboard_summary",
    "get_customer",
    "list_customers",
    "record_payment",
    "record_udhaar",
]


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
    "You'll Get" -- which is a debit (+AR). The balancing leg is posted to `SALES`
    rather than the full data model's `OWNER_EQUITY`: that account is out of scope for
    this slice (see docs/DECISIONS.md), and `SALES` is the only in-scope account that
    can stand on the other side of an AR debit, which is exactly the shape a credit
    sale already posts.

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
                business_date=when.date(),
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
                account_kind=AccountKind.SALES,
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


def list_customers(session: Session, *, tenant_id: uuid.UUID) -> list[dict[str, Any]]:
    """Every customer plus their live balance, in one query.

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
    rows = session.execute(
        select(Customer, func.coalesce(balances.c.balance_paise, 0))
        .outerjoin(balances, balances.c.party_id == Customer.id)
        .where(Customer.tenant_id == tenant_id)
        .order_by(Customer.name_normalised)
    ).all()
    return [_customer_dict(customer, balance) for customer, balance in rows]


def get_customer(
    session: Session, *, tenant_id: uuid.UUID, customer_id: uuid.UUID
) -> dict[str, Any]:
    customer = _require_customer(session, tenant_id, customer_id)
    return _customer_dict(customer, _customer_balance(session, tenant_id, customer_id))


def customer_ledger(
    session: Session, *, tenant_id: uuid.UUID, customer_id: uuid.UUID
) -> list[dict[str, Any]]:
    """Every txn touching this customer's AR line, oldest first, with a running total."""
    _require_customer(session, tenant_id, customer_id)

    rows = session.execute(
        select(
            Txn.id,
            Txn.kind,
            Txn.note,
            Txn.occurred_at,
            Txn.recorded_at,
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

    running = 0
    entries: list[dict[str, Any]] = []
    for txn_id, kind, note, occurred_at, recorded_at, amount_paise in rows:
        running += amount_paise
        entries.append(
            {
                "txn_id": txn_id,
                "kind": kind,
                "amount_paise": amount_paise,
                "note": note,
                "occurred_at": occurred_at,
                "recorded_at": recorded_at,
                "running_balance_paise": running,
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

    `with_for_update=True` covers the rest: once the row does exist, this read also
    locks it for the remainder of this transaction, so the `content_hash` we compare
    and the `txn_id` we return cannot change underneath us between the check and the
    response.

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

    existing = session.get(
        SyncEnvelope, (tenant_id, idempotency_key), with_for_update=True
    )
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


# --------------------------------------------------------------------- dashboard


def dashboard_summary(
    session: Session, *, tenant_id: uuid.UUID, business_date: dt.date
) -> dict[str, Any]:
    """One business day's figures, reconcilable straight off `ledger_line`.

    `total_paise`: every CASH/DIGITAL/AR debit that day -- the total value moved.
    `money_in_paise`: the positive CASH/DIGITAL lines (cash and digital actually
    received). `money_out_paise`: the negative CASH/DIGITAL lines, as a positive
    magnitude. No separate running total is kept anywhere that could drift from this.
    """
    rows = session.execute(
        select(LedgerLine.account_kind, LedgerLine.amount_paise)
        .join(
            Txn,
            (Txn.tenant_id == LedgerLine.tenant_id) & (Txn.id == LedgerLine.txn_id),
        )
        .where(
            LedgerLine.tenant_id == tenant_id,
            LedgerLine.account_kind.in_(
                (AccountKind.CASH, AccountKind.DIGITAL, AccountKind.AR)
            ),
            Txn.business_date == business_date,
        )
    ).all()

    total_paise = 0
    money_in_paise = 0
    money_out_paise = 0
    for account_kind, amount_paise in rows:
        if amount_paise > 0:
            total_paise += amount_paise
        if account_kind in (AccountKind.CASH, AccountKind.DIGITAL):
            if amount_paise > 0:
                money_in_paise += amount_paise
            elif amount_paise < 0:
                money_out_paise += -amount_paise

    return {
        "business_date": business_date,
        "total_paise": total_paise,
        "money_in_paise": money_in_paise,
        "money_out_paise": money_out_paise,
    }
