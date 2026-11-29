"""F2: the server-backed Daybook (`GET /v1/transactions`).

Needs a real PostgreSQL -- see conftest.py's `database` fixture. The property that
matters most is reconciliation: a day's entries must add up to that day's dashboard
header, because both are read from the same ledger lines.
"""

from __future__ import annotations

import datetime as dt
import uuid

import pytest

from bahisaathi.db.session import tenant_session
from bahisaathi.ledger import service as ledger_service
from bahisaathi.ledger.models import TxnKind
from tests.test_sales import (
    DAY,
    _customer,
    _onboard,
    _sale,
    _sale_payload,
    _shop_with_device,
    _signed_post,
)

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

WHEN = dt.datetime(2026, 11, 28, 12, 0, tzinfo=dt.UTC)


def _udhaar(tenant_id, owner_id, device_id, customer_id, amount, day=DAY):
    with tenant_session(tenant_id) as db:
        return ledger_service.record_udhaar(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            customer_id=customer_id,
            amount_paise=amount,
            note="purana hisaab",
            occurred_at=WHEN,
            business_date=day,
            idempotency_key=uuid.uuid4(),
        )


def _payment(tenant_id, owner_id, device_id, customer_id, amount, method="CASH", day=DAY):
    with tenant_session(tenant_id) as db:
        return ledger_service.record_payment(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            customer_id=customer_id,
            amount_paise=amount,
            method=method,
            note=None,
            occurred_at=WHEN,
            business_date=day,
            idempotency_key=uuid.uuid4(),
        )


def _daybook(tenant_id, **kw):
    with tenant_session(tenant_id) as db:
        return ledger_service.list_transactions(db, tenant_id=tenant_id, **kw)


def _a_full_day(make_shop, settings):
    """Opening balance, itemised split sale, udhaar, payment, walk-in cash sale."""
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    # The opening balance's business date is the server's today, not DAY.
    customer_id = _customer(settings, tenant_id, owner_id, name="Ramesh", opening=7_000)
    split = _sale(
        tenant_id,
        owner_id,
        device_id,
        customer_id=customer_id,
        discount=1_000,
        cash=5_000,
        digital=4_000,
    )
    udhaar = _udhaar(tenant_id, owner_id, device_id, customer_id, 5_000)
    payment = _payment(tenant_id, owner_id, device_id, customer_id, 3_000, method="DIGITAL")
    walk_in = _sale(tenant_id, owner_id, device_id, cash=16_000)
    return tenant_id, customer_id, split, udhaar, payment, walk_in


def test_every_kind_is_listed_newest_first_with_its_own_figures(make_shop, settings):
    tenant_id, customer_id, split, udhaar, payment, walk_in = _a_full_day(make_shop, settings)

    entries = _daybook(tenant_id)
    by_id = {e["txn_id"]: e for e in entries}

    assert [e["txn_id"] for e in entries[:4]] == [
        walk_in["txn_id"],
        payment["txn_id"],
        udhaar["txn_id"],
        split["txn_id"],
    ], "newest first, by server recorded_at"
    assert len(entries) == 5

    s = by_id[split["txn_id"]]
    assert (s["kind"], s["bill_number"], s["has_lines"], s["settlement"]) == (
        TxnKind.SALE,
        "A-1",
        True,
        "SPLIT",
    )
    assert (s["total_paise"], s["money_in_paise"], s["money_out_paise"]) == (15_000, 9_000, 0)
    assert s["udhaar_change_paise"] == 6_000
    assert (s["party_id"], s["party_name"]) == (customer_id, "Ramesh")

    u = by_id[udhaar["txn_id"]]
    assert (u["kind"], u["bill_number"], u["has_lines"], u["settlement"]) == (
        TxnKind.SALE,
        None,
        False,
        "CREDIT",
    )
    assert (u["total_paise"], u["money_in_paise"], u["udhaar_change_paise"]) == (
        5_000,
        0,
        5_000,
    )
    assert u["note"] == "purana hisaab"

    p = by_id[payment["txn_id"]]
    assert (p["kind"], p["method"], p["settlement"], p["bill_number"]) == (
        TxnKind.PAYMENT_IN,
        "DIGITAL",
        None,
        None,
    )
    assert (p["total_paise"], p["money_in_paise"], p["udhaar_change_paise"]) == (
        3_000,
        3_000,
        -3_000,
    )
    assert p["party_name"] == "Ramesh"

    w = by_id[walk_in["txn_id"]]
    assert (w["party_id"], w["party_name"], w["udhaar_change_paise"]) == (None, None, 0)
    assert (w["total_paise"], w["money_in_paise"]) == (16_000, 16_000)

    o = next(e for e in entries if e["kind"] == TxnKind.OPENING)
    assert (o["total_paise"], o["money_in_paise"], o["money_out_paise"]) == (7_000, 0, 0)
    assert (o["udhaar_change_paise"], o["party_name"]) == (7_000, "Ramesh")


def test_a_days_entries_add_up_to_that_days_dashboard(make_shop, settings):
    """The reconciliation property: the list and the header can never disagree."""
    tenant_id, *_ = _a_full_day(make_shop, settings)
    # The opening balance falls on the server's today, not DAY; checking the other
    # day too proves each day's list reconciles with that day's header alone.
    other_day = dt.date(2026, 11, 27)
    opening_day = next(
        e["business_date"] for e in _daybook(tenant_id) if e["kind"] == TxnKind.OPENING
    )

    for day in {DAY, other_day, opening_day}:
        entries = _daybook(tenant_id, date_from=day, date_to=day)
        with tenant_session(tenant_id) as db:
            header = ledger_service.dashboard_summary(
                db, tenant_id=tenant_id, business_date=day
            )
        assert sum(e["money_in_paise"] for e in entries) == header["money_in_paise"], day
        assert sum(e["money_out_paise"] for e in entries) == header["money_out_paise"], day
        assert (
            sum(e["total_paise"] for e in entries if e["kind"] == TxnKind.SALE)
            == (header["total_paise"])
        ), day

    day_entries = _daybook(tenant_id, date_from=DAY, date_to=DAY)
    assert sum(e["money_in_paise"] for e in day_entries) == 9_000 + 3_000 + 16_000
    assert sum(e["total_paise"] for e in day_entries if e["kind"] == TxnKind.SALE) == (
        15_000 + 5_000 + 16_000
    )


def test_an_opening_balance_the_shop_owes_is_negative(make_shop, settings):
    tenant_id, owner_id, _ = _shop_with_device(make_shop)
    _customer(settings, tenant_id, owner_id, name="Advance wala", opening=-2_000)

    [entry] = _daybook(tenant_id)
    assert entry["kind"] == TxnKind.OPENING
    assert (entry["total_paise"], entry["udhaar_change_paise"]) == (-2_000, -2_000)
    assert (entry["money_in_paise"], entry["money_out_paise"]) == (0, 0)


def test_date_range_and_limit(make_shop, settings):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    earlier = dt.date(2026, 11, 26)
    old = _sale(tenant_id, owner_id, device_id, cash=16_000, business_date=earlier)
    new = _sale(tenant_id, owner_id, device_id, cash=16_000)

    assert [e["txn_id"] for e in _daybook(tenant_id, date_from=DAY, date_to=DAY)] == [
        new["txn_id"]
    ]
    assert [e["txn_id"] for e in _daybook(tenant_id, date_to=earlier)] == [old["txn_id"]]
    assert [e["txn_id"] for e in _daybook(tenant_id, date_from=earlier)] == [
        new["txn_id"],
        old["txn_id"],
    ]
    assert [e["txn_id"] for e in _daybook(tenant_id, limit=1)] == [new["txn_id"]]
    assert _daybook(tenant_id, date_from=dt.date(2026, 12, 1)) == []


def test_another_shops_transactions_are_invisible(make_shop, settings):
    tenant_a, *_ = _a_full_day(make_shop, settings)
    tenant_b, _, _ = make_shop()

    assert _daybook(tenant_b) == []
    # Even naming tenant A explicitly inside tenant B's session gets nothing (RLS).
    with tenant_session(tenant_b) as db:
        assert ledger_service.list_transactions(db, tenant_id=tenant_a) == []


# ------------------------------------------------------------------ HTTP API


def test_api_lists_the_day_and_needs_a_session(client, otp_sender):
    session, private = _onboard(client, otp_sender)
    auth = {"Authorization": f"Bearer {session['access_token']}"}
    created = _signed_post(client, session, private, "/v1/sales", _sale_payload())
    assert created.status_code == 201, created.text

    listed = client.get(
        "/v1/transactions", params={"from": "2026-11-28", "to": "2026-11-28"}, headers=auth
    )
    assert listed.status_code == 200, listed.text
    [entry] = listed.json()
    assert entry["txn_id"] == created.json()["txn_id"]
    assert entry["kind"] == "SALE"
    assert entry["bill_number"] == f"{session['seq_prefix']}-1"
    assert (entry["total_paise"], entry["money_in_paise"]) == (16_000, 16_000)
    assert isinstance(entry["total_paise"], int)

    assert (
        client.get("/v1/transactions", params={"from": "2026-11-29"}, headers=auth).json()
        == []
    )
    assert client.get("/v1/transactions").status_code == 401
    for bad in ("0", "501", "abc"):
        assert (
            client.get("/v1/transactions", params={"limit": bad}, headers=auth).status_code
            == 422
        )


def test_api_another_shop_sees_none_of_it(client, otp_sender):
    session_a, private_a = _onboard(client, otp_sender)
    session_b, _ = _onboard(client, otp_sender)
    assert (
        _signed_post(client, session_a, private_a, "/v1/sales", _sale_payload()).status_code
        == 201
    )

    other = client.get(
        "/v1/transactions", headers={"Authorization": f"Bearer {session_b['access_token']}"}
    )
    assert other.status_code == 200
    assert other.json() == []
