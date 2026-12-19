"""F7.4: owner and helper access (decisions D-053, D-058).

Needs a real PostgreSQL. Three layers:

* **The database** refuses owner-only writes unless the transaction carries the verified
  role OWNER (`app.role`, migration 0012) -- tested with the API's own owner checks
  switched off, so it is the database alone that refuses.
* **The counter view**: a helper reads stock, finds customers and sees one customer's
  balance, and sees only their own entries of today; shop totals, dues lists, other
  people's entries and device management are the owner's.
* **The PIN re-check** on adding a user and revoking a device.

And a route census: every API route is classified, so a new one cannot ship unreviewed.
"""

from __future__ import annotations

import datetime as dt
import json
import uuid
from zoneinfo import ZoneInfo

import pytest
from fastapi.routing import APIRoute, APIWebSocketRoute
from sqlalchemy import text
from sqlalchemy.exc import ProgrammingError

from bahisaathi.api.deps import Caller
from bahisaathi.auth import service as auth_service
from bahisaathi.config import get_settings
from bahisaathi.db.session import tenant_session
from bahisaathi.main import app
from bahisaathi.tenancy import service as shop_service
from tests.factories import (
    assertion_headers,
    helper_session,
    next_phone,
    owner_session,
    signed_owner_post,
)
from tests.test_auth import _q
from tests.test_business import FULL
from tests.test_inventory import _product_payload, _signed
from tests.test_purchasing import _helper
from tests.test_sales import _onboard, _sale_payload, _signed_post
from tests.test_session import _renew

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

def _today(**overrides):
    """Dated today by the shop's calendar -- computed per call, as the server does."""
    today = dt.datetime.now(ZoneInfo("Asia/Kolkata")).date().isoformat()
    return {"business_date": today, "occurred_at": f"{today}T10:00:00+05:30", **overrides}


def _auth(session):
    return {"Authorization": f"Bearer {session['access_token']}"}


@pytest.fixture
def shop(client, otp_sender):
    owner, okey = _onboard(client, otp_sender)
    helper, hkey = _helper(client, otp_sender, owner, okey)
    return owner, okey, helper, hkey


def _set_pin(client, session, key, pin="4321"):
    body = json.dumps({"pin": pin}, separators=(",", ":")).encode()
    r = client.post(
        "/v1/auth/pin/set",
        content=body,
        headers={
            **_auth(session),
            "Content-Type": "application/json",
            **assertion_headers(key, method="POST", path="/v1/auth/pin/set", body=body),
        },
    )
    assert r.status_code == 204, r.text


def _stale(client, session, key):
    """The same user with an access token that carries no fresh PIN check (a renewal)."""
    r, _ = _renew(client, session, key, session["refresh_token"])
    assert r.status_code == 200, r.text
    return {**session, "access_token": r.json()["access_token"]}


# ------------------------------------------------- the database refuses on its own


@pytest.fixture
def api_owner_checks_off(monkeypatch):
    """Every API owner check passes for anyone. The role the DATABASE sees is still the
    verified one, so what refuses a helper below is migration 0012 alone."""
    monkeypatch.setattr(Caller, "is_owner", property(lambda self: True))


def _owner_only_refusal(r):
    assert r.status_code == 403, r.text
    assert r.json()["error"]["details"] == {"reason": "owner_only"}, r.json()


def test_without_the_api_checks_the_database_still_refuses_a_helper_every_owner_write(
    client, shop, api_owner_checks_off
):
    owner, okey, helper, hkey = shop
    category = client.get("/v1/expense-categories", headers=_auth(helper)).json()[0]["id"]

    _owner_only_refusal(_signed_post(client, helper, hkey, "/v1/expense-categories",
                                     {"name": "Chai"}))
    _owner_only_refusal(_signed_post(client, helper, hkey, "/v1/expenses", _today(
        amount_paise=25_000, method="CASH", category_id=category,
        idempotency_key=str(uuid.uuid4()))))

    sup = _signed_post(client, helper, hkey, "/v1/suppliers",
                       {"name": "Gupta Traders", "idempotency_key": str(uuid.uuid4())})
    assert sup.status_code == 201, sup.text
    _owner_only_refusal(_signed_post(
        client, helper, hkey, f"/v1/suppliers/{sup.json()['id']}/payments",
        _today(amount_paise=5_000, method="CASH", idempotency_key=str(uuid.uuid4()))))

    _owner_only_refusal(_signed_post(client, helper, hkey, "/v1/shop/profile",
                                     {**FULL, "base_version": 1}))

    item = _signed(client, helper, hkey, "POST", "/v1/products", _product_payload())
    assert item.status_code == 201, item.text  # adding an item is allowed to both
    path = f"/v1/products/{item.json()['id']}"
    _owner_only_refusal(_signed(client, helper, hkey, "PATCH", path,
                                {"sale_price_paise": 1}))
    for reason, body in (("CORRECTION", {"counted_qty": "5"}), ("DAMAGE", {"qty": "1"})):
        _owner_only_refusal(_signed_post(client, helper, hkey, f"{path}/stock-adjustments",
                                         _today(reason=reason, **body,
                                                idempotency_key=str(uuid.uuid4()))))

    _owner_only_refusal(signed_owner_post(client, helper, hkey, "/v1/users",
                                          {"phone": next_phone(), "display_name": "Third"}))
    _owner_only_refusal(signed_owner_post(client, helper, hkey,
                                          f"/v1/auth/devices/{owner['device_id']}/revoke"))

    # Nothing was written, and the owner's device still works.
    assert client.get("/v1/shop/profile", headers=_auth(owner)).json()["version"] == 1
    assert client.get(path, headers=_auth(owner)).json()["sale_price_paise"] == 4_500


def test_a_helpers_selling_and_buying_are_not_owner_only(client, shop, api_owner_checks_off):
    """The database rules must not catch what a helper is allowed to do."""
    _, _, helper, hkey = shop
    item = _signed(client, helper, hkey, "POST", "/v1/products", _product_payload())
    assert item.status_code == 201, item.text
    sale = _signed_post(client, helper, hkey, "/v1/sales", _sale_payload(**_today()))
    assert sale.status_code == 201, sale.text
    bought = _signed_post(client, helper, hkey, "/v1/purchases", _today(
        lines=[{"product_id": item.json()["id"], "qty_base": "2", "unit_cost_paise": 100}],
        cash_paise=200, idempotency_key=str(uuid.uuid4())))
    assert bought.status_code == 201, bought.text


def test_with_no_role_set_owner_only_writes_fail_closed(settings, make_shop):
    tenant_id, owner_id, _ = make_shop()
    with pytest.raises(ProgrammingError) as exc_info, tenant_session(tenant_id) as db:
        shop_service.add_helper(db, settings, tenant_id=tenant_id, by_user_id=owner_id,
                                phone=next_phone(), display_name="X")
    assert exc_info.value.orig.sqlstate == "42501"
    with owner_session(tenant_id) as db:  # the owner, stated, may
        shop_service.add_helper(db, settings, tenant_id=tenant_id, by_user_id=owner_id,
                                phone=next_phone(), display_name="Y")


@pytest.mark.parametrize("kind", ["EXPENSE", "PAYMENT_OUT"])
def test_the_ledger_itself_refuses_a_helpers_owner_only_entry_kinds(make_shop, kind):
    """The txn rule on its own: Payment Out and expenses each also have a rule on their
    own table, so this is the one layer the API tests above cannot single out."""
    tenant_id, owner_id, _ = make_shop()
    with pytest.raises(ProgrammingError) as exc_info, helper_session(tenant_id) as db:
        db.execute(
            text(f"INSERT INTO {_q('txn')} (tenant_id, id, kind, occurred_at, business_date,"
                 " actor_user_id, source, content_hash) VALUES (:t, :id, :k, now(),"
                 " current_date, :u, 'MANUAL', :h)"),
            {"t": tenant_id, "id": uuid.uuid4(), "k": kind, "u": owner_id, "h": b"\x00"},
        )
    assert exc_info.value.orig.sqlstate == "42501"


def test_a_helper_cannot_change_any_users_role_or_status(settings, make_shop):
    tenant_id, owner_id, _ = make_shop()
    with owner_session(tenant_id) as db:
        helper_id = shop_service.add_helper(db, settings, tenant_id=tenant_id,
                                            by_user_id=owner_id, phone=next_phone(),
                                            display_name="H")
    for column, value, who in (("role", "OWNER", helper_id), ("status", "REMOVED", owner_id)):
        with pytest.raises(ProgrammingError) as exc_info, helper_session(tenant_id) as db:
            db.execute(text(f"UPDATE {_q('app_user')} SET {column} = :v WHERE id = :id"),
                       {"v": value, "id": who})
        assert exc_info.value.orig.sqlstate == "42501", column
    # Other columns of a user row stay writable: PIN failure counters, profile switch.
    with helper_session(tenant_id) as db:
        db.execute(text(f"UPDATE {_q('app_user')} SET pin_fail_count = 1 WHERE id = :id"),
                   {"id": owner_id})


def test_a_helper_cannot_revoke_a_device_but_renewal_still_records_contact(
    settings, make_shop, device_keypair
):
    from tests.test_auth import _sign_in

    tenant_id, owner_id, phone = make_shop()
    _, der = device_keypair()
    s = _sign_in(settings, phone, der)
    with pytest.raises(ProgrammingError), helper_session(tenant_id) as db:
        auth_service.revoke_device(db, tenant_id=tenant_id, device_id=s.device_id,
                                   by_user_id=owner_id)
    with tenant_session(tenant_id) as db:  # renewal sets no role and must still work
        auth_service.refresh_tokens(db, settings, tenant_id=tenant_id,
                                    raw_refresh=s.refresh_token, device_id=s.device_id)


# ------------------------------------------------------------------- counter view


def test_a_helper_sees_customers_without_dues_and_one_customers_balance(client, shop):
    owner, okey, helper, hkey = shop
    made = _signed_post(client, owner, okey, "/v1/customers",
                        {"name": "Ramesh", "idempotency_key": str(uuid.uuid4())})
    assert made.status_code == 201, made.text
    cid = made.json()["id"]
    udhaar = _signed_post(client, owner, okey, f"/v1/customers/{cid}/udhaar",
                          _today(amount_paise=2_500_00, idempotency_key=str(uuid.uuid4())))
    assert udhaar.status_code == 201, udhaar.text

    listed = client.get("/v1/customers", headers=_auth(helper)).json()
    assert [(c["name"], c["balance_paise"]) for c in listed] == [("Ramesh", None)]
    assert client.get(f"/v1/customers/{cid}", headers=_auth(helper)).json()[
        "balance_paise"] == 2_500_00
    ledger = client.get(f"/v1/customers/{cid}/ledger", headers=_auth(helper))
    assert ledger.status_code == 403

    owner_list = client.get("/v1/customers", headers=_auth(owner)).json()
    assert owner_list[0]["balance_paise"] == 2_500_00
    assert client.get(f"/v1/customers/{cid}/ledger", headers=_auth(owner)).status_code == 200


def test_a_helper_sees_only_their_own_entries_of_today(client, shop):
    owner, okey, helper, hkey = shop
    own = _signed_post(client, helper, hkey, "/v1/sales", _sale_payload(**_today()))
    owners = _signed_post(client, owner, okey, "/v1/sales", _sale_payload(**_today()))
    old = _signed_post(client, helper, hkey, "/v1/sales", _sale_payload(
        business_date="2026-11-01", occurred_at="2026-11-01T10:00:00+05:30"))
    for r in (own, owners, old):
        assert r.status_code == 201, r.text
    own_id, owners_id, old_id = (r.json()["txn_id"] for r in (own, owners, old))

    wide = {"from": "2026-01-01", "to": "2026-12-31"}  # a helper cannot widen the window
    for path in ("/v1/sales", "/v1/transactions"):
        mine = client.get(path, params=wide, headers=_auth(helper)).json()
        got = [e["txn_id"] for e in mine]
        assert got == [own_id], path
        everyone = client.get(path, params=wide, headers=_auth(owner)).json()
        assert {e["txn_id"] for e in everyone} == {own_id, owners_id, old_id}, path

    assert client.get(f"/v1/sales/{own_id}", headers=_auth(helper)).status_code == 200
    assert client.get(f"/v1/sales/{old_id}", headers=_auth(helper)).status_code == 200
    assert client.get(f"/v1/sales/{owners_id}", headers=_auth(helper)).status_code == 404


def test_a_helper_sees_own_purchases_and_suppliers_without_dues(client, shop):
    owner, okey, helper, hkey = shop
    item = _signed(client, owner, okey, "POST", "/v1/products", _product_payload())
    pid = item.json()["id"]
    sup = _signed_post(client, owner, okey, "/v1/suppliers",
                       {"name": "Gupta Traders", "opening_balance_paise": 9_000,
                        "idempotency_key": str(uuid.uuid4())})
    sid = sup.json()["id"]

    def buy(who, key):
        r = _signed_post(client, who, key, "/v1/purchases", _today(
            supplier_id=sid, lines=[{"product_id": pid, "qty_base": "1",
                                     "unit_cost_paise": 100}],
            cash_paise=0, idempotency_key=str(uuid.uuid4())))
        assert r.status_code == 201, r.text
        return r.json()["txn_id"]

    mine, theirs = buy(helper, hkey), buy(owner, okey)
    assert [p["txn_id"] for p in client.get("/v1/purchases", headers=_auth(helper)).json()] \
        == [mine]
    assert client.get(f"/v1/purchases/{theirs}", headers=_auth(helper)).status_code == 404
    assert client.get(f"/v1/purchases/{mine}", headers=_auth(helper)).json()[
        "supplier_balance_paise"] is None
    assert [s["balance_paise"] for s in client.get("/v1/suppliers",
                                                   headers=_auth(helper)).json()] == [None]
    assert client.get(f"/v1/suppliers/{sid}", headers=_auth(helper)).json()[
        "balance_paise"] is None
    assert client.get(f"/v1/suppliers/{sid}", headers=_auth(owner)).json()[
        "balance_paise"] == 9_200


def test_shop_totals_and_device_management_are_the_owners(client, shop):
    owner, _, helper, _ = shop
    for path in ("/v1/dashboard/summary", "/v1/auth/devices"):
        r = client.get(path, headers=_auth(helper))
        assert r.status_code == 403, path
        assert r.json()["error"]["details"]["required_role"] == "OWNER"
        assert client.get(path, headers=_auth(owner)).status_code == 200, path
    assert client.get("/v1/bootstrap", headers=_auth(helper)).json()["devices"] == []
    assert len(client.get("/v1/bootstrap", headers=_auth(owner)).json()["devices"]) == 2


def test_bootstrap_gives_a_helper_no_customer_dues(client, shop):
    """Review HIGH-1: the dues hidden on /v1/customers must not arrive via bootstrap."""
    owner, okey, helper, _ = shop
    made = _signed_post(client, owner, okey, "/v1/customers",
                        {"name": "Ramesh", "opening_balance_paise": 2_500_00,
                         "idempotency_key": str(uuid.uuid4())})
    assert made.status_code == 201, made.text
    as_helper = client.get("/v1/bootstrap", headers=_auth(helper)).json()["customers"]
    assert [(c["name"], c["balance_paise"]) for c in as_helper] == [("Ramesh", None)]
    as_owner = client.get("/v1/bootstrap", headers=_auth(owner)).json()["customers"]
    assert [c["balance_paise"] for c in as_owner] == [2_500_00], "integer paise, not a string"


def test_an_items_stock_history_follows_the_counter_view(client, shop):
    """Review MEDIUM-2: a helper sees only their own movements of today."""
    owner, okey, helper, hkey = shop
    item = _signed(client, owner, okey, "POST", "/v1/products", _product_payload(**_today()))
    assert item.status_code == 201, item.text
    path = f"/v1/products/{item.json()['id']}"
    damage = _signed_post(client, owner, okey, f"{path}/stock-adjustments", _today(
        reason="DAMAGE", qty="1", note="owner private note",
        idempotency_key=str(uuid.uuid4())))
    assert damage.status_code == 201, damage.text
    line = {"product_id": item.json()["id"], "description": "Chini", "qty_base": "2",
            "unit": "kg", "unit_price_paise": 4_500}
    sale = _signed_post(client, helper, hkey, "/v1/sales",
                        _sale_payload(**_today(), lines=[line], cash_paise=9_000))
    assert sale.status_code == 201, sale.text

    mine = client.get(f"{path}/movements", headers=_auth(helper)).json()
    assert [m["reason"] for m in mine] == ["SALE"]
    everything = client.get(f"{path}/movements", headers=_auth(owner)).json()
    assert {m["reason"] for m in everything} == {"SALE", "DAMAGE", "OPENING"}


def test_only_the_owner_rules_become_403_other_refusals_stay_500(client, shop, monkeypatch):
    """Review MEDIUM-3: a write to the wrong shop is a bug (rule 8), never a permission
    answer -- it must surface as a 500, logged, not as 403 owner_only."""
    owner, okey, _, _ = shop
    import bahisaathi.api.routes_ledger as routes_ledger

    real = routes_ledger.ledger_service.create_customer

    def wrong_shop(session, *args, **kwargs):
        kwargs["tenant_id"] = uuid.uuid4()
        return real(session, *args, **kwargs)

    monkeypatch.setattr(routes_ledger.ledger_service, "create_customer", wrong_shop)
    r = _signed_post(client, owner, okey, "/v1/customers",
                     {"name": "Z", "idempotency_key": str(uuid.uuid4())})
    assert r.status_code == 500, r.text
    assert r.json()["error"]["details"] == {}


# --------------------------------------------------------------------- PIN re-check


def test_adding_a_user_and_revoking_a_device_need_a_fresh_pin(client, shop):
    owner, okey, helper, _ = shop
    _set_pin(client, owner, okey)
    stale = _stale(client, owner, okey)

    asks = signed_owner_post(client, stale, okey, "/v1/users",
                             {"phone": next_phone(), "display_name": "H2"})
    assert asks.status_code == 403 and asks.json()["error"]["code"] == "REAUTH_REQUIRED"
    revoke = f"/v1/auth/devices/{helper['device_id']}/revoke"
    assert signed_owner_post(client, stale, okey, revoke).json()["error"]["code"] \
        == "REAUTH_REQUIRED"

    wrong = client.post("/v1/auth/pin/verify", json={"pin": "0000"}, headers=_auth(stale))
    assert wrong.json()["error"]["code"] == "PIN_INVALID"
    ok = client.post("/v1/auth/pin/verify", json={"pin": "4321"}, headers=_auth(stale))
    assert ok.status_code == 200 and ok.json()["ok"] is True
    fresh = {**stale, "access_token": ok.json()["access_token"]}
    assert signed_owner_post(client, fresh, okey, "/v1/users",
                             {"phone": next_phone(), "display_name": "H2"}).status_code == 201
    assert signed_owner_post(client, fresh, okey, revoke).status_code == 204
    # Without the phone's signature, even a PIN-fresh token is refused (re-review LOW-1).
    bare = client.post("/v1/users", json={"phone": next_phone(), "display_name": "H3"},
                       headers=_auth(fresh))
    assert bare.status_code == 401
    assert bare.json()["error"]["code"] == "DEVICE_ASSERTION_INVALID"
    for path in ("/v1/auth/recovery-code", revoke):
        assert client.post(path, headers=_auth(fresh)).json()["error"]["code"] \
            == "DEVICE_ASSERTION_INVALID", path


def test_a_helper_is_refused_by_role_not_asked_for_a_pin(client, shop):
    _, _, helper, hkey = shop
    _set_pin(client, helper, hkey)
    r = signed_owner_post(client, helper, hkey, "/v1/users",
                          {"phone": next_phone(), "display_name": "X"})
    assert r.status_code == 403 and r.json()["error"]["code"] == "FORBIDDEN"


def test_the_pin_window_closes(client, shop, monkeypatch):
    owner, okey, _, _ = shop
    _set_pin(client, owner, okey)
    stale = _stale(client, owner, okey)
    fresh = {**stale, "access_token": client.post(
        "/v1/auth/pin/verify", json={"pin": "4321"}, headers=_auth(stale)
    ).json()["access_token"]}
    window = get_settings().reauth_window_s
    import bahisaathi.api.deps as deps

    later = deps.utcnow() + dt.timedelta(seconds=window + 1)
    monkeypatch.setattr(deps, "utcnow", lambda: later)
    r = signed_owner_post(client, fresh, okey, "/v1/users",
                          {"phone": next_phone(), "display_name": "Late"})
    assert r.json()["error"]["code"] == "REAUTH_REQUIRED"


# ------------------------------------------------------------------ route census

# Every route, by who may call it. A route missing here fails the suite: deciding who may
# call a new endpoint is part of adding it (default deny, CLAUDE.md rule 7).
PUBLIC = "public (no session)"
BOTH = "owner and helper"
COUNTER = "owner and helper, helper sees the counter view"
OWNER = "owner only"
OWNER_PIN = "owner only, fresh PIN"

ROUTES: dict[tuple[str, str], str] = {
    ("GET", "/v1/health"): PUBLIC,
    ("GET", "/v1/health/ready"): PUBLIC,
    ("POST", "/v1/auth/otp/request"): PUBLIC,
    ("POST", "/v1/auth/otp/verify"): PUBLIC,
    ("POST", "/v1/auth/refresh"): PUBLIC,
    ("POST", "/v1/shops"): PUBLIC,
    ("POST", "/v1/auth/pin/set"): BOTH,
    ("POST", "/v1/auth/pin/verify"): BOTH,
    ("POST", "/v1/auth/pin/reset"): OWNER,
    ("POST", "/v1/auth/pin/reset-request"): OWNER,
    ("POST", "/v1/auth/pin/reset-cancel"): OWNER,
    ("POST", "/v1/auth/recovery-code"): OWNER_PIN,
    ("POST", "/v1/auth/profile/switch"): BOTH,
    # D-065: fingerprint for one's own PIN checks, on one's own (PERSONAL) phone.
    ("GET", "/v1/auth/biometric"): BOTH,
    ("POST", "/v1/auth/biometric/enroll"): BOTH,
    ("POST", "/v1/auth/biometric/disable"): BOTH,
    ("POST", "/v1/auth/biometric/challenge"): BOTH,
    ("POST", "/v1/auth/biometric/verify"): BOTH,
    ("GET", "/v1/auth/devices"): OWNER,
    ("POST", "/v1/auth/devices/{device_id}/revoke"): OWNER_PIN,
    ("POST", "/v1/users"): OWNER_PIN,
    ("GET", "/v1/bootstrap"): COUNTER,
    ("GET", "/v1/shop/profile"): BOTH,
    ("POST", "/v1/shop/profile"): OWNER,
    ("POST", "/v1/customers"): BOTH,
    ("GET", "/v1/customers"): COUNTER,
    ("GET", "/v1/customers/{customer_id}"): BOTH,
    ("GET", "/v1/customers/{customer_id}/ledger"): OWNER,
    ("POST", "/v1/customers/{customer_id}/udhaar"): BOTH,
    ("POST", "/v1/customers/{customer_id}/payments"): BOTH,
    # F7.6 (D-064): taking back khata entries -- owner, fresh PIN, device-signed.
    ("POST", "/v1/customers/{customer_id}/reversals"): OWNER_PIN,
    # D-072: off the list / back on it -- owner, fresh PIN, device-signed.
    ("POST", "/v1/customers/archive"): OWNER_PIN,
    ("POST", "/v1/suppliers/archive"): OWNER_PIN,
    ("POST", "/v1/sales"): BOTH,
    ("GET", "/v1/sales"): COUNTER,
    ("GET", "/v1/sales/{txn_id}"): COUNTER,
    ("GET", "/v1/transactions"): COUNTER,
    ("GET", "/v1/dashboard/summary"): OWNER,
    # Charan C: the day's hisaab spoken -- shop totals and dues, so the owner's.
    ("GET", "/v1/dashboard/briefing"): OWNER,
    # Charan C (D-067): dues ageing and the reminder draft -- the dues list is the owner's.
    ("GET", "/v1/dues-ageing"): OWNER,
    ("GET", "/v1/customers/{customer_id}/reminder"): OWNER,
    ("POST", "/v1/products"): BOTH,
    ("GET", "/v1/products"): BOTH,
    # D-075: many items and prices at once is the owner's.
    ("POST", "/v1/products/import/read"): OWNER,
    ("POST", "/v1/products/import"): OWNER,
    ("GET", "/v1/products/{product_id}"): BOTH,
    ("PATCH", "/v1/products/{product_id}"): OWNER,
    ("POST", "/v1/products/{product_id}/stock-adjustments"): OWNER,
    ("GET", "/v1/products/{product_id}/movements"): BOTH,
    ("POST", "/v1/suppliers"): COUNTER,
    ("GET", "/v1/suppliers"): COUNTER,
    ("GET", "/v1/suppliers/{supplier_id}"): COUNTER,
    ("POST", "/v1/suppliers/{supplier_id}/payments"): OWNER,
    ("POST", "/v1/purchases"): COUNTER,
    ("GET", "/v1/purchases"): COUNTER,
    ("GET", "/v1/purchases/{txn_id}"): COUNTER,
    ("GET", "/v1/expense-categories"): OWNER,
    ("POST", "/v1/expense-categories"): OWNER,
    ("POST", "/v1/expenses"): OWNER,
    ("GET", "/v1/expenses"): OWNER,
    ("GET", "/v1/expenses/{txn_id}"): OWNER,
    # Voice V1: a ticket, the transcript stream, and names only (never balances) -- the
    # counter view holds for a helper by construction (tests/test_voice.py).
    ("POST", "/v1/voice/ticket"): BOTH,
    ("GET", "/v1/voice/vocabulary"): BOTH,
    ("WS", "/v1/voice/stream"): BOTH,
}


def test_every_route_has_a_declared_audience():
    actual = {
        (method, route.path)
        for route in app.routes
        if isinstance(route, APIRoute)
        for method in route.methods - {"HEAD", "OPTIONS"}
    }
    # WebSocket routes are not APIRoutes and were invisible to this census (Voice V1).
    actual |= {
        ("WS", route.path) for route in app.routes if isinstance(route, APIWebSocketRoute)
    }
    assert actual - ROUTES.keys() == set(), "classify these new routes in ROUTES"
    assert ROUTES.keys() - actual == set(), "these classified routes no longer exist"


@pytest.mark.parametrize(
    ("method", "path"),
    [k for k, v in ROUTES.items() if v in (OWNER, OWNER_PIN)],
)
def test_every_owner_route_refuses_a_helper(client, shop, method, path):
    _, _, helper, hkey = shop
    concrete = path.replace("{device_id}", str(uuid.uuid4())).replace(
        "{customer_id}", str(uuid.uuid4())).replace("{product_id}", str(uuid.uuid4())).replace(
        "{supplier_id}", str(uuid.uuid4())).replace("{txn_id}", str(uuid.uuid4()))
    # A valid body, so it is the role check that answers, not validation.
    money = _today(amount_paise=5_000, method="CASH", idempotency_key=str(uuid.uuid4()))
    bodies = {
        "/v1/shop/profile": {**FULL, "base_version": 1},
        "/v1/products/{product_id}/stock-adjustments": _today(
            reason="DAMAGE", qty="1", idempotency_key=str(uuid.uuid4())),
        "/v1/suppliers/{supplier_id}/payments": money,
        "/v1/expense-categories": {"name": "Chai"},
        "/v1/expenses": {**money, "category_id": str(uuid.uuid4())},
        "/v1/auth/pin/reset": {"recovery_code": "AAAAA-BBBBB-CCCCC-DDDDD", "new_pin": "2468"},
        "/v1/customers/{customer_id}/reversals": _today(
            txn_ids=[str(uuid.uuid4())], idempotency_key=str(uuid.uuid4())),
        "/v1/customers/archive": {"ids": [str(uuid.uuid4())], "archived": True},
        "/v1/suppliers/archive": {"ids": [str(uuid.uuid4())], "archived": True},
        "/v1/products/import/read": {"pdf_b64": "JVBERi0" + "A" * 200},
        "/v1/products/import": _today(
            items=[{"name": "Maggi", "sale_price_paise": 1500}],
            idempotency_key=str(uuid.uuid4())),
    }
    if method == "GET":
        r = client.get(concrete, headers=_auth(helper))
    else:
        r = _signed(client, helper, hkey, method, concrete, bodies.get(path, {}))
    assert r.status_code == 403, (path, r.status_code, r.text)
    assert r.json()["error"]["code"] == "FORBIDDEN", (path, r.json())


# ------------------------------------------- strict PIN (review HIGH-2 / MEDIUM-1)


def test_once_a_pin_exists_an_otp_sign_in_is_not_a_pin_check(client, otp_sender):
    """Anyone holding the owner's phone receives the OTP; only the PIN proves the owner."""
    from tests.test_api import _onboard as onboard_with_phone
    from tests.test_api import _sign_in as http_sign_in

    phone = next_phone()
    owner, okey = onboard_with_phone(client, otp_sender, phone)
    first = signed_owner_post(client, owner, okey, "/v1/users",
                              {"phone": next_phone(), "display_name": "H1"})
    assert first.status_code == 201, "no PIN yet: the OTP sign-in is the check"
    _set_pin(client, owner, okey)

    again, again_key = http_sign_in(client, otp_sender, phone)
    asks = signed_owner_post(client, again, again_key, "/v1/users",
                             {"phone": next_phone(), "display_name": "H2"})
    assert asks.status_code == 403 and asks.json()["error"]["code"] == "REAUTH_REQUIRED"
    ok = client.post("/v1/auth/pin/verify", json={"pin": "4321"}, headers=_auth(again))
    fresh = {**again, "access_token": ok.json()["access_token"]}
    assert signed_owner_post(client, fresh, again_key, "/v1/users",
                             {"phone": next_phone(), "display_name": "H2"}).status_code == 201


def _pin_set(client, session, key, body):
    raw = json.dumps(body, separators=(",", ":")).encode()
    return client.post(
        "/v1/auth/pin/set",
        content=raw,
        headers={
            **_auth(session),
            "Content-Type": "application/json",
            **assertion_headers(key, method="POST", path="/v1/auth/pin/set", body=raw),
        },
    )


def test_replacing_a_pin_needs_the_current_one(client, shop):
    owner, okey, _, _ = shop
    _set_pin(client, owner, okey, pin="4321")

    bare = _pin_set(client, owner, okey, {"pin": "9999"})
    assert bare.json()["error"]["code"] == "PIN_INVALID"
    assert bare.json()["error"]["details"] == {"reason": "current_pin_required"}
    wrong = _pin_set(client, owner, okey, {"pin": "9999", "current_pin": "1111"})
    assert wrong.json()["error"]["code"] == "PIN_INVALID"
    stale = _stale(client, owner, okey)
    assert client.post("/v1/auth/pin/verify", json={"pin": "9999"},
                       headers=_auth(stale)).json()["error"]["code"] == "PIN_INVALID"

    right = _pin_set(client, owner, okey, {"pin": "9999", "current_pin": "4321"})
    assert right.status_code == 204, right.text
    assert client.post("/v1/auth/pin/verify", json={"pin": "9999"},
                       headers=_auth(stale)).json()["ok"] is True


def test_a_wrong_current_pin_counts_towards_the_lockout(client, shop):
    owner, okey, _, _ = shop
    _set_pin(client, owner, okey, pin="4321")
    wrong = {"pin": "9999", "current_pin": "1111"}
    codes = [
        _pin_set(client, owner, okey, wrong).json()["error"]["code"]
        for _ in range(get_settings().pin_max_attempts + 1)
    ]
    assert codes[-1] == "PIN_LOCKED", codes


def test_a_helper_does_not_see_item_cost(client, shop):
    owner, okey, helper, hkey = shop
    item = _signed(client, owner, okey, "POST", "/v1/products",
                   _product_payload(purchase_price_paise=3_000, **_today()))
    assert item.status_code == 201, item.text
    pid = item.json()["id"]
    bought = _signed_post(client, helper, hkey, "/v1/purchases", _today(
        lines=[{"product_id": pid, "qty_base": "2", "unit_cost_paise": 3_100}],
        cash_paise=6_200, idempotency_key=str(uuid.uuid4())))
    assert bought.status_code == 201, bought.text

    for path in (f"/v1/products/{pid}", "/v1/products"):
        body = client.get(path, headers=_auth(helper)).json()
        rows = body if isinstance(body, list) else [body]
        assert [r["purchase_price_paise"] for r in rows] == [None], path
    moves = client.get(f"/v1/products/{pid}/movements", headers=_auth(helper)).json()
    assert moves and all(m["unit_cost_paise"] is None for m in moves)
    assert client.get(f"/v1/products/{pid}", headers=_auth(owner)).json()[
        "purchase_price_paise"] == 3_000


# --------------------------------------- forgotten PIN: the recovery code (owner decision)


def _shop_with_code(client, otp_sender):
    from tests.test_api import _sign_in as http_sign_in

    phone = next_phone()
    created = client.post("/v1/shops", json={"shop_name": "Code Kirana", "owner_phone": phone,
                                             "owner_name": "Owner"})
    assert created.status_code == 201, created.text
    owner, okey = http_sign_in(client, otp_sender, phone)
    return owner, okey, created.json()["recovery_code"]


def _reset(client, session, key, code, pin="2468"):
    return _pin_set_like(client, session, key, "/v1/auth/pin/reset",
                         {"recovery_code": code, "new_pin": pin})


def _pin_set_like(client, session, key, path, body):
    raw = json.dumps(body, separators=(",", ":")).encode()
    return client.post(path, content=raw, headers={
        **_auth(session), "Content-Type": "application/json",
        **assertion_headers(key, method="POST", path=path, body=raw)})


def test_the_code_shown_at_shop_creation_resets_a_forgotten_pin(client, otp_sender):
    owner, okey, code = _shop_with_code(client, otp_sender)
    _set_pin(client, owner, okey, pin="4321")
    typed = code.lower().replace("-", " ")  # read off paper, typed loosely
    r = _reset(client, owner, okey, typed)
    assert r.status_code == 204, r.text
    stale = _stale(client, owner, okey)
    assert client.post("/v1/auth/pin/verify", json={"pin": "2468"},
                       headers=_auth(stale)).json()["ok"] is True
    assert client.post("/v1/auth/pin/verify", json={"pin": "4321"},
                       headers=_auth(stale)).json()["error"]["code"] == "PIN_INVALID"


def test_wrong_codes_lock_like_wrong_pins_and_a_locked_reset_refuses_the_right_code(
    client, otp_sender
):
    owner, okey, code = _shop_with_code(client, otp_sender)
    _set_pin(client, owner, okey, pin="4321")
    codes = [_reset(client, owner, okey, "AAAAA-BBBBB-CCCCC-DDDDD").json()["error"]
             for _ in range(get_settings().pin_max_attempts)]
    assert codes[0]["details"] == {"reason": "recovery_code_invalid"}
    assert _reset(client, owner, okey, code).json()["error"]["code"] == "PIN_LOCKED"


def test_a_helper_cannot_use_the_recovery_code(client, otp_sender):
    owner, okey, code = _shop_with_code(client, otp_sender)
    helper, hkey = _helper(client, otp_sender, owner, okey)
    r = _reset(client, helper, hkey, code)
    assert r.status_code == 403 and r.json()["error"]["code"] == "FORBIDDEN"


def test_a_new_code_needs_a_fresh_pin_and_replaces_the_old_one(client, otp_sender):
    owner, okey, old = _shop_with_code(client, otp_sender)
    _set_pin(client, owner, okey, pin="4321")
    stale = _stale(client, owner, okey)
    asks = signed_owner_post(client, stale, okey, "/v1/auth/recovery-code")
    assert asks.json()["error"]["code"] == "REAUTH_REQUIRED"
    checked = client.post("/v1/auth/pin/verify", json={"pin": "4321"}, headers=_auth(stale))
    fresh = {**stale, "access_token": checked.json()["access_token"]}
    made = signed_owner_post(client, fresh, okey, "/v1/auth/recovery-code")
    assert made.status_code == 201, made.text
    new = made.json()["recovery_code"]
    assert new != old
    assert _reset(client, owner, okey, old).json()["error"]["code"] == "PIN_INVALID"
    assert _reset(client, owner, okey, new).status_code == 204


def test_a_shop_from_before_codes_were_stored_is_told_to_make_one(client, shop, admin_session):
    owner, okey, _, _ = shop
    # As an admin script must (migration 0012's note): state the owner role first.
    admin_session.execute(text("SET LOCAL app.role = 'OWNER'"))
    admin_session.execute(text(f"UPDATE {_q('shop')} SET recovery_hash = NULL, "
                               "recovery_salt = NULL WHERE id = :t"),
                          {"t": owner["tenant_id"]})
    admin_session.commit()
    r = _reset(client, owner, okey, "AAAAA-BBBBB-CCCCC-DDDDD")
    assert r.json()["error"]["details"] == {"reason": "no_recovery_code"}


def test_a_helper_cannot_change_the_recovery_code_in_the_database(client, shop):
    owner, _, _, _ = shop
    with pytest.raises(ProgrammingError) as exc_info, helper_session(owner["tenant_id"]) as db:
        db.execute(text(f"UPDATE {_q('shop')} SET recovery_hash = :h WHERE id = :t"),
                   {"h": b"x", "t": owner["tenant_id"]})
    assert exc_info.value.orig.sqlstate == "42501"


# ------------------------------------- re-review: counter-phone lockout, no-code reset


def _counter_phone(client, otp_sender, owner, okey):
    """A helper signed in on a SHARED counter phone (profile switch lives there)."""
    from tests.test_api import _sign_in as http_sign_in

    phone = next_phone()
    made = signed_owner_post(client, owner, okey, "/v1/users",
                             {"phone": phone, "display_name": "Counter"})
    assert made.status_code == 201, made.text
    return http_sign_in(client, otp_sender, phone, kind="SHARED")


def _switch(client, session, target_user_id, pin):
    return client.post(f"/v1/auth/profile/switch?target_user_id={target_user_id}",
                       json={"pin": pin}, headers=_auth(session))


def test_wrong_switch_pins_lock_the_counter_phone_not_the_owner(client, otp_sender):
    owner, okey, code = _shop_with_code(client, otp_sender)
    _set_pin(client, owner, okey, pin="4321")
    counter, _ = _counter_phone(client, otp_sender, owner, okey)

    codes = [_switch(client, counter, owner["user_id"], "0000").json()["error"]["code"]
             for _ in range(get_settings().switch_max_attempts + 1)]
    assert codes[-1] == "PIN_LOCKED", codes
    locked = _switch(client, counter, owner["user_id"], "4321").json()["error"]
    assert locked["details"]["reason"] == "switch_locked", "the counter phone is locked..."

    stale = _stale(client, owner, okey)
    ok = client.post("/v1/auth/pin/verify", json={"pin": "4321"}, headers=_auth(stale))
    assert ok.json()["ok"] is True, "...but the owner's own PIN still works"
    assert _reset(client, owner, okey, code).status_code == 204, "and so does the code"

    fresh_owner = {**stale, "access_token": ok.json()["access_token"]}
    devices = client.get("/v1/auth/devices", headers=_auth(fresh_owner)).json()
    shared = next(d for d in devices if d["id"] == counter["device_id"])
    assert shared["switch_fail_count"] >= get_settings().switch_max_attempts
    assert shared["switch_locked_until"] is not None, "the owner sees the attempts"


def test_a_right_switch_pin_still_switches_and_resets_the_phones_count(client, otp_sender):
    owner, okey, _ = _shop_with_code(client, otp_sender)
    _set_pin(client, owner, okey, pin="4321")
    counter, _ = _counter_phone(client, otp_sender, owner, okey)
    wrong = _switch(client, counter, owner["user_id"], "0000").json()["error"]["code"]
    assert wrong == "PIN_INVALID"
    switched = _switch(client, counter, owner["user_id"], "4321")
    assert switched.status_code == 200, switched.text
    assert switched.json()["role"] == "OWNER"


def test_the_recovery_code_has_its_own_counter(client, otp_sender):
    """Wrong PINs, the owner's own included, never block the code."""
    owner, okey, code = _shop_with_code(client, otp_sender)
    _set_pin(client, owner, okey, pin="4321")
    stale = _stale(client, owner, okey)
    for _ in range(get_settings().pin_max_attempts):
        client.post("/v1/auth/pin/verify", json={"pin": "0000"}, headers=_auth(stale))
    assert client.post("/v1/auth/pin/verify", json={"pin": "4321"},
                       headers=_auth(stale)).json()["error"]["code"] == "PIN_LOCKED"
    assert _reset(client, owner, okey, code).status_code == 204
    assert client.post("/v1/auth/pin/verify", json={"pin": "2468"},
                       headers=_auth(stale)).json()["ok"] is True, "a reset clears the lock"


def _age_reset_request(admin_session, user_id, hours):
    admin_session.execute(text("SET LOCAL app.role = 'OWNER'"))
    admin_session.execute(
        text(f"UPDATE {_q('app_user')} SET pin_reset_requested_at = now() - "
             "make_interval(hours => :h) WHERE id = :u"
             " AND pin_reset_requested_at IS NOT NULL"),
        {"h": hours, "u": user_id},
    )
    admin_session.commit()


def test_without_a_code_the_owner_resets_by_waiting_24_hours(client, shop, admin_session):
    owner, okey, helper, hkey = shop
    _set_pin(client, owner, okey, pin="4321")
    asked = _pin_set_like(client, owner, okey, "/v1/auth/pin/reset-request", {})
    assert asked.status_code == 201, asked.text
    assert asked.json()["ready"] is False

    # Every phone of the shop is told, the helper's included.
    for who in (owner, helper):
        pending = client.get("/v1/bootstrap", headers=_auth(who)).json()["pin_reset"]
        assert pending["user_id"] == owner["user_id"] and pending["ready"] is False

    early = _pin_set(client, owner, okey, {"pin": "2468"})
    assert early.json()["error"]["details"] == {"reason": "current_pin_required"}

    again = _pin_set_like(client, owner, okey, "/v1/auth/pin/reset-request", {})
    assert again.json()["requested_at"] == asked.json()["requested_at"], "no restart"

    _age_reset_request(admin_session, owner["user_id"], 24)
    assert _pin_set(client, owner, okey, {"pin": "2468"}).status_code == 204
    stale = _stale(client, owner, okey)
    assert client.post("/v1/auth/pin/verify", json={"pin": "2468"},
                       headers=_auth(stale)).json()["ok"] is True
    assert client.get("/v1/bootstrap", headers=_auth(owner)).json()["pin_reset"] is None


def test_the_owner_cancels_a_reset_they_did_not_ask_for(client, shop, admin_session):
    owner, okey, helper, hkey = shop
    _set_pin(client, owner, okey, pin="4321")
    _pin_set_like(client, owner, okey, "/v1/auth/pin/reset-request", {})
    assert _pin_set_like(client, helper, hkey, "/v1/auth/pin/reset-cancel", {}).status_code \
        == 403, "a helper cannot cancel (or request) it"
    assert _pin_set_like(client, owner, okey, "/v1/auth/pin/reset-cancel", {}).status_code \
        == 204
    _age_reset_request(admin_session, owner["user_id"], 25)  # nothing pending: no effect
    assert _pin_set(client, owner, okey, {"pin": "2468"}).json()["error"]["details"] == {
        "reason": "current_pin_required"}


def test_a_helper_cannot_start_a_reset_even_in_the_database(client, shop):
    owner, _, _, _ = shop
    with pytest.raises(ProgrammingError) as exc_info, helper_session(owner["tenant_id"]) as db:
        db.execute(text(f"UPDATE {_q('app_user')} SET pin_reset_requested_at = now() "
                        "WHERE id = :u"), {"u": owner["user_id"]})
    assert exc_info.value.orig.sqlstate == "42501"
