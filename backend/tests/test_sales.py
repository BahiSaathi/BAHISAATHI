"""Itemised sales (D-043): one SALE txn per bill, split settlement, stored lines.

Needs a real PostgreSQL -- see conftest.py's `database` fixture (skipped by default;
opt in with --run-db-tests or BAHI_RUN_DB_TESTS=1). The things under test here are
database behaviour -- the balance trigger, the lines-sum trigger, RLS, the missing
UPDATE/DELETE grants, advisory locks under real concurrency -- so none of it would
mean anything against a mock.
"""

from __future__ import annotations

import base64
import datetime as dt
import json
import threading
import traceback
import uuid
from decimal import Decimal

import pytest
from sqlalchemy import func, select, text
from sqlalchemy.exc import DBAPIError, ProgrammingError

from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.db.base import SCHEMA, utcnow
from bahisaathi.db.session import tenant_session
from bahisaathi.ledger import service as ledger_service
from bahisaathi.ledger.models import (
    AccountKind,
    LedgerLine,
    Sale,
    SaleLine,
    Txn,
    TxnKind,
)
from bahisaathi.sync.models import SyncEnvelope
from bahisaathi.tenancy.models import Device
from tests.factories import assertion_headers, generate_keypair, next_phone

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

DAY = dt.date(2026, 11, 28)


def q(name: str) -> str:
    return f'"{SCHEMA}"."{name}"'


def _make_device(db, tenant_id: uuid.UUID, user_id: uuid.UUID, prefix: str = "A") -> uuid.UUID:
    _, der = generate_keypair()
    device_id = uuid7()
    db.add(
        Device(
            tenant_id=tenant_id,
            id=device_id,
            user_id=user_id,
            public_key_der=der,
            seq_prefix=prefix,
        )
    )
    db.flush()
    return device_id


def _shop_with_device(make_shop):
    tenant_id, owner_id, _ = make_shop()
    with tenant_session(tenant_id) as db:
        device_id = _make_device(db, tenant_id, owner_id)
    return tenant_id, owner_id, device_id


def _customer(settings, tenant_id, owner_id, name="Anita", opening=0) -> uuid.UUID:
    with tenant_session(tenant_id) as db:
        return ledger_service.create_customer(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            name=name,
            opening_balance_paise=opening,
            idempotency_key=uuid.uuid4(),
        ).id


# 2 x Rs 50 + 1.5 kg x Rs 40 = 10,000 + 6,000 = 16,000 paise.
LINES = [
    {"description": "Amul doodh", "qty_base": "2", "unit": "pcs", "unit_price_paise": 5_000},
    {"description": "Chawal", "qty_base": "1.500", "unit": "kg", "unit_price_paise": 4_000},
]


def _sale(
    tenant_id,
    owner_id,
    device_id,
    *,
    lines=LINES,
    customer_id=None,
    discount=0,
    cash=0,
    digital=0,
    note=None,
    key=None,
    business_date=DAY,
    occurred_at=None,
):
    with tenant_session(tenant_id) as db:
        return ledger_service.create_sale(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            customer_id=customer_id,
            lines=lines,
            discount_paise=discount,
            cash_paise=cash,
            digital_paise=digital,
            note=note,
            occurred_at=occurred_at or dt.datetime(2026, 11, 28, 10, 0, tzinfo=dt.UTC),
            business_date=business_date,
            idempotency_key=key or uuid.uuid4(),
        )


def _postings(tenant_id, txn_id) -> list[tuple[str, uuid.UUID | None, int]]:
    with tenant_session(tenant_id) as db:
        rows = db.execute(
            select(LedgerLine.account_kind, LedgerLine.party_id, LedgerLine.amount_paise)
            .where(LedgerLine.tenant_id == tenant_id, LedgerLine.txn_id == txn_id)
            .order_by(LedgerLine.seq)
        ).all()
    return [tuple(r) for r in rows]


def _count(tenant_id, model, *where) -> int:
    with tenant_session(tenant_id) as db:
        return db.execute(
            select(func.count()).select_from(model).where(model.tenant_id == tenant_id, *where)
        ).scalar_one()


def _expect_validation(fn, field: str, reason: str | None = None) -> None:
    with pytest.raises(AppError) as exc_info:
        fn()
    assert exc_info.value.code == ErrorCode.VALIDATION_FAILED
    assert exc_info.value.details.get("field") == field, exc_info.value.details
    if reason is not None:
        assert exc_info.value.details.get("reason") == reason, exc_info.value.details


# ------------------------------------------------------------- line arithmetic


@pytest.mark.parametrize(
    ("qty", "price", "expected"),
    [
        ("2", 5_000, 10_000),
        ("1.500", 4_000, 6_000),
        ("0.333", 100, 33),  # 33.3 -> 33
        ("0.125", 4, 1),  # 0.5 -> 1: half rounds up, never to even
        ("0.375", 4, 2),  # 1.5 -> 2
        ("0.625", 4, 3),  # 2.5 -> 3 (banker's rounding would give 2)
        ("0.001", 1, 0),  # 0.001 -> 0
        ("999999999999.999", 1, 1_000_000_000_000),
    ],
)
def test_line_total_rounds_half_up_at_the_line(qty, price, expected):
    assert ledger_service.line_total_paise(Decimal(qty), price) == expected


# ------------------------------------------------------------------- postings


def test_cash_sale_posts_cash_and_sales_and_stores_lines(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)

    sale = _sale(tenant_id, owner_id, device_id, cash=16_000, note=" counter ")

    assert sale["total_paise"] == 16_000
    assert sale["cash_paise"] == 16_000
    assert sale["digital_paise"] == 0
    assert sale["credit_paise"] == 0
    assert sale["discount_paise"] == 0
    assert sale["settlement"] == "CASH"
    assert sale["has_lines"] is True
    assert sale["bill_number"] == "A-1"
    assert sale["customer_id"] is None
    assert sale["customer_balance_paise"] is None
    assert sale["note"] == "counter"
    assert [(ln["seq"], ln["description"], ln["qty_base"], ln["line_total_paise"])
            for ln in sale["lines"]] == [
        (1, "Amul doodh", Decimal("2.000"), 10_000),
        (2, "Chawal", Decimal("1.500"), 6_000),
    ]

    assert _postings(tenant_id, sale["txn_id"]) == [
        (AccountKind.CASH, None, 16_000),
        (AccountKind.SALES, None, -16_000),
    ]
    with tenant_session(tenant_id) as db:
        txn = db.get(Txn, (tenant_id, sale["txn_id"]))
        assert txn.kind == TxnKind.SALE
        assert txn.actor_device_id == device_id


def test_credit_sale_posts_receivable_against_the_customer(make_shop, settings):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    customer_id = _customer(settings, tenant_id, owner_id)

    sale = _sale(tenant_id, owner_id, device_id, customer_id=customer_id)

    assert sale["settlement"] == "CREDIT"
    assert sale["credit_paise"] == 16_000
    assert sale["customer_name"] == "Anita"
    assert sale["customer_balance_paise"] == 16_000
    assert _postings(tenant_id, sale["txn_id"]) == [
        (AccountKind.AR, customer_id, 16_000),
        (AccountKind.SALES, None, -16_000),
    ]
    with tenant_session(tenant_id) as db:
        customer = ledger_service.get_customer(
            db, tenant_id=tenant_id, customer_id=customer_id
        )
    assert customer["balance_paise"] == 16_000


def test_split_sale_with_discount_posts_every_leg_and_balances(make_shop, settings):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    customer_id = _customer(settings, tenant_id, owner_id)

    # subtotal 16,000 - discount 1,000 = total 15,000 = 5,000 cash + 4,000 UPI + 6,000 udhaar
    sale = _sale(
        tenant_id,
        owner_id,
        device_id,
        customer_id=customer_id,
        discount=1_000,
        cash=5_000,
        digital=4_000,
    )

    assert sale["total_paise"] == 15_000
    assert sale["credit_paise"] == 6_000
    assert sale["settlement"] == "SPLIT"
    assert sale["customer_balance_paise"] == 6_000
    postings = _postings(tenant_id, sale["txn_id"])
    assert postings == [
        (AccountKind.CASH, None, 5_000),
        (AccountKind.DIGITAL, None, 4_000),
        (AccountKind.AR, customer_id, 6_000),
        (AccountKind.DISCOUNT, None, 1_000),
        (AccountKind.SALES, None, -16_000),
    ]
    assert sum(p[2] for p in postings) == 0


def test_partly_paid_sale_with_customer_leaves_only_the_unpaid_part_as_udhaar(
    make_shop, settings
):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    customer_id = _customer(settings, tenant_id, owner_id)

    sale = _sale(tenant_id, owner_id, device_id, customer_id=customer_id, digital=10_000)

    assert sale["settlement"] == "SPLIT"
    assert sale["credit_paise"] == 6_000
    assert sale["customer_balance_paise"] == 6_000


def test_fully_paid_sale_with_customer_adds_no_udhaar(make_shop, settings):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    customer_id = _customer(settings, tenant_id, owner_id)

    sale = _sale(tenant_id, owner_id, device_id, customer_id=customer_id, cash=16_000)

    assert sale["settlement"] == "CASH"
    assert sale["customer_balance_paise"] == 0
    assert all(p[0] != AccountKind.AR for p in _postings(tenant_id, sale["txn_id"]))


def test_sale_is_audited(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    sale = _sale(tenant_id, owner_id, device_id, cash=16_000)

    with tenant_session(tenant_id) as db:
        row = db.execute(
            text(
                f"SELECT actor_user_id, actor_device_id, detail FROM {q('audit_log')} "
                "WHERE action = 'SALE_RECORDED' AND target_id = :t"
            ),
            {"t": str(sale["txn_id"])},
        ).one()
    assert row.actor_user_id == owner_id
    assert row.actor_device_id == device_id
    assert row.detail["bill_number"] == "A-1"
    assert row.detail["total_paise"] == 16_000


# ----------------------------------------------------------------- validation


def test_credit_without_a_customer_is_refused_and_writes_nothing(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)

    _expect_validation(
        lambda: _sale(tenant_id, owner_id, device_id, cash=10_000),
        "customer_id",
        "credit_requires_customer",
    )
    assert _count(tenant_id, Txn) == 0
    assert _count(tenant_id, Sale) == 0


def test_discount_larger_than_subtotal_is_refused(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    _expect_validation(
        lambda: _sale(tenant_id, owner_id, device_id, discount=16_001),
        "discount_paise",
        "exceeds_subtotal",
    )


def test_discount_equal_to_subtotal_is_a_zero_total_and_refused(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    _expect_validation(
        lambda: _sale(tenant_id, owner_id, device_id, discount=16_000),
        "lines",
        "zero_total",
    )


def test_received_more_than_total_is_refused(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    _expect_validation(
        lambda: _sale(tenant_id, owner_id, device_id, cash=10_000, digital=6_001),
        "cash_paise",
        "received_exceeds_total",
    )
    assert _count(tenant_id, Txn) == 0


@pytest.mark.parametrize(
    ("line", "field"),
    [
        ({"qty_base": 1.5}, "lines[0].qty_base"),  # float quantity
        ({"qty_base": "1.2345"}, "lines[0].qty_base"),  # more than 3 decimals
        ({"qty_base": "0"}, "lines[0].qty_base"),
        ({"qty_base": "-1"}, "lines[0].qty_base"),
        ({"qty_base": "abc"}, "lines[0].qty_base"),
        ({"qty_base": "NaN"}, "lines[0].qty_base"),
        ({"unit_price_paise": 50.0}, "lines[0].unit_price_paise"),  # float money
        ({"unit_price_paise": True}, "lines[0].unit_price_paise"),
        ({"unit_price_paise": -1}, "lines[0].unit_price_paise"),
        ({"unit_price_paise": 2**63}, "lines[0].unit_price_paise"),
        ({"description": "   "}, "lines[0].description"),
        ({"description": "x" * 201}, "lines[0].description"),
        ({"unit": "u" * 17}, "lines[0].unit"),
    ],
)
def test_bad_line_is_refused_before_anything_is_written(make_shop, line, field):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    bad = {"description": "Doodh", "qty_base": "1", "unit_price_paise": 5_000, **line}

    _expect_validation(lambda: _sale(tenant_id, owner_id, device_id, lines=[bad]), field)
    assert _count(tenant_id, Txn) == 0


def test_line_total_beyond_bigint_is_refused_cleanly(make_shop):
    """Both inputs in range, the product not: a clean 422, never a DB overflow."""
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    huge = [
        {
            "description": "Gold",
            "qty_base": "999999999999.999",
            "unit_price_paise": 9_000_000_000_000_000_000,
        }
    ]
    _expect_validation(
        lambda: _sale(tenant_id, owner_id, device_id, lines=huge),
        "lines[0]",
        "line_total_out_of_range",
    )


def test_subtotal_beyond_bigint_is_refused_cleanly(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    line = {
        "description": "Gold",
        "qty_base": "1",
        "unit_price_paise": 5_000_000_000_000_000_000,
    }
    _expect_validation(
        lambda: _sale(tenant_id, owner_id, device_id, lines=[line, line]),
        "lines",
        "subtotal_out_of_range",
    )


@pytest.mark.parametrize("field", ["discount", "cash", "digital"])
def test_negative_or_float_settlement_amounts_are_refused(make_shop, field):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    _expect_validation(
        lambda: _sale(tenant_id, owner_id, device_id, **{field: -1}), f"{field}_paise"
    )
    _expect_validation(
        lambda: _sale(tenant_id, owner_id, device_id, **{field: 100.0}), f"{field}_paise"
    )


def test_empty_and_oversized_bills_are_refused(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    _expect_validation(
        lambda: _sale(tenant_id, owner_id, device_id, lines=[]), "lines", "empty"
    )
    many = [
        {"description": f"i{i}", "qty_base": "1", "unit_price_paise": 1} for i in range(101)
    ]
    _expect_validation(
        lambda: _sale(tenant_id, owner_id, device_id, lines=many, cash=101),
        "lines",
        "too_many",
    )


def test_unknown_customer_is_not_found(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    with pytest.raises(AppError) as exc_info:
        _sale(tenant_id, owner_id, device_id, customer_id=uuid.uuid4())
    assert exc_info.value.code == ErrorCode.NOT_FOUND


def test_a_sale_needs_a_device(make_shop):
    tenant_id, owner_id, _ = make_shop()
    _expect_validation(lambda: _sale(tenant_id, owner_id, None, cash=16_000), "device")


def test_another_shops_customer_cannot_be_billed(make_shop, settings):
    """IDOR: a customer id from shop B, used in shop A, is simply not found (RLS)."""
    tenant_a, owner_a, device_a = _shop_with_device(make_shop)
    tenant_b, owner_b, _ = make_shop()
    foreign_customer = _customer(settings, tenant_b, owner_b, name="Other shop")

    with pytest.raises(AppError) as exc_info:
        _sale(tenant_a, owner_a, device_a, customer_id=foreign_customer)
    assert exc_info.value.code == ErrorCode.NOT_FOUND
    assert _count(tenant_a, Txn) == 0


# ---------------------------------------------------------------- bill numbers


def test_bill_numbers_are_sequential_per_device_prefix(make_shop):
    tenant_id, owner_id, device_a = _shop_with_device(make_shop)
    with tenant_session(tenant_id) as db:
        device_b = _make_device(db, tenant_id, owner_id, prefix="B")

    bills = [
        _sale(tenant_id, owner_id, device_a, cash=16_000)["bill_number"],
        _sale(tenant_id, owner_id, device_a, cash=16_000)["bill_number"],
        _sale(tenant_id, owner_id, device_b, cash=16_000)["bill_number"],
        _sale(tenant_id, owner_id, device_a, cash=16_000)["bill_number"],
    ]
    assert bills == ["A-1", "A-2", "B-1", "A-3"]


def test_bill_numbers_continue_past_nine_numerically(make_shop):
    """`max()` over the text would put A-9 above A-10 and hand out A-10 twice."""
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    bills = [
        _sale(tenant_id, owner_id, device_id, cash=16_000)["bill_number"] for _ in range(11)
    ]
    assert bills[-2:] == ["A-10", "A-11"]


def test_concurrent_sales_get_distinct_bill_numbers(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    workers = 4
    barrier = threading.Barrier(workers)
    results: dict[int, tuple] = {}

    def attempt(n: int) -> None:
        try:
            with tenant_session(tenant_id) as db:
                barrier.wait(timeout=5)
                sale = ledger_service.create_sale(
                    db,
                    tenant_id=tenant_id,
                    actor_user_id=owner_id,
                    actor_device_id=device_id,
                    customer_id=None,
                    lines=LINES,
                    discount_paise=0,
                    cash_paise=16_000,
                    digital_paise=0,
                    note=f"till {n}",
                    occurred_at=utcnow(),
                    business_date=DAY,
                    idempotency_key=uuid.uuid4(),
                )
            results[n] = ("success", sale["bill_number"])
        except Exception:
            results[n] = ("unexpected", traceback.format_exc())

    threads = [threading.Thread(target=attempt, args=(n,)) for n in range(workers)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=30)

    assert len(results) == workers, f"a thread did not finish: {results}"
    failures = [r[1] for r in results.values() if r[0] != "success"]
    assert not failures, "\n".join(failures)
    assert sorted(r[1] for r in results.values()) == ["A-1", "A-2", "A-3", "A-4"]


# --------------------------------------------------------------- idempotency


def test_replay_with_same_content_returns_the_same_sale(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    key = uuid.uuid4()

    first = _sale(tenant_id, owner_id, device_id, cash=16_000, key=key)
    second = _sale(tenant_id, owner_id, device_id, cash=16_000, key=key)

    assert second["txn_id"] == first["txn_id"]
    assert second["bill_number"] == first["bill_number"] == "A-1"
    assert _count(tenant_id, Txn) == 1
    assert _count(tenant_id, SaleLine) == 2
    assert _count(tenant_id, SyncEnvelope) == 1


def test_replay_with_different_content_is_a_conflict(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    key = uuid.uuid4()
    _sale(tenant_id, owner_id, device_id, cash=16_000, key=key)

    changed = [dict(LINES[0], unit_price_paise=5_100), LINES[1]]
    with pytest.raises(AppError) as exc_info:
        _sale(tenant_id, owner_id, device_id, lines=changed, cash=16_200, key=key)
    assert exc_info.value.code == ErrorCode.IDEMPOTENCY_CONFLICT
    assert _count(tenant_id, Txn) == 1


def test_concurrent_same_key_posts_exactly_one_sale(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    key = uuid.uuid4()
    when = utcnow()
    barrier = threading.Barrier(2)
    results: dict[str, tuple] = {}

    def attempt(name: str) -> None:
        try:
            with tenant_session(tenant_id) as db:
                barrier.wait(timeout=5)
                sale = ledger_service.create_sale(
                    db,
                    tenant_id=tenant_id,
                    actor_user_id=owner_id,
                    actor_device_id=device_id,
                    customer_id=None,
                    lines=LINES,
                    discount_paise=0,
                    cash_paise=16_000,
                    digital_paise=0,
                    note=None,
                    occurred_at=when,
                    business_date=DAY,
                    idempotency_key=key,
                )
            results[name] = ("success", sale["txn_id"])
        except AppError as exc:
            results[name] = ("error", exc.code)
        except Exception:
            results[name] = ("unexpected", traceback.format_exc())

    threads = [threading.Thread(target=attempt, args=(n,)) for n in ("A", "B")]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=30)

    outcomes = list(results.values())
    assert len(outcomes) == 2, f"a thread did not finish: {results}"
    unexpected = [o[1] for o in outcomes if o[0] == "unexpected"]
    assert not unexpected, "\n".join(unexpected)
    assert all(o[1] == ErrorCode.IDEMPOTENCY_CONFLICT for o in outcomes if o[0] == "error")
    assert len({o[1] for o in outcomes if o[0] == "success"}) == 1
    assert _count(tenant_id, Txn) == 1
    assert _count(tenant_id, Sale) == 1


# ------------------------------------------------------- database enforcement


def test_lines_that_do_not_add_up_are_rejected_at_commit(make_shop):
    """The deferred `sale_lines_sum` trigger, not application code, is the guarantee.

    An extra line inserted later -- by a bug, or by anything holding the app role --
    makes the lines disagree with the stored total, and the commit must fail.
    """
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    sale = _sale(tenant_id, owner_id, device_id, cash=16_000)

    with pytest.raises(DBAPIError) as exc_info:
        with tenant_session(tenant_id) as db:
            db.add(
                SaleLine(
                    tenant_id=tenant_id,
                    txn_id=sale["txn_id"],
                    seq=3,
                    description="smuggled",
                    qty_base=Decimal("1"),
                    unit=None,
                    unit_price_paise=100,
                    line_total_paise=100,
                )
            )
            db.flush()
    assert "lines do not add up" in str(exc_info.value)
    assert _count(tenant_id, SaleLine) == 2


def test_app_role_cannot_update_or_delete_sale_lines(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    sale = _sale(tenant_id, owner_id, device_id, cash=16_000)

    for statement in (
        f"UPDATE {q('sale_line')} SET line_total_paise = 1",
        f"DELETE FROM {q('sale_line')}",
        f"UPDATE {q('sale')} SET total_paise = 1",
        f"DELETE FROM {q('sale')}",
    ):
        with pytest.raises(ProgrammingError) as exc_info:
            with tenant_session(tenant_id) as db:
                db.execute(text(statement))
        assert "permission denied" in str(exc_info.value).lower(), statement

    with tenant_session(tenant_id) as db:
        stored = ledger_service.get_sale(db, tenant_id=tenant_id, txn_id=sale["txn_id"])
    assert [ln["line_total_paise"] for ln in stored["lines"]] == [10_000, 6_000]
    assert stored["total_paise"] == 16_000


def test_sales_are_invisible_across_tenants(make_shop):
    tenant_a, owner_a, device_a = _shop_with_device(make_shop)
    tenant_b, _, _ = make_shop()
    sale = _sale(tenant_a, owner_a, device_a, cash=16_000)

    with tenant_session(tenant_b) as db:
        with pytest.raises(AppError) as exc_info:
            ledger_service.get_sale(db, tenant_id=tenant_b, txn_id=sale["txn_id"])
        assert exc_info.value.code == ErrorCode.NOT_FOUND
        # Not even asking for tenant A's id directly gets past RLS.
        with pytest.raises(AppError):
            ledger_service.get_sale(db, tenant_id=tenant_a, txn_id=sale["txn_id"])
        visible = db.execute(text(f"SELECT count(*) FROM {q('sale_line')}")).scalar_one()
        assert visible == 0
        assert ledger_service.list_sales(db, tenant_id=tenant_b) == []


# ----------------------------------------------------------- reads and reports


def test_list_sales_is_newest_first_and_filters(make_shop, settings):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    customer_id = _customer(settings, tenant_id, owner_id)
    earlier = dt.date(2026, 11, 27)

    old = _sale(tenant_id, owner_id, device_id, cash=16_000, business_date=earlier)
    mid = _sale(tenant_id, owner_id, device_id, customer_id=customer_id)
    new = _sale(tenant_id, owner_id, device_id, cash=16_000)

    with tenant_session(tenant_id) as db:
        everything = ledger_service.list_sales(db, tenant_id=tenant_id)
        today = ledger_service.list_sales(db, tenant_id=tenant_id, date_from=DAY, date_to=DAY)
        for_customer = ledger_service.list_sales(
            db, tenant_id=tenant_id, customer_id=customer_id
        )
        limited = ledger_service.list_sales(db, tenant_id=tenant_id, limit=1)

    assert [s["txn_id"] for s in everything] == [new["txn_id"], mid["txn_id"], old["txn_id"]]
    assert [s["txn_id"] for s in today] == [new["txn_id"], mid["txn_id"]]
    assert [s["txn_id"] for s in for_customer] == [mid["txn_id"]]
    assert [s["txn_id"] for s in limited] == [new["txn_id"]]


def test_dashboard_counts_only_sales_and_real_money_movement(make_shop, settings):
    """D-043: Sales = SALE txns only; Money In/Out = CASH/DIGITAL actually moved.

    An opening balance is neither a sale nor money received -- it moves to
    OWNER_EQUITY -- so it must not inflate either figure.
    """
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    customer_id = _customer(settings, tenant_id, owner_id, opening=7_000)

    with tenant_session(tenant_id) as db:
        opening_txn = db.execute(
            select(Txn.id).where(Txn.tenant_id == tenant_id, Txn.kind == TxnKind.OPENING)
        ).scalar_one()
    assert sorted(p[:1] + p[2:] for p in _postings(tenant_id, opening_txn)) == sorted(
        [(AccountKind.AR, 7_000), (AccountKind.OWNER_EQUITY, -7_000)]
    )

    # Itemised sale: 16,000 subtotal, 1,000 discount, 9,000 cash + 6,000 udhaar.
    _sale(tenant_id, owner_id, device_id, customer_id=customer_id, discount=1_000, cash=9_000)
    when = dt.datetime(2026, 11, 28, 12, 0, tzinfo=dt.UTC)
    with tenant_session(tenant_id) as db:
        ledger_service.record_udhaar(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            customer_id=customer_id,
            amount_paise=5_000,
            note=None,
            occurred_at=when,
            business_date=DAY,
            idempotency_key=uuid.uuid4(),
        )
        ledger_service.record_payment(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            customer_id=customer_id,
            amount_paise=3_000,
            method="DIGITAL",
            note=None,
            occurred_at=when,
            business_date=DAY,
            idempotency_key=uuid.uuid4(),
        )

    with tenant_session(tenant_id) as db:
        summary = ledger_service.dashboard_summary(db, tenant_id=tenant_id, business_date=DAY)
        other_day = ledger_service.dashboard_summary(
            db, tenant_id=tenant_id, business_date=dt.date(2026, 11, 29)
        )
        balance = ledger_service.get_customer(db, tenant_id=tenant_id, customer_id=customer_id)

    # Net sales: 15,000 (itemised, after discount) + 5,000 (udhaar) -- not the payment,
    # not the opening balance.
    assert summary["total_paise"] == 20_000
    assert summary["money_in_paise"] == 9_000 + 3_000
    assert summary["money_out_paise"] == 0
    assert other_day["total_paise"] == 0
    # 7,000 opening + 6,000 + 5,000 - 3,000.
    assert balance["balance_paise"] == 15_000


# ------------------------------------------------------------------ HTTP API


def _onboard(client, otp_sender):
    phone = next_phone()
    created = client.post(
        "/v1/shops",
        json={"shop_name": "Sale Kirana", "owner_phone": phone, "owner_name": "Owner"},
    )
    assert created.status_code == 201, created.text
    private, der = generate_keypair()
    requested = client.post("/v1/auth/otp/request", json={"phone": phone})
    assert requested.status_code == 200, requested.text
    verified = client.post(
        "/v1/auth/otp/verify",
        json={
            "request_id": requested.json()["request_id"],
            "code": otp_sender.last_code(),
            "phone": phone,
            "device_public_key_b64": base64.b64encode(der).decode(),
        },
    )
    assert verified.status_code == 200, verified.text
    return verified.json(), private


def _signed_post(client, session, private, path: str, payload: dict):
    body = json.dumps(payload, separators=(",", ":")).encode()
    return client.post(
        path,
        content=body,
        headers={
            "Authorization": f"Bearer {session['access_token']}",
            "Content-Type": "application/json",
            **assertion_headers(private, method="POST", path=path, body=body),
        },
    )


def _sale_payload(**overrides) -> dict:
    payload = {
        "lines": LINES,
        "cash_paise": 16_000,
        "occurred_at": "2026-11-28T10:00:00+05:30",
        "business_date": "2026-11-28",
        "idempotency_key": str(uuid.uuid4()),
    }
    payload.update(overrides)
    return payload


def test_api_creates_lists_and_reads_a_sale(client, otp_sender):
    session, private = _onboard(client, otp_sender)
    auth = {"Authorization": f"Bearer {session['access_token']}"}

    created = _signed_post(client, session, private, "/v1/sales", _sale_payload())
    assert created.status_code == 201, created.text
    sale = created.json()
    assert sale["bill_number"] == f"{session['seq_prefix']}-1"
    assert sale["total_paise"] == 16_000
    assert sale["settlement"] == "CASH"
    # Quantities come back as decimal strings, never JSON numbers.
    assert [ln["qty_base"] for ln in sale["lines"]] == ["2.000", "1.500"]

    listed = client.get("/v1/sales", params={"from": "2026-11-28", "to": "2026-11-28"},
                        headers=auth)
    assert listed.status_code == 200, listed.text
    assert [s["txn_id"] for s in listed.json()] == [sale["txn_id"]]
    assert client.get("/v1/sales", params={"from": "2026-11-29"}, headers=auth).json() == []

    fetched = client.get(f"/v1/sales/{sale['txn_id']}", headers=auth)
    assert fetched.status_code == 200
    assert fetched.json() == sale

    summary = client.get(
        "/v1/dashboard/summary", params={"business_date": "2026-11-28"}, headers=auth
    ).json()
    assert summary["total_paise"] == 16_000
    assert summary["money_in_paise"] == 16_000


def test_api_sale_requires_a_device_signature(client, otp_sender):
    session, _ = _onboard(client, otp_sender)
    response = client.post(
        "/v1/sales",
        json=_sale_payload(),
        headers={"Authorization": f"Bearer {session['access_token']}"},
    )
    assert response.status_code == 401, response.text
    listed = client.get(
        "/v1/sales", headers={"Authorization": f"Bearer {session['access_token']}"}
    )
    assert listed.json() == []


def test_api_sale_with_a_signature_from_another_key_is_refused(client, otp_sender):
    session, _ = _onboard(client, otp_sender)
    impostor, _ = generate_keypair()
    response = _signed_post(client, session, impostor, "/v1/sales", _sale_payload())
    assert response.status_code == 401, response.text


@pytest.mark.parametrize(
    "overrides",
    [
        {"lines": [dict(LINES[0], qty_base=1.5)]},  # quantity as a JSON number
        {"lines": [dict(LINES[0], qty_base=2)]},
        {"lines": [dict(LINES[0], unit_price_paise=5000.0)]},  # money as a JSON float
        {"cash_paise": 16000.0},
        {"discount_paise": -1},
        {"lines": []},
        {"total_paise": 1},  # the client never supplies a total
    ],
)
def test_api_refuses_malformed_sales_and_writes_nothing(client, otp_sender, overrides):
    session, private = _onboard(client, otp_sender)
    response = _signed_post(client, session, private, "/v1/sales", _sale_payload(**overrides))
    assert response.status_code == 422, response.text
    listed = client.get(
        "/v1/sales", headers={"Authorization": f"Bearer {session['access_token']}"}
    )
    assert listed.json() == []


def test_api_replay_and_conflict(client, otp_sender):
    session, private = _onboard(client, otp_sender)
    payload = _sale_payload()

    first = _signed_post(client, session, private, "/v1/sales", payload)
    again = _signed_post(client, session, private, "/v1/sales", payload)
    assert first.status_code == again.status_code == 201
    assert again.json()["txn_id"] == first.json()["txn_id"]

    divergent = _signed_post(
        client, session, private, "/v1/sales", dict(payload, note="different")
    )
    assert divergent.status_code == 409, divergent.text
    assert divergent.json()["error"]["code"] == "IDEMPOTENCY_CONFLICT"


def test_api_cannot_read_another_shops_sale(client, otp_sender):
    session_a, private_a = _onboard(client, otp_sender)
    session_b, _ = _onboard(client, otp_sender)
    sale = _signed_post(client, session_a, private_a, "/v1/sales", _sale_payload()).json()

    response = client.get(
        f"/v1/sales/{sale['txn_id']}",
        headers={"Authorization": f"Bearer {session_b['access_token']}"},
    )
    assert response.status_code == 404
