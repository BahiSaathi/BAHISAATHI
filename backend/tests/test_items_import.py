"""D-075: items from a PDF. The model only copies text out; amounts are parsed here, the
owner checks the rows, and the confirmed ones are added all or none. Real PostgreSQL."""

from __future__ import annotations

import base64
import json
import uuid

import pytest

import bahisaathi.voice.interpret as interpret_module
from tests.test_purchasing import _helper
from tests.test_reversals import _fresh_owner, _today
from tests.test_roles import _auth
from tests.test_sales import _signed_post

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

PDF = base64.b64encode(b"%PDF-1.4\n" + b"0" * 200).decode()


def _item(name, price=15_00, **more):
    return {"name": name, "unit": "pcs", "sale_price_paise": price, **more}


def _import(client, session, key, items, idempotency_key=None):
    return _signed_post(client, session, key, "/v1/products/import", _today(
        items=items, idempotency_key=idempotency_key or str(uuid.uuid4())))


def _products(client, session):
    return {p["name"]: p for p in
            client.get("/v1/products", headers=_auth(session)).json()}


def _read(client, session, pdf=PDF):
    return client.post("/v1/products/import/read", headers=_auth(session),
                       json={"pdf_b64": pdf})


def test_the_checked_rows_are_added_once(client, otp_sender):
    owner, key, _ = _fresh_owner(client, otp_sender)
    items = [_item("Maggi", opening_stock_qty="20", purchase_price_paise=12_00),
             _item("चावल", 80_50)]
    idem = str(uuid.uuid4())
    r = _import(client, owner, key, items, idem)
    assert r.status_code == 201 and r.json()["count"] == 2, r.text
    again = _import(client, owner, key, items, idem)  # the answer was lost: sent again
    assert again.status_code == 201, again.text
    assert again.json()["product_ids"] == r.json()["product_ids"]
    products = _products(client, owner)
    assert set(products) == {"Maggi", "चावल"}
    assert products["Maggi"]["stock_qty"] == "20.000"
    assert products["चावल"]["sale_price_paise"] == 80_50


def test_one_bad_row_adds_nothing_and_is_named(client, otp_sender):
    owner, key, _ = _fresh_owner(client, otp_sender)
    assert _import(client, owner, key, [_item("Maggi")]).status_code == 201
    r = _import(client, owner, key, [_item("Daal"), _item("maggi", 99_00)])
    assert r.status_code == 422
    assert r.json()["error"]["details"] == {"field": "name", "reason": "duplicate", "row": 1}
    r = _import(client, owner, key, [_item("Daal"), _item("Tel", 0)])
    assert r.json()["error"]["details"]["row"] == 1
    products = _products(client, owner)
    assert set(products) == {"Maggi"} and products["Maggi"]["sale_price_paise"] == 15_00


def test_owner_only(client, otp_sender):
    owner, key, _ = _fresh_owner(client, otp_sender)
    helper, hkey = _helper(client, otp_sender, owner, key)
    assert _import(client, helper, hkey, [_item("Maggi")]).status_code == 403
    assert _read(client, helper).status_code == 403
    assert _products(client, owner) == {}


def test_reading_a_pdf_proposes_rows_and_saves_nothing(client, otp_sender, monkeypatch):
    owner, key, _ = _fresh_owner(client, otp_sender)
    assert _import(client, owner, key, [_item("Maggi")]).status_code == 201
    sent = {}

    def fake_call(settings, parts, **kwargs):
        sent["mime"] = parts[1]["inline_data"]["mime_type"]
        return json.loads(json.dumps({"items": [
            {"name": " maggi ", "sale_price": "14"},
            {"name": "चावल", "unit": "kg", "sale_price": "₹1,080.50",
             "purchase_price": "60", "stock": "12.5"},
            {"name": "Tel", "unit": "tin", "sale_price": "pata nahi"},
            {"name": "tel", "sale_price": "5"},
            {"name": ""},
        ]}))

    monkeypatch.setattr(interpret_module, "_call", fake_call)
    r = _read(client, owner)
    assert r.status_code == 200, r.text
    assert sent["mime"] == "application/pdf"
    assert r.json() == {"more": 0, "items": [
        {"name": "maggi", "unit": "", "sale_price_paise": 14_00,
         "purchase_price_paise": None, "opening_stock_qty": None, "exists": True},
        {"name": "चावल", "unit": "kg", "sale_price_paise": 1080_50,
         "purchase_price_paise": 60_00, "opening_stock_qty": "12.5", "exists": False},
        {"name": "Tel", "unit": "", "sale_price_paise": None,
         "purchase_price_paise": None, "opening_stock_qty": None, "exists": False},
    ]}
    assert set(_products(client, owner)) == {"Maggi"}


def test_not_a_pdf_is_refused_before_anything_is_sent(client, otp_sender, monkeypatch):
    owner, _, _ = _fresh_owner(client, otp_sender)
    monkeypatch.setattr(interpret_module, "_call",
                        lambda *a, **k: pytest.fail("sent to the model"))
    for bad in (base64.b64encode(b"x" * 200).decode(), "!" * 200):
        r = _read(client, owner, bad)
        assert r.status_code == 422
        assert r.json()["error"]["details"]["reason"] == "not_pdf"


@pytest.mark.parametrize(("written", "unit"), [
    ("litre", "l"), ("Ltr.", "l"), ("KG", "kg"), ("per kg", "kg"), ("किलो", "kg"),
    ("Pkt", "packet"), ("tin", ""), (None, ""),
])
def test_a_unit_as_shops_print_it(written, unit):
    assert interpret_module._unit(written) == unit
