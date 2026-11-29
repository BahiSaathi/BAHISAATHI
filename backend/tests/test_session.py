"""F7.2: token renewal over HTTP (`POST /v1/auth/refresh`, decision D-055).

Needs a real PostgreSQL. Renewal must be signed by the device the token belongs to, each
signed renewal request is single-use (its nonce is recorded), and a lost renewal response
is recovered once by re-presenting the old token -- while every other re-presentation of
a replaced token still ends the session.
"""

from __future__ import annotations

import json

import pytest

from tests.factories import assertion_headers, next_phone
from tests.test_api import _onboard, _sign_in

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

PATH = "/v1/auth/refresh"


def _request(session, refresh_token):
    """One signed renewal request as the app builds it: body, headers (incl. nonce)."""
    body = json.dumps({"refresh_token": refresh_token}, separators=(",", ":")).encode()
    return body, {
        "Content-Type": "application/json",
        "X-Device-Id": session["device_id"],
        "X-Tenant-Id": session["tenant_id"],
    }


def _renew(client, session, private, refresh_token, *, replay=None):
    body, headers = _request(session, refresh_token)
    signed = replay or assertion_headers(private, method="POST", path=PATH, body=body)
    return client.post(PATH, content=body, headers={**headers, **signed}), signed


def test_a_signed_renewal_rotates_the_pair(client, otp_sender):
    owner, private = _onboard(client, otp_sender, next_phone())
    r, _ = _renew(client, owner, private, owner["refresh_token"])
    assert r.status_code == 200, r.text
    assert r.json()["refresh_token"] != owner["refresh_token"]
    auth = {"Authorization": f"Bearer {r.json()['access_token']}"}
    assert client.get("/v1/shop/profile", headers=auth).status_code == 200


def test_a_replayed_renewal_request_is_refused(client, otp_sender):
    """Byte-for-byte the same request (same nonce): without the nonce record this would
    look like a lost response and be reissued."""
    owner, private = _onboard(client, otp_sender, next_phone())
    first, signed = _renew(client, owner, private, owner["refresh_token"])
    assert first.status_code == 200
    replayed, _ = _renew(client, owner, private, owner["refresh_token"], replay=signed)
    assert replayed.status_code == 401
    assert replayed.json()["error"]["details"]["reason"] == "nonce_replayed"
    # The genuine new token is unaffected.
    after, _ = _renew(client, owner, private, first.json()["refresh_token"])
    assert after.status_code == 200, after.text


def test_an_unsigned_renewal_is_refused(client, otp_sender):
    owner, _ = _onboard(client, otp_sender, next_phone())
    body, headers = _request(owner, owner["refresh_token"])
    r = client.post(PATH, content=body, headers=headers)
    assert r.status_code == 401
    assert r.json()["error"]["details"]["reason"] == "missing_headers"


def test_a_token_renewed_by_another_device_ends_its_session(client, otp_sender):
    phone = next_phone()
    phone_a, key_a = _onboard(client, otp_sender, phone)
    phone_b, key_b = _sign_in(client, otp_sender, phone)  # the owner's second phone
    assert phone_a["device_id"] != phone_b["device_id"]

    stolen, _ = _renew(client, phone_b, key_b, phone_a["refresh_token"])
    assert stolen.status_code == 401
    assert stolen.json()["error"]["details"]["reason"] == "device_mismatch"
    own, _ = _renew(client, phone_a, key_a, phone_a["refresh_token"])
    assert own.status_code == 401, "the leaked token's family is revoked"
    b_own, _ = _renew(client, phone_b, key_b, phone_b["refresh_token"])
    assert b_own.status_code == 200, "phone B's own session is untouched"


def test_a_lost_renewal_response_is_recovered_once(client, otp_sender):
    owner, private = _onboard(client, otp_sender, next_phone())
    lost, _ = _renew(client, owner, private, owner["refresh_token"])
    assert lost.status_code == 200  # the phone never receives this

    retry, _ = _renew(client, owner, private, owner["refresh_token"])  # new nonce
    assert retry.status_code == 200, retry.text
    dead, _ = _renew(client, owner, private, lost.json()["refresh_token"])
    assert dead.status_code == 401, "the response nobody received was discarded"
    third, _ = _renew(client, owner, private, owner["refresh_token"])
    assert third.status_code == 401
    assert third.json()["error"]["details"]["reason"] == "token_reuse_detected"
    after, _ = _renew(client, owner, private, retry.json()["refresh_token"])
    assert after.status_code == 401, "a second re-presentation is theft: the family is gone"


def test_a_revoked_device_cannot_renew(client, otp_sender):
    phone = next_phone()
    owner, key = _onboard(client, otp_sender, phone)
    other, other_key = _sign_in(client, otp_sender, phone)
    revoked = client.post(
        f"/v1/auth/devices/{other['device_id']}/revoke",
        headers={"Authorization": f"Bearer {owner['access_token']}"},
    )
    assert revoked.status_code == 204, revoked.text
    r, _ = _renew(client, other, other_key, other["refresh_token"])
    assert r.status_code == 403
    assert r.json()["error"]["code"] == "DEVICE_REVOKED"
