"""F4: suppliers, purchases, Payment Out and weighted-average costing (migration 0008, D-050).

Needs a real PostgreSQL. Beyond the usual (validation, idempotency, isolation, grants),
these prove the accounting: a purchase is atomic and balanced; costs flow at weighted
average with pre-F4 stock uncosted and sold first; the INVENTORY balance always equals the
pool; and F1's sale postings, dashboard and Daybook figures are unchanged by costing.
"""

from __future__ import annotations

import datetime as dt
import threading
import traceback
import uuid
from decimal import Decimal

import pytest
from sqlalchemy import func, select, text
from sqlalchemy.exc import DBAPIError, ProgrammingError

from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.inventory import service as inventory
from bahisaathi.inventory.models import ProductCostState, StockMovement
from bahisaathi.ledger import service as ledger_service
from bahisaathi.ledger.models import AccountKind, LedgerLine, SaleLine, Txn, TxnKind
from bahisaathi.purchasing import service as purchasing
from bahisaathi.purchasing.models import PurchaseLine
from tests.factories import next_phone, owner_session
from tests.test_inventory import _adjust, _item, _signed
from tests.test_sales import (
    DAY,
    _customer,
    _make_device,
    _onboard,
    _sale,
    _shop_with_device,
    _signed_post,
    q,
)

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

WHEN = dt.datetime(2026, 11, 28, 11, 0, tzinfo=dt.UTC)


def _supplier(
    settings, tenant_id, owner_id, device_id, name="Gupta Traders", opening=0, key=None
):
    with owner_session(tenant_id) as db:
        return purchasing.create_supplier(
            db,
            settings,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            name=name,
            phone=None,
            opening_balance_paise=opening,
            idempotency_key=key or uuid.uuid4(),
        )


def _buy(
    tenant_id,
    owner_id,
    device_id,
    lines,
    *,
    supplier_id=None,
    cash=0,
    digital=0,
    key=None,
    bill_no=None,
    day=DAY,
):
    with owner_session(tenant_id) as db:
        return purchasing.create_purchase(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            supplier_id=supplier_id,
            supplier_bill_no=bill_no,
            lines=lines,
            cash_paise=cash,
            digital_paise=digital,
            note=None,
            occurred_at=WHEN,
            business_date=day,
            idempotency_key=key or uuid.uuid4(),
        )


def _line(product_id, qty="10", cost=9_000):
    return {"product_id": product_id, "qty_base": qty, "unit_cost_paise": cost}


def _postings(tenant_id, txn_id):
    with owner_session(tenant_id) as db:
        return [
            tuple(r)
            for r in db.execute(
                select(LedgerLine.account_kind, LedgerLine.amount_paise)
                .where(LedgerLine.tenant_id == tenant_id, LedgerLine.txn_id == txn_id)
                .order_by(LedgerLine.seq)
            ).all()
        ]


def _account_balance(tenant_id, account):
    with owner_session(tenant_id) as db:
        return int(
            db.execute(
                select(func.coalesce(func.sum(LedgerLine.amount_paise), 0)).where(
                    LedgerLine.tenant_id == tenant_id, LedgerLine.account_kind == account
                )
            ).scalar_one()
        )


def _state(tenant_id, product_id) -> ProductCostState:
    with owner_session(tenant_id) as db:
        s = db.get(ProductCostState, (tenant_id, product_id))
        db.expunge(s)
        return s


def _assert_books_conserved(tenant_id):
    """INVENTORY = SUM(pool values); costed + uncosted = SUM(movements), every item."""
    with owner_session(tenant_id) as db:
        states = (
            db.execute(select(ProductCostState).where(ProductCostState.tenant_id == tenant_id))
            .scalars()
            .all()
        )
        pool = sum(s.costed_total_paise for s in states)
        for s in states:
            moved = Decimal(
                db.execute(
                    select(func.coalesce(func.sum(StockMovement.qty_base), 0)).where(
                        StockMovement.tenant_id == tenant_id,
                        StockMovement.product_id == s.product_id,
                    )
                ).scalar_one()
            )
            assert s.costed_qty + s.uncosted_qty == moved, s.product_id
    assert _account_balance(tenant_id, AccountKind.INVENTORY) == pool


def _expect(fn, code, field=None, reason=None):
    with pytest.raises(AppError) as exc_info:
        fn()
    assert exc_info.value.code == code, exc_info.value.details
    if field is not None:
        assert exc_info.value.details.get("field") == field, exc_info.value.details
    if reason is not None:
        assert exc_info.value.details.get("reason") == reason, exc_info.value.details


# ------------------------------------------------------------------------- suppliers


def test_a_supplier_with_dues_from_before_posts_ap_against_owner_equity(make_shop, settings):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    key = uuid.uuid4()
    s = _supplier(settings, tenant_id, owner_id, device_id, opening=50_000, key=key)
    again = _supplier(settings, tenant_id, owner_id, device_id, opening=50_000, key=key)

    assert again["id"] == s["id"]
    assert s["balance_paise"] == 50_000, "the shop owes Rs 500"
    with owner_session(tenant_id) as db:
        opening = db.execute(
            select(Txn.id).where(Txn.tenant_id == tenant_id, Txn.kind == TxnKind.OPENING)
        ).scalar_one()
        assert len(purchasing.list_suppliers(db, tenant_id=tenant_id)) == 1
    assert _postings(tenant_id, opening) == [
        (AccountKind.AP, -50_000),
        (AccountKind.OWNER_EQUITY, 50_000),
    ]
    zero = _supplier(settings, tenant_id, owner_id, device_id, name="Naya Supplier")
    assert zero["balance_paise"] == 0


# ------------------------------------------------------------------------- purchases


def test_a_purchase_on_credit_receives_stock_at_cost_and_owes_the_supplier(
    make_shop, settings
):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    sup = _supplier(settings, tenant_id, owner_id, device_id)

    p = _buy(
        tenant_id,
        owner_id,
        device_id,
        [_line(item["id"], "10", 9_000)],
        supplier_id=sup["id"],
        bill_no="GT-881",
    )

    assert (p["total_paise"], p["credit_paise"], p["supplier_bill_no"]) == (
        90_000,
        90_000,
        "GT-881",
    )
    assert p["supplier_balance_paise"] == 90_000
    assert p["lines"][0]["qty_base"] == Decimal("10.000")
    assert _postings(tenant_id, p["txn_id"]) == [
        (AccountKind.INVENTORY, 90_000),
        (AccountKind.AP, -90_000),
    ]
    with owner_session(tenant_id) as db:
        [m] = inventory.list_movements(db, tenant_id=tenant_id, product_id=item["id"])
    assert (m["reason"], m["qty_base"], m["unit_cost_paise"]) == (
        "PURCHASE",
        Decimal("10"),
        9_000,
    )
    st = _state(tenant_id, item["id"])
    assert (st.costed_qty, st.costed_total_paise, st.uncosted_qty) == (
        Decimal("10"),
        90_000,
        0,
    )
    _assert_books_conserved(tenant_id)


def test_a_purchase_paid_now_is_money_out_and_never_a_sale(make_shop, settings):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    a = _item(tenant_id, owner_id, device_id, name="A", opening=None)
    b = _item(tenant_id, owner_id, device_id, name="B", unit="pcs", opening=None)
    sup = _supplier(settings, tenant_id, owner_id, device_id)

    p = _buy(
        tenant_id,
        owner_id,
        device_id,
        [_line(a["id"], "2.5", 4_000), _line(b["id"], "3", 1_500)],
        supplier_id=sup["id"],
        cash=10_000,
        digital=2_000,
    )

    assert (p["total_paise"], p["credit_paise"]) == (14_500, 2_500)
    assert _postings(tenant_id, p["txn_id"]) == [
        (AccountKind.INVENTORY, 14_500),
        (AccountKind.CASH, -10_000),
        (AccountKind.DIGITAL, -2_000),
        (AccountKind.AP, -2_500),
    ]
    with owner_session(tenant_id) as db:
        header = ledger_service.dashboard_summary(db, tenant_id=tenant_id, business_date=DAY)
        [entry] = ledger_service.list_transactions(
            db, tenant_id=tenant_id, date_from=DAY, date_to=DAY
        )
    assert (header["total_paise"], header["money_in_paise"], header["money_out_paise"]) == (
        0,
        0,
        12_000,
    )
    assert (entry["kind"], entry["party_kind"], entry["party_name"]) == (
        "PURCHASE",
        "SUPPLIER",
        "Gupta Traders",
    )
    assert (
        entry["total_paise"],
        entry["money_out_paise"],
        entry["supplier_due_change_paise"],
    ) == (
        14_500,
        12_000,
        2_500,
    )


@pytest.mark.parametrize(
    ("kwargs", "field", "reason"),
    [
        ({"lines": []}, "lines", "empty"),
        (
            {"lines": [{"qty_base": "1", "unit_cost_paise": 100}]},
            "lines[0].product_id",
            "required",
        ),
        ({"lines": "QTY"}, "lines[0].qty_base", None),
        ({"lines": "COST"}, "lines[0].unit_cost_paise", None),
        ({"lines": "ZERO"}, "lines", "zero_total"),
        ({"cash": 90_001}, "cash_paise", "paid_exceeds_total"),
        ({"supplier": False}, "supplier_id", "credit_requires_supplier"),
        ({"bill_no": "x" * 41}, "supplier_bill_no", None),
    ],
)
def test_bad_purchases_are_refused_and_nothing_is_written(
    make_shop, settings, kwargs, field, reason
):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    sup = _supplier(settings, tenant_id, owner_id, device_id)
    lines = kwargs.get("lines", [_line(item["id"])])
    if lines == "QTY":
        lines = [_line(item["id"], qty="1.2345")]
    elif lines == "COST":
        lines = [_line(item["id"], cost=90.5)]
    elif lines == "ZERO":
        lines = [_line(item["id"], cost=0)]

    _expect(
        lambda: _buy(
            tenant_id,
            owner_id,
            device_id,
            lines,
            supplier_id=None if kwargs.get("supplier") is False else sup["id"],
            cash=kwargs.get("cash", 0),
            bill_no=kwargs.get("bill_no"),
        ),
        ErrorCode.VALIDATION_FAILED,
        field,
        reason,
    )
    with owner_session(tenant_id) as db:
        assert (
            db.execute(
                select(func.count())
                .select_from(Txn)
                .where(Txn.tenant_id == tenant_id, Txn.kind == TxnKind.PURCHASE)
            ).scalar_one()
            == 0
        )
    assert _state(tenant_id, item["id"]).costed_qty == 0


def test_unknown_archived_and_foreign_items_or_suppliers_are_refused(make_shop, settings):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    other, other_owner, other_device = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    old = _item(tenant_id, owner_id, device_id, name="Old", opening=None)
    with owner_session(tenant_id) as db:
        inventory.update_product(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            product_id=old["id"],
            archived=True,
        )
    theirs = _item(other, other_owner, other_device, opening=None)
    their_sup = _supplier(settings, other, other_owner, other_device)

    _expect(
        lambda: _buy(tenant_id, owner_id, device_id, [_line(uuid.uuid4())], cash=90_000),
        ErrorCode.NOT_FOUND,
        "lines[0].product_id",
    )
    _expect(
        lambda: _buy(tenant_id, owner_id, device_id, [_line(theirs["id"])], cash=90_000),
        ErrorCode.NOT_FOUND,
        "lines[0].product_id",
    )
    _expect(
        lambda: _buy(tenant_id, owner_id, device_id, [_line(old["id"])], cash=90_000),
        ErrorCode.VALIDATION_FAILED,
        "lines[0].product_id",
        "archived",
    )
    _expect(
        lambda: _buy(
            tenant_id, owner_id, device_id, [_line(item["id"])], supplier_id=their_sup["id"]
        ),
        ErrorCode.NOT_FOUND,
        "supplier_id",
    )


def test_a_purchase_replay_receives_nothing_twice_and_a_divergent_one_conflicts(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    key = uuid.uuid4()
    first = _buy(tenant_id, owner_id, device_id, [_line(item["id"])], cash=90_000, key=key)
    again = _buy(tenant_id, owner_id, device_id, [_line(item["id"])], cash=90_000, key=key)

    assert again["txn_id"] == first["txn_id"]
    assert _state(tenant_id, item["id"]).costed_qty == Decimal("10")
    _expect(
        lambda: _buy(
            tenant_id,
            owner_id,
            device_id,
            [_line(item["id"], cost=9_100)],
            cash=91_000,
            key=key,
        ),
        ErrorCode.IDEMPOTENCY_CONFLICT,
    )


def test_purchase_lines_that_do_not_add_up_are_rejected_at_commit(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    p = _buy(tenant_id, owner_id, device_id, [_line(item["id"])], cash=90_000)

    with pytest.raises(DBAPIError) as exc_info:
        with owner_session(tenant_id) as db:
            db.add(
                PurchaseLine(
                    tenant_id=tenant_id,
                    txn_id=p["txn_id"],
                    seq=2,
                    product_id=item["id"],
                    qty_base=Decimal("1"),
                    unit_cost_paise=1,
                    line_total_paise=1,
                )
            )
            db.flush()
    assert "lines do not add up" in str(exc_info.value)


# -------------------------------------------------------- costing through sales


def _sell(tenant_id, owner_id, device_id, product_id, qty, price=11_000, **kw):
    total = int(Decimal(qty) * price)
    return _sale(
        tenant_id,
        owner_id,
        device_id,
        cash=total,
        lines=[
            {
                "description": "item",
                "qty_base": qty,
                "unit_price_paise": price,
                "product_id": product_id,
            },
        ],
        **kw,
    )


def test_selling_a_bought_item_posts_cogs_at_weighted_average(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    _buy(tenant_id, owner_id, device_id, [_line(item["id"], "10", 9_000)], cash=90_000)
    _buy(tenant_id, owner_id, device_id, [_line(item["id"], "10", 11_000)], cash=110_000)

    sale = _sell(tenant_id, owner_id, device_id, item["id"], "2.5", price=12_000)

    # F1's lines first, exactly as before; costing appended after them.
    assert _postings(tenant_id, sale["txn_id"]) == [
        (AccountKind.CASH, 30_000),
        (AccountKind.SALES, -30_000),
        (AccountKind.COGS, 25_000),
        (AccountKind.INVENTORY, -25_000),
    ]
    with owner_session(tenant_id) as db:
        line = db.execute(
            select(SaleLine).where(
                SaleLine.tenant_id == tenant_id, SaleLine.txn_id == sale["txn_id"]
            )
        ).scalar_one()
    assert (line.cogs_paise, line.cost_basis) == (25_000, "WAC")
    _assert_books_conserved(tenant_id)


def test_pre_f4_stock_is_uncosted_and_sold_first(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="5")  # no purchase behind it
    assert _state(tenant_id, item["id"]).uncosted_qty == Decimal("5")
    _buy(tenant_id, owner_id, device_id, [_line(item["id"], "10", 9_000)], cash=90_000)

    straddle = _sell(tenant_id, owner_id, device_id, item["id"], "7")  # 5 uncosted + 2 pool
    clean = _sell(tenant_id, owner_id, device_id, item["id"], "1")
    with owner_session(tenant_id) as db:
        lines = {
            ln.txn_id: (ln.cogs_paise, ln.cost_basis)
            for ln in db.execute(
                select(SaleLine).where(SaleLine.tenant_id == tenant_id)
            ).scalars()
        }
    assert lines[straddle["txn_id"]] == (
        18_000,
        "UNKNOWN",
    ), "real cost posted, line not fully costed"
    assert lines[clean["txn_id"]] == (9_000, "WAC")
    assert _account_balance(tenant_id, AccountKind.COGS) == 27_000
    _assert_books_conserved(tenant_id)


def test_a_purchase_after_negative_stock_recognises_the_cost_of_goods_already_sold(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    early = _sell(tenant_id, owner_id, device_id, item["id"], "2")  # stock -2, cost unknown

    p = _buy(tenant_id, owner_id, device_id, [_line(item["id"], "10", 9_000)], cash=90_000)

    assert _postings(tenant_id, p["txn_id"]) == [
        (AccountKind.INVENTORY, 72_000),
        (AccountKind.COGS, 18_000),
        (AccountKind.CASH, -90_000),
    ]
    assert _postings(tenant_id, early["txn_id"]) == [
        (AccountKind.CASH, 22_000),
        (AccountKind.SALES, -22_000),
    ], "the earlier sale itself is never rewritten"
    _assert_books_conserved(tenant_id)


def test_damage_and_counts_are_valued_at_weighted_average(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    _buy(tenant_id, owner_id, device_id, [_line(item["id"], "10", 9_000)], cash=90_000)

    damage = _adjust(tenant_id, owner_id, device_id, item["id"], reason="DAMAGE", qty="1")
    found = _adjust(
        tenant_id, owner_id, device_id, item["id"], reason="CORRECTION", counted="10"
    )
    lost = _adjust(
        tenant_id, owner_id, device_id, item["id"], reason="CORRECTION", counted="8"
    )

    assert _postings(tenant_id, damage["movement"]["txn_id"]) == [
        (AccountKind.STOCK_ADJUSTMENT, 9_000),
        (AccountKind.INVENTORY, -9_000),
    ]
    assert _postings(tenant_id, found["movement"]["txn_id"]) == [], "found goods have no cost"
    # 9 costed + 1 found (uncosted): losing 2 takes the uncosted 1 first, then 1 at 9,000.
    assert _postings(tenant_id, lost["movement"]["txn_id"]) == [
        (AccountKind.STOCK_ADJUSTMENT, 9_000),
        (AccountKind.INVENTORY, -9_000),
    ]
    _assert_books_conserved(tenant_id)


def test_f1_figures_are_unchanged_by_costing(make_shop, settings):
    """The regression plan: costing adds COGS lines and nothing else moves."""
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    customer_id = _customer(settings, tenant_id, owner_id)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    _buy(
        tenant_id,
        owner_id,
        device_id,
        [_line(item["id"], "10", 9_000)],
        cash=90_000,
        day=dt.date(2026, 11, 27),
    )

    sale = _sale(
        tenant_id,
        owner_id,
        device_id,
        customer_id=customer_id,
        discount=1_000,
        cash=5_000,
        digital=4_000,
        lines=[
            {
                "description": "Chawal",
                "qty_base": "1",
                "unit_price_paise": 11_000,
                "product_id": item["id"],
            },
            {"description": "typed", "qty_base": "1", "unit_price_paise": 5_000},
        ],
    )

    assert _postings(tenant_id, sale["txn_id"])[:5] == [
        (AccountKind.CASH, 5_000),
        (AccountKind.DIGITAL, 4_000),
        (AccountKind.AR, 6_000),
        (AccountKind.DISCOUNT, 1_000),
        (AccountKind.SALES, -16_000),
    ], "exactly F1's postings for this bill"
    assert sale["total_paise"] == 15_000 and sale["credit_paise"] == 6_000
    with owner_session(tenant_id) as db:
        header = ledger_service.dashboard_summary(db, tenant_id=tenant_id, business_date=DAY)
        [entry] = ledger_service.list_transactions(
            db, tenant_id=tenant_id, date_from=DAY, date_to=DAY
        )
        balance = ledger_service.get_customer(db, tenant_id=tenant_id, customer_id=customer_id)
    assert (header["total_paise"], header["money_in_paise"], header["money_out_paise"]) == (
        15_000,
        9_000,
        0,
    )
    assert (entry["total_paise"], entry["money_in_paise"], entry["udhaar_change_paise"]) == (
        15_000,
        9_000,
        6_000,
    )
    assert balance["balance_paise"] == 6_000


def test_two_concurrent_sales_of_one_item_cannot_lose_a_cost_update(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    _buy(tenant_id, owner_id, device_id, [_line(item["id"], "10", 9_000)], cash=90_000)
    # Two counters (devices A and B): different bill-number locks, so nothing but the
    # cost-state row lock stands between the two read-modify-writes of the pool.
    with owner_session(tenant_id) as db:
        device_b = _make_device(db, tenant_id, owner_id, prefix="B")
    barrier = threading.Barrier(2)
    errors: list[str] = []

    def sell(device) -> None:
        try:
            with owner_session(tenant_id) as db:
                barrier.wait(timeout=5)
                ledger_service.create_sale(
                    db,
                    tenant_id=tenant_id,
                    actor_user_id=owner_id,
                    actor_device_id=device,
                    customer_id=None,
                    discount_paise=0,
                    cash_paise=33_000,
                    digital_paise=0,
                    note=None,
                    occurred_at=WHEN,
                    business_date=DAY,
                    idempotency_key=uuid.uuid4(),
                    lines=[
                        {
                            "description": "x",
                            "qty_base": "3",
                            "unit_price_paise": 11_000,
                            "product_id": item["id"],
                        }
                    ],
                )
        except Exception:
            errors.append(traceback.format_exc())

    threads = [threading.Thread(target=sell, args=(d,)) for d in (device_id, device_b)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=30)

    assert not errors, "\n".join(errors)
    st = _state(tenant_id, item["id"])
    assert (st.costed_qty, st.costed_total_paise) == (Decimal("4"), 36_000)
    assert _account_balance(tenant_id, AccountKind.COGS) == 54_000
    _assert_books_conserved(tenant_id)


# ----------------------------------------------------------------------- Payment Out


def test_payment_out_settles_dues_and_may_go_into_advance(make_shop, settings):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    sup = _supplier(settings, tenant_id, owner_id, device_id, opening=30_000)

    def pay(amount, method="CASH", key=None):
        with owner_session(tenant_id) as db:
            return purchasing.record_payment_out(
                db,
                tenant_id=tenant_id,
                actor_user_id=owner_id,
                actor_device_id=device_id,
                supplier_id=sup["id"],
                amount_paise=amount,
                method=method,
                note=None,
                occurred_at=WHEN,
                business_date=DAY,
                idempotency_key=key or uuid.uuid4(),
            )

    key = uuid.uuid4()
    first = pay(20_000, "DIGITAL", key=key)
    assert first["new_balance_paise"] == 10_000
    assert pay(20_000, "DIGITAL", key=key)["txn_id"] == first["txn_id"], "replay"
    assert _postings(tenant_id, first["txn_id"]) == [
        (AccountKind.AP, 20_000),
        (AccountKind.DIGITAL, -20_000),
    ]
    assert pay(15_000)["new_balance_paise"] == -5_000, "an advance, recorded not refused"
    _expect(lambda: pay(0), ErrorCode.VALIDATION_FAILED, "amount_paise")
    _expect(lambda: pay(100, "UPI"), ErrorCode.VALIDATION_FAILED, "method")
    with owner_session(tenant_id) as db:
        header = ledger_service.dashboard_summary(db, tenant_id=tenant_id, business_date=DAY)
    assert header["money_out_paise"] == 35_000


# ---------------------------------------------------------- database enforcement


def test_the_app_role_cannot_rewrite_purchases_or_delete_cost_state(make_shop, settings):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    sup = _supplier(settings, tenant_id, owner_id, device_id, opening=100)
    _buy(tenant_id, owner_id, device_id, [_line(item["id"])], supplier_id=sup["id"])
    with owner_session(tenant_id) as db:
        purchasing.record_payment_out(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            supplier_id=sup["id"],
            amount_paise=100,
            method="CASH",
            note=None,
            occurred_at=WHEN,
            business_date=DAY,
            idempotency_key=uuid.uuid4(),
        )

    for statement in (
        f"UPDATE {q('purchase')} SET total_paise = 1",
        f"DELETE FROM {q('purchase')}",
        f"UPDATE {q('purchase_line')} SET unit_cost_paise = 1",
        f"DELETE FROM {q('purchase_line')}",
        f"UPDATE {q('supplier_payment')} SET amount_paise = 1",
        f"DELETE FROM {q('supplier_payment')}",
        f"DELETE FROM {q('product_cost_state')}",
        f"DELETE FROM {q('supplier')}",
    ):
        with pytest.raises(ProgrammingError) as exc_info:
            with owner_session(tenant_id) as db:
                db.execute(text(statement))
        assert "permission denied" in str(exc_info.value).lower(), statement


def test_another_shops_suppliers_and_purchases_are_invisible(make_shop, settings):
    tenant_a, owner_a, device_a = _shop_with_device(make_shop)
    tenant_b, _, _ = _shop_with_device(make_shop)
    item = _item(tenant_a, owner_a, device_a, opening=None)
    sup = _supplier(settings, tenant_a, owner_a, device_a)
    p = _buy(tenant_a, owner_a, device_a, [_line(item["id"])], supplier_id=sup["id"])

    with owner_session(tenant_b) as db:
        assert purchasing.list_suppliers(db, tenant_id=tenant_b) == []
        assert purchasing.list_purchases(db, tenant_id=tenant_b) == []
        for fn in (
            lambda: purchasing.get_purchase(db, tenant_id=tenant_a, txn_id=p["txn_id"]),
            lambda: purchasing.get_supplier(db, tenant_id=tenant_a, supplier_id=sup["id"]),
        ):
            with pytest.raises(AppError) as exc_info:
                fn()
            assert exc_info.value.code == ErrorCode.NOT_FOUND
        assert (
            db.execute(text(f"SELECT count(*) FROM {q('product_cost_state')}")).scalar_one()
            == 0
        )


# ------------------------------------------------------------------------- HTTP API


def _helper(client, otp_sender, owner, owner_key):
    from tests.factories import signed_owner_post
    from tests.test_api import _sign_in

    phone = next_phone()
    created = signed_owner_post(
        client, owner, owner_key, "/v1/users", {"phone": phone, "display_name": "Helper"}
    )
    assert created.status_code == 201, created.text
    return _sign_in(client, otp_sender, phone)


def _api_item(client, session, key):
    r = _signed(
        client,
        session,
        key,
        "POST",
        "/v1/products",
        {
            "name": "Atta",
            "unit": "kg",
            "sale_price_paise": 5_000,
            "occurred_at": "2026-11-28T09:00:00+05:30",
            "business_date": "2026-11-28",
            "idempotency_key": str(uuid.uuid4()),
        },
    )
    assert r.status_code == 201, r.text
    return r.json()["id"]


def test_api_helpers_buy_but_only_the_owner_pays_out(client, otp_sender):
    owner, okey = _onboard(client, otp_sender)
    helper, hkey = _helper(client, otp_sender, owner, okey)
    pid = _api_item(client, owner, okey)

    sup = _signed_post(
        client,
        helper,
        hkey,
        "/v1/suppliers",
        {"name": "Gupta Traders", "idempotency_key": str(uuid.uuid4())},
    )
    assert sup.status_code == 201, sup.text
    sid = sup.json()["id"]
    bought = _signed_post(
        client,
        helper,
        hkey,
        "/v1/purchases",
        {
            "supplier_id": sid,
            "lines": [{"product_id": pid, "qty_base": "20", "unit_cost_paise": 4_000}],
            "cash_paise": 30_000,
            "occurred_at": "2026-11-28T10:00:00+05:30",
            "business_date": "2026-11-28",
            "idempotency_key": str(uuid.uuid4()),
        },
    )
    assert bought.status_code == 201, bought.text
    # Supplier dues are the owner's (counter view, F7.4): the helper's reply leaves them out.
    assert (bought.json()["total_paise"], bought.json()["supplier_balance_paise"]) == (
        80_000,
        None,
    )
    o_auth = {"Authorization": f"Bearer {owner['access_token']}"}
    assert client.get(f"/v1/suppliers/{sid}", headers=o_auth).json()["balance_paise"] == 50_000
    assert bought.json()["lines"][0]["qty_base"] == "20.000"

    pay = {
        "amount_paise": 50_000,
        "method": "CASH",
        "occurred_at": "2026-11-28T12:00:00+05:30",
        "business_date": "2026-11-28",
        "idempotency_key": str(uuid.uuid4()),
    }
    refused = _signed_post(client, helper, hkey, f"/v1/suppliers/{sid}/payments", pay)
    assert refused.status_code == 403
    assert refused.json()["error"]["details"]["required_role"] == "OWNER"
    paid = _signed_post(client, owner, okey, f"/v1/suppliers/{sid}/payments", pay)
    assert paid.status_code == 201, paid.text
    assert paid.json()["new_balance_paise"] == 0

    auth = {"Authorization": f"Bearer {owner['access_token']}"}
    stock = client.get(f"/v1/products/{pid}", headers=auth).json()["stock_qty"]
    assert stock == "20.000"
    assert [p["txn_id"] for p in client.get("/v1/purchases", headers=auth).json()] == [
        bought.json()["txn_id"]
    ]


@pytest.mark.parametrize(
    "line",
    [
        {"qty_base": "1", "unit_cost_paise": 100},  # no item: purchases are items only
        {"product_id": "PID", "qty_base": 2, "unit_cost_paise": 100},  # quantity as a number
        {"product_id": "PID", "qty_base": "2", "unit_cost_paise": 100.0},  # money as a float
    ],
)
def test_api_refuses_malformed_purchases(client, otp_sender, line):
    owner, okey = _onboard(client, otp_sender)
    pid = _api_item(client, owner, okey)
    if line.get("product_id") == "PID":
        line = {**line, "product_id": pid}
    r = _signed_post(
        client,
        owner,
        okey,
        "/v1/purchases",
        {
            "lines": [line],
            "cash_paise": 200,
            "occurred_at": "2026-11-28T10:00:00+05:30",
            "business_date": "2026-11-28",
            "idempotency_key": str(uuid.uuid4()),
        },
    )
    assert r.status_code == 422, r.text


def test_api_isolation_and_signatures(client, otp_sender):
    a, akey = _onboard(client, otp_sender)
    b, _ = _onboard(client, otp_sender)
    pid = _api_item(client, a, akey)
    p = _signed_post(
        client,
        a,
        akey,
        "/v1/purchases",
        {
            "lines": [{"product_id": pid, "qty_base": "1", "unit_cost_paise": 100}],
            "cash_paise": 100,
            "occurred_at": "2026-11-28T10:00:00+05:30",
            "business_date": "2026-11-28",
            "idempotency_key": str(uuid.uuid4()),
        },
    ).json()
    b_auth = {"Authorization": f"Bearer {b['access_token']}"}
    assert client.get(f"/v1/purchases/{p['txn_id']}", headers=b_auth).status_code == 404
    assert client.get("/v1/purchases", headers=b_auth).json() == []
    assert client.get("/v1/suppliers", headers=b_auth).json() == []
    a_auth = {"Authorization": f"Bearer {a['access_token']}"}
    assert client.post("/v1/purchases", json={}, headers=a_auth).status_code == 401
    assert client.get("/v1/suppliers").status_code == 401
