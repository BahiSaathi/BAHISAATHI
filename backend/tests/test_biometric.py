"""D-065: fingerprint in place of the PIN check, on a person's own phone.

Needs a real PostgreSQL. The phone's fingerprint-bound Keystore key is stood in for by
an ordinary P-256 key here (rule 10: doubles only in tests): what matters on the server
is the same -- a one-minute challenge, signed with SHA256withECDSA, checked against the
public half stored when fingerprint was turned on.

What must hold:
* Turning it on needs the PIN (a fresh re-auth stamp) and the phone's signature, and
  only a PERSONAL phone may -- Android accepts any finger enrolled on a phone.
* A good fingerprint check opens exactly the window a PIN opens, no more.
* A challenge works once, only for its own shop / person / phone / key, and not after
  it expires; a turned-off or replaced key is refused; failures are audited.
* A challenge can never be used as an access token.
"""

from __future__ import annotations

import base64
import uuid

import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from sqlalchemy import text

from bahisaathi.config import get_settings
from bahisaathi.core import security
from tests.factories import generate_keypair
from tests.test_auth import _q
from tests.test_reversals import _customer, _fresh_owner, _reverse, _udhaar
from tests.test_roles import _auth, _counter_phone, _set_pin
from tests.test_sales import _signed_post

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]


def _b64(raw: bytes) -> str:
    return base64.b64encode(raw).decode()


def _enroll(client, session, device_key, public_der):
    return _signed_post(client, session, device_key, "/v1/auth/biometric/enroll",
                        {"public_key_b64": _b64(public_der)})


def _challenge(client, session) -> str:
    r = client.post("/v1/auth/biometric/challenge", headers=_auth(session))
    assert r.status_code == 200, r.text
    assert r.json()["expires_in_s"] == 60
    return r.json()["challenge"]


def _sign(private, challenge: str) -> str:
    """What the phone does after the fingerprint: SHA256withECDSA over the challenge."""
    return _b64(private.sign(challenge.encode("utf-8"), ec.ECDSA(hashes.SHA256())))


def _verify(client, session, challenge, signature):
    return client.post("/v1/auth/biometric/verify", headers=_auth(session),
                       json={"challenge": challenge, "signature_b64": signature})


def _reason(r) -> str:
    assert r.status_code == 400, r.text
    assert r.json()["error"]["code"] == "BIOMETRIC_INVALID", r.text
    return r.json()["error"]["details"]["reason"]


def _audit(admin_session, tenant, action) -> int:
    return admin_session.execute(text(
        f"SELECT count(*) FROM {_q('audit_log')} WHERE tenant_id = :t AND action = :a"),
        {"t": tenant, "a": action}).scalar_one()


def test_a_fingerprint_opens_the_pin_window_and_takes_back_an_entry(
    client, otp_sender, admin_session
):
    owner, okey, stale = _fresh_owner(client, otp_sender)
    assert client.get("/v1/auth/biometric", headers=_auth(owner)).json() == {
        "allowed": True, "enabled": False, "key_id": None}
    finger, finger_der = generate_keypair()
    on = _enroll(client, owner, okey, finger_der)
    assert on.status_code == 201, on.text
    status = client.get("/v1/auth/biometric", headers=_auth(owner)).json()
    assert status["enabled"] is True and status["key_id"] == on.json()["key_id"]

    cid = _customer(client, owner, okey)
    udhaar = _udhaar(client, owner, okey, cid, 250_00)
    # Without a fresh check the server asks for it ...
    asks = _reverse(client, stale, okey, cid, [udhaar])
    assert asks.json()["error"]["code"] == "REAUTH_REQUIRED"
    # ... and a fingerprint-signed challenge answers it, exactly like the PIN would.
    challenge = _challenge(client, stale)
    ok = _verify(client, stale, challenge, _sign(finger, challenge))
    assert ok.status_code == 200, ok.text
    assert ok.json()["ok"] is True
    fresh = {**stale, "access_token": ok.json()["access_token"]}
    done = _reverse(client, fresh, okey, cid, [udhaar])
    assert done.status_code == 201, done.text

    tenant = owner["tenant_id"]
    assert _audit(admin_session, tenant, "BIOMETRIC_ENROLLED") == 1
    assert _audit(admin_session, tenant, "BIOMETRIC_VERIFIED") == 1
    # Nothing about the finger: only a P-256 public key is stored.
    stored = admin_session.execute(text(
        f"SELECT public_key_der FROM {_q('biometric_key')} WHERE tenant_id = :t"),
        {"t": tenant}).scalar_one()
    assert bytes(stored) == finger_der


def test_turning_it_on_needs_the_pin_and_this_phones_signature(client, otp_sender):
    owner, okey, stale = _fresh_owner(client, otp_sender)
    _, finger_der = generate_keypair()

    asks = _enroll(client, stale, okey, finger_der)
    assert asks.status_code == 403 and asks.json()["error"]["code"] == "REAUTH_REQUIRED"

    unsigned = client.post("/v1/auth/biometric/enroll", headers=_auth(owner),
                           json={"public_key_b64": _b64(finger_der)})
    assert unsigned.status_code == 401
    assert unsigned.json()["error"]["code"] == "DEVICE_ASSERTION_INVALID"

    not_p256 = ec.generate_private_key(ec.SECP384R1()).public_key().public_bytes(
        encoding=serialization.Encoding.DER,
        format=serialization.PublicFormat.SubjectPublicKeyInfo)
    assert _enroll(client, owner, okey, not_p256).status_code == 422
    # The phone's own signing key is not a fingerprint key.
    device_der = okey.public_key().public_bytes(
        encoding=serialization.Encoding.DER,
        format=serialization.PublicFormat.SubjectPublicKeyInfo)
    assert _enroll(client, owner, okey, device_der).status_code == 422

    assert client.get("/v1/auth/biometric", headers=_auth(owner)).json()["enabled"] is False


def test_a_challenge_works_once_only_for_its_key_and_not_after_a_minute(
    client, otp_sender, admin_session
):
    owner, okey, stale = _fresh_owner(client, otp_sender)
    finger, finger_der = generate_keypair()
    assert _enroll(client, owner, okey, finger_der).status_code == 201

    # Signed by some other key (a different phone, a forged one): refused.
    stranger, _ = generate_keypair()
    challenge = _challenge(client, stale)
    refused = _verify(client, stale, challenge, _sign(stranger, challenge))
    assert _reason(refused) == "signature"

    # Once accepted, the same challenge and signature never work again.
    challenge = _challenge(client, stale)
    signature = _sign(finger, challenge)
    assert _verify(client, stale, challenge, signature).status_code == 200
    assert _reason(_verify(client, stale, challenge, signature)) == "replayed"

    # A changed challenge is not one the server issued.
    tampered = challenge[:-2] + ("AA" if not challenge.endswith("AA") else "BB")
    assert _reason(_verify(client, stale, tampered, _sign(finger, tampered))) == "invalid"

    # An expired one is refused even with a good signature.
    key_id = client.get("/v1/auth/biometric", headers=_auth(owner)).json()["key_id"]
    old = security.issue_biometric_challenge(
        tenant_id=uuid.UUID(owner["tenant_id"]), user_id=uuid.UUID(owner["user_id"]),
        device_id=uuid.UUID(owner["device_id"]), key_id=uuid.UUID(key_id),
        secret=get_settings().jwt_secret, ttl_s=-1)
    assert _reason(_verify(client, stale, old, _sign(finger, old))) == "expired"

    # Failures outlive the refusal: they are in the audit log.
    assert _audit(admin_session, owner["tenant_id"], "BIOMETRIC_FAILED") >= 3


def test_another_persons_challenge_is_refused(client, otp_sender):
    owner, okey, stale = _fresh_owner(client, otp_sender)
    finger, finger_der = generate_keypair()
    assert _enroll(client, owner, okey, finger_der).status_code == 201
    from tests.test_purchasing import _helper

    helper, _ = _helper(client, otp_sender, owner, okey)
    challenge = _challenge(client, stale)  # the owner's
    assert _reason(_verify(client, helper, challenge, _sign(finger, challenge))) \
        == "other_session"
    # The helper has no fingerprint of their own on their phone: no challenge either.
    r = client.post("/v1/auth/biometric/challenge", headers=_auth(helper))
    assert _reason(r) == "not_enabled"


def test_a_turned_off_or_replaced_key_is_refused(client, otp_sender):
    owner, okey, stale = _fresh_owner(client, otp_sender)
    first, first_der = generate_keypair()
    assert _enroll(client, owner, okey, first_der).status_code == 201

    # Replaced (e.g. a new finger was added on the phone and it was turned on again).
    second, second_der = generate_keypair()
    assert _enroll(client, owner, okey, second_der).status_code == 201
    challenge = _challenge(client, stale)
    assert _reason(_verify(client, stale, challenge, _sign(first, challenge))) == "signature"
    assert _verify(client, stale, challenge, _sign(second, challenge)).status_code == 200

    # Turned off: no challenge, and a challenge issued before is refused.
    pending = _challenge(client, stale)
    off = _signed_post(client, owner, okey, "/v1/auth/biometric/disable", {})
    assert off.status_code == 204, off.text
    assert _signed_post(client, owner, okey, "/v1/auth/biometric/disable", {}).status_code \
        == 204, "turning it off twice changes nothing"
    assert client.get("/v1/auth/biometric", headers=_auth(owner)).json()["enabled"] is False
    assert _reason(client.post("/v1/auth/biometric/challenge", headers=_auth(stale))) \
        == "not_enabled"
    assert _reason(_verify(client, stale, pending, _sign(second, pending))) == "not_enabled"


def test_a_shared_counter_phone_cannot_use_it(client, otp_sender):
    owner, okey, _ = _fresh_owner(client, otp_sender)
    counter, ckey = _counter_phone(client, otp_sender, owner, okey)
    _set_pin(client, counter, ckey, pin="2468")
    ok = client.post("/v1/auth/pin/verify", json={"pin": "2468"}, headers=_auth(counter))
    assert ok.status_code == 200, ok.text
    fresh = {**counter, "access_token": ok.json()["access_token"]}
    assert client.get("/v1/auth/biometric", headers=_auth(fresh)).json()["allowed"] is False
    _, finger_der = generate_keypair()
    r = _enroll(client, fresh, ckey, finger_der)
    assert r.status_code == 403, r.text
    assert r.json()["error"]["details"] == {"reason": "shared_device"}


def test_a_challenge_is_never_an_access_token(client, otp_sender):
    owner, okey, stale = _fresh_owner(client, otp_sender)
    _, finger_der = generate_keypair()
    assert _enroll(client, owner, okey, finger_der).status_code == 201
    challenge = _challenge(client, stale)
    r = client.get("/v1/customers", headers={"Authorization": f"Bearer {challenge}"})
    assert r.status_code == 401, r.text
