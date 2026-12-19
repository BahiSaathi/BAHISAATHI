"""Charan C (D-067): how old unpaid udhaar is (FIFO), and the reminder draft.

Needs a real PostgreSQL. What must hold:
* FIFO (owner decision): payments settle the oldest udhaar first; what is left, and
  how old its oldest part is, is what the owner sees. Integer paise only.
* Taken-back entries are left out; customers who owe nothing are not listed.
* The reminder is a draft built from the ledger -- nothing is sent from the server and
  no phone number is used. By voice it is a draft too, and a model's own figure never
  reaches it (rules 1 and 10).
* Owner only.
"""

from __future__ import annotations

import datetime as dt
import uuid
from zoneinfo import ZoneInfo

import pytest

import bahisaathi.voice.interpret as interpret_module
from tests.test_purchasing import _helper
from tests.test_reversals import _customer, _fresh_owner, _reverse
from tests.test_roles import _auth
from tests.test_sales import _signed_post

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]


def _ago(days: int) -> dict:
    day = dt.datetime.now(ZoneInfo("Asia/Kolkata")).date() - dt.timedelta(days=days)
    return {"business_date": day.isoformat(),
            "occurred_at": f"{day.isoformat()}T10:00:00+05:30",
            "idempotency_key": str(uuid.uuid4())}


def _udhaar(client, owner, key, cid, amount, days_ago):
    r = _signed_post(client, owner, key, f"/v1/customers/{cid}/udhaar",
                     {**_ago(days_ago), "amount_paise": amount})
    assert r.status_code == 201, r.text
    return r.json()["txn_id"]


def _paid(client, owner, key, cid, amount, days_ago=0):
    r = _signed_post(client, owner, key, f"/v1/customers/{cid}/payments",
                     {**_ago(days_ago), "amount_paise": amount, "method": "CASH"})
    assert r.status_code == 201, r.text


def _ageing(client, owner):
    r = client.get("/v1/dues-ageing", headers=_auth(owner))
    assert r.status_code == 200, r.text
    return {row["name"]: row for row in r.json()}


def test_payments_settle_the_oldest_udhaar_first(client, otp_sender):
    owner, key, _ = _fresh_owner(client, otp_sender)
    # The owner's own example: ₹500 forty days ago, ₹800 eight days ago, then ₹500 paid.
    ramesh = _customer(client, owner, key, "Ramesh")
    _udhaar(client, owner, key, ramesh, 500_00, 40)
    _udhaar(client, owner, key, ramesh, 800_00, 8)
    _paid(client, owner, key, ramesh, 500_00)
    # Part-settled: ₹600 paid against ₹500 (70 days), ₹300 (45 days), ₹200 (5 days).
    suresh = _customer(client, owner, key, "Suresh")
    _udhaar(client, owner, key, suresh, 500_00, 70)
    _udhaar(client, owner, key, suresh, 300_00, 45)
    _udhaar(client, owner, key, suresh, 200_00, 5)
    _paid(client, owner, key, suresh, 600_00)
    # Long unpaid, and an opening balance counts as udhaar too.
    mohan = _customer(client, owner, key, "Mohan", opening=0)
    _udhaar(client, owner, key, mohan, 250_00, 90)
    # Paid up, overpaid, and a wrong entry taken back: none of them listed.
    clear = _customer(client, owner, key, "Clear")
    _udhaar(client, owner, key, clear, 100_00, 10)
    _paid(client, owner, key, clear, 100_00)
    ahead = _customer(client, owner, key, "Ahead")
    _paid(client, owner, key, ahead, 50_00)
    wrong = _customer(client, owner, key, "Wrong")
    entry = _udhaar(client, owner, key, wrong, 9_999_00, 20)
    assert _reverse(client, owner, key, wrong, [entry]).status_code == 201

    rows = _ageing(client, owner)
    assert set(rows) == {"Ramesh", "Suresh", "Mohan"}
    r = rows["Ramesh"]
    assert (r["balance_paise"], r["days"], r["d0_30_paise"], r["d31_60_paise"],
            r["d61_plus_paise"]) == (800_00, 8, 800_00, 0, 0)
    s = rows["Suresh"]
    assert (s["balance_paise"], s["days"], s["d0_30_paise"], s["d31_60_paise"],
            s["d61_plus_paise"]) == (400_00, 45, 200_00, 200_00, 0)
    m = rows["Mohan"]
    assert (m["balance_paise"], m["days"], m["d61_plus_paise"]) == (250_00, 90, 250_00)
    # Largest dues first, and the balance is the customer's live balance.
    listed = client.get("/v1/dues-ageing", headers=_auth(owner)).json()
    assert [row["name"] for row in listed] == ["Ramesh", "Suresh", "Mohan"]
    for name, cid in (("Ramesh", ramesh), ("Suresh", suresh), ("Mohan", mohan)):
        live = client.get(f"/v1/customers/{cid}", headers=_auth(owner)).json()
        assert live["balance_paise"] == rows[name]["balance_paise"], name


def test_the_reminder_is_a_draft_from_the_ledger(client, otp_sender):
    owner, key, _ = _fresh_owner(client, otp_sender)
    ramesh = _customer(client, owner, key, "Ramesh")
    _udhaar(client, owner, key, ramesh, 1_300_00, 45)
    r = client.get(f"/v1/customers/{ramesh}/reminder", headers=_auth(owner))
    assert r.status_code == 200, r.text
    body = r.json()
    assert (body["balance_paise"], body["days"]) == (1_300_00, 45)
    assert body["text"] == ("Namaste Ramesh ji, Sale Kirana mein aapka ₹1300 baaki hai "
                            "(45 din se). Suvidha ho to jama kar dijiye. Dhanyavaad.")

    today = _customer(client, owner, key, "Suresh")
    _udhaar(client, owner, key, today, 75_50, 0)
    assert "(aaj se)" in client.get(f"/v1/customers/{today}/reminder",
                                    headers=_auth(owner)).json()["text"]

    nothing = _customer(client, owner, key, "Mohan")
    body = client.get(f"/v1/customers/{nothing}/reminder", headers=_auth(owner)).json()
    assert body["text"] is None and body["balance_paise"] == 0

    missing = client.get(f"/v1/customers/{uuid.uuid4()}/reminder", headers=_auth(owner))
    assert missing.status_code == 404


def test_owner_only(client, otp_sender):
    owner, key, _ = _fresh_owner(client, otp_sender)
    helper, _ = _helper(client, otp_sender, owner, key)
    cid = _customer(client, owner, key, "Ramesh")
    for path in ("/v1/dues-ageing", f"/v1/customers/{cid}/reminder"):
        r = client.get(path, headers=_auth(helper))
        assert r.status_code == 403, path
        assert r.json()["error"]["details"]["required_role"] == "OWNER"


def test_by_voice_it_is_a_draft_and_the_model_adds_no_figure(client, otp_sender, monkeypatch):
    owner, key, _ = _fresh_owner(client, otp_sender)
    helper, _ = _helper(client, otp_sender, owner, key)
    ramesh = _customer(client, owner, key, "Ramesh")
    _udhaar(client, owner, key, ramesh, 500_00, 12)
    # A stand-in for the model (rule 10: doubles only in tests) that tries to add its
    # own figure, as a field and in its reply.
    monkeypatch.setattr(interpret_module, "_gemini", lambda *a, **k: {
        "intent": "REMIND_CUSTOMER", "customer_name": "Ramesh", "amount": "99999",
        "reply": "Ramesh ko ₹99999 ki yaad dila raha hun."})

    said = client.post("/v1/voice/interpret", json={"transcript": "ramesh ko yaad dilao"},
                       headers=_auth(owner)).json()
    assert said["kind"] == "reminder"
    draft = client.get(f"/v1/customers/{ramesh}/reminder", headers=_auth(owner)).json()
    assert said["action"]["text"] == draft["text"]
    assert said["action"]["customer_id"] == ramesh
    assert said["reply"] is None
    assert "99999" not in str(said)

    by_helper = client.post("/v1/voice/interpret", json={"transcript": "ramesh ko yaad dilao"},
                            headers=_auth(helper)).json()
    assert by_helper["kind"] == "refuse"


def test_taking_back_an_entry_by_voice_is_refused_in_hinglish(client, otp_sender,
                                                              monkeypatch):
    """Owner, 19 Dec 2026: "Ronit ka 500 udhaar hatana hai" was refused in English. The
    refusal is the app's own Hinglish line, with the way to do it in the app."""
    owner, key, _ = _fresh_owner(client, otp_sender)
    helper, _ = _helper(client, otp_sender, owner, key)
    ronit = _customer(client, owner, key, "Ronit")
    _udhaar(client, owner, key, ronit, 500_00, 3)
    said = "ronit ka 500 udhaar hatana hai"

    # A stand-in for the model (rule 10: doubles only in tests), answering in English.
    monkeypatch.setattr(interpret_module, "_gemini", lambda *a, **k: {
        "intent": "BLOCKED", "blocked": "EDIT_ENTRY", "customer_name": "ronit",
        "reason": "Deleting past entries is not allowed by voice.",
        "reply": "Sorry, I cannot delete entries by voice."})
    by_owner = client.post("/v1/voice/interpret", json={"transcript": said},
                           headers=_auth(owner)).json()
    assert by_owner["kind"] == "refuse"
    assert by_owner["say"] == ("Entry awaaz se nahi hatti. Ronit ka khata kholiye, "
                               "upar ⋮ mein 'Galat entry hatayein' dabaiye, "
                               "entry tick karke 'Hatayein' dabaiye.")
    assert by_owner["reply"] is None
    by_helper = client.post("/v1/voice/interpret", json={"transcript": said},
                            headers=_auth(helper)).json()
    assert by_helper["kind"] == "refuse"
    assert "sirf dukaan ke maalik" in by_helper["say"]

    # Basic mode (no AI key) says the same.
    from bahisaathi.voice.rules import understand
    monkeypatch.setattr(interpret_module, "_gemini", lambda s, t, *a, **k: understand(t))
    basic = client.post("/v1/voice/interpret", json={"transcript": said},
                        headers=_auth(owner)).json()
    assert basic["say"] == by_owner["say"]

    # Nothing was taken back: the entry is still on the khata.
    live = client.get(f"/v1/customers/{ronit}", headers=_auth(owner)).json()
    assert live["balance_paise"] == 500_00
