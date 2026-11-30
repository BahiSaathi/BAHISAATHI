"""F6: business details on the server, versioned (migration 0010, D-052).

Needs a real PostgreSQL. Proves: every shop has version 1; saving appends a version and
an identical save appends nothing; values are validated and normalised (GSTIN check
digit, Indian mobiles, PIN code, the 36 states/UTs); a bill keeps showing the details
it was issued with, and a pre-F6 bill shows version 1; concurrent saves cannot collide;
only the owner may save, both roles may read; another shop sees nothing; the app role
cannot rewrite history.
"""

from __future__ import annotations

import datetime as dt
import threading
import traceback
import uuid

import pytest
from sqlalchemy import func, select, text
from sqlalchemy.exc import ProgrammingError

from bahisaathi.audit.models import AuditLog
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.db.session import tenant_session
from bahisaathi.ledger.models import Sale
from bahisaathi.tenancy import profile as shop_profile
from bahisaathi.tenancy.models import Shop, ShopProfile
from tests.factories import owner_session
from tests.test_expenses import _helper
from tests.test_purchasing import _expect
from tests.test_sales import _onboard, _sale, _sale_payload, _shop_with_device, _signed_post, q

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

FULL = {
    "business_name": "  Gupta   Kirana Store ",
    "owner_name": "Ramesh Gupta",
    "business_type": "Kirana / General store",
    "phone1": "98765 43210",
    "phone2": "",
    "email": "Gupta.Kirana@Example.com",
    "address_line": "Shop 4, Station Road",
    "city": "Pune",
    "state": "maharashtra",
    "pin_code": "411001",
    "licence_no": "FSSAI-11223344556677",
    "gstin": "27aapfu0939f1zv",
}


def _save(tenant_id, user_id, device_id, base=None, **fields):
    """Save as a freshly loaded form would: from the current version unless told."""
    with owner_session(tenant_id) as db:
        if base is None:
            base = shop_profile.current_version(db, tenant_id=tenant_id)
        return shop_profile.save_profile(
            db, tenant_id=tenant_id, actor_user_id=user_id, actor_device_id=device_id,
            fields=fields, base_version=base,
        )


def _versions(tenant_id):
    with owner_session(tenant_id) as db:
        return db.execute(
            select(func.count()).where(ShopProfile.tenant_id == tenant_id)
        ).scalar_one()


def test_every_new_shop_starts_with_version_1_holding_its_name(make_shop):
    tenant_id, _, _ = _shop_with_device(make_shop)
    with owner_session(tenant_id) as db:
        p = shop_profile.profile_dict(shop_profile.current_profile(db, tenant_id=tenant_id))
        shop_name = db.get(Shop, tenant_id).name
    assert p["version"] == 1 and p["business_name"] == shop_name
    assert all(p[f] is None for f in shop_profile.PROFILE_FIELDS if f != "business_name")


def test_saving_appends_a_normalised_version_and_an_identical_save_appends_nothing(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    saved, changed = _save(tenant_id, owner_id, device_id, **FULL)

    assert changed and saved["version"] == 2
    assert saved["business_name"] == "Gupta Kirana Store"
    assert (saved["phone1"], saved["phone2"]) == ("+919876543210", None)
    assert (saved["email"], saved["state"], saved["gstin"]) == (
        "gupta.kirana@example.com", "Maharashtra", "27AAPFU0939F1ZV",
    )
    again, changed_again = _save(tenant_id, owner_id, device_id, **FULL)
    assert (again["version"], changed_again) == (2, False), "no version nobody asked for"
    assert _versions(tenant_id) == 2

    with owner_session(tenant_id) as db:
        assert db.get(Shop, tenant_id).name == "Gupta Kirana Store", "shop.name follows"
        detail = db.execute(
            select(AuditLog.detail).where(
                AuditLog.tenant_id == tenant_id, AuditLog.action == "SHOP_PROFILE_UPDATED"
            )
        ).scalar_one()
    assert detail["version"] == 2 and "gstin" in detail["changed"]
    assert "27AAPFU0939F1ZV" not in str(detail), "values stay on the version row"

    only_name, _ = _save(tenant_id, owner_id, device_id, business_name="Gupta Kirana")
    assert only_name["version"] == 3
    assert only_name["gstin"] is None, "an omitted optional field is cleared, not kept"


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("business_name", "   "),
        ("business_name", "x" * 121),
        ("gstin", "27AAPFU0939F1ZW"),  # wrong check digit
        ("gstin", "27AAPFU0939F1Z"),  # too short
        ("gstin", "00AAPFU0939F1ZV"),  # no such state code
        ("phone1", "12345"),
        ("phone2", "5876543210"),  # not an Indian mobile
        ("email", "not-an-email"),
        ("pin_code", "011001"),
        ("pin_code", "41100A"),
        ("state", "Atlantis"),
        ("city", "c" * 61),
    ],
)
def test_bad_details_are_refused_and_no_version_is_written(make_shop, field, value):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    fields = {**FULL, field: value}
    _expect(lambda: _save(tenant_id, owner_id, device_id, **fields),
            ErrorCode.VALIDATION_FAILED, field)
    assert _versions(tenant_id) == 1


def test_a_bill_keeps_the_details_it_was_issued_with(make_shop, admin_session):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    _save(tenant_id, owner_id, device_id, **FULL)
    first = _sale(tenant_id, owner_id, device_id, cash=16_000)
    _save(tenant_id, owner_id, device_id, **{**FULL, "address_line": "New shop, MG Road",
                                              "gstin": "07AAGFF2194N1Z1", "state": "Delhi"})
    second = _sale(tenant_id, owner_id, device_id, cash=16_000)

    assert (first["business"]["version"], first["business"]["address_line"]) == (
        2, "Shop 4, Station Road")
    assert (second["business"]["version"], second["business"]["gstin"]) == (
        3, "07AAGFF2194N1Z1")
    from bahisaathi.ledger import service as ledger_service

    with owner_session(tenant_id) as db:
        reopened = ledger_service.get_sale(db, tenant_id=tenant_id, txn_id=first["txn_id"])
    assert reopened["business"]["address_line"] == "Shop 4, Station Road", "never rewritten"
    assert reopened["business"]["gstin"] == "27AAPFU0939F1ZV"

    # A bill from before F6 has no version recorded: it shows version 1.
    admin_session.execute(
        text(f"UPDATE {q('sale')} SET profile_version = NULL WHERE txn_id = :t"),
        {"t": first["txn_id"]},
    )
    admin_session.commit()
    with owner_session(tenant_id) as db:
        legacy = ledger_service.get_sale(db, tenant_id=tenant_id, txn_id=first["txn_id"])
        recorded = db.execute(
            select(Sale.profile_version).where(Sale.txn_id == second["txn_id"])
        ).scalar_one()
    assert legacy["business"]["version"] == 1
    assert recorded == 3


def test_two_concurrent_saves_from_one_version_write_one_and_refuse_the_other(make_shop):
    """Both forms were filled from version 1: the first save wins, the second is told the
    details changed (STALE_VERSION) instead of silently overwriting them."""
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    barrier = threading.Barrier(2)
    results, stale, errors = [], [], []

    def save(city):
        try:
            with owner_session(tenant_id) as db:
                barrier.wait(timeout=5)
                results.append(shop_profile.save_profile(
                    db, tenant_id=tenant_id, actor_user_id=owner_id, actor_device_id=device_id,
                    fields={**FULL, "city": city}, base_version=1,
                ))
        except AppError as exc:
            stale.append(exc.code)
        except Exception:
            errors.append(traceback.format_exc())

    threads = [threading.Thread(target=save, args=(c,)) for c in ("Pune", "Nashik")]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=30)
    assert not errors, "\n".join(errors)
    assert [r[0]["version"] for r in results] == [2]
    assert stale == [ErrorCode.STALE_VERSION]
    assert _versions(tenant_id) == 2


def test_a_save_from_stale_details_is_refused_not_written_over_newer_ones(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    _save(tenant_id, owner_id, device_id, **FULL)  # phone A and phone B both load v2
    _save(tenant_id, owner_id, device_id, **{**FULL, "gstin": "07AAGFF2194N1Z1"})  # B: v3
    with pytest.raises(AppError) as exc_info:  # A, still on v2, changes only the city
        _save(tenant_id, owner_id, device_id, base=2, **{**FULL, "city": "Nashik"})
    assert exc_info.value.code == ErrorCode.STALE_VERSION
    assert exc_info.value.details["current_version"] == 3
    with owner_session(tenant_id) as db:
        current = shop_profile.current_profile(db, tenant_id=tenant_id)
    assert (current.version, current.gstin) == (3, "07AAGFF2194N1Z1"), "B's GSTIN survives"
    # Resubmitting exactly what is already current is harmless whatever the base.
    same, changed = _save(tenant_id, owner_id, device_id, base=1,
                          **{**FULL, "gstin": "07AAGFF2194N1Z1"})
    assert (same["version"], changed) == (3, False)


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("email", "x" * 100 + "\u0130" * 8 + "@ab.com"),  # 115 chars; longer once lowered
        ("business_name", "Pl\x00ain"),  # NUL cannot be stored
        ("city", "Pu\x07ne"),  # a control character (a newline just becomes a space)
        ("phone1", "9\u096e\u096d\u096c\u096b\u096a\u0969\u0968\u0967\u0966"),  # Devanagari
    ],
)
def test_values_that_used_to_reach_the_database_are_refused_cleanly(make_shop, field, value):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    _expect(lambda: _save(tenant_id, owner_id, device_id, **{**FULL, field: value}),
            ErrorCode.VALIDATION_FAILED, field)
    assert _versions(tenant_id) == 1


def test_a_gstin_typed_with_spaces_is_accepted(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    saved, _ = _save(tenant_id, owner_id, device_id, **{**FULL, "gstin": "27 AAPFU 0939F1ZV"})
    assert saved["gstin"] == "27AAPFU0939F1ZV"


def test_shop_name_and_business_name_never_drift(make_shop, settings, admin_session):
    from bahisaathi.tenancy import service as shop_service

    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    # A pre-F6 shop row with a name the profile cleaned (shop.name is what sign-in shows).
    admin_session.execute(
        text(f"UPDATE {q('shop')} SET name = :n WHERE id = :t"),
        {"n": "  Old   Name  ", "t": tenant_id},
    )
    admin_session.commit()
    with owner_session(tenant_id) as db:
        name = shop_profile.current_profile(db, tenant_id=tenant_id).business_name
    _, changed = _save(tenant_id, owner_id, device_id, business_name=name)
    with owner_session(tenant_id) as db:
        assert db.get(Shop, tenant_id).name == name, "brought into line"
    assert changed is False and _versions(tenant_id) == 1, "without a version nobody asked for"

    # Drifted again, then a save that changes something else (not the name): still synced.
    admin_session.execute(
        text(f"UPDATE {q('shop')} SET name = 'Drifted' WHERE id = :t"), {"t": tenant_id}
    )
    admin_session.commit()
    _save(tenant_id, owner_id, device_id, business_name=name, city="Pune")
    with owner_session(tenant_id) as db:
        assert db.get(Shop, tenant_id).name == name

    with tenant_session(uuid.uuid4()) as db:  # creation runs before any tenant exists
        for bad in ("   ", "x" * 121):
            with pytest.raises(AppError) as exc_info:
                shop_service.create_shop_with_owner(
                    db, settings, shop_name=bad, owner_phone="9812300001", owner_name="O")
            assert exc_info.value.details["field"] == "shop_name"


def test_udhaar_records_its_version_and_a_sale_replay_keeps_the_original(make_shop, settings):
    from bahisaathi.ledger import service as ledger_service
    from tests.test_sales import _customer

    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    customer = _customer(settings, tenant_id, owner_id)
    with owner_session(tenant_id) as db:
        udhaar = ledger_service.record_udhaar(
            db, tenant_id=tenant_id, actor_user_id=owner_id, actor_device_id=device_id,
            customer_id=customer, amount_paise=5_000, note=None,
            occurred_at=dt.datetime(2026, 11, 28, 10, tzinfo=dt.UTC),
            business_date=dt.date(2026, 11, 28), idempotency_key=uuid.uuid4(),
        )
        recorded = db.execute(
            select(Sale.profile_version).where(Sale.txn_id == udhaar["txn_id"])
        ).scalar_one()
    assert recorded == 1

    key = uuid.uuid4()
    first = _sale(tenant_id, owner_id, device_id, cash=16_000, key=key)
    _save(tenant_id, owner_id, device_id, **FULL)  # version 2
    replay = _sale(tenant_id, owner_id, device_id, cash=16_000, key=key)
    assert replay["txn_id"] == first["txn_id"]
    assert replay["business"]["version"] == 1, "a replay is the original bill"


def test_the_app_role_cannot_rewrite_a_version_and_other_shops_see_none(make_shop):
    tenant_a, owner_a, device_a = _shop_with_device(make_shop)
    tenant_b, _, _ = _shop_with_device(make_shop)
    _save(tenant_a, owner_a, device_a, **FULL)
    for statement in (
        f"UPDATE {q('shop_profile')} SET gstin = NULL",
        f"DELETE FROM {q('shop_profile')}",
    ):
        with pytest.raises(ProgrammingError) as exc_info:
            with owner_session(tenant_a) as db:
                db.execute(text(statement))
        assert "permission denied" in str(exc_info.value).lower(), statement
    with owner_session(tenant_b) as db:
        assert db.execute(text(f"SELECT count(*) FROM {q('shop_profile')}")).scalar_one() == 1
        with pytest.raises(AppError) as exc_info:
            shop_profile.profile_version(db, tenant_id=tenant_a, version=2)
        assert exc_info.value.code == ErrorCode.NOT_FOUND


# ------------------------------------------------------------------------- HTTP API


def test_api_the_owner_saves_both_roles_read_and_bills_carry_the_details(client, otp_sender):
    owner, okey = _onboard(client, otp_sender)
    helper, hkey = _helper(client, otp_sender, owner, okey)
    h_auth = {"Authorization": f"Bearer {helper['access_token']}"}

    start = client.get("/v1/shop/profile", headers=h_auth)
    assert start.status_code == 200 and start.json()["version"] == 1

    body = {**FULL, "base_version": 1}
    refused = _signed_post(client, helper, hkey, "/v1/shop/profile", body)
    assert refused.status_code == 403
    assert refused.json()["error"]["details"]["required_role"] == "OWNER"

    saved = _signed_post(client, owner, okey, "/v1/shop/profile", {**FULL, "base_version": 1})
    assert saved.status_code == 201, saved.text
    assert (saved.json()["version"], saved.json()["gstin"]) == (2, "27AAPFU0939F1ZV")
    same = _signed_post(client, owner, okey, "/v1/shop/profile", {**FULL, "base_version": 1})
    assert same.status_code == 200 and same.json()["version"] == 2
    assert client.get("/v1/shop/profile", headers=h_auth).json()["city"] == "Pune"

    sale = _signed_post(client, owner, okey, "/v1/sales", _sale_payload())
    assert sale.status_code == 201, sale.text
    assert sale.json()["business"]["business_name"] == "Gupta Kirana Store"
    stale = _signed_post(client, owner, okey, "/v1/shop/profile",
                         {**FULL, "city": "Nashik", "base_version": 1})
    assert stale.status_code == 409 and stale.json()["error"]["code"] == "STALE_VERSION"
    _signed_post(client, owner, okey, "/v1/shop/profile",
                 {**FULL, "city": "Mumbai", "base_version": 2})
    o_auth = {"Authorization": f"Bearer {owner['access_token']}"}
    bill = client.get(f"/v1/sales/{sale.json()['txn_id']}", headers=o_auth).json()
    assert bill["business"]["city"] == "Pune", "the bill keeps its details"
    # Counter view (F7.4): a helper reprints their own bills only.
    assert client.get(f"/v1/sales/{sale.json()['txn_id']}", headers=h_auth).status_code == 404


@pytest.mark.parametrize(
    "body",
    [
        {**FULL, "base_version": 1, "gstin": "27AAPFU0939F1ZW"},
        # a client-supplied shop is not accepted
        {**FULL, "base_version": 1, "tenant_id": str(uuid.uuid4())},
        {k: v for k, v in {**FULL, "base_version": 1}.items() if k != "business_name"},
        {**FULL, "base_version": 1, "pin_code": 411001},
        FULL,  # no base_version: a save must say which version it was filled from
    ],
)
def test_api_refuses_bad_profiles(client, otp_sender, body):
    owner, okey = _onboard(client, otp_sender)
    r = _signed_post(client, owner, okey, "/v1/shop/profile", body)
    assert r.status_code == 422, r.text
    auth = {"Authorization": f"Bearer {owner['access_token']}"}
    assert client.get("/v1/shop/profile", headers=auth).json()["version"] == 1


def test_api_isolation_and_signatures(client, otp_sender):
    a, akey = _onboard(client, otp_sender)
    b, _ = _onboard(client, otp_sender)
    assert _signed_post(client, a, akey, "/v1/shop/profile",
                        {**FULL, "base_version": 1}).status_code == 201
    b_view = client.get("/v1/shop/profile",
                        headers={"Authorization": f"Bearer {b['access_token']}"}).json()
    assert b_view["version"] == 1 and b_view["gstin"] is None, "B sees only its own"
    a_auth = {"Authorization": f"Bearer {a['access_token']}"}
    assert client.post("/v1/shop/profile", json=FULL, headers=a_auth).status_code == 401
    assert client.get("/v1/shop/profile").status_code == 401
