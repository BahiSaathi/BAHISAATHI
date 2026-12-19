"""D-072: the owner takes customers and suppliers off the list. D-073: settled udhaar.

Needs a real PostgreSQL. What must hold:
* Owner, fresh PIN, this phone; all or none; never while anything is owed either way.
* Nothing is deleted: the khata stays, and the party can be brought back.
* Money owed is never hidden: an entry that arrives later shows the party again.
* The database itself refuses a helper (migration 0018).
"""

from __future__ import annotations

import uuid

import pytest
from hypothesis import given
from hypothesis import strategies as st
from sqlalchemy import text
from sqlalchemy.exc import DBAPIError

from bahisaathi.ledger.service import fifo_open
from tests.factories import helper_session, owner_session
from tests.test_purchasing import _helper
from tests.test_reversals import (
    _customer,
    _fresh_owner,
    _payment,
    _reverse,
    _udhaar,
)
from tests.test_roles import _auth
from tests.test_sales import _signed_post

db = [pytest.mark.db, pytest.mark.usefixtures("database")]


def _needs_db(fn):
    for mark in db:
        fn = mark(fn)
    return fn


def _archive(client, session, key, ids, archived=True, kind="customers"):
    return _signed_post(client, session, key, f"/v1/{kind}/archive",
                        {"ids": ids, "archived": archived})


def _names(client, session, kind="customers", **params):
    r = client.get(f"/v1/{kind}", headers=_auth(session), params=params)
    assert r.status_code == 200, r.text
    return {c["name"]: c["archived"] for c in r.json()}


def _supplier(client, session, key, name, opening=0):
    r = _signed_post(client, session, key, "/v1/suppliers", {
        "name": name, "opening_balance_paise": opening, "idempotency_key": str(uuid.uuid4())})
    assert r.status_code == 201, r.text
    return r.json()["id"]


@_needs_db
def test_off_the_list_and_back_with_the_khata_intact(client, otp_sender, admin_session):
    owner, key, _ = _fresh_owner(client, otp_sender)
    a, b = _customer(client, owner, key, "Asha"), _customer(client, owner, key, "Bina")
    _udhaar(client, owner, key, a, 40_00)
    _payment(client, owner, key, a, 40_00)

    r = _archive(client, owner, key, [a, b])
    assert r.status_code == 200, r.text
    assert _names(client, owner) == {}
    assert _names(client, owner, include_archived=True) == {"Asha": True, "Bina": True}
    assert len(client.get(f"/v1/customers/{a}/ledger", headers=_auth(owner)).json()) == 2
    vocab = client.get("/v1/voice/vocabulary", headers=_auth(owner)).json()
    assert vocab["customers"] == []

    # A resend changes nothing and writes no second audit row.
    assert _archive(client, owner, key, [a, b]).status_code == 200
    assert admin_session.execute(text(
        "SELECT count(*) FROM bahi.audit_log WHERE action = 'CUSTOMER_ARCHIVED' "
        "AND target_id = :id"), {"id": a}).scalar_one() == 1

    assert _archive(client, owner, key, [a], archived=False).status_code == 200
    assert _names(client, owner) == {"Asha": False}


@_needs_db
def test_refused_while_anything_is_owed_and_all_or_none(client, otp_sender):
    owner, key, _ = _fresh_owner(client, otp_sender)
    clear = _customer(client, owner, key, "Clear")
    owes = _customer(client, owner, key, "Owes")
    _udhaar(client, owner, key, owes, 10_00)
    advance = _customer(client, owner, key, "Advance", opening=-5_00)
    for bad in (owes, advance):
        r = _archive(client, owner, key, [clear, bad])
        assert r.status_code == 422, r.text
        details = r.json()["error"]["details"]
        assert (details["reason"], details["ids"]) == ("balance_not_zero", [bad])
    assert set(_names(client, owner)) == {"Clear", "Owes", "Advance"}


@_needs_db
def test_an_udhaar_that_arrives_later_shows_the_customer_again(client, otp_sender):
    owner, key, _ = _fresh_owner(client, otp_sender)
    cid = _customer(client, owner, key, "Late")
    assert _archive(client, owner, key, [cid]).status_code == 200
    _udhaar(client, owner, key, cid, 75_00)  # an offline write reaching the server
    assert "Late" in _names(client, owner)
    vocab = client.get("/v1/voice/vocabulary", headers=_auth(owner)).json()
    assert vocab["customers"] == ["Late"]


@_needs_db
def test_suppliers_the_same_way(client, otp_sender):
    owner, key, _ = _fresh_owner(client, otp_sender)
    clear = _supplier(client, owner, key, "Clear Traders")
    due = _supplier(client, owner, key, "Due Traders", opening=200_00)
    assert _archive(client, owner, key, [clear, due], kind="suppliers").status_code == 422
    assert _archive(client, owner, key, [clear], kind="suppliers").status_code == 200
    assert _names(client, owner, "suppliers") == {"Due Traders": False}
    assert _names(client, owner, "suppliers", include_archived=True)["Clear Traders"] is True


@_needs_db
def test_owner_fresh_pin_signed_and_own_shop_only(client, otp_sender):
    owner, key, stale = _fresh_owner(client, otp_sender)
    cid = _customer(client, owner, key)
    helper, hkey = _helper(client, otp_sender, owner, key)
    assert _archive(client, helper, hkey, [cid]).json()["error"]["code"] == "FORBIDDEN"
    assert _archive(client, stale, key, [cid]).json()["error"]["code"] == "REAUTH_REQUIRED"
    unsigned = client.post("/v1/customers/archive", headers=_auth(owner),
                           json={"ids": [cid], "archived": True})
    assert unsigned.status_code in (401, 403)

    other, okey, _ = _fresh_owner(client, otp_sender)
    assert _archive(client, other, okey, [cid]).status_code == 404

    assert _archive(client, owner, key, [cid]).status_code == 200
    # A helper asking for the hidden ones simply does not get them.
    assert _names(client, helper, include_archived=True) == {}


@_needs_db
@pytest.mark.parametrize("table", ["customer", "supplier"])
def test_the_database_refuses_a_helper(make_shop, table):
    tenant_id, owner_id, device_id = make_shop()
    del owner_id, device_id
    pid = str(uuid.uuid4())
    with owner_session(tenant_id) as s:
        s.execute(text(
            f"INSERT INTO bahi.{table} (tenant_id, id, name, name_normalised) "
            "VALUES (:t, :i, 'X', 'x')"), {"t": str(tenant_id), "i": pid})
    update = text(f"UPDATE bahi.{table} SET archived_at = now() WHERE id = :i")
    with pytest.raises(DBAPIError, match="owner only"), helper_session(tenant_id) as s:
        s.execute(update, {"i": pid})
    with owner_session(tenant_id) as s:
        assert s.execute(update, {"i": pid}).rowcount == 1


# ------------------------------------------------------------- settled udhaar (D-073)


def _khata(client, owner, cid):
    rows = client.get(f"/v1/customers/{cid}/ledger", headers=_auth(owner)).json()
    balance = client.get(f"/v1/customers/{cid}", headers=_auth(owner)).json()["balance_paise"]
    assert sum(r["open_paise"] for r in rows) == balance, "what shows adds up to the balance"
    return {r["txn_id"]: (r["open_paise"], r["settled"]) for r in rows}


@_needs_db
def test_paid_udhaar_is_settled_and_part_paid_shows_what_is_left(client, otp_sender):
    owner, key, _ = _fresh_owner(client, otp_sender)
    cid = _customer(client, owner, key, "Rahul")
    first = _udhaar(client, owner, key, cid, 40_00)
    assert _khata(client, owner, cid) == {first: (40_00, False)}
    paid = _payment(client, owner, key, cid, 40_00)
    assert _khata(client, owner, cid) == {first: (0, True), paid: (0, True)}

    second, third = (_udhaar(client, owner, key, cid, a) for a in (100_00, 50_00))
    more = _payment(client, owner, key, cid, 120_00)
    khata = _khata(client, owner, cid)
    assert khata[second] == (0, True) and khata[more] == (0, True)
    assert khata[third] == (30_00, False)

    # Too much paid: the rest is an advance and stays in sight.
    extra = _payment(client, owner, key, cid, 45_00)
    khata = _khata(client, owner, cid)
    assert khata[third] == (0, True) and khata[extra] == (-15_00, False)


@_needs_db
def test_a_taken_back_payment_opens_the_udhaar_again(client, otp_sender):
    owner, key, _ = _fresh_owner(client, otp_sender)
    cid = _customer(client, owner, key, "Rahul")
    udhaar = _udhaar(client, owner, key, cid, 40_00)
    paid = _payment(client, owner, key, cid, 40_00)
    assert _reverse(client, owner, key, cid, [paid]).status_code == 201
    khata = _khata(client, owner, cid)
    assert khata[udhaar] == (40_00, False)
    # The pair is "hatayi gayi", not "chukta".
    assert all(v == (0, False) for t, v in khata.items() if t != udhaar)


@given(st.lists(st.integers(-10**9, 10**9).filter(bool), max_size=30))
def test_fifo_always_adds_up_to_the_balance(amounts):
    left = fifo_open(amounts)
    assert sum(left) == sum(amounts)
    for before, after in zip(amounts, left, strict=True):
        assert abs(after) <= abs(before) and before * after >= 0
    # One side is fully settled; on the other, the settled ones come first.
    assert not (any(x > 0 for x in left) and any(x < 0 for x in left))
    sign = 1 if sum(amounts) > 0 else -1
    side = [a for b, a in zip(amounts, left, strict=True) if b * sign > 0]
    started = False
    for value in side:
        assert not (started and value == 0)
        started = started or value != 0
