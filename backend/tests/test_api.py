"""End-to-end HTTP tests, including cross-tenant attempts through the real API."""

from __future__ import annotations

import base64
import hashlib
import json
import time
import uuid

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import Prehashed

from bahisaathi.core import security


def _keypair():
    private = ec.generate_private_key(ec.SECP256R1())
    der = private.public_key().public_bytes(
        serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo
    )
    return private, der


def _assertion_headers(private, *, method: str, path: str, body: bytes):
    timestamp = int(time.time())
    nonce = uuid.uuid4().hex
    payload = security.assertion_payload(
        method=method, path=path, body=body, timestamp=timestamp, nonce=nonce
    )
    signature = private.sign(
        hashlib.sha256(payload).digest(), ec.ECDSA(Prehashed(hashes.SHA256()))
    )
    return {
        "X-Device-Assertion": base64.b64encode(signature).decode(),
        "X-Device-Timestamp": str(timestamp),
        "X-Device-Nonce": nonce,
    }


def _sign_in(client, otp_sender, phone: str, *, kind: str = "PERSONAL"):
    """Sign in an existing user through the HTTP API.

    The code comes from the recording sender injected by the `client` fixture, because
    it is never stored in a recoverable form — which is the correct design.
    """
    private, der = _keypair()
    requested = client.post("/v1/auth/otp/request", json={"phone": phone})
    assert requested.status_code == 200, requested.text
    verified = client.post(
        "/v1/auth/otp/verify",
        json={
            "request_id": requested.json()["request_id"],
            "code": otp_sender.last_code(),
            "phone": phone,
            "device_public_key_b64": base64.b64encode(der).decode(),
            "device_kind": kind,
        },
    )
    assert verified.status_code == 200, verified.text
    return verified.json(), private


def _onboard(client, otp_sender, phone: str, shop_name: str = "API Kirana"):
    """Create a shop and sign its owner in through the HTTP API."""
    created = client.post(
        "/v1/shops",
        json={"shop_name": shop_name, "owner_phone": phone, "owner_name": "Owner"},
    )
    assert created.status_code == 201, created.text
    # The recovery code is shown exactly once and only its hash is kept.
    assert created.json()["recovery_code"]
    return _sign_in(client, otp_sender, phone)


class TestHealth:
    def test_health(self, client, otp_sender):
        assert client.get("/v1/health").json() == {"status": "ok"}

    def test_ready_reports_schema_version(self, client, otp_sender):
        body = client.get("/v1/health/ready").json()
        assert body["status"] == "ready"
        assert body["schema_version"] == "0002_rls_and_grants"


class TestErrorEnvelope:
    def test_errors_carry_english_and_hindi(self, client, otp_sender):
        """A Hindi-first app whose errors are English only is not Hindi-first."""
        response = client.get("/v1/bootstrap")
        assert response.status_code == 401
        error = response.json()["error"]
        assert error["code"] == "AUTH_REQUIRED"
        assert error["message_en"]
        assert error["message_hi"]
        # Devanagari actually present, not an English string in a Hindi field.
        assert any("ऀ" <= ch <= "ॿ" for ch in error["message_hi"])

    def test_unknown_field_is_rejected(self, client, otp_sender):
        """extra="forbid": a typo'd field is a 422, not silently ignored."""
        response = client.post(
            "/v1/auth/otp/request", json={"phone": "9876500001", "surprise": 1}
        )
        assert response.status_code == 422


class TestOtpEndpoint:
    def test_response_is_honest_about_sms_delivery(self, client, otp_sender):
        client.post(
            "/v1/shops",
            json={
                "shop_name": "Honest",
                "owner_phone": "9876511111",
                "owner_name": "Owner",
            },
        )
        body = client.post(
            "/v1/auth/otp/request", json={"phone": "9876511111"}
        ).json()
        # The test environment uses the recording sender; what matters is that the
        # field exists and the app can tell a logged code from a delivered one.
        assert "delivered_to_phone" in body
        assert "sender" in body

    def test_unregistered_and_registered_phones_look_identical(self, client, otp_sender):
        client.post(
            "/v1/shops",
            json={
                "shop_name": "Known",
                "owner_phone": "9876522222",
                "owner_name": "Owner",
            },
        )
        known = client.post("/v1/auth/otp/request", json={"phone": "9876522222"})
        unknown = client.post("/v1/auth/otp/request", json={"phone": "9000099999"})
        assert known.status_code == unknown.status_code == 200
        assert set(known.json()) == set(unknown.json())


class TestBootstrapAndIsolation:
    def test_owner_can_bootstrap_their_own_shop(self, client, otp_sender):
        session, _ = _onboard(client, otp_sender, "9876533333", "Bootstrap Kirana")
        response = client.get(
            "/v1/bootstrap",
            headers={"Authorization": f"Bearer {session['access_token']}"},
        )
        assert response.status_code == 200, response.text
        body = response.json()
        assert body["shop"]["name"] == "Bootstrap Kirana"
        assert body["shop"]["timezone"] == "Asia/Kolkata"
        assert len(body["users"]) == 1
        assert body["users"][0]["role"] == "OWNER"
        assert body["devices"][0]["seq_prefix"] == "A"

    def test_one_shops_token_cannot_see_another_shop(self, client, otp_sender):
        """The gate, exercised through the real API this time."""
        session_a, _ = _onboard(client, otp_sender, "9876544444", "Shop A")
        session_b, _ = _onboard(client, otp_sender, "9876555555", "Shop B")

        body_a = client.get(
            "/v1/bootstrap",
            headers={"Authorization": f"Bearer {session_a['access_token']}"},
        ).json()
        assert body_a["shop"]["name"] == "Shop A"
        assert body_a["shop"]["id"] == session_a["tenant_id"]

        body_b = client.get(
            "/v1/bootstrap",
            headers={"Authorization": f"Bearer {session_b['access_token']}"},
        ).json()
        assert body_b["shop"]["name"] == "Shop B"

        # Shop A's device list must contain only shop A's device.
        devices_a = client.get(
            "/v1/auth/devices",
            headers={"Authorization": f"Bearer {session_a['access_token']}"},
        ).json()
        assert [d["id"] for d in devices_a] == [session_a["device_id"]]

    def test_a_forged_tenant_in_the_token_fails_the_signature(
        self, client, otp_sender, settings
    ):
        """There is no field in which to ask for another tenant.

        The tenant comes from the signed token, so the only way to change it is to
        forge the signature.
        """
        session_a, _ = _onboard(client, otp_sender, "9876566666", "Shop A2")
        forged = security.issue_access_token(
            security.AccessClaims(
                tenant_id=uuid.uuid4(),
                user_id=uuid.UUID(session_a["user_id"]),
                device_id=uuid.UUID(session_a["device_id"]),
                role="OWNER",
                reauth_at=None,
            ),
            "the-wrong-secret",
        )
        response = client.get(
            "/v1/bootstrap", headers={"Authorization": f"Bearer {forged}"}
        )
        assert response.status_code == 401
        assert response.json()["error"]["code"] == "AUTH_INVALID"

    def test_a_validly_signed_token_for_a_nonexistent_tenant_finds_nothing(
        self, client, otp_sender, settings
    ):
        """Even a correctly signed token cannot conjure a shop.

        RLS means the device lookup returns nothing, so this is a 401 about the device
        rather than a leak.
        """
        session_a, _ = _onboard(client, otp_sender, "9876577777", "Shop A3")
        token = security.issue_access_token(
            security.AccessClaims(
                tenant_id=uuid.uuid4(),
                user_id=uuid.UUID(session_a["user_id"]),
                device_id=uuid.UUID(session_a["device_id"]),
                role="OWNER",
                reauth_at=None,
            ),
            settings.jwt_secret,
        )
        response = client.get(
            "/v1/bootstrap", headers={"Authorization": f"Bearer {token}"}
        )
        assert response.status_code == 401
        assert response.json()["error"]["code"] == "DEVICE_UNKNOWN"


class TestHelperManagement:
    def test_owner_can_add_two_helpers_but_not_three(self, client, otp_sender):
        session, _ = _onboard(client, otp_sender, "9876588888", "Helper Kirana")
        headers = {"Authorization": f"Bearer {session['access_token']}"}

        for i, phone in enumerate(["9876588801", "9876588802"]):
            response = client.post(
                "/v1/users",
                json={"phone": phone, "display_name": f"Helper {i + 1}"},
                headers=headers,
            )
            assert response.status_code == 201, response.text

        third = client.post(
            "/v1/users",
            json={"phone": "9876588803", "display_name": "Helper 3"},
            headers=headers,
        )
        assert third.status_code == 422
        assert third.json()["error"]["details"]["reason"] == "helper_limit_reached"

    def test_helper_cannot_add_users(self, client, otp_sender):
        """Every forbidden role action must be refused, not merely hidden in the UI."""
        session, _ = _onboard(client, otp_sender, "9876599999", "Role Kirana")
        owner_headers = {"Authorization": f"Bearer {session['access_token']}"}
        created = client.post(
            "/v1/users",
            json={"phone": "9876599801", "display_name": "Helper"},
            headers=owner_headers,
        )
        assert created.status_code == 201

        helper_session, _ = _sign_in(client, otp_sender, "9876599801")
        response = client.post(
            "/v1/users",
            json={"phone": "9876599802", "display_name": "Another"},
            headers={"Authorization": f"Bearer {helper_session['access_token']}"},
        )
        assert response.status_code == 403
        assert response.json()["error"]["details"]["required_role"] == "OWNER"

    def test_duplicate_phone_is_refused(self, client, otp_sender):
        session, _ = _onboard(client, otp_sender, "9876600000", "Dup Kirana")
        headers = {"Authorization": f"Bearer {session['access_token']}"}
        first = client.post(
            "/v1/users",
            json={"phone": "9876600001", "display_name": "Helper"},
            headers=headers,
        )
        assert first.status_code == 201
        again = client.post(
            "/v1/users",
            json={"phone": "9876600001", "display_name": "Helper again"},
            headers=headers,
        )
        assert again.status_code == 422
        assert again.json()["error"]["details"]["reason"] == "phone_already_registered"


class TestDeviceAssertionOnWrites:
    def test_pin_set_requires_an_assertion(self, client, otp_sender):
        """A bearer token alone must not be able to write.

        The PIN is what gates owner-only actions, so setting it is exactly the call a
        stolen token would want.
        """
        session, _ = _onboard(client, otp_sender, "9876611111", "Assert Kirana")
        response = client.post(
            "/v1/auth/pin/set",
            json={"pin": "123456"},
            headers={"Authorization": f"Bearer {session['access_token']}"},
        )
        assert response.status_code == 401
        assert response.json()["error"]["code"] == "DEVICE_ASSERTION_INVALID"

    def test_pin_set_succeeds_with_a_valid_assertion(self, client, otp_sender):
        session, private = _onboard(client, otp_sender, "9876622222", "Assert OK Kirana")
        body = json.dumps({"pin": "123456"}, separators=(",", ":")).encode()
        headers = {
            "Authorization": f"Bearer {session['access_token']}",
            "Content-Type": "application/json",
            **_assertion_headers(
                private, method="POST", path="/v1/auth/pin/set", body=body
            ),
        }
        response = client.post("/v1/auth/pin/set", content=body, headers=headers)
        assert response.status_code == 204, response.text

    def test_an_assertion_cannot_be_replayed(self, client, otp_sender):
        """The nonce is single-use, which closes what the clock window only narrows."""
        session, private = _onboard(client, otp_sender, "9876633333", "Replay Kirana")
        body = json.dumps({"pin": "123456"}, separators=(",", ":")).encode()
        assertion = _assertion_headers(
            private, method="POST", path="/v1/auth/pin/set", body=body
        )
        headers = {
            "Authorization": f"Bearer {session['access_token']}",
            "Content-Type": "application/json",
            **assertion,
        }
        first = client.post("/v1/auth/pin/set", content=body, headers=headers)
        assert first.status_code == 204

        second = client.post("/v1/auth/pin/set", content=body, headers=headers)
        assert second.status_code == 401
        assert second.json()["error"]["details"]["reason"] == "nonce_replayed"


class TestReauthWindow:
    def test_pin_verify_issues_a_token_with_a_fresh_stamp(self, client, otp_sender):
        session, private = _onboard(client, otp_sender, "9876644444", "Reauth Kirana")
        body = json.dumps({"pin": "123456"}, separators=(",", ":")).encode()
        client.post(
            "/v1/auth/pin/set",
            content=body,
            headers={
                "Authorization": f"Bearer {session['access_token']}",
                "Content-Type": "application/json",
                **_assertion_headers(
                    private, method="POST", path="/v1/auth/pin/set", body=body
                ),
            },
        )
        response = client.post(
            "/v1/auth/pin/verify",
            json={"pin": "123456"},
            headers={"Authorization": f"Bearer {session['access_token']}"},
        )
        assert response.status_code == 200, response.text
        assert response.json()["ok"] is True
        assert response.json()["access_token"]

    def test_wrong_pin_returns_ok_false_without_a_token(self, client, otp_sender):
        session, private = _onboard(client, otp_sender, "9876655555", "Wrong PIN Kirana")
        body = json.dumps({"pin": "123456"}, separators=(",", ":")).encode()
        client.post(
            "/v1/auth/pin/set",
            content=body,
            headers={
                "Authorization": f"Bearer {session['access_token']}",
                "Content-Type": "application/json",
                **_assertion_headers(
                    private, method="POST", path="/v1/auth/pin/set", body=body
                ),
            },
        )
        response = client.post(
            "/v1/auth/pin/verify",
            json={"pin": "999999"},
            headers={"Authorization": f"Bearer {session['access_token']}"},
        )
        assert response.status_code == 200
        body = response.json()
        assert body["ok"] is False
        # No token on failure: a wrong PIN must not open the re-auth window.
        assert body["access_token"] is None
