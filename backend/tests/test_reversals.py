"""F7.6 (D-064): the owner takes back wrong khata entries.

Needs a real PostgreSQL. What must hold:

* **Exact.** Taking back an entry returns every balance -- the customer's khata, cash,
  sales -- exactly to what it was without it, and day views (Daybook, sales list,
  dashboard) read as if it had never been written.
* **Append-only.** Nothing is edited or deleted: a linked REVERSAL is added (rule 3).
* **Owner, fresh PIN, this phone.** A helper is refused by role; a stale token is asked
  for the PIN; a request without the phone's signature is refused.
* **Once, all or nothing.** An entry is taken back at most once, even under concurrent
  requests; one bad entry in a batch refuses the whole batch.
* **The database holds the rules on its own** (migration 0016): owner role, one
  reversal per entry, an exact mirror, never a reversal of a reversal.
"""

from __future__ import annotations

import datetime as dt
import threading
import uuid
from zoneinfo import ZoneInfo

import pytest
from sqlalchemy import text
from sqlalchemy.exc import DBAPIError, ProgrammingError

from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.db.base import utcnow
from bahisaathi.ledger import service as ledger_service
from bahisaathi.ledger.models import AccountKind, LedgerLine, Txn, TxnKind, TxnSource
from tests.factories import helper_session, owner_session
from tests.test_auth import _q
from tests.test_purchasing import _helper
from tests.test_roles import _auth, _set_pin, _stale
from tests.test_sales import _onboard, _signed_post

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]


def _today(**overrides):
    today = dt.datetime.now(ZoneInfo("Asia/Kolkata")).date().isoformat()
    return {"business_date": today, "occurred_at": f"{today}T10:00:00+05:30", **overrides}


def _key() -> str:
    return str(uuid.uuid4())


def _fresh_owner(client, otp_sender):
    """An owner with a PIN, holding a token stamped by a PIN check just now."""
    owner, okey = _onboard(client, otp_sender)
    _set_pin(client, owner, okey)
    stale = _stale(client, owner, okey)
    ok = client.post("/v1/auth/pin/verify", json={"pin": "4321"}, headers=_auth(stale))
    assert ok.status_code == 200, ok.text
    return {**stale, "access_token": ok.json()["access_token"]}, okey, stale


def _customer(client, session, key, name="Ramesh", opening=0):
    r = _signed_post(client, session, key, "/v1/customers", {
        "name": name, "opening_balance_paise": opening, "idempotency_key": _key()})
    assert r.status_code == 201, r.text
    return r.json()["id"]


def _udhaar(client, session, key, cid, amount):
    r = _signed_post(client, session, key, f"/v1/customers/{cid}/udhaar",
                     _today(amount_paise=amount, idempotency_key=_key()))
    assert r.status_code == 201, r.text
    return r.json()["txn_id"]


def _payment(client, session, key, cid, amount, method="CASH"):
    r = _signed_post(client, session, key, f"/v1/customers/{cid}/payments",
                     _today(amount_paise=amount, method=method, idempotency_key=_key()))
    assert r.status_code == 201, r.text
    return r.json()["txn_id"]


def _reverse(client, session, key, cid, txn_ids, *, idempotency_key=None,
             reason="Galat entry"):
    return _signed_post(client, session, key, f"/v1/customers/{cid}/reversals", _today(
        txn_ids=txn_ids, reason=reason, idempotency_key=idempotency_key or _key()))


def _balance(client, session, cid) -> int:
    return client.get(f"/v1/customers/{cid}", headers=_auth(session)).json()["balance_paise"]


# ------------------------------------------------------------------- the main path


def test_owner_takes_back_udhaar_and_payment_and_every_balance_is_exact(
    client, otp_sender, admin_session
):
    owner, okey, _ = _fresh_owner(client, otp_sender)
    cid = _customer(client, owner, okey, opening=1_000_00)
    udhaar = _udhaar(client, owner, okey, cid, 500_00)
    payment = _payment(client, owner, okey, cid, 200_00)
    assert _balance(client, owner, cid) == 1_300_00

    r = _reverse(client, owner, okey, cid, [udhaar, payment])
    assert r.status_code == 201, r.text
    body = r.json()
    assert body["new_balance_paise"] == 1_000_00
    assert [x["txn_id"] for x in body["reversals"]] == [udhaar, payment]
    assert _balance(client, owner, cid) == 1_000_00

    # The khata keeps the whole history: originals marked, reversals linked.
    ledger = {e["txn_id"]: e for e in client.get(
        f"/v1/customers/{cid}/ledger", headers=_auth(owner)).json()}
    for original, rev in ((udhaar, body["reversals"][0]), (payment, body["reversals"][1])):
        assert ledger[original]["reversed_by_txn_id"] == rev["reversal_txn_id"]
        assert ledger[original]["reversed_by_name"] == "Owner"
        assert ledger[original]["reversal_reason"] == "Galat entry"
        assert ledger[original]["reversed_at"]
        assert ledger[original]["reversible"] is False
        mirror = ledger[rev["reversal_txn_id"]]
        assert mirror["kind"] == "REVERSAL"
        assert mirror["reverses_txn_id"] == original
        assert mirror["amount_paise"] == -ledger[original]["amount_paise"]
        assert mirror["reversible"] is False
    opening = next(e for e in ledger.values() if e["kind"] == "OPENING")
    assert opening["reversible"] is True and opening["reversed_by_txn_id"] is None

    # Append-only: the originals are still there, untouched; each reversal is a mirror.
    tenant = owner["tenant_id"]
    sums = dict(admin_session.execute(text(
        f"SELECT account_kind, SUM(amount_paise) FROM {_q('ledger_line')}"
        " WHERE tenant_id = :t GROUP BY account_kind"), {"t": tenant}).all())
    assert sums["AR"] == 1_000_00          # only the opening balance is left
    assert sums["CASH"] == 0               # the ₹200 payment is gone from cash
    assert sums["SALES"] == 0              # the ₹500 udhaar is gone from sales
    assert sums["OWNER_EQUITY"] == -1_000_00
    count = admin_session.execute(text(
        f"SELECT count(*) FROM {_q('txn')} WHERE tenant_id = :t AND id IN (:a, :b)"),
        {"t": tenant, "a": udhaar, "b": payment}).scalar_one()
    assert count == 2

    # Day views read as if the two entries had never been written.
    day = _today()["business_date"]
    daybook = client.get("/v1/transactions", params={"from": day, "to": day},
                         headers=_auth(owner)).json()
    assert [e["kind"] for e in daybook] == ["OPENING"]
    assert client.get("/v1/sales", params={"from": day, "to": day},
                      headers=_auth(owner)).json() == []
    summary = client.get("/v1/dashboard/summary", params={"business_date": day},
                         headers=_auth(owner)).json()
    assert (summary["total_paise"], summary["money_in_paise"], summary["money_out_paise"]) \
        == (0, 0, 0)

    # One audit row per entry taken back, with who, what and why.
    rows = admin_session.execute(text(
        f"SELECT target_id, detail FROM {_q('audit_log')}"
        " WHERE tenant_id = :t AND action = 'ENTRY_REVERSED' ORDER BY seq"),
        {"t": tenant}).all()
    assert [r.target_id for r in rows] == [udhaar, payment]
    assert [r.detail["amount_paise"] for r in rows] == [500_00, -200_00]
    assert {r.detail["reason"] for r in rows} == {"Galat entry"}


def test_opening_balance_can_be_taken_back(client, otp_sender):
    owner, okey, _ = _fresh_owner(client, otp_sender)
    cid = _customer(client, owner, okey, opening=750_00)
    opening = client.get(f"/v1/customers/{cid}/ledger", headers=_auth(owner)).json()[0]
    r = _reverse(client, owner, okey, cid, [opening["txn_id"]], reason=None)
    assert r.status_code == 201, r.text
    assert r.json()["new_balance_paise"] == 0


def test_an_opening_balance_is_on_the_shops_day_in_india(
    client, otp_sender, admin_session, monkeypatch
):
    """An opening balance is dated by the server. It once took the UTC date, so one
    written between 00:00 and 05:30 IST sat on yesterday's Daybook (19 Dec 2026)."""
    import bahisaathi.purchasing.service as purchasing_service

    late = dt.datetime(2026, 12, 18, 19, 0, tzinfo=dt.UTC)  # 00:30 on the 19th in IST
    for module in (ledger_service, purchasing_service):
        monkeypatch.setattr(module, "utcnow", lambda: late)
    owner, okey, _ = _fresh_owner(client, otp_sender)
    _customer(client, owner, okey, opening=400_00)
    sup = _signed_post(client, owner, okey, "/v1/suppliers", {
        "name": "Gupta Traders", "opening_balance_paise": 300_00, "idempotency_key": _key()})
    assert sup.status_code == 201, sup.text

    dates = admin_session.execute(text(
        f"SELECT business_date FROM {_q('txn')} WHERE tenant_id = :t AND kind = 'OPENING'"),
        {"t": owner["tenant_id"]}).scalars().all()
    assert dates == [dt.date(2026, 12, 19)] * 2


# ------------------------------------------------------------- who may do it


def test_only_the_owner_with_a_fresh_pin_and_this_phones_signature(client, otp_sender):
    owner, okey, stale = _fresh_owner(client, otp_sender)
    helper, hkey = _helper(client, otp_sender, owner, okey)
    cid = _customer(client, owner, okey)
    udhaar = _udhaar(client, owner, okey, cid, 300_00)

    by_helper = _reverse(client, helper, hkey, cid, [udhaar])
    assert by_helper.status_code == 403 and by_helper.json()["error"]["code"] == "FORBIDDEN"

    asks = _reverse(client, stale, okey, cid, [udhaar])
    assert asks.status_code == 403 and asks.json()["error"]["code"] == "REAUTH_REQUIRED"

    unsigned = client.post(f"/v1/customers/{cid}/reversals", headers=_auth(owner),
                           json=_today(txn_ids=[udhaar], idempotency_key=_key()))
    assert unsigned.status_code == 401
    assert unsigned.json()["error"]["code"] == "DEVICE_ASSERTION_INVALID"

    assert _balance(client, owner, cid) == 300_00, "nothing was taken back"


# ---------------------------------------------------------- once, all or nothing


def test_an_entry_is_taken_back_once_and_a_batch_is_all_or_nothing(client, otp_sender):
    owner, okey, _ = _fresh_owner(client, otp_sender)
    cid = _customer(client, owner, okey)
    first = _udhaar(client, owner, okey, cid, 100_00)
    second = _udhaar(client, owner, okey, cid, 40_00)

    key = _key()
    done = _reverse(client, owner, okey, cid, [first], idempotency_key=key)
    assert done.status_code == 201, done.text

    # The same request again (a lost response, retried): the same answer, nothing new.
    replay = _reverse(client, owner, okey, cid, [first], idempotency_key=key)
    assert replay.status_code == 201, replay.text
    assert replay.json() == done.json()
    # The same key with different content is a conflict, never a silent choice.
    other = _reverse(client, owner, okey, cid, [first], idempotency_key=key, reason="X")
    assert other.status_code == 409 and other.json()["error"]["code"] == "IDEMPOTENCY_CONFLICT"

    again = _reverse(client, owner, okey, cid, [first])
    assert again.status_code == 409 and again.json()["error"]["code"] == "ALREADY_REVERSED"

    # One already taken back in a batch: the other one is not taken back either.
    batch = _reverse(client, owner, okey, cid, [second, first])
    assert batch.status_code == 409, batch.text
    assert batch.json()["error"]["details"]["txn_ids"] == [first]
    assert _balance(client, owner, cid) == 40_00

    dupes = _reverse(client, owner, okey, cid, [second, second])
    assert dupes.status_code == 422


def test_what_cannot_be_taken_back(client, otp_sender):
    owner, okey, _ = _fresh_owner(client, otp_sender)
    ramesh = _customer(client, owner, okey, "Ramesh")
    suresh = _customer(client, owner, okey, "Suresh")
    udhaar = _udhaar(client, owner, okey, ramesh, 100_00)

    # An itemised bill moves stock: it is undone by a return (F8), not here.
    bill = _signed_post(client, owner, okey, "/v1/sales", _today(
        customer_id=ramesh, cash_paise=0, idempotency_key=_key(),
        lines=[{"description": "Chawal", "qty_base": "2", "unit": "kg",
                "unit_price_paise": 50_00}]))
    assert bill.status_code == 201, bill.text
    r = _reverse(client, owner, okey, ramesh, [bill.json()["txn_id"]])
    assert r.status_code == 422, r.text
    assert r.json()["error"]["details"] == {
        "reason": "not_reversible", "txn_id": bill.json()["txn_id"], "why": "itemised_bill"}

    # Ramesh's entry is not Suresh's to take back.
    r = _reverse(client, owner, okey, suresh, [udhaar])
    assert r.status_code == 422 and r.json()["error"]["details"]["why"] == "other_customer"

    # A reversal is never itself reversed.
    done = _reverse(client, owner, okey, ramesh, [udhaar])
    assert done.status_code == 201, done.text
    reversal = done.json()["reversals"][0]["reversal_txn_id"]
    r = _reverse(client, owner, okey, ramesh, [reversal])
    assert r.status_code == 422 and r.json()["error"]["details"]["why"] == "kind"

    missing = _reverse(client, owner, okey, ramesh, [str(uuid.uuid4())])
    assert missing.status_code == 404

    ledger = client.get(f"/v1/customers/{ramesh}/ledger", headers=_auth(owner)).json()
    bill_row = next(e for e in ledger if e["txn_id"] == bill.json()["txn_id"])
    assert bill_row["reversible"] is False


def test_concurrent_requests_take_an_entry_back_exactly_once(make_shop, settings):
    tenant_id, owner_id, _ = make_shop()
    when = utcnow()
    with owner_session(tenant_id) as db:
        cid = ledger_service.create_customer(
            db, settings, tenant_id=tenant_id, actor_user_id=owner_id, name="Ramesh",
            idempotency_key=uuid.uuid4()).id
        txn_id = ledger_service.record_udhaar(
            db, tenant_id=tenant_id, actor_user_id=owner_id, actor_device_id=None,
            customer_id=cid, amount_paise=500_00, note=None, occurred_at=when,
            business_date=when.date(), idempotency_key=uuid.uuid4())["txn_id"]

    barrier = threading.Barrier(2)
    results: dict[str, object] = {}

    def attempt(name: str) -> None:
        try:
            with owner_session(tenant_id) as db:
                barrier.wait(timeout=5)
                ledger_service.reverse_entries(
                    db, tenant_id=tenant_id, actor_user_id=owner_id, actor_device_id=None,
                    customer_id=cid, txn_ids=[txn_id], reason=None, occurred_at=when,
                    business_date=when.date(), idempotency_key=uuid.uuid4())
            results[name] = "ok"
        except AppError as exc:
            results[name] = exc.code
        except Exception as exc:  # surfaced, never lost
            results[name] = repr(exc)

    threads = [threading.Thread(target=attempt, args=(n,)) for n in ("A", "B")]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=30)
    assert sorted(results.values()) == sorted(["ok", ErrorCode.ALREADY_REVERSED]), results
    with owner_session(tenant_id) as db:
        assert db.execute(text(
            f"SELECT count(*) FROM {_q('txn')} WHERE reverses_txn_id = :id"),
            {"id": txn_id}).scalar_one() == 1
        assert ledger_service.get_customer(db, tenant_id=tenant_id, customer_id=cid)[
            "balance_paise"] == 0


# --------------------------------------------- the database holds the rules itself


def _udhaar_in_db(tenant_id, owner_id, settings, amount=500_00):
    when = utcnow()
    with owner_session(tenant_id) as db:
        cid = ledger_service.create_customer(
            db, settings, tenant_id=tenant_id, actor_user_id=owner_id, name="Ramesh",
            idempotency_key=uuid.uuid4()).id
        txn_id = ledger_service.record_udhaar(
            db, tenant_id=tenant_id, actor_user_id=owner_id, actor_device_id=None,
            customer_id=cid, amount_paise=amount, note=None, occurred_at=when,
            business_date=when.date(), idempotency_key=uuid.uuid4())["txn_id"]
    return cid, txn_id


def _raw_reversal(db, tenant_id, owner_id, of, lines, *, kind=TxnKind.REVERSAL):
    """A REVERSAL written by hand, bypassing the service, to test the database alone."""
    rid = uuid7()
    db.add(Txn(tenant_id=tenant_id, id=rid, kind=kind, occurred_at=utcnow(),
               business_date=utcnow().date(), actor_user_id=owner_id, actor_device_id=None,
               source=TxnSource.MANUAL, reverses_txn_id=of, content_hash=b"\x00" * 32))
    db.flush()
    for seq, (account, party, amount) in enumerate(lines, start=1):
        db.add(LedgerLine(tenant_id=tenant_id, txn_id=rid, seq=seq, account_kind=account,
                          party_id=party, amount_paise=amount))
    db.flush()
    return rid


def test_the_database_refuses_a_helpers_reversal(make_shop, settings):
    tenant_id, owner_id, _ = make_shop()
    cid, txn_id = _udhaar_in_db(tenant_id, owner_id, settings)
    mirror = [(AccountKind.AR, cid, -500_00), (AccountKind.SALES, None, 500_00)]
    with pytest.raises(ProgrammingError) as exc_info, helper_session(tenant_id) as db:
        _raw_reversal(db, tenant_id, owner_id, txn_id, mirror)
    assert exc_info.value.orig.sqlstate == "42501"


def test_the_database_refuses_a_reversal_that_is_not_an_exact_mirror(make_shop, settings):
    tenant_id, owner_id, _ = make_shop()
    cid, txn_id = _udhaar_in_db(tenant_id, owner_id, settings)
    # Balanced, but only half of the udhaar: it would leave ₹250 behind.
    half = [(AccountKind.AR, cid, -250_00), (AccountKind.SALES, None, 250_00)]
    with pytest.raises(DBAPIError) as exc_info, owner_session(tenant_id) as db:
        _raw_reversal(db, tenant_id, owner_id, txn_id, half)
    assert "not the exact opposite" in str(exc_info.value)

    # The exact mirror is accepted -- once.
    mirror = [(AccountKind.AR, cid, -500_00), (AccountKind.SALES, None, 500_00)]
    with owner_session(tenant_id) as db:
        rid = _raw_reversal(db, tenant_id, owner_id, txn_id, mirror)
    with pytest.raises(DBAPIError) as exc_info, owner_session(tenant_id) as db:
        _raw_reversal(db, tenant_id, owner_id, txn_id, mirror)
    assert "uq_txn_reverses" in str(exc_info.value)

    # A reversal of the reversal is refused, even as an exact mirror of it.
    back = [(AccountKind.AR, cid, 500_00), (AccountKind.SALES, None, -500_00)]
    with pytest.raises(DBAPIError) as exc_info, owner_session(tenant_id) as db:
        _raw_reversal(db, tenant_id, owner_id, rid, back)
    assert "must reverse an ordinary entry" in str(exc_info.value)


def test_only_a_reversal_names_the_entry_it_reverses(make_shop, settings):
    tenant_id, owner_id, _ = make_shop()
    cid, txn_id = _udhaar_in_db(tenant_id, owner_id, settings)
    lines = [(AccountKind.AR, cid, -500_00), (AccountKind.SALES, None, 500_00)]
    with pytest.raises(DBAPIError) as exc_info, owner_session(tenant_id) as db:
        _raw_reversal(db, tenant_id, owner_id, txn_id, lines, kind=TxnKind.OPENING)
    assert "ck_txn_reversal_link" in str(exc_info.value)
    with pytest.raises(DBAPIError) as exc_info, owner_session(tenant_id) as db:
        _raw_reversal(db, tenant_id, owner_id, None, lines)
    assert "ck_txn_reversal_link" in str(exc_info.value)
