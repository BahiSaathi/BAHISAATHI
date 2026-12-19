"""The model's spoken acknowledgement must not claim what did not happen (rule 10).

Offline, no database: `with_reply` only combines the app's own proposal with the
model's one-line reply.
"""

from __future__ import annotations

from bahisaathi.voice.interpret import (
    _SCHEMA,
    _SYSTEM,
    _answer_pending,
    _blocked_say,
    _proposal,
    with_reply,
)


def test_schema_requires_bill_lines() -> None:
    # Optional, the model often dropped them and a clear bill never reached read-back.
    assert "lines" in _SCHEMA["required"]
    assert {"intent", "reply"} <= set(_SCHEMA["required"])


def test_bill_line_rate_comes_after_qty() -> None:
    # A-Z order put price before qty and the model mostly dropped "50 rupaye kilo".
    line = _SCHEMA["properties"]["lines"]["items"]
    assert line["propertyOrdering"] == ["name", "qty", "unit", "price"]
    assert set(line["propertyOrdering"]) == set(line["properties"])
    assert '"2 kilo chawal 50 rupaye kilo"' in _SYSTEM


def test_haan_with_nothing_open_says_only_the_app_line() -> None:
    # "हाँ" with no question pending: the model said "Theek hai, bill save kar raha
    # hun", which would be untrue -- nothing is saved.
    result = _proposal("answer", "UNKNOWN", "Abhi koi sawaal baaki nahi hai. Command boliye.")
    out = with_reply(result, {"intent": "YES", "reply": "Theek hai, bill save kar raha hun."})
    assert out["reply"] is None
    assert out["say"] == "Abhi koi sawaal baaki nahi hai. Command boliye."


def test_nahi_with_nothing_open_says_only_the_app_line() -> None:
    result = _proposal("answer", "UNKNOWN", "Abhi koi sawaal baaki nahi hai. Command boliye.")
    out = with_reply(result, {"intent": "NO", "reply": "Theek hai, rehne deta hun."})
    assert out["reply"] is None


def test_haan_to_an_open_read_back_keeps_the_reply() -> None:
    pending = {"type": "CONFIRM", "intent": "UDHAAR", "question": "x",
               "action": {"customer_id": "c1", "amount_paise": 50000}}
    result = _answer_pending("YES", pending)
    assert result is not None and result["kind"] == "execute"
    out = with_reply(result, {"intent": "YES", "reply": "Haan ji, likh raha hun."})
    assert out["reply"] == "Haan ji, likh raha hun."


def test_unknown_small_talk_becomes_the_answer() -> None:
    result = _proposal("clarify", "UNKNOWN", "Samajh nahi aaya.")
    out = with_reply(result, {"intent": "UNKNOWN", "reply": "Ji, boliye kya madad karun?"})
    assert out["kind"] == "answer"
    assert out["say"] == "Ji, boliye kya madad karun?"
    assert out["reply"] is None


def test_a_refusal_drops_the_models_own_words() -> None:
    # The model answered "Deleting past entries is not allowed by voice" in English;
    # only the app's Hinglish refusal is said (owner, 19 Dec 2026).
    result = _proposal("refuse", "BLOCKED", _blocked_say("EDIT_ENTRY", True, "Ronit"))
    out = with_reply(result, {"intent": "BLOCKED",
                              "reply": "Deleting past entries is not allowed by voice."})
    assert out["reply"] is None
    assert out["say"] == ("Entry awaaz se nahi hatti. Ronit ka khata kholiye, upar ⋮ mein "
                          "'Galat entry hatayein' dabaiye, entry tick karke 'Hatayein' dabaiye.")


def test_refusals_are_hinglish_and_say_where_to_go() -> None:
    assert "Customer ka khata kholiye" in _blocked_say("EDIT_ENTRY", True, None)
    helper = _blocked_say("EDIT_ENTRY", False, "Ronit")
    assert "sirf dukaan ke maalik" in helper and "Ronit" not in helper
    assert "Sale Report" in _blocked_say("PROFIT", True, None)
    assert "Udhaar ki seema" in _blocked_say("CREDIT_LIMIT", True, None)
    assert "Helpers aur phones" in _blocked_say("USERS", True, None)
    assert _blocked_say(None, True, None).startswith("Yeh kaam awaaz se nahi hota.")
    for kind in ("EDIT_ENTRY", "PROFIT", "CREDIT_LIMIT", "USERS", None):
        text = _blocked_say(kind, True, "Ronit")
        assert "not allowed" not in text and "voice" not in text, text


def test_prompt_forbids_claiming_actions() -> None:
    assert "never say that something" in _SYSTEM
    assert "cannot be done by voice yet" in _SYSTEM
