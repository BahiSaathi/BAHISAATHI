"""D-076: "is hafte ka hisaab" spoken in detail. Real PostgreSQL.

Every figure is the ledger's and equals the sum of the dashboard's 7 days; the model only
says which week; owner only; the whole text is spoken, not cut short.
"""

from __future__ import annotations

import datetime as dt
import uuid
from zoneinfo import ZoneInfo

import pytest

import bahisaathi.voice.interpret as interpret_module
from tests.test_briefing import _ist_today, _on, _summary
from tests.test_purchasing import _helper
from tests.test_reversals import _customer, _fresh_owner, _reverse
from tests.test_roles import _auth
from tests.test_sales import _sale_payload, _signed_post

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

DAYS = ["Somvaar", "Mangalvaar", "Budhvaar", "Guruvaar", "Shukravaar", "Shanivaar",
        "Ravivaar"]


def _ask(client, session, monkeypatch, day="WEEK"):
    # A stand-in for the model (rule 10: doubles only in tests) that also tries to slip
    # a figure of its own in.
    monkeypatch.setattr(interpret_module, "_gemini", lambda *a, **k: {
        "intent": "ASK_SALES_TODAY", "day": day, "amount": "99999",
        "reply": "Bikri ₹99999 hui."})
    r = client.post("/v1/voice/interpret", json={"transcript": "is hafte ka hisaab"},
                    headers=_auth(session))
    assert r.status_code == 200, r.text
    assert "99999" not in str(r.json()) and r.json()["reply"] is None
    return r.json()


def _post(client, owner, key, path, day, **fields):
    r = _signed_post(client, owner, key, path, _on(day, **fields))
    assert r.status_code == 201, r.text
    return r.json()


def _name(day: dt.date) -> str:
    return DAYS[day.weekday()]


def test_the_week_in_detail_adds_up_to_its_days(client, otp_sender, monkeypatch):
    owner, key, _ = _fresh_owner(client, otp_sender)
    today = _ist_today()
    d2, d6, d7 = (today - dt.timedelta(days=n) for n in (2, 6, 7))
    ramesh = _customer(client, owner, key, "Ramesh", opening=1_000_00)  # never a sale
    udhaar = f"/v1/customers/{ramesh}/udhaar"
    _post(client, owner, key, udhaar, d7, amount_paise=100_00)  # the week before
    _post(client, owner, key, udhaar, d6, amount_paise=500_00)  # the week's first day
    r = _signed_post(client, owner, key, "/v1/sales", _sale_payload(**_on(d2)))
    assert r.status_code == 201, r.text
    _post(client, owner, key, f"/v1/customers/{ramesh}/payments", today,
          amount_paise=200_00, method="DIGITAL")
    wrong = _post(client, owner, key, udhaar, today, amount_paise=9_999_00)["txn_id"]
    assert _reverse(client, owner, key, ramesh, [wrong]).status_code == 201

    said = _ask(client, owner, monkeypatch)
    days = [_summary(client, owner, today - dt.timedelta(days=n)) for n in range(7)]
    assert sum(d["total_paise"] for d in days) == 660_00
    assert sum(d["money_in_paise"] for d in days) == 360_00
    assert said["kind"] == "answer"
    text = said["say"]
    assert text.startswith("Is hafte, ")
    assert " kul bikri ₹660. Usse pehle ke hafte se ₹560 zyada. " in text
    assert (f"Din ke hisaab se: {_name(d6)} ₹500, {_name(d2)} ₹160. "
            f"Baaki din bikri nahi hui. Sabse achha din {_name(d6)}. ") in text
    assert "Sabse zyada bika: " in text
    assert text.endswith(
        "Paise aaye ₹360, cash ₹160 aur online ₹200. Paise gaye ₹0. Naya udhaar diya ₹500. "
        "Purana udhaar wapas mila ₹200. Abhi sabse zyada baaki: Ramesh ₹1400.")

    # Home's "Hisaab suniye" on "This week": the same words, the same figures.
    home = client.get("/v1/dashboard/briefing", params={"day": "week"}, headers=_auth(owner))
    assert home.status_code == 200, home.text
    assert home.json()["text"] == text
    assert home.json()["business_date"] == today.isoformat()
    assert (home.json()["total_paise"], home.json()["money_in_paise"]) == (660_00, 360_00)
    assert [d["balance_paise"] for d in home.json()["top_dues"]] == [1_400_00]

    before = _ask(client, owner, monkeypatch, "LAST_WEEK")["say"]
    assert before.startswith("Pichhle hafte, ") and "kul bikri ₹100." in before


def test_where_the_money_went(client, otp_sender, monkeypatch):
    owner, key, _ = _fresh_owner(client, otp_sender)
    categories = client.get("/v1/expense-categories", headers=_auth(owner)).json()
    _post(client, owner, key, "/v1/expenses", _ist_today(),
          category_id=categories[0]["id"], amount_paise=300_00, method="CASH")
    text = _ask(client, owner, monkeypatch)["say"]
    assert "kul bikri ₹0. Paise aaye ₹0. Paise gaye ₹300, kharcha ₹300. " in text


def test_an_empty_week_and_a_helper(client, otp_sender, monkeypatch):
    owner, key, _ = _fresh_owner(client, otp_sender)
    text = _ask(client, owner, monkeypatch)["say"]
    assert text.endswith(
        "koi bikri ya len-den nahi hua. Abhi kisi ka udhaar baaki nahi.")
    helper, _ = _helper(client, otp_sender, owner, key)
    assert _ask(client, helper, monkeypatch)["kind"] == "refuse"
    assert client.get("/v1/dashboard/briefing", params={"day": "week"},
                      headers=_auth(helper)).status_code == 403


def test_the_dates_are_the_shops_calendar(client, otp_sender):
    from bahisaathi.ledger.service import weekly_briefing
    from tests.test_reversals import owner_session

    owner, _, _ = _fresh_owner(client, otp_sender)
    tenant_id = uuid.UUID(owner["tenant_id"])
    late_utc = dt.datetime(2026, 12, 18, 19, 0, tzinfo=dt.UTC)  # 00:30 on the 19th in IST
    with owner_session(tenant_id) as db:
        got = weekly_briefing(db, tenant_id=tenant_id, week="WEEK", now=late_utc)
    assert got["first"] == dt.date(2026, 12, 13)
    assert got["business_date"] == dt.date(2026, 12, 19)
    assert late_utc.astimezone(ZoneInfo("Asia/Kolkata")).date() == got["business_date"]
    assert "13 Dec se 19 Dec" in got["text"]


def test_a_long_hisaab_is_spoken_whole(monkeypatch):
    sent = {}

    class _Answer:
        status_code = 200

        def json(self):
            return {"audios": ["UklGRg=="]}

    def post(url, json, headers, timeout):
        sent.update(json)
        return _Answer()

    from types import SimpleNamespace

    from pydantic import SecretStr

    monkeypatch.setattr(interpret_module.httpx, "post", post)
    settings = SimpleNamespace(
        sarvam_tts_api_key=SecretStr("k"), sarvam_api_key=SecretStr(""),
        sarvam_tts_model="bulbul:v3", sarvam_tts_speaker="")
    interpret_module.speak(settings, text="a" * 900)
    assert len(sent["text"]) == 900
