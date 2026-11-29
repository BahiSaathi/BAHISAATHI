"""F3: items and stock (migration 0007, decision D-049).

Needs a real PostgreSQL -- see conftest.py's `database` fixture. What matters most:
stock is exactly the SUM of append-only movements, a sale and its stock movement commit
or fail together, corrections cannot race, and the owner-only rules hold on the server.
"""

from __future__ import annotations

import datetime as dt
import json
import threading
import traceback
import uuid
from decimal import Decimal

import pytest
from sqlalchemy import func, select, text
from sqlalchemy.exc import ProgrammingError

from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.db.session import tenant_session
from bahisaathi.inventory import service as inventory
from bahisaathi.inventory.models import StockMovement
from bahisaathi.ledger import service as ledger_service
from bahisaathi.ledger.models import LedgerLine, SaleLine, Txn, TxnKind
from tests.factories import assertion_headers, next_phone
from tests.test_sales import (
    DAY,
    _customer,
    _onboard,
    _sale,
    _shop_with_device,
    _signed_post,
    q,
)

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

WHEN = dt.datetime(2026, 11, 28, 9, 0, tzinfo=dt.UTC)


def _item(
    tenant_id,
    owner_id,
    device_id,
    *,
    name="Basmati Rice",
    unit="kg",
    price=11_000,
    cost=9_000,
    opening="10",
    low=None,
    key=None,
):
    with tenant_session(tenant_id) as db:
        return inventory.create_product(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            name=name,
            unit=unit,
            sale_price_paise=price,
            purchase_price_paise=cost,
            low_stock_qty=low,
            opening_stock_qty=opening,
            occurred_at=WHEN,
            business_date=DAY,
            idempotency_key=key or uuid.uuid4(),
        )


def _adjust(
    tenant_id,
    owner_id,
    device_id,
    product_id,
    *,
    reason,
    qty=None,
    counted=None,
    key=None,
    note=None,
):
    with tenant_session(tenant_id) as db:
        return inventory.adjust_stock(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            product_id=product_id,
            reason=reason,
            qty=qty,
            counted_qty=counted,
            note=note,
            occurred_at=WHEN,
            business_date=DAY,
            idempotency_key=key or uuid.uuid4(),
        )


def _stock(tenant_id, product_id) -> Decimal:
    with tenant_session(tenant_id) as db:
        return inventory.get_product(db, tenant_id=tenant_id, product_id=product_id)[
            "stock_qty"
        ]


def _movement_sum(tenant_id, product_id) -> Decimal:
    with tenant_session(tenant_id) as db:
        return Decimal(
            db.execute(
                select(func.coalesce(func.sum(StockMovement.qty_base), 0)).where(
                    StockMovement.tenant_id == tenant_id,
                    StockMovement.product_id == product_id,
                )
            ).scalar_one()
        )


def _expect(fn, code, field=None, reason=None):
    with pytest.raises(AppError) as exc_info:
        fn()
    assert exc_info.value.code == code, exc_info.value.details
    if field is not None:
        assert exc_info.value.details.get("field") == field, exc_info.value.details
    if reason is not None:
        assert exc_info.value.details.get("reason") == reason, exc_info.value.details


# ------------------------------------------------------------------ creating items


def test_an_item_with_opening_stock_gets_an_opening_movement_and_no_money(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10.500", low="2")

    assert (item["name"], item["unit"], item["sale_price_paise"]) == (
        "Basmati Rice",
        "kg",
        11_000,
    )
    assert item["stock_qty"] == Decimal("10.500")
    assert (item["is_low"], item["is_negative"], item["archived"]) == (False, False, False)

    with tenant_session(tenant_id) as db:
        [movement] = inventory.list_movements(db, tenant_id=tenant_id, product_id=item["id"])
        txn = db.get(Txn, (tenant_id, movement["txn_id"]))
        money_lines = db.execute(
            select(func.count())
            .select_from(LedgerLine)
            .where(LedgerLine.tenant_id == tenant_id, LedgerLine.txn_id == movement["txn_id"])
        ).scalar_one()
    assert (movement["reason"], movement["qty_base"]) == ("OPENING", Decimal("10.500"))
    assert movement["unit_cost_paise"] == 9_000, "kept for F4's weighted average"
    assert txn.kind == TxnKind.STOCK
    assert money_lines == 0, "costing is F4's: no ledger lines for stock in F3"


def test_an_item_without_opening_stock_posts_nothing_and_still_replays(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    key = uuid.uuid4()
    first = _item(tenant_id, owner_id, device_id, opening=None, key=key)
    again = _item(tenant_id, owner_id, device_id, opening=None, key=key)

    assert again["id"] == first["id"]
    assert first["stock_qty"] == 0
    with tenant_session(tenant_id) as db:
        assert len(inventory.list_products(db, tenant_id=tenant_id)) == 1
        txns = db.execute(
            select(func.count()).select_from(Txn).where(Txn.tenant_id == tenant_id)
        )
        assert txns.scalar_one() == 0
    _expect(
        lambda: _item(tenant_id, owner_id, device_id, opening=None, price=12_000, key=key),
        ErrorCode.IDEMPOTENCY_CONFLICT,
    )


def test_active_names_are_unique_ignoring_case_and_spacing(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    first = _item(tenant_id, owner_id, device_id, name="Basmati Rice")
    _expect(
        lambda: _item(tenant_id, owner_id, device_id, name="  basmati   RICE "),
        ErrorCode.VALIDATION_FAILED,
        "name",
        "duplicate",
    )
    # Archived, the name is free again.
    with tenant_session(tenant_id) as db:
        inventory.update_product(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            product_id=first["id"],
            archived=True,
        )
    second = _item(tenant_id, owner_id, device_id, name="basmati rice")
    assert second["id"] != first["id"]


@pytest.mark.parametrize(
    ("kwargs", "field"),
    [
        ({"unit": "bori"}, "unit"),
        ({"price": 0}, "sale_price_paise"),
        ({"price": -1}, "sale_price_paise"),
        ({"price": 110.5}, "sale_price_paise"),
        ({"cost": -1}, "purchase_price_paise"),
        ({"opening": "1.2345"}, "opening_stock_qty"),
        ({"opening": "-1"}, "opening_stock_qty"),
        ({"opening": 2.5}, "opening_stock_qty"),
        ({"low": "abc"}, "low_stock_qty"),
        ({"name": "   "}, "name"),
        ({"name": "x" * 121}, "name"),
    ],
)
def test_bad_item_details_are_refused_and_nothing_is_written(make_shop, kwargs, field):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    _expect(
        lambda: _item(tenant_id, owner_id, device_id, **kwargs),
        ErrorCode.VALIDATION_FAILED,
        field,
    )
    with tenant_session(tenant_id) as db:
        assert inventory.list_products(db, tenant_id=tenant_id, include_archived=True) == []


# ------------------------------------------------------------------- selling items


def _sell(
    tenant_id,
    owner_id,
    device_id,
    product_id,
    qty="2",
    unit=None,
    price=11_000,
    description="Basmati",
    **kw,
):
    line = {
        "description": description,
        "qty_base": qty,
        "unit_price_paise": price,
        "product_id": product_id,
    }
    if unit is not None:
        line["unit"] = unit
    total = int(Decimal(qty) * price)
    return _sale(tenant_id, owner_id, device_id, lines=[line], cash=total, **kw)


def test_selling_an_item_takes_it_out_of_stock_in_the_same_transaction(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10")

    sale = _sell(tenant_id, owner_id, device_id, item["id"], qty="2.500")

    assert _stock(tenant_id, item["id"]) == Decimal("7.500")
    [line] = sale["lines"]
    assert line["product_id"] == item["id"]
    assert line["unit"] == "kg", "the item's unit is taken by the server"
    with tenant_session(tenant_id) as db:
        movements = inventory.list_movements(db, tenant_id=tenant_id, product_id=item["id"])
    newest = movements[0]
    assert (newest["reason"], newest["qty_base"], newest["txn_id"]) == (
        "SALE",
        Decimal("-2.500"),
        sale["txn_id"],
    )


def test_a_typed_line_stays_amount_only(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10")
    _sale(tenant_id, owner_id, device_id, cash=16_000)  # LINES from test_sales, no product

    assert _stock(tenant_id, item["id"]) == Decimal("10")
    with tenant_session(tenant_id) as db:
        assert (
            db.execute(
                select(func.count())
                .select_from(SaleLine)
                .where(SaleLine.tenant_id == tenant_id, SaleLine.product_id.is_not(None))
            ).scalar_one()
            == 0
        )


def test_stock_may_go_negative_and_is_flagged(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="1", low="2")
    _sell(tenant_id, owner_id, device_id, item["id"], qty="3")

    with tenant_session(tenant_id) as db:
        after = inventory.get_product(db, tenant_id=tenant_id, product_id=item["id"])
    assert after["stock_qty"] == Decimal("-2")
    assert (after["is_negative"], after["is_low"]) == (True, True)


def test_a_wrong_unit_archived_item_or_unknown_item_fails_the_whole_sale(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10")
    old = _item(tenant_id, owner_id, device_id, name="Old Item", opening="5")
    with tenant_session(tenant_id) as db:
        inventory.update_product(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            product_id=old["id"],
            archived=True,
        )

    _expect(
        lambda: _sell(tenant_id, owner_id, device_id, item["id"], unit="g"),
        ErrorCode.VALIDATION_FAILED,
        "lines[0].unit",
        "unit_mismatch",
    )
    _expect(
        lambda: _sell(tenant_id, owner_id, device_id, old["id"]),
        ErrorCode.VALIDATION_FAILED,
        "lines[0].product_id",
        "archived",
    )
    _expect(
        lambda: _sell(tenant_id, owner_id, device_id, uuid.uuid4()),
        ErrorCode.NOT_FOUND,
        "lines[0].product_id",
    )

    assert _stock(tenant_id, item["id"]) == Decimal("10")
    with tenant_session(tenant_id) as db:
        sales = db.execute(
            select(func.count())
            .select_from(Txn)
            .where(Txn.tenant_id == tenant_id, Txn.kind == TxnKind.SALE)
        ).scalar_one()
    assert sales == 0, "nothing of a refused sale is written"


def test_another_shops_item_cannot_be_sold(make_shop):
    tenant_a, owner_a, device_a = _shop_with_device(make_shop)
    tenant_b, owner_b, device_b = _shop_with_device(make_shop)
    theirs = _item(tenant_b, owner_b, device_b, opening="10")

    _expect(
        lambda: _sell(tenant_a, owner_a, device_a, theirs["id"]),
        ErrorCode.NOT_FOUND,
        "lines[0].product_id",
    )
    assert _stock(tenant_b, theirs["id"]) == Decimal("10")


def test_a_sale_replay_does_not_take_stock_twice(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10")
    key = uuid.uuid4()
    first = _sell(tenant_id, owner_id, device_id, item["id"], key=key)
    again = _sell(tenant_id, owner_id, device_id, item["id"], key=key)

    assert again["txn_id"] == first["txn_id"]
    assert _stock(tenant_id, item["id"]) == Decimal("8")


# ------------------------------------------------------------- stock adjustments


def test_damage_and_a_physical_count(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10")

    damage = _adjust(
        tenant_id, owner_id, device_id, item["id"], reason="DAMAGE", qty="1.5", note="chuhe"
    )
    assert damage["movement"]["qty_base"] == Decimal("-1.5")
    assert damage["movement"]["note"] == "chuhe"
    assert damage["product"]["stock_qty"] == Decimal("8.5")

    count = _adjust(
        tenant_id, owner_id, device_id, item["id"], reason="CORRECTION", counted="7"
    )
    assert count["movement"]["qty_base"] == Decimal("-1.5"), "counted 7 against 8.5 on hand"
    assert count["product"]["stock_qty"] == Decimal("7")

    up = _adjust(tenant_id, owner_id, device_id, item["id"], reason="CORRECTION", counted="9")
    assert up["movement"]["qty_base"] == Decimal("2")

    assert (
        _stock(tenant_id, item["id"]) == _movement_sum(tenant_id, item["id"]) == Decimal("9")
    )


def test_bad_adjustments_are_refused(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10")
    pid = item["id"]

    _expect(
        lambda: _adjust(tenant_id, owner_id, device_id, pid, reason="SALE", qty="1"),
        ErrorCode.VALIDATION_FAILED,
        "reason",
    )
    _expect(
        lambda: _adjust(tenant_id, owner_id, device_id, pid, reason="DAMAGE", qty="0"),
        ErrorCode.VALIDATION_FAILED,
        "qty",
    )
    _expect(
        lambda: _adjust(tenant_id, owner_id, device_id, pid, reason="DAMAGE", qty="-1"),
        ErrorCode.VALIDATION_FAILED,
        "qty",
    )
    _expect(
        lambda: _adjust(tenant_id, owner_id, device_id, pid, reason="DAMAGE", counted="1"),
        ErrorCode.VALIDATION_FAILED,
        "counted_qty",
    )
    _expect(
        lambda: _adjust(
            tenant_id, owner_id, device_id, pid, reason="CORRECTION", counted="10"
        ),
        ErrorCode.VALIDATION_FAILED,
        "counted_qty",
        "matches_stock",
    )
    _expect(
        lambda: _adjust(
            tenant_id, owner_id, device_id, uuid.uuid4(), reason="DAMAGE", qty="1"
        ),
        ErrorCode.NOT_FOUND,
    )
    assert _stock(tenant_id, pid) == Decimal("10")


def test_an_adjustment_replays_from_its_count_not_from_todays_stock(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10")
    key = uuid.uuid4()
    first = _adjust(
        tenant_id, owner_id, device_id, item["id"], reason="CORRECTION", counted="7", key=key
    )
    # Stock moves on (a sale) before the retry of the same count arrives.
    _sell(tenant_id, owner_id, device_id, item["id"], qty="1")
    again = _adjust(
        tenant_id, owner_id, device_id, item["id"], reason="CORRECTION", counted="7", key=key
    )

    assert again["movement"]["id"] == first["movement"]["id"]
    assert _stock(tenant_id, item["id"]) == Decimal("6"), "the replay recorded nothing new"
    _expect(
        lambda: _adjust(
            tenant_id,
            owner_id,
            device_id,
            item["id"],
            reason="CORRECTION",
            counted="5",
            key=key,
        ),
        ErrorCode.IDEMPOTENCY_CONFLICT,
    )


def test_two_people_counting_at_once_cannot_both_apply_a_stale_difference(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10")
    barrier = threading.Barrier(2)
    results: dict[str, tuple] = {}

    def attempt(name: str) -> None:
        try:
            with tenant_session(tenant_id) as db:
                barrier.wait(timeout=5)
                inventory.adjust_stock(
                    db,
                    tenant_id=tenant_id,
                    actor_user_id=owner_id,
                    actor_device_id=device_id,
                    product_id=item["id"],
                    reason="CORRECTION",
                    qty=None,
                    counted_qty="7",
                    note=None,
                    occurred_at=WHEN,
                    business_date=DAY,
                    idempotency_key=uuid.uuid4(),
                )
            results[name] = ("success",)
        except AppError as exc:
            results[name] = ("error", exc.details.get("reason"))
        except Exception:
            results[name] = ("unexpected", traceback.format_exc())

    threads = [threading.Thread(target=attempt, args=(n,)) for n in ("A", "B")]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=30)

    outcomes = sorted(results.values())
    assert not [o for o in outcomes if o[0] == "unexpected"], outcomes
    # Unlocked, both would compute 7 - 10 = -3 and leave 4. Locked, the second sees 7.
    assert outcomes == [("error", "matches_stock"), ("success",)], outcomes
    assert _stock(tenant_id, item["id"]) == Decimal("7")


# ---------------------------------------------------------------- editing items


def test_edits_are_audited_and_the_unit_is_locked_once_stock_exists(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10")
    blank = _item(tenant_id, owner_id, device_id, name="Pen", unit="", opening=None)

    with tenant_session(tenant_id) as db:
        updated = inventory.update_product(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            product_id=item["id"],
            sale_price_paise=11_500,
            purchase_price_paise=None,
            low_stock_qty="3",
        )
        detail = db.execute(
            text(
                f"SELECT detail FROM {q('audit_log')} WHERE action = 'PRODUCT_UPDATED' "
                "AND target_id = :t"
            ),
            {"t": str(item["id"])},
        ).scalar_one()
    assert (updated["sale_price_paise"], updated["purchase_price_paise"]) == (11_500, None)
    assert updated["low_stock_qty"] == Decimal("3")
    assert detail["sale_price_paise"] == {"from": 11_000, "to": 11_500}
    assert detail["purchase_price_paise"] == {"from": 9_000, "to": None}

    def change_unit(pid):
        with tenant_session(tenant_id) as db:
            return inventory.update_product(
                db,
                tenant_id=tenant_id,
                actor_user_id=owner_id,
                actor_device_id=device_id,
                product_id=pid,
                unit="g",
            )

    _expect(lambda: change_unit(item["id"]), ErrorCode.VALIDATION_FAILED, "unit", "has_stock")
    assert change_unit(blank["id"])["unit"] == "g", "no movements yet: the unit may change"


def test_archived_items_leave_the_list_but_keep_their_history(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10")
    with tenant_session(tenant_id) as db:
        inventory.update_product(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            product_id=item["id"],
            archived=True,
        )
        assert inventory.list_products(db, tenant_id=tenant_id) == []
        [archived] = inventory.list_products(db, tenant_id=tenant_id, include_archived=True)
        assert archived["archived"] is True
        assert (
            len(inventory.list_movements(db, tenant_id=tenant_id, product_id=item["id"])) == 1
        )
    _expect(
        lambda: _adjust(tenant_id, owner_id, device_id, item["id"], reason="DAMAGE", qty="1"),
        ErrorCode.VALIDATION_FAILED,
        "product_id",
        "archived",
    )


# ----------------------------------------------------- invariants and isolation


def test_stock_equals_the_sum_of_movements_after_a_mixed_history(make_shop, settings):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    customer_id = _customer(settings, tenant_id, owner_id)
    a = _item(tenant_id, owner_id, device_id, name="A", opening="10")
    b = _item(tenant_id, owner_id, device_id, name="B", unit="pcs", price=1_000, opening="5")
    _sell(tenant_id, owner_id, device_id, a["id"], qty="1.250")
    _sale(
        tenant_id,
        owner_id,
        device_id,
        customer_id=customer_id,
        lines=[
            {
                "description": "A",
                "qty_base": "2",
                "unit_price_paise": 11_000,
                "product_id": a["id"],
            },
            {
                "description": "B",
                "qty_base": "3",
                "unit_price_paise": 1_000,
                "product_id": b["id"],
            },
            {"description": "typed", "qty_base": "1", "unit_price_paise": 500},
        ],
    )
    _adjust(tenant_id, owner_id, device_id, b["id"], reason="DAMAGE", qty="1")
    _adjust(tenant_id, owner_id, device_id, a["id"], reason="CORRECTION", counted="6")

    with tenant_session(tenant_id) as db:
        listed = {
            p["id"]: p["stock_qty"] for p in inventory.list_products(db, tenant_id=tenant_id)
        }
    for item, expected in ((a, Decimal("6")), (b, Decimal("1"))):
        assert listed[item["id"]] == _stock(tenant_id, item["id"]) == expected
        assert _movement_sum(tenant_id, item["id"]) == expected


def test_stock_adjustments_stay_out_of_the_money_daybook(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    item = _item(tenant_id, owner_id, device_id, opening="10")
    _adjust(tenant_id, owner_id, device_id, item["id"], reason="DAMAGE", qty="1")
    sale = _sell(tenant_id, owner_id, device_id, item["id"], qty="1")

    with tenant_session(tenant_id) as db:
        entries = ledger_service.list_transactions(db, tenant_id=tenant_id)
        header = ledger_service.dashboard_summary(db, tenant_id=tenant_id, business_date=DAY)
    assert [e["txn_id"] for e in entries] == [sale["txn_id"]]
    assert header["total_paise"] == 11_000


def test_the_app_role_cannot_rewrite_stock_history_or_delete_items(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    _item(tenant_id, owner_id, device_id, opening="10")

    for statement in (
        f"UPDATE {q('stock_movement')} SET qty_base = 999",
        f"DELETE FROM {q('stock_movement')}",
        f"DELETE FROM {q('product')}",
    ):
        with pytest.raises(ProgrammingError) as exc_info:
            with tenant_session(tenant_id) as db:
                db.execute(text(statement))
        assert "permission denied" in str(exc_info.value).lower(), statement


def test_another_shops_items_are_invisible(make_shop):
    tenant_a, owner_a, device_a = _shop_with_device(make_shop)
    tenant_b, _, _ = _shop_with_device(make_shop)
    item = _item(tenant_a, owner_a, device_a, opening="10")

    with tenant_session(tenant_b) as db:
        assert inventory.list_products(db, tenant_id=tenant_b, include_archived=True) == []
        with pytest.raises(AppError) as exc_info:
            inventory.get_product(db, tenant_id=tenant_a, product_id=item["id"])
        assert exc_info.value.code == ErrorCode.NOT_FOUND
        assert (
            db.execute(text(f"SELECT count(*) FROM {q('stock_movement')}")).scalar_one() == 0
        )


# ------------------------------------------------------------------ HTTP API


def _signed(client, session, private, method, path, payload):
    body = json.dumps(payload, separators=(",", ":")).encode()
    return client.request(
        method,
        path,
        content=body,
        headers={
            "Authorization": f"Bearer {session['access_token']}",
            "Content-Type": "application/json",
            **assertion_headers(private, method=method, path=path, body=body),
        },
    )


def _product_payload(**overrides):
    payload = {
        "name": "Chini",
        "unit": "kg",
        "sale_price_paise": 4_500,
        "opening_stock_qty": "20",
        "occurred_at": "2026-11-28T09:00:00+05:30",
        "business_date": "2026-11-28",
        "idempotency_key": str(uuid.uuid4()),
    }
    payload.update(overrides)
    return payload


def _helper_session(client, otp_sender, owner_session):
    from tests.test_api import _sign_in

    phone = next_phone()
    created = client.post(
        "/v1/users",
        json={"phone": phone, "display_name": "Helper"},
        headers={"Authorization": f"Bearer {owner_session['access_token']}"},
    )
    assert created.status_code == 201, created.text
    return _sign_in(client, otp_sender, phone)


def test_api_helpers_add_and_sell_items_but_only_the_owner_edits_or_corrects(
    client, otp_sender
):
    owner, owner_key = _onboard(client, otp_sender)
    helper, helper_key = _helper_session(client, otp_sender, owner)

    created = _signed(client, helper, helper_key, "POST", "/v1/products", _product_payload())
    assert created.status_code == 201, created.text
    product = created.json()
    assert (product["stock_qty"], product["unit"]) == ("20.000", "kg")
    path = f"/v1/products/{product['id']}"

    # A helper may sell it ...
    sale = _signed_post(
        client,
        helper,
        helper_key,
        "/v1/sales",
        {
            "lines": [
                {
                    "description": "chini",
                    "qty_base": "1.5",
                    "unit_price_paise": 4_500,
                    "product_id": product["id"],
                }
            ],
            "cash_paise": 6_750,
            "occurred_at": "2026-11-28T10:00:00+05:30",
            "business_date": "2026-11-28",
            "idempotency_key": str(uuid.uuid4()),
        },
    )
    assert sale.status_code == 201, sale.text
    assert sale.json()["lines"][0]["product_id"] == product["id"]

    # ... but not edit it or correct its stock: refused on the server, nothing written.
    edit = _signed(client, helper, helper_key, "PATCH", path, {"sale_price_paise": 1})
    assert edit.status_code == 403
    assert edit.json()["error"]["details"]["required_role"] == "OWNER"
    count = _signed(
        client,
        helper,
        helper_key,
        "POST",
        f"{path}/stock-adjustments",
        {
            "reason": "CORRECTION",
            "counted_qty": "100",
            "occurred_at": "2026-11-28T11:00:00+05:30",
            "business_date": "2026-11-28",
            "idempotency_key": str(uuid.uuid4()),
        },
    )
    assert count.status_code == 403

    auth = {"Authorization": f"Bearer {owner['access_token']}"}
    now = client.get(path, headers=auth).json()
    assert (now["sale_price_paise"], now["stock_qty"]) == (4_500, "18.500")

    # The owner may.
    edited = _signed(
        client,
        owner,
        owner_key,
        "PATCH",
        path,
        {"sale_price_paise": 4_800, "low_stock_qty": "5"},
    )
    assert edited.status_code == 200, edited.text
    assert (edited.json()["sale_price_paise"], edited.json()["low_stock_qty"]) == (
        4_800,
        "5.000",
    )
    counted = _signed(
        client,
        owner,
        owner_key,
        "POST",
        f"{path}/stock-adjustments",
        {
            "reason": "CORRECTION",
            "counted_qty": "18",
            "occurred_at": "2026-11-28T11:00:00+05:30",
            "business_date": "2026-11-28",
            "idempotency_key": str(uuid.uuid4()),
        },
    )
    assert counted.status_code == 201, counted.text
    assert counted.json()["movement"]["qty_base"] == "-0.500"
    assert counted.json()["product"]["stock_qty"] == "18.000"

    history = client.get(f"{path}/movements", headers=auth).json()
    assert [m["reason"] for m in history] == ["CORRECTION", "SALE", "OPENING"]


@pytest.mark.parametrize(
    "overrides",
    [
        {"opening_stock_qty": 20},  # a quantity as a JSON number
        {"sale_price_paise": 4500.0},  # money as a JSON float
        {"unit": "bori"},
        {"name": ""},
        {"stock_qty": "5"},  # stock is never set directly
    ],
)
def test_api_refuses_malformed_items(client, otp_sender, overrides):
    owner, key = _onboard(client, otp_sender)
    response = _signed(
        client, owner, key, "POST", "/v1/products", _product_payload(**overrides)
    )
    assert response.status_code == 422, response.text
    listed = client.get(
        "/v1/products", headers={"Authorization": f"Bearer {owner['access_token']}"}
    )
    assert listed.json() == []


def test_api_writes_need_a_signature_and_reads_a_session(client, otp_sender):
    owner, _ = _onboard(client, otp_sender)
    auth = {"Authorization": f"Bearer {owner['access_token']}"}
    assert (
        client.post("/v1/products", json=_product_payload(), headers=auth).status_code == 401
    )
    assert client.get("/v1/products").status_code == 401


def test_api_another_shops_item_is_not_found(client, otp_sender):
    a, a_key = _onboard(client, otp_sender)
    b, b_key = _onboard(client, otp_sender)
    item = _signed(client, a, a_key, "POST", "/v1/products", _product_payload()).json()
    path = f"/v1/products/{item['id']}"
    b_auth = {"Authorization": f"Bearer {b['access_token']}"}

    assert client.get(path, headers=b_auth).status_code == 404
    assert client.get(f"{path}/movements", headers=b_auth).status_code == 404
    assert _signed(client, b, b_key, "PATCH", path, {"sale_price_paise": 1}).status_code == 404
    assert client.get("/v1/products", headers=b_auth).json() == []
    owner_view = client.get(path, headers={"Authorization": f"Bearer {a['access_token']}"})
    assert owner_view.json()["sale_price_paise"] == 4_500
