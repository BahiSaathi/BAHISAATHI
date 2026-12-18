"""Charan C: "aaj ka hisaab" spoken -- the day's figures and the largest dues.

Needs a real PostgreSQL. What must hold:
* Every figure is the ledger's: the day's numbers equal the dashboard's for that day
  (so an entry taken back is left out the same way), the dues are live balances.
* No model figure ever reaches the answer (rule 1 / rule 10): the voice model only
  says which day; here a stand-in model even tries to add its own amount.
* Owner only: a helper is refused on the API and by voice.
"""

from __future__ import annotations

import datetime as dt
import uuid
from zoneinfo import ZoneInfo

import pytest

import bahisaathi.voice.interpret as interpret_module
from bahisaathi.ledger.service import briefing_day
from tests.test_purchasing import _helper
from tests.test_reversals import _customer, _fresh_owner, _payment, _reverse, _udhaar
from tests.test_roles import _auth
from tests.test_sales import _onboard, _sale_payload, _signed_post

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]


def _ist_today() -> dt.date:
    return dt.datetime.now(ZoneInfo("Asia/Kolkata")).date()


def _on(day: dt.date, **fields):
    return {"business_date": day.isoformat(),
            "occurred_at": f"{day.isoformat()}T10:00:00+05:30",
            "idempotency_key": str(uuid.uuid4()), **fields}


def _briefing(client, session, day="today"):
    r = client.get("/v1/dashboard/briefing", params={"day": day}, headers=_auth(session))
    assert r.status_code == 200, r.text
    return r.json()


def _summary(client, session, day: dt.date):
    r = client.get("/v1/dashboard/summary", params={"business_date": day.isoformat()},
                   headers=_auth(session))
    assert r.status_code == 200, r.text
    return r.json()


def test_the_days_figures_are_the_dashboards_and_the_dues_are_live(client, otp_sender):
    owner, okey, _ = _fresh_owner(client, otp_sender)
    ramesh = _customer(client, owner, okey, "Ramesh")
    suresh = _customer(client, owner, okey, "Suresh")
    mohan = _customer(client, owner, okey, "Mohan")
    ravi = _customer(client, owner, okey, "Ravi")
    _udhaar(client, owner, okey, ramesh, 1_300_00)
    _udhaar(client, owner, okey, suresh, 500_00)
    _udhaar(client, owner, okey, mohan, 300_00)
    _payment(client, owner, okey, mohan, 100_00)
    wrong = _udhaar(client, owner, okey, ravi, 9_999_00)
    # An entry taken back is left out of the day, exactly as on the dashboard.
    assert _reverse(client, owner, okey, ravi, [wrong]).status_code == 201
    sale = _signed_post(client, owner, okey, "/v1/sales",
                        _sale_payload(**_on(_ist_today())))
    assert sale.status_code == 201, sale.text

    got = _briefing(client, owner)
    day = _summary(client, owner, _ist_today())
    assert got["business_date"] == day["business_date"]
    assert (got["total_paise"], got["money_in_paise"], got["money_out_paise"]) == (
        day["total_paise"], day["money_in_paise"], day["money_out_paise"])
    assert got["total_paise"] == 1_300_00 + 500_00 + 300_00 + 160_00
    assert got["money_in_paise"] == 100_00 + 160_00
    assert [(d["name"], d["balance_paise"]) for d in got["top_dues"]] == [
        ("Ramesh", 1_300_00), ("Suresh", 500_00), ("Mohan", 200_00)]
    assert got["text"] == (
        "Aaj ki bikri ₹2260. Paise aaye ₹260, gaye ₹0. "
        "Abhi sabse zyada baaki: Ramesh ₹1300, Suresh ₹500, Mohan ₹200.")


def test_yesterday_and_an_empty_day(client, otp_sender):
    owner, okey = _onboard(client, otp_sender)
    assert _briefing(client, owner)["text"] == (
        "Aaj koi bikri ya len-den nahi hua. Abhi kisi ka udhaar baaki nahi.")

    yesterday = _ist_today() - dt.timedelta(days=1)
    cid = _customer(client, owner, okey, "Ramesh")
    r = _signed_post(client, owner, okey, f"/v1/customers/{cid}/udhaar",
                     _on(yesterday, amount_paise=750_50))
    assert r.status_code == 201, r.text

    got = _briefing(client, owner, "yesterday")
    assert got["business_date"] == yesterday.isoformat()
    assert got["text"] == (
        "Kal ki bikri ₹750.50. Paise aaye ₹0, gaye ₹0. "
        "Abhi sabse zyada baaki: Ramesh ₹750.50.")
    # Today has none of yesterday's sale.
    assert _briefing(client, owner)["text"].startswith("Aaj koi bikri")

    assert client.get("/v1/dashboard/briefing", params={"day": "tomorrow"},
                      headers=_auth(owner)).status_code == 422


def test_a_helper_is_refused(client, otp_sender, monkeypatch):
    owner, okey = _onboard(client, otp_sender)
    helper, _ = _helper(client, otp_sender, owner, okey)
    r = client.get("/v1/dashboard/briefing", headers=_auth(helper))
    assert r.status_code == 403
    assert r.json()["error"]["details"]["required_role"] == "OWNER"

    monkeypatch.setattr(interpret_module, "_gemini",
                        lambda *a, **k: {"intent": "ASK_SALES_TODAY", "day": "TODAY",
                                         "reply": "Aaj ki bikri ₹5000."})
    said = client.post("/v1/voice/interpret", json={"transcript": "aaj ka hisaab batao"},
                       headers=_auth(helper)).json()
    assert said["kind"] == "refuse"
    assert "5000" not in said["say"] and said["reply"] is None


@pytest.mark.parametrize(("day", "label"), [("TODAY", "Aaj"), ("YESTERDAY", "Kal")])
def test_by_voice_the_model_only_picks_the_day(client, otp_sender, monkeypatch, day, label):
    owner, okey = _onboard(client, otp_sender)
    cid = _customer(client, owner, okey, "Ramesh")
    on = _ist_today() - dt.timedelta(days=1 if day == "YESTERDAY" else 0)
    assert _signed_post(client, owner, okey, f"/v1/customers/{cid}/udhaar",
                        _on(on, amount_paise=400_00)).status_code == 201

    # A stand-in for the model (rule 10: doubles only in tests) that also tries to slip
    # its own figure in, both as a field and in its reply.
    monkeypatch.setattr(interpret_module, "_gemini",
                        lambda *a, **k: {"intent": "ASK_SALES_TODAY", "day": day,
                                         "amount": "99999", "reply": "Bikri ₹99999 hui."})
    said = client.post("/v1/voice/interpret", json={"transcript": "hisaab batao"},
                       headers=_auth(owner)).json()
    assert said["kind"] == "answer"
    assert said["say"] == _briefing(client, owner, day.lower())["text"]
    assert said["say"].startswith(f"{label} ki bikri ₹400.")
    assert said["reply"] is None
    assert "99999" not in str(said)


def test_the_days_are_the_shops_calendar_in_india():
    late_utc = dt.datetime(2026, 12, 18, 19, 0, tzinfo=dt.UTC)  # 00:30 on the 19th in IST
    assert briefing_day("TODAY", now=late_utc) == (dt.date(2026, 12, 19), "Aaj")
    assert briefing_day("YESTERDAY", now=late_utc) == (dt.date(2026, 12, 18), "Kal")
