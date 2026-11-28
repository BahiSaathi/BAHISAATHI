"""The ledger: the balance trigger, customers, udhaar, payments, idempotency, RLS.

Needs a real PostgreSQL -- see conftest.py's `database` fixture (skipped by default;
opt in with --run-db-tests or BAHI_RUN_DB_TESTS=1).
"""

from __future__ import annotations

import threading
import traceback
import uuid

import pytest
from sqlalchemy import func, select, text
from sqlalchemy.exc import DBAPIError

from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.db.base import SCHEMA, utcnow
from bahisaathi.db.session import tenant_session
from bahisaathi.ledger import service as ledger_service
from bahisaathi.ledger.models import (
    AccountKind,
    Customer,
    LedgerLine,
    Txn,
    TxnKind,
    TxnSource,
)
from bahisaathi.sync.models import SyncEnvelope
from bahisaathi.tenancy.models import Device
from tests.factories import generate_keypair

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]


def _make_device(db, tenant_id: uuid.UUID, user_id: uuid.UUID) -> uuid.UUID:
    """A device row to attribute a txn to, standing in for one bound at sign-in."""
    _, der = generate_keypair()
    device_id = uuid7()
    db.add(
        Device(
            tenant_id=tenant_id,
            id=device_id,
            user_id=user_id,
            public_key_der=der,
            seq_prefix="A",
        )
    )
    db.flush()
    return device_id


def _ledger_line_sum(db, tenant_id: uuid.UUID, txn_id: uuid.UUID) -> int:
    return db.execute(
        select(func.coalesce(func.sum(LedgerLine.amount_paise), 0)).where(
            LedgerLine.tenant_id == tenant_id, LedgerLine.txn_id == txn_id
        )
    ).scalar_one()


# ------------------------------------------------------- the balance trigger


def test_balanced_ledger_lines_commit_successfully(make_shop):
    tenant_id, owner_id, _ = make_shop()
    txn_id = uuid7()

    with tenant_session(tenant_id) as db:
        db.add(
            Txn(
                tenant_id=tenant_id,
                id=txn_id,
                kind=TxnKind.OPENING,
                occurred_at=utcnow(),
                business_date=utcnow().date(),
                actor_user_id=owner_id,
                actor_device_id=None,
                source=TxnSource.MANUAL,
                content_hash=b"\x00" * 32,
            )
        )
        db.flush()
        db.add(
            LedgerLine(
                tenant_id=tenant_id, txn_id=txn_id, seq=1,
                account_kind=AccountKind.CASH, party_id=None, amount_paise=10_000,
            )
        )
        db.add(
            LedgerLine(
                tenant_id=tenant_id, txn_id=txn_id, seq=2,
                account_kind=AccountKind.SALES, party_id=None, amount_paise=-10_000,
            )
        )
    # `with` exits here -> commits. A balanced txn must not raise.

    with tenant_session(tenant_id) as db:
        assert _ledger_line_sum(db, tenant_id, txn_id) == 0


def test_unbalanced_ledger_lines_rejected_at_commit(make_shop):
    """The deferred constraint trigger: a txn that commits still unbalanced is refused."""
    tenant_id, owner_id, _ = make_shop()
    txn_id = uuid7()

    with pytest.raises(DBAPIError) as exc_info:
        with tenant_session(tenant_id) as db:
            db.add(
                Txn(
                    tenant_id=tenant_id,
                    id=txn_id,
                    kind=TxnKind.OPENING,
                    occurred_at=utcnow(),
                    business_date=utcnow().date(),
                    actor_user_id=owner_id,
                    actor_device_id=None,
                    source=TxnSource.MANUAL,
                    content_hash=b"\x00" * 32,
                )
            )
            db.flush()
            db.add(
                LedgerLine(
                    tenant_id=tenant_id, txn_id=txn_id, seq=1,
                    account_kind=AccountKind.CASH, party_id=None, amount_paise=10_000,
                )
            )
            # No balancing line. Commit on `with` exit must raise.
    assert "does not balance" in str(exc_info.value).lower()

    # The whole transaction rolled back -- not even the txn row survives.
    with tenant_session(tenant_id) as db:
        assert db.get(Txn, (tenant_id, txn_id)) is None


def test_deferred_trigger_permits_intermediate_imbalance_then_balances(make_shop):
    """Proves the deferral, not just the rejection.

    A single unbalanced INSERT must not raise immediately -- only a transaction that is
    still unbalanced when it commits. This inserts one unbalanced line, flushes (so it
    really reaches PostgreSQL) and confirms it is visible and un-rejected, then adds the
    balancing line and commits successfully.
    """
    tenant_id, owner_id, _ = make_shop()
    txn_id = uuid7()

    with tenant_session(tenant_id) as db:
        db.add(
            Txn(
                tenant_id=tenant_id,
                id=txn_id,
                kind=TxnKind.OPENING,
                occurred_at=utcnow(),
                business_date=utcnow().date(),
                actor_user_id=owner_id,
                actor_device_id=None,
                source=TxnSource.MANUAL,
                content_hash=b"\x00" * 32,
            )
        )
        db.flush()
        db.add(
            LedgerLine(
                tenant_id=tenant_id, txn_id=txn_id, seq=1,
                account_kind=AccountKind.CASH, party_id=None, amount_paise=30_000,
            )
        )
        # Flushing sends the INSERT to PostgreSQL right now. If the trigger fired
        # immediately rather than at commit, this would raise here.
        db.flush()
        assert _ledger_line_sum(db, tenant_id, txn_id) == 30_000, (
            "the single unbalanced line should be visible, uncommitted, inside its "
            "own transaction"
        )
        db.add(
            LedgerLine(
                tenant_id=tenant_id, txn_id=txn_id, seq=2,
                account_kind=AccountKind.SALES, party_id=None, amount_paise=-30_000,
            )
        )
    # Commits here, now balanced -- must succeed.

    with tenant_session(tenant_id) as db:
        assert _ledger_line_sum(db, tenant_id, txn_id) == 0


# --------------------------------------------------------- customers, postings


def test_record_udhaar_then_get_customer_shows_right_balance(make_shop, settings):
    tenant_id, owner_id, _ = make_shop()
    with tenant_session(tenant_id) as db:
        customer = ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            name="Suresh",
            idempotency_key=uuid.uuid4(),
        )
        customer_id = customer.id

    when = utcnow()
    with tenant_session(tenant_id) as db:
        result = ledger_service.record_udhaar(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=None,
            customer_id=customer_id,
            amount_paise=150_000,
            note="atta aur chawal",
            occurred_at=when,
            business_date=when.date(),
            idempotency_key=uuid.uuid4(),
        )
        assert result["new_balance_paise"] == 150_000

    with tenant_session(tenant_id) as db:
        fetched = ledger_service.get_customer(db, tenant_id=tenant_id, customer_id=customer_id)
        assert fetched["balance_paise"] == 150_000
        assert fetched["name"] == "Suresh"


def test_record_payment_reduces_ar_correctly(make_shop, settings):
    tenant_id, owner_id, _ = make_shop()
    when = utcnow()
    with tenant_session(tenant_id) as db:
        customer = ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            name="Meena",
            idempotency_key=uuid.uuid4(),
        )
        customer_id = customer.id
        ledger_service.record_udhaar(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=None,
            customer_id=customer_id,
            amount_paise=100_000,
            note="groceries",
            occurred_at=when,
            business_date=when.date(),
            idempotency_key=uuid.uuid4(),
        )

    with tenant_session(tenant_id) as db:
        result = ledger_service.record_payment(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=None,
            customer_id=customer_id,
            amount_paise=40_000,
            method="CASH",
            note="part payment",
            occurred_at=when,
            business_date=when.date(),
            idempotency_key=uuid.uuid4(),
        )
        assert result["new_balance_paise"] == 60_000

    with tenant_session(tenant_id) as db:
        fetched = ledger_service.get_customer(db, tenant_id=tenant_id, customer_id=customer_id)
        assert fetched["balance_paise"] == 60_000


def test_opening_balance_sets_initial_customer_balance(make_shop, settings):
    tenant_id, owner_id, _ = make_shop()
    with tenant_session(tenant_id) as db:
        customer = ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            name="Ramesh",
            opening_balance_paise=25_000,
            idempotency_key=uuid.uuid4(),
        )
        customer_id = customer.id

    with tenant_session(tenant_id) as db:
        fetched = ledger_service.get_customer(db, tenant_id=tenant_id, customer_id=customer_id)
        assert fetched["balance_paise"] == 25_000


def test_opening_balance_without_a_key_is_refused(make_shop, settings):
    """`idempotency_key` is required unconditionally, same as `record_udhaar`/
    `record_payment` -- including with a non-zero opening balance.
    """
    tenant_id, owner_id, _ = make_shop()
    with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
        ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            name="Noor",
            opening_balance_paise=10_000,
        )
    assert exc_info.value.code == ErrorCode.VALIDATION_FAILED


def test_zero_opening_balance_also_requires_a_key(make_shop, settings):
    """Closes the gap an independent reviewer found: `create_customer` used to skip
    `_check_idempotency`/`_record_envelope` entirely when `opening_balance_paise ==
    0` (no txn was posted, so the old AR-line replay-recovery had nothing to read),
    which meant no key was required for that case either -- and a retry after a lost
    response created a second customer with the same name every time.

    Now the check runs unconditionally, so the key requirement
    `test_opening_balance_without_a_key_is_refused` asserts for a non-zero balance
    applies here too.
    """
    tenant_id, owner_id, _ = make_shop()
    with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
        ledger_service.create_customer(
            db, settings, tenant_id=tenant_id, actor_user_id=owner_id, name="Salim"
        )
    assert exc_info.value.code == ErrorCode.VALIDATION_FAILED


# --------------------------------------------------- customer creation idempotency


def test_duplicate_create_customer_idempotency_key_same_content_is_a_noop(
    make_shop, settings
):
    """The `create_customer` counterpart to
    `test_duplicate_idempotency_key_same_content_is_a_noop`.

    Unlike `record_udhaar`/`record_payment`, a replay here must not create a second
    *customer row* either -- not just skip a second txn -- because this call creates
    the customer, not just a posting against one that already exists.
    """
    tenant_id, owner_id, _ = make_shop()
    key = uuid.uuid4()

    with tenant_session(tenant_id) as db:
        device_id = _make_device(db, tenant_id, owner_id)

    with tenant_session(tenant_id) as db:
        first = ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            name="Geeta",
            opening_balance_paise=15_000,
            idempotency_key=key,
        )
        first_id = first.id

    with tenant_session(tenant_id) as db:
        second = ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            name="Geeta",
            opening_balance_paise=15_000,
            idempotency_key=key,
        )

    assert second.id == first_id, "the replay must return the same customer"

    with tenant_session(tenant_id) as db:
        customer_count = db.execute(
            select(func.count())
            .select_from(Customer)
            .where(Customer.tenant_id == tenant_id)
        ).scalar_one()
        assert customer_count == 1, "the replay must not create a second customer row"

        txn_count = db.execute(
            select(func.count())
            .select_from(Txn)
            .where(Txn.tenant_id == tenant_id, Txn.kind == TxnKind.OPENING)
        ).scalar_one()
        assert txn_count == 1, "the replay must not post a second opening-balance txn"

        fetched = ledger_service.get_customer(
            db, tenant_id=tenant_id, customer_id=first_id
        )
        assert fetched["balance_paise"] == 15_000, "the customer was charged twice"


def test_duplicate_create_customer_idempotency_key_different_content_raises_conflict(
    make_shop, settings
):
    tenant_id, owner_id, _ = make_shop()
    key = uuid.uuid4()

    with tenant_session(tenant_id) as db:
        device_id = _make_device(db, tenant_id, owner_id)

    with tenant_session(tenant_id) as db:
        ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            name="Geeta",
            opening_balance_paise=15_000,
            idempotency_key=key,
        )

    with pytest.raises(AppError) as exc_info:
        with tenant_session(tenant_id) as db:
            ledger_service.create_customer(
                db,
                settings,
                tenant_id=tenant_id,
                actor_user_id=owner_id,
                actor_device_id=device_id,
                name="Geeta",
                opening_balance_paise=30_000,  # different amount, same key
                idempotency_key=key,
            )
    assert exc_info.value.code == ErrorCode.IDEMPOTENCY_CONFLICT

    with tenant_session(tenant_id) as db:
        customer_count = db.execute(
            select(func.count())
            .select_from(Customer)
            .where(Customer.tenant_id == tenant_id)
        ).scalar_one()
        assert customer_count == 1, (
            "a divergent replay must not have created a second customer"
        )


def test_concurrent_same_idempotency_key_creates_exactly_one_customer(
    make_shop, settings
):
    """The concurrent counterpart to
    `test_duplicate_create_customer_idempotency_key_same_content_is_a_noop`.

    Mirrors `test_concurrent_same_idempotency_key_posts_exactly_one_txn`: two threads,
    two independent sessions and connections, racing the exact same `idempotency_key`
    and the exact same content. The advisory lock in `_check_idempotency` is taken
    *before* the customer row is created here, which is what stops both threads from
    reading "no envelope" and each inserting its own customer.
    """
    tenant_id, owner_id, _ = make_shop()
    key = uuid.uuid4()

    with tenant_session(tenant_id) as db:
        device_id = _make_device(db, tenant_id, owner_id)

    results: dict[str, tuple] = {}
    barrier = threading.Barrier(2)

    def attempt(name: str) -> None:
        try:
            with tenant_session(tenant_id) as db:
                barrier.wait(timeout=5)
                result = ledger_service.create_customer(
                    db,
                    settings,
                    tenant_id=tenant_id,
                    actor_user_id=owner_id,
                    actor_device_id=device_id,
                    name="Farida",
                    opening_balance_paise=15_000,
                    idempotency_key=key,
                )
            results[name] = ("success", result.id)
        except AppError as exc:
            results[name] = ("error", exc.code)
        except Exception:
            results[name] = ("unexpected", traceback.format_exc())

    t1 = threading.Thread(target=attempt, args=("A",))
    t2 = threading.Thread(target=attempt, args=("B",))
    t1.start()
    t2.start()
    t1.join(timeout=30)
    t2.join(timeout=30)

    outcomes = [results.get("A"), results.get("B")]
    assert all(outcomes), f"a thread did not complete in time: {outcomes}"
    unexpected = [o for o in outcomes if o[0] == "unexpected"]
    assert not unexpected, "unexpected exception in a thread:\n" + "\n".join(
        o[1] for o in unexpected
    )
    successes = [o for o in outcomes if o[0] == "success"]
    errors = [o for o in outcomes if o[0] == "error"]
    assert successes, f"neither thread created the customer: {outcomes}"
    assert all(e[1] == ErrorCode.IDEMPOTENCY_CONFLICT for e in errors), (
        f"the loser must fail cleanly, not with a raw database error: {outcomes}"
    )
    customer_ids = {s[1] for s in successes}
    assert len(customer_ids) == 1, (
        f"two different customers were created for one idempotency key: {customer_ids}"
    )

    with tenant_session(tenant_id) as db:
        customer_count = db.execute(
            select(func.count())
            .select_from(Customer)
            .where(Customer.tenant_id == tenant_id)
        ).scalar_one()
        assert customer_count == 1, "exactly one customer must exist for one key"

        txn_count = db.execute(
            select(func.count())
            .select_from(Txn)
            .where(Txn.tenant_id == tenant_id, Txn.kind == TxnKind.OPENING)
        ).scalar_one()
        assert txn_count == 1, "exactly one opening-balance txn must exist for one key"


# ------------------------------------- customer creation idempotency, zero balance


def test_duplicate_create_customer_idempotency_key_same_content_is_a_noop_zero_balance(
    make_shop, settings
):
    """The zero-opening-balance counterpart to
    `test_duplicate_create_customer_idempotency_key_same_content_is_a_noop`.

    This is the gap an independent reviewer found: before `sync_envelope.customer_id`
    existed, a zero-balance `create_customer` posted no txn, so the only
    replay-recovery mechanism (reading the customer back off the opening txn's AR
    line) had nothing to read -- `_check_idempotency`/`_record_envelope` were skipped
    for this path entirely, and a duplicate request created a second customer with
    the same name every time. From the server's side, a retry after a lost response
    is indistinguishable from this same-key-same-content duplicate call, so this one
    test covers both.
    """
    tenant_id, owner_id, _ = make_shop()
    key = uuid.uuid4()

    with tenant_session(tenant_id) as db:
        device_id = _make_device(db, tenant_id, owner_id)

    with tenant_session(tenant_id) as db:
        first = ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            name="Zoya",
            opening_balance_paise=0,
            idempotency_key=key,
        )
        first_id = first.id

    with tenant_session(tenant_id) as db:
        second = ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            name="Zoya",
            opening_balance_paise=0,
            idempotency_key=key,
        )

    assert second.id == first_id, "the replay must return the same customer"

    with tenant_session(tenant_id) as db:
        customer_count = db.execute(
            select(func.count())
            .select_from(Customer)
            .where(Customer.tenant_id == tenant_id)
        ).scalar_one()
        assert customer_count == 1, "the replay must not create a second customer row"

        txn_count = db.execute(
            select(func.count())
            .select_from(Txn)
            .where(Txn.tenant_id == tenant_id, Txn.kind == TxnKind.OPENING)
        ).scalar_one()
        assert txn_count == 0, "a zero-balance create must never post a txn"


def test_duplicate_create_customer_different_content_raises_conflict_zero_balance(
    make_shop, settings
):
    """The zero-opening-balance counterpart to
    `test_duplicate_create_customer_idempotency_key_different_content_raises_conflict`.
    """
    tenant_id, owner_id, _ = make_shop()
    key = uuid.uuid4()

    with tenant_session(tenant_id) as db:
        device_id = _make_device(db, tenant_id, owner_id)

    with tenant_session(tenant_id) as db:
        ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            name="Zoya",
            opening_balance_paise=0,
            idempotency_key=key,
        )

    with pytest.raises(AppError) as exc_info:
        with tenant_session(tenant_id) as db:
            ledger_service.create_customer(
                db,
                settings,
                tenant_id=tenant_id,
                actor_user_id=owner_id,
                actor_device_id=device_id,
                name="Zainab",  # different name, same key
                opening_balance_paise=0,
                idempotency_key=key,
            )
    assert exc_info.value.code == ErrorCode.IDEMPOTENCY_CONFLICT

    with tenant_session(tenant_id) as db:
        customer_count = db.execute(
            select(func.count())
            .select_from(Customer)
            .where(Customer.tenant_id == tenant_id)
        ).scalar_one()
        assert customer_count == 1, (
            "a divergent replay must not have created a second customer"
        )


def test_concurrent_same_idempotency_key_creates_exactly_one_customer_zero_balance(
    make_shop, settings
):
    """The zero-opening-balance counterpart to
    `test_concurrent_same_idempotency_key_creates_exactly_one_customer`. Mirrors its
    structure exactly: two threads, two independent sessions and connections, racing
    the exact same `idempotency_key` and the exact same content, with no opening
    balance at all -- so, before this fix, no txn and therefore no idempotency
    enforcement of any kind.
    """
    tenant_id, owner_id, _ = make_shop()
    key = uuid.uuid4()

    with tenant_session(tenant_id) as db:
        device_id = _make_device(db, tenant_id, owner_id)

    results: dict[str, tuple] = {}
    barrier = threading.Barrier(2)

    def attempt(name: str) -> None:
        try:
            with tenant_session(tenant_id) as db:
                barrier.wait(timeout=5)
                result = ledger_service.create_customer(
                    db,
                    settings,
                    tenant_id=tenant_id,
                    actor_user_id=owner_id,
                    actor_device_id=device_id,
                    name="Imran",
                    opening_balance_paise=0,
                    idempotency_key=key,
                )
            results[name] = ("success", result.id)
        except AppError as exc:
            results[name] = ("error", exc.code)
        except Exception:
            results[name] = ("unexpected", traceback.format_exc())

    t1 = threading.Thread(target=attempt, args=("A",))
    t2 = threading.Thread(target=attempt, args=("B",))
    t1.start()
    t2.start()
    t1.join(timeout=30)
    t2.join(timeout=30)

    outcomes = [results.get("A"), results.get("B")]
    assert all(outcomes), f"a thread did not complete in time: {outcomes}"
    unexpected = [o for o in outcomes if o[0] == "unexpected"]
    assert not unexpected, "unexpected exception in a thread:\n" + "\n".join(
        o[1] for o in unexpected
    )
    successes = [o for o in outcomes if o[0] == "success"]
    errors = [o for o in outcomes if o[0] == "error"]
    assert successes, f"neither thread created the customer: {outcomes}"
    assert all(e[1] == ErrorCode.IDEMPOTENCY_CONFLICT for e in errors), (
        f"the loser must fail cleanly, not with a raw database error: {outcomes}"
    )
    customer_ids = {s[1] for s in successes}
    assert len(customer_ids) == 1, (
        f"two different customers were created for one idempotency key: {customer_ids}"
    )

    with tenant_session(tenant_id) as db:
        customer_count = db.execute(
            select(func.count())
            .select_from(Customer)
            .where(Customer.tenant_id == tenant_id)
        ).scalar_one()
        assert customer_count == 1, "exactly one customer must exist for one key"

        txn_count = db.execute(
            select(func.count())
            .select_from(Txn)
            .where(Txn.tenant_id == tenant_id, Txn.kind == TxnKind.OPENING)
        ).scalar_one()
        assert txn_count == 0, "a zero-balance create must never post a txn"


# ------------------------------------------------------------------ idempotency


def test_duplicate_idempotency_key_same_content_is_a_noop(make_shop, settings):
    tenant_id, owner_id, _ = make_shop()
    when = utcnow()
    key = uuid.uuid4()

    with tenant_session(tenant_id) as db:
        customer = ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            name="Deepa",
            idempotency_key=uuid.uuid4(),
        )
        customer_id = customer.id
        device_id = _make_device(db, tenant_id, owner_id)

    with tenant_session(tenant_id) as db:
        first = ledger_service.record_udhaar(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            customer_id=customer_id,
            amount_paise=20_000,
            note="milk",
            occurred_at=when,
            business_date=when.date(),
            idempotency_key=key,
        )

    with tenant_session(tenant_id) as db:
        second = ledger_service.record_udhaar(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            customer_id=customer_id,
            amount_paise=20_000,
            note="milk",
            occurred_at=when,
            business_date=when.date(),
            idempotency_key=key,
        )

    assert second["txn_id"] == first["txn_id"]
    assert second["new_balance_paise"] == first["new_balance_paise"] == 20_000

    with tenant_session(tenant_id) as db:
        txn_count = db.execute(
            select(func.count())
            .select_from(Txn)
            .where(Txn.tenant_id == tenant_id, Txn.kind == TxnKind.SALE)
        ).scalar_one()
        assert txn_count == 1, "the replay must not create a second txn"


def test_duplicate_idempotency_key_different_content_raises_conflict(make_shop, settings):
    tenant_id, owner_id, _ = make_shop()
    when = utcnow()
    key = uuid.uuid4()

    with tenant_session(tenant_id) as db:
        customer = ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            name="Kiran",
            idempotency_key=uuid.uuid4(),
        )
        customer_id = customer.id
        device_id = _make_device(db, tenant_id, owner_id)

    with tenant_session(tenant_id) as db:
        ledger_service.record_udhaar(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            customer_id=customer_id,
            amount_paise=20_000,
            note="milk",
            occurred_at=when,
            business_date=when.date(),
            idempotency_key=key,
        )

    with pytest.raises(AppError) as exc_info:
        with tenant_session(tenant_id) as db:
            ledger_service.record_udhaar(
                db,
                tenant_id=tenant_id,
                actor_user_id=owner_id,
                actor_device_id=device_id,
                customer_id=customer_id,
                amount_paise=30_000,  # different amount, same key
                note="milk",
                occurred_at=when,
                business_date=when.date(),
                idempotency_key=key,
            )
    assert exc_info.value.code == ErrorCode.IDEMPOTENCY_CONFLICT

    with tenant_session(tenant_id) as db:
        txn_count = db.execute(
            select(func.count())
            .select_from(Txn)
            .where(Txn.tenant_id == tenant_id, Txn.kind == TxnKind.SALE)
        ).scalar_one()
        assert txn_count == 1, "a divergent replay must not have posted a second txn"


def test_concurrent_same_idempotency_key_posts_exactly_one_txn(make_shop, settings):
    """The concurrent counterpart to `test_duplicate_idempotency_key_same_content_is_a_noop`.

    Two threads, two independent sessions and connections, racing the exact same
    `idempotency_key` with the exact same content. This is what the advisory lock in
    `ledger.service._check_idempotency` exists to serialise: unlocked, both threads
    read "no envelope", both post a complete txn + sale + ledger lines, and they
    collide only at the end on `sync_envelope`'s primary key. Real PostgreSQL locking
    is the entire thing under test, so this would pass trivially and prove nothing
    against a mock or SQLite.

    The loser is allowed either outcome: it may return the winner's stored result
    (what it does when the winner commits before the loser re-reads) or a clean
    `IDEMPOTENCY_CONFLICT`. What it may *not* do is post a second transaction, and
    that is the assertion that matters -- one `txn` row, one envelope, and a balance
    of 20,000 paise rather than 40,000.
    """
    tenant_id, owner_id, _ = make_shop()
    when = utcnow()
    key = uuid.uuid4()

    with tenant_session(tenant_id) as db:
        customer = ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            name="Anita",
            idempotency_key=uuid.uuid4(),
        )
        customer_id = customer.id
        device_id = _make_device(db, tenant_id, owner_id)

    results: dict[str, tuple] = {}
    barrier = threading.Barrier(2)

    def attempt(name: str) -> None:
        try:
            with tenant_session(tenant_id) as db:
                # Inside the transaction, so both threads are racing with a
                # connection already open and a tenant already set.
                barrier.wait(timeout=5)
                result = ledger_service.record_udhaar(
                    db,
                    tenant_id=tenant_id,
                    actor_user_id=owner_id,
                    actor_device_id=device_id,
                    customer_id=customer_id,
                    amount_paise=20_000,
                    note="milk",
                    occurred_at=when,
                    business_date=when.date(),
                    idempotency_key=key,
                )
            results[name] = ("success", result)
        except AppError as exc:
            results[name] = ("error", exc.code)
        except Exception:
            # Anything other than AppError (a deadlock, a broken barrier, the raw
            # IntegrityError this fix exists to prevent) must be surfaced, not lost:
            # a bare `except AppError` would leave `results[name]` unset and report
            # a misleading "did not complete in time" for what is actually the
            # unhandled database error under test.
            results[name] = ("unexpected", traceback.format_exc())

    t1 = threading.Thread(target=attempt, args=("A",))
    t2 = threading.Thread(target=attempt, args=("B",))
    t1.start()
    t2.start()
    t1.join(timeout=30)
    t2.join(timeout=30)

    outcomes = [results.get("A"), results.get("B")]
    assert all(outcomes), f"a thread did not complete in time: {outcomes}"
    unexpected = [o for o in outcomes if o[0] == "unexpected"]
    assert not unexpected, "unexpected exception in a thread:\n" + "\n".join(
        o[1] for o in unexpected
    )
    successes = [o for o in outcomes if o[0] == "success"]
    errors = [o for o in outcomes if o[0] == "error"]
    assert successes, f"neither thread recorded the udhaar: {outcomes}"
    assert all(e[1] == ErrorCode.IDEMPOTENCY_CONFLICT for e in errors), (
        f"the loser must fail cleanly, not with a raw database error: {outcomes}"
    )
    txn_ids = {s[1]["txn_id"] for s in successes}
    assert len(txn_ids) == 1, (
        f"two different transactions were posted for one idempotency key: {txn_ids}"
    )

    with tenant_session(tenant_id) as db:
        txn_count = db.execute(
            select(func.count())
            .select_from(Txn)
            .where(Txn.tenant_id == tenant_id, Txn.kind == TxnKind.SALE)
        ).scalar_one()
        assert txn_count == 1, "exactly one txn must exist for one idempotency key"

        envelope_count = db.execute(
            select(func.count())
            .select_from(SyncEnvelope)
            .where(
                SyncEnvelope.tenant_id == tenant_id,
                SyncEnvelope.idempotency_key == key,
            )
        ).scalar_one()
        assert envelope_count == 1

        (txn_id,) = txn_ids
        assert _ledger_line_sum(db, tenant_id, txn_id) == 0, "the posted txn must balance"
        fetched = ledger_service.get_customer(
            db, tenant_id=tenant_id, customer_id=customer_id
        )
        assert fetched["balance_paise"] == 20_000, (
            "the customer was charged twice for one idempotency key"
        )


# -------------------------------------------------------------------------- RLS


def test_rls_blocks_cross_tenant_access_to_customer_and_txn(make_shop, settings):
    """Same attack style as test_isolation.py: raw SQL, no tenant filter, as the app role.

    Covers two of the five new tables directly; the migration applies the identical
    policy pattern to all five, which `tests/test_isolation.py`'s table-sweep tests
    already exercise generically.
    """
    tenant_a, owner_a, _ = make_shop("Ledger Shop A")
    tenant_b, owner_b, _ = make_shop("Ledger Shop B")

    when = utcnow()
    with tenant_session(tenant_a) as db:
        customer_a = ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_a,
            actor_user_id=owner_a,
            name="A's customer",
            idempotency_key=uuid.uuid4(),
        )
        result_a = ledger_service.record_udhaar(
            db,
            tenant_id=tenant_a,
            actor_user_id=owner_a,
            actor_device_id=None,
            customer_id=customer_a.id,
            amount_paise=5_000,
            note=None,
            occurred_at=when,
            business_date=when.date(),
            idempotency_key=uuid.uuid4(),
        )

    with tenant_session(tenant_b) as db:
        # Targeted lookups for shop A's exact rows, from shop B's session.
        customer_count = db.execute(
            text(f"SELECT count(*) FROM {SCHEMA}.customer WHERE id = :i"),
            {"i": customer_a.id},
        ).scalar_one()
        assert customer_count == 0, "shop B could see shop A's customer"

        txn_count = db.execute(
            text(f"SELECT count(*) FROM {SCHEMA}.txn WHERE id = :i"),
            {"i": result_a["txn_id"]},
        ).scalar_one()
        assert txn_count == 0, "shop B could see shop A's txn"

        # Unfiltered SELECTs must still show only shop B's own rows (none yet).
        assert db.execute(text(f"SELECT count(*) FROM {SCHEMA}.customer")).scalar_one() == 0
        assert db.execute(text(f"SELECT count(*) FROM {SCHEMA}.txn")).scalar_one() == 0

    with tenant_session(tenant_a) as db:
        # Shop A's own unfiltered SELECT still sees only its own row.
        rows = db.execute(text(f"SELECT tenant_id FROM {SCHEMA}.customer")).scalars().all()
        assert set(rows) == {tenant_a}
