"""F7.3: `max_offline_days` cannot be bypassed by token renewal (decision D-056).

Needs a real PostgreSQL. Offline time is measured by the DATABASE clock from a device's
last successful contact (sign-in or renewal). Past `max_offline_days x 24 h` a renewal
is refused with `offline_limit_exceeded`, the token family is revoked, and only a fresh
OTP sign-in -- which keeps the same device -- continues.
"""

from __future__ import annotations

import datetime as dt
import threading
import traceback

import pytest
from sqlalchemy import select, text

from bahisaathi.auth import service as auth_service
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.db.session import tenant_session
from bahisaathi.tenancy.models import Device, RefreshToken
from tests.factories import next_phone, owner_session
from tests.test_api import _onboard
from tests.test_auth import _q, _sign_in
from tests.test_session import _renew as _http_renew

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

LIMIT_DAYS = 14  # the shop default


def _renew(settings, tenant_id, raw, device_id):
    with tenant_session(tenant_id) as db:
        return auth_service.refresh_tokens(
            db, settings, tenant_id=tenant_id, raw_refresh=raw, device_id=device_id
        )


def _offline_for(tenant_id, device_id, *, days, seconds=0):
    """Pretend the last contact was this long ago -- by the database clock."""
    with tenant_session(tenant_id) as db:
        db.execute(
            text(f"UPDATE {_q('device')} SET last_sync_at = now() - "
                 "make_interval(days => :d, secs => :s) WHERE id = :id"),
            {"d": days, "s": seconds, "id": device_id},
        )


def _last_contact(tenant_id, device_id):
    with tenant_session(tenant_id) as db:
        return db.execute(
            select(Device.last_sync_at).where(
                Device.tenant_id == tenant_id, Device.id == device_id
            )
        ).scalar_one()


def _usable(tenant_id):
    with tenant_session(tenant_id) as db:
        return db.execute(
            select(RefreshToken).where(
                RefreshToken.tenant_id == tenant_id,
                RefreshToken.revoked_at.is_(None),
                RefreshToken.rotated_at.is_(None),
            )
        ).scalars().all()


def _refused(settings, tenant_id, raw, device_id, reason="offline_limit_exceeded"):
    with pytest.raises(AppError) as exc_info:
        _renew(settings, tenant_id, raw, device_id)
    assert exc_info.value.code == ErrorCode.AUTH_INVALID
    assert exc_info.value.details.get("reason") == reason, exc_info.value.details
    return exc_info.value


@pytest.fixture
def signed_in(settings, make_shop, device_keypair):
    tenant_id, owner_id, phone = make_shop()
    _, der = device_keypair()
    return tenant_id, phone, der, _sign_in(settings, phone, der)


def test_the_boundary_is_exactly_max_offline_days_times_24_hours(signed_in):
    tenant_id, _, _, s = signed_in
    contact = dt.datetime(2026, 11, 1, 12, 0, tzinfo=dt.UTC)
    with tenant_session(tenant_id) as db:
        db.execute(text(f"UPDATE {_q('device')} SET last_sync_at = :c WHERE id = :id"),
                   {"c": contact, "id": s.device_id})

    def exceeded(at):
        with tenant_session(tenant_id) as db:
            return auth_service.offline_limit_exceeded(
                db, tenant_id=tenant_id, device_id=s.device_id, as_of=at)[0]

    limit = dt.timedelta(days=LIMIT_DAYS)
    assert exceeded(contact + limit - dt.timedelta(seconds=1)) is False, "just before"
    assert exceeded(contact + limit) is False, "exactly at the limit is still allowed"
    assert exceeded(contact + limit + dt.timedelta(microseconds=1)) is True, "after"


def test_sign_in_records_contact_by_the_database_clock(settings, signed_in):
    tenant_id, phone, der, s = signed_in
    assert _last_contact(tenant_id, s.device_id) is not None, (
        "a never-renewed device must still be measured"
    )
    with tenant_session(tenant_id) as db:  # an old device, last seen 10 days ago
        db.execute(
            text(f"UPDATE {_q('device')} SET created_at = now() - interval '30 days', "
                 "last_sync_at = now() - interval '10 days' WHERE id = :id"),
            {"id": s.device_id},
        )
    again = _sign_in(settings, phone, der)
    assert again.device_id == s.device_id
    with tenant_session(tenant_id) as db:
        age = db.execute(
            text(f"SELECT now() - last_sync_at FROM {_q('device')} WHERE id = :id"),
            {"id": s.device_id},
        ).scalar_one()
    assert age < dt.timedelta(minutes=1), "sign-in must record contact as now"


def test_just_before_the_limit_a_renewal_succeeds_and_records_contact(settings, signed_in):
    tenant_id, _, _, s = signed_in
    _offline_for(tenant_id, s.device_id, days=LIMIT_DAYS - 1, seconds=86400 - 60)
    _renew(settings, tenant_id, s.refresh_token, s.device_id)
    with tenant_session(tenant_id) as db:
        age = db.execute(
            text(f"SELECT now() - last_sync_at FROM {_q('device')} WHERE id = :id"),
            {"id": s.device_id},
        ).scalar_one()
    assert age < dt.timedelta(minutes=1)


def test_after_the_limit_an_otherwise_valid_token_is_refused_and_its_family_revoked(
    settings, signed_in
):
    tenant_id, _, _, s = signed_in
    _offline_for(tenant_id, s.device_id, days=LIMIT_DAYS, seconds=60)
    before = _last_contact(tenant_id, s.device_id)

    err = _refused(settings, tenant_id, s.refresh_token, s.device_id)
    assert err.details["days"] == LIMIT_DAYS
    assert _usable(tenant_id) == [], "no token of the family may continue"
    assert _last_contact(tenant_id, s.device_id) == before, "a refusal is not contact"


def test_repeated_renewals_cannot_extend_eligibility(settings, signed_in):
    tenant_id, _, _, s = signed_in
    _offline_for(tenant_id, s.device_id, days=LIMIT_DAYS + 3)
    before = _last_contact(tenant_id, s.device_id)
    _refused(settings, tenant_id, s.refresh_token, s.device_id)
    for _ in range(3):
        with pytest.raises(AppError):
            _renew(settings, tenant_id, s.refresh_token, s.device_id)
    assert _last_contact(tenant_id, s.device_id) == before


def test_concurrent_renewals_of_an_expired_device_are_all_refused(settings, signed_in):
    tenant_id, _, _, s = signed_in
    _offline_for(tenant_id, s.device_id, days=LIMIT_DAYS + 1)
    before = _last_contact(tenant_id, s.device_id)
    barrier = threading.Barrier(2)
    results: list[object] = []

    def go():
        try:
            with tenant_session(tenant_id) as db:
                barrier.wait(timeout=5)
                auth_service.refresh_tokens(db, settings, tenant_id=tenant_id,
                                            raw_refresh=s.refresh_token, device_id=s.device_id)
            results.append("success")
        except AppError as exc:
            results.append(exc.code)
        except Exception:
            results.append(traceback.format_exc())

    threads = [threading.Thread(target=go) for _ in range(2)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=20)
    assert results == [ErrorCode.AUTH_INVALID, ErrorCode.AUTH_INVALID], results
    assert _usable(tenant_id) == []
    assert _last_contact(tenant_id, s.device_id) == before


def test_the_lost_response_grace_does_not_bypass_the_limit(settings, signed_in):
    tenant_id, _, _, s = signed_in
    _renew(settings, tenant_id, s.refresh_token, s.device_id)  # response "lost"
    _offline_for(tenant_id, s.device_id, days=LIMIT_DAYS, seconds=5)
    _refused(settings, tenant_id, s.refresh_token, s.device_id)  # grace-shaped retry
    assert _usable(tenant_id) == []


def test_a_stolen_token_is_dead_after_the_limit_refusal(settings, signed_in, device_keypair):
    tenant_id, phone, _, s = signed_in
    _offline_for(tenant_id, s.device_id, days=LIMIT_DAYS + 1)
    _refused(settings, tenant_id, s.refresh_token, s.device_id)
    _, der_thief = device_keypair()
    thief = _sign_in(settings, phone, der_thief)  # another enrolled device of the shop
    with pytest.raises(AppError):
        _renew(settings, tenant_id, s.refresh_token, thief.device_id)
    with pytest.raises(AppError):
        _renew(settings, tenant_id, s.refresh_token, s.device_id)


def test_the_device_user_mismatch_check_still_applies(settings, signed_in, admin_session):
    from bahisaathi.tenancy import service as shop_service

    tenant_id, _, _, s = signed_in
    with owner_session(tenant_id) as db:
        owner = db.execute(select(Device.user_id).where(Device.id == s.device_id)).scalar_one()
        helper = shop_service.add_helper(db, settings, tenant_id=tenant_id, by_user_id=owner,
                                         phone=next_phone(), display_name="Helper")
    admin_session.execute(text(f"UPDATE {_q('device')} SET user_id = :h WHERE id = :d"),
                          {"h": helper, "d": s.device_id})
    admin_session.commit()
    _refused(settings, tenant_id, s.refresh_token, s.device_id, reason="device_user_changed")


def test_a_fresh_otp_sign_in_recovers_on_the_same_device(settings, signed_in):
    tenant_id, phone, der, s = signed_in
    _offline_for(tenant_id, s.device_id, days=LIMIT_DAYS + 5)
    _refused(settings, tenant_id, s.refresh_token, s.device_id)

    again = _sign_in(settings, phone, der)  # same key: same device, same bill prefix
    assert again.device_id == s.device_id
    _, fresh = _renew(settings, tenant_id, again.refresh_token, again.device_id)
    assert fresh


def test_other_devices_of_the_shop_are_unaffected(settings, signed_in, device_keypair):
    tenant_id, phone, _, s = signed_in
    _, der_b = device_keypair()
    b = _sign_in(settings, phone, der_b)
    _offline_for(tenant_id, s.device_id, days=LIMIT_DAYS + 1)
    _refused(settings, tenant_id, s.refresh_token, s.device_id)
    _renew(settings, tenant_id, b.refresh_token, b.device_id)


# ------------------------------------------------------------------------- over HTTP


def test_over_http_an_expired_device_gets_offline_limit_exceeded_for_renewal_and_requests(
    client, otp_sender
):
    owner, key = _onboard(client, otp_sender, next_phone())
    _offline_for(owner["tenant_id"], owner["device_id"], days=LIMIT_DAYS, seconds=60)

    auth = {"Authorization": f"Bearer {owner['access_token']}"}
    r = client.get("/v1/shop/profile", headers=auth)
    assert r.status_code == 401
    assert r.json()["error"]["details"]["reason"] == "offline_limit_exceeded"

    renewed, _ = _http_renew(client, owner, key, owner["refresh_token"])
    assert renewed.status_code == 401
    assert renewed.json()["error"]["details"]["reason"] == "offline_limit_exceeded"


def test_a_device_from_before_f7_3_with_no_recorded_contact_counts_from_registration(
    settings, signed_in
):
    """Devices registered before F7.3 may have last_sync_at NULL: they are measured from
    when they were registered, never exempt."""
    tenant_id, _, _, s = signed_in
    with tenant_session(tenant_id) as db:
        db.execute(
            text(f"UPDATE {_q('device')} SET last_sync_at = NULL, "
                 "created_at = now() - make_interval(days => :d) WHERE id = :id"),
            {"d": LIMIT_DAYS + 2, "id": s.device_id},
        )
    _refused(settings, tenant_id, s.refresh_token, s.device_id)


# --------------------------------------------- the reason survives (F7.3 review MEDIUM-1)


def test_past_the_limit_with_an_expired_refresh_token_the_reason_is_still_offline(
    settings, signed_in
):
    """61 days away: the refresh token (60 days) has expired too. The phone must still
    hear `offline_limit_exceeded`, or the app would wipe its device key."""
    tenant_id, _, _, s = signed_in
    _offline_for(tenant_id, s.device_id, days=61)
    with tenant_session(tenant_id) as db:
        db.execute(
            text(f"UPDATE {_q('refresh_token')} SET expires_at = now() - interval '1 day' "
                 "WHERE tenant_id = :t"),
            {"t": tenant_id},
        )
    _refused(settings, tenant_id, s.refresh_token, s.device_id)
    assert _usable(tenant_id) == []


def test_a_retry_after_a_lost_refusal_still_hears_offline(settings, signed_in):
    """The refusal revoked the family; the phone never got the reply and retries."""
    tenant_id, _, _, s = signed_in
    _offline_for(tenant_id, s.device_id, days=LIMIT_DAYS + 1)
    before = _last_contact(tenant_id, s.device_id)
    _refused(settings, tenant_id, s.refresh_token, s.device_id)
    _refused(settings, tenant_id, s.refresh_token, s.device_id)
    assert _last_contact(tenant_id, s.device_id) == before


def test_another_device_presenting_the_token_is_still_a_device_mismatch(
    settings, signed_in, device_keypair
):
    tenant_id, phone, _, s = signed_in
    _, der_b = device_keypair()
    b = _sign_in(settings, phone, der_b)
    _offline_for(tenant_id, s.device_id, days=LIMIT_DAYS + 1)
    _refused(settings, tenant_id, s.refresh_token, b.device_id, reason="device_mismatch")
    survivors = _usable(tenant_id)
    assert [t.device_id for t in survivors] == [b.device_id], "only B's own session survives"
