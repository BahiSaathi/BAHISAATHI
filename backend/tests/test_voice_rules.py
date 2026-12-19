"""Basic voice mode (no AI key): spoken commands -> typed commands.

Offline, no database. The amounts matter most: a misheard multiplier ("5 sau" read as
100) would propose the wrong udhaar. Proposals are still read back before saving, but
the parser must not be the thing that gets them wrong.
"""

from __future__ import annotations

import pytest

from bahisaathi.voice.rules import understand, understand_form


@pytest.mark.parametrize(
    ("said", "day"),
    [
        ("aaj ka hisaab batao", "TODAY"),
        ("aaj kitni bikri hui", "TODAY"),
        ("kal ka hisaab batao", "YESTERDAY"),
        ("kal ki sale kitni thi", "YESTERDAY"),
        ("आज का हिसाब बताओ", "TODAY"),
        ("is hafte ka hisaab batao", "WEEK"),
        ("pure week ka detailed hisaab batao", "WEEK"),
        ("इस हफ्ते का हिसाब बताओ", "WEEK"),
        ("पूरे हफ़्ते का हिसाब बताओ", "WEEK"),
        ("pichhle saat din ki bikri", "WEEK"),
        ("पिछले सात दिन का हिसाब", "WEEK"),
        ("pichhle hafte ka hisaab batao", "LAST_WEEK"),
        ("पिछले हफ्ते की बिक्री बताओ", "LAST_WEEK"),
    ],
)
def test_the_days_hisaab(said: str, day: str) -> None:
    """Charan C: basic mode says which day; the figures come from the ledger."""
    cmd = understand(said)
    assert cmd["intent"] == "ASK_SALES_TODAY", cmd
    assert cmd["day"] == day
    assert "amount" not in cmd


@pytest.mark.parametrize(
    ("said", "name"),
    [
        ("ramesh ko yaad dilao", "Ramesh"),
        ("suresh ko reminder bhejo", "Suresh"),
        ("mohan ko tagada karo", "Mohan"),
    ],
)
def test_a_reminder_draft(said: str, name: str) -> None:
    """Charan C (D-067): basic mode recognises a reminder; the text is the ledger's."""
    cmd = understand(said)
    assert cmd["intent"] == "REMIND_CUSTOMER", cmd
    assert cmd["customer_name"] == name
    assert "amount" not in cmd


@pytest.mark.parametrize(
    ("said", "kind", "name"),
    [
        ("ronit ka 500 udhaar hatana hai", "EDIT_ENTRY", "Ronit"),
        ("ramesh ki entry delete karo", "EDIT_ENTRY", "Ramesh"),
        ("woh entry galat hai mita do", "EDIT_ENTRY", None),
        ("aaj ka munafa batao", "PROFIT", None),
        ("suresh ki credit limit badhao", "CREDIT_LIMIT", None),
        ("naya helper jodo", "USERS", None),
    ],
)
def test_refused_tasks_say_their_kind(said: str, kind: str, name: str | None) -> None:
    """A refused task is recognised with its kind (and whose khata, for an entry), so
    the app can say in Hinglish where to do it instead (19 Dec 2026)."""
    cmd = understand(said)
    assert cmd["intent"] == "BLOCKED", cmd
    assert cmd["blocked"] == kind
    assert cmd.get("customer_name") == name
    assert not cmd["reply"], "the words said back are the app's own"


@pytest.mark.parametrize(
    ("said", "amount"),
    [
        ("5 sau rupees Ramesh ko udhar", "500"),
        ("Ramesh ko paanch sau udhaar", "500"),
        ("Ramesh ko do hazaar udhaar", "2000"),
        ("Ramesh ko do hazaar paanch sau udhaar", "2500"),
        ("Ramesh ko 1,500 rupaye udhaar", "1500"),
        ("Ramesh ko ₹750 udhar", "750"),
        ("Ramesh ko 250.50 rupees udhaar", "250.50"),
        ("Ramesh ko ek lakh udhaar", "100000"),
        ("Ramesh ko das rupaye udhaar", "10"),
    ],
)
def test_udhaar_amounts(said: str, amount: str) -> None:
    cmd = understand(said)
    assert cmd["intent"] == "UDHAAR"
    assert cmd["amount"] == amount
    assert cmd["customer_name"] == "Ramesh"


@pytest.mark.parametrize(
    ("said", "amount", "method"),
    [
        ("Ramesh se 200 rupees mile", "200", "CASH"),
        ("Ramesh se sau rupaye mile", "100", "CASH"),
        ("Suresh ne 300 UPI se diye", "300", "DIGITAL"),
    ],
)
def test_payments(said: str, amount: str, method: str) -> None:
    cmd = understand(said)
    assert (cmd["intent"], cmd["amount"], cmd["method"]) == ("PAYMENT", amount, method)


def test_quantity_is_never_a_price() -> None:
    # "1 packet Maggi" must stay a quantity, not become a ₹1 price for the line before.
    cmd = understand_form("SALE", "Ramesh 2 kg chawal 1 packet Maggi")
    assert cmd["customer_name"] == "Ramesh"
    assert [(ln["name"], ln["qty"], ln["unit"], ln["price"]) for ln in cmd["lines"]] == [
        ("Chawal", "2", "kg", None),
        ("Maggi", "1", "packet", None),
    ]


def test_price_only_with_a_money_word() -> None:
    cmd = understand("Ramesh ka 2 kg chawal 50 rupees kilo ka bill banao")
    assert cmd["intent"] == "SALE"
    assert cmd["lines"] == [{"name": "Chawal", "qty": "2", "unit": "kg", "price": "50"}]


def test_spoken_fractions() -> None:
    cmd = understand_form("SALE", "dedh kilo aata aur do packet maggi")
    assert [(ln["qty"], ln["unit"]) for ln in cmd["lines"]] == [("1.5", "kg"), ("2", "packet")]


def test_customer_form() -> None:
    cmd = understand_form("CUSTOMER", "naam Suresh Kumar number 98765 43210")
    assert (cmd["customer_name"], cmd["phone"]) == ("Suresh Kumar", "9876543210")


def test_item_form() -> None:
    cmd = understand_form("ITEM", "basmati rice 110 rupees per kg 25 kg stock")
    assert (cmd["item_name"], cmd["price"], cmd["unit"], cmd["stock"]) == (
        "Basmati Rice", "110", "kg", "25")
    cmd = understand_form("ITEM", "Parle G biscuit ₹10")
    assert (cmd["item_name"], cmd["price"], cmd["unit"]) == ("Parle G Biscuit", "10", None)


@pytest.mark.parametrize(
    ("said", "intent"),
    [
        ("naya customer Suresh Kumar", "ADD_CUSTOMER"),
        ("Suresh Kumar ko customer add karo", "ADD_CUSTOMER"),
        ("Maggi item add karo 15 rupees", "ADD_ITEM"),
        ("Ramesh ka balance", "ASK_BALANCE"),
        ("aaj ka profit batao", "BLOCKED"),
        ("haan kar do", "YES"),
        ("nahi sirf bill", "NO"),
        ("hello", "UNKNOWN"),
    ],
)
def test_intents(said: str, intent: str) -> None:
    assert understand(said)["intent"] == intent


@pytest.mark.parametrize(
    ("said", "intent", "fields"),
    [
        # Chrome's Hindi recognition returns Devanagari; basic mode transliterates it.
        ("सुरेश को पांच सौ रुपये उधार", "UDHAAR", {"amount": "500", "customer_name": "Suresh"}),
        ("रमेश से दो हज़ार रुपये मिले", "PAYMENT", {"amount": "2000", "customer_name": "Ramesh"}),
        ("नया कस्टमर सुरेश कुमार", "ADD_CUSTOMER", {"customer_name": "Suresh Kumar"}),
        ("सुरेश का बैलेंस", "ASK_BALANCE", {"customer_name": "Suresh"}),
        ("आज का प्रॉफिट बताओ", "BLOCKED", {}),
    ],
)
def test_devanagari(said: str, intent: str, fields: dict[str, str]) -> None:
    cmd = understand(said)
    assert cmd["intent"] == intent
    for key, value in fields.items():
        assert cmd[key] == value


def test_devanagari_bill_price() -> None:
    cmd = understand("रमेश का 2 किलो चावल 50 रुपये किलो का बिल बनाओ")
    assert cmd["customer_name"] == "Ramesh"
    assert cmd["lines"] == [{"name": "Chawal", "qty": "2", "unit": "kg", "price": "50"}]
