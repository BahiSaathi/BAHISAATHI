"""F1: the three money-writing ledger routes require a verified device assertion.

`POST /v1/customers`, `POST /v1/customers/{id}/udhaar` and
`POST /v1/customers/{id}/payments` are the only routes that write real money into the
ledger. Until now they took `current_caller` (bearer token only); `api/deps.py`'s own
docstring says a bearer token alone must not be enough to write, and `/v1/auth/pin/set`
was the only route that actually enforced that. This file is the HTTP-level proof that
all three now go through `verify_request_assertion` -- same dependency, same contract
as `/v1/auth/pin/set`, exercised through the real ASGI stack rather than by calling the
dependency function directly.

The full header/timestamp/nonce/cross-tenant matrix is run once, against
`record_udhaar`, because `verify_request_assertion` is the exact same dependency
object on all three routes -- there is only one implementation to exercise. The other
two routes each get a "missing assertion is refused" and "valid assertion succeeds"
pair, which is what actually differs route to route: whether the dependency is wired in
at all.

Needs a real PostgreSQL -- see conftest.py's `database` fixture (skipped by default;
opt in with --run-db-tests or BAHI_RUN_DB_TESTS=1).
"""

from __future__ import annotations

import base64
import json
import time
import uuid

import pytest

from bahisaathi.core import security
from tests.factories import assertion_headers as _assertion_headers
from tests.factories import generate_keypair as _keypair

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]


def _onboard(client, otp_sender, phone: str, shop_name: str = "Security Kirana"):
    """Create a shop and sign its owner in through the HTTP API.

    Mirrors `test_api.py`'s helper of the same name rather than importing it: the two
    test modules are independent, and this is three lines.
    """
    private, der = _keypair()
    created = client.post(
        "/v1/shops",
        json={"shop_name": shop_name, "owner_phone": phone, "owner_name": "Owner"},
    )
    assert created.status_code == 201, created.text

    requested = client.post("/v1/auth/otp/request", json={"phone": phone})
    assert requested.status_code == 200, requested.text
    verified = client.post(
        "/v1/auth/otp/verify",
        json={
            "request_id": requested.json()["request_id"],
            "code": otp_sender.last_code(),
            "phone": phone,
            "device_public_key_b64": base64.b64encode(der).decode(),
        },
    )
    assert verified.status_code == 200, verified.text
    return verified.json(), private


def _json_body(payload: dict) -> bytes:
    return json.dumps(payload, separators=(",", ":")).encode()


def _create_customer(client, auth: dict, private, *, name: str = "Test Customer") -> str:
    """A signed, successful customer creation -- the setup every other test needs."""
    body = _json_body({"name": name, "idempotency_key": str(uuid.uuid4())})
    response = client.post(
        "/v1/customers",
        content=body,
        headers={
            **auth,
            "Content-Type": "application/json",
            **_assertion_headers(private, method="POST", path="/v1/customers", body=body),
        },
    )
    assert response.status_code == 201, response.text
    return response.json()["id"]


def _udhaar_body(key: uuid.UUID | None = None) -> bytes:
    return _json_body(
        {
            "amount_paise": 10_000,
            "note": "atta",
            "occurred_at": "2026-11-28T10:00:00+05:30",
            "business_date": "2026-11-28",
            "idempotency_key": str(key or uuid.uuid4()),
        }
    )


class TestCreateCustomerRequiresAssertion:
    def test_without_assertion_is_refused(self, client, otp_sender):
        session, _ = _onboard(client, otp_sender, "9877700001")
        auth = {"Authorization": f"Bearer {session['access_token']}"}
        body = _json_body({"name": "No Signature", "idempotency_key": str(uuid.uuid4())})

        response = client.post(
            "/v1/customers",
            content=body,
            headers={**auth, "Content-Type": "application/json"},
        )
        assert response.status_code == 401, response.text
        assert response.json()["error"]["code"] == "DEVICE_ASSERTION_INVALID"

    def test_with_valid_assertion_succeeds(self, client, otp_sender):
        session, private = _onboard(client, otp_sender, "9877700002")
        auth = {"Authorization": f"Bearer {session['access_token']}"}
        customer_id = _create_customer(client, auth, private, name="Signed Customer")
        assert customer_id


class TestRecordPaymentRequiresAssertion:
    def test_without_assertion_is_refused(self, client, otp_sender):
        session, private = _onboard(client, otp_sender, "9877700003")
        auth = {"Authorization": f"Bearer {session['access_token']}"}
        customer_id = _create_customer(client, auth, private)

        body = _json_body(
            {
                "amount_paise": 5_000,
                "method": "CASH",
                "note": None,
                "occurred_at": "2026-11-28T10:00:00+05:30",
                "business_date": "2026-11-28",
                "idempotency_key": str(uuid.uuid4()),
            }
        )
        response = client.post(
            f"/v1/customers/{customer_id}/payments",
            content=body,
            headers={**auth, "Content-Type": "application/json"},
        )
        assert response.status_code == 401, response.text
        assert response.json()["error"]["code"] == "DEVICE_ASSERTION_INVALID"

    def test_with_valid_assertion_succeeds(self, client, otp_sender):
        session, private = _onboard(client, otp_sender, "9877700004")
        auth = {"Authorization": f"Bearer {session['access_token']}"}
        customer_id = _create_customer(client, auth, private)

        path = f"/v1/customers/{customer_id}/payments"
        body = _json_body(
            {
                "amount_paise": 5_000,
                "method": "CASH",
                "note": None,
                "occurred_at": "2026-11-28T10:00:00+05:30",
                "business_date": "2026-11-28",
                "idempotency_key": str(uuid.uuid4()),
            }
        )
        response = client.post(
            path,
            content=body,
            headers={
                **auth,
                "Content-Type": "application/json",
                **_assertion_headers(private, method="POST", path=path, body=body),
            },
        )
        assert response.status_code == 201, response.text


class TestRecordUdhaarAssertionMatrix:
    """The full F1 matrix, exercised once against `record_udhaar`.

    `verify_request_assertion` is the one piece of code under test here, shared by
    all three routes, so this class is where every header/timestamp/nonce/cross-tenant
    case lives rather than being repeated three times.
    """

    def test_valid_bearer_and_valid_signature_succeeds(self, client, otp_sender):
        session, private = _onboard(client, otp_sender, "9877700010")
        auth = {"Authorization": f"Bearer {session['access_token']}"}
        customer_id = _create_customer(client, auth, private)

        path = f"/v1/customers/{customer_id}/udhaar"
        body = _udhaar_body()
        response = client.post(
            path,
            content=body,
            headers={
                **auth,
                "Content-Type": "application/json",
                **_assertion_headers(private, method="POST", path=path, body=body),
            },
        )
        assert response.status_code == 201, response.text
        assert response.json()["new_balance_paise"] == 10_000

    def test_valid_bearer_missing_signature_headers_is_401(self, client, otp_sender):
        session, private = _onboard(client, otp_sender, "9877700011")
        auth = {"Authorization": f"Bearer {session['access_token']}"}
        customer_id = _create_customer(client, auth, private)

        path = f"/v1/customers/{customer_id}/udhaar"
        body = _udhaar_body()
        response = client.post(
            path, content=body, headers={**auth, "Content-Type": "application/json"}
        )
        assert response.status_code == 401, response.text
        assert response.json()["error"]["code"] == "DEVICE_ASSERTION_INVALID"
        assert response.json()["error"]["details"]["reason"] == "missing_headers"

    def test_valid_bearer_tampered_signature_is_401(self, client, otp_sender):
        """A signature that does not come from the caller's registered device key.

        Signed by a *different* P-256 key over the exact same method/path/body/
        timestamp/nonce -- the server verifies against the device named by the
        bearer token, so this is indistinguishable from a bit-flipped signature as
        far as the check under test is concerned, and it avoids relying on a
        corrupted DER blob still happening to parse.
        """
        session, private = _onboard(client, otp_sender, "9877700012")
        auth = {"Authorization": f"Bearer {session['access_token']}"}
        customer_id = _create_customer(client, auth, private)
        wrong_private, _ = _keypair()

        path = f"/v1/customers/{customer_id}/udhaar"
        body = _udhaar_body()
        headers = _assertion_headers(wrong_private, method="POST", path=path, body=body)

        response = client.post(
            path,
            content=body,
            headers={**auth, "Content-Type": "application/json", **headers},
        )
        assert response.status_code == 401, response.text
        assert response.json()["error"]["code"] == "DEVICE_ASSERTION_INVALID"

    def test_expired_timestamp_outside_skew_window_is_401(self, client, otp_sender):
        session, private = _onboard(client, otp_sender, "9877700013")
        auth = {"Authorization": f"Bearer {session['access_token']}"}
        customer_id = _create_customer(client, auth, private)

        path = f"/v1/customers/{customer_id}/udhaar"
        body = _udhaar_body()
        stale = int(time.time()) - (security.ASSERTION_SKEW_S + 60)
        headers = _assertion_headers(
            private, method="POST", path=path, body=body, timestamp=stale
        )

        response = client.post(
            path,
            content=body,
            headers={**auth, "Content-Type": "application/json", **headers},
        )
        assert response.status_code == 401, response.text
        assert response.json()["error"]["code"] == "DEVICE_ASSERTION_INVALID"

    def test_replayed_nonce_is_rejected_on_the_second_use(self, client, otp_sender):
        """Same pattern as `test_api.py`'s `test_an_assertion_cannot_be_replayed`."""
        session, private = _onboard(client, otp_sender, "9877700014")
        auth = {"Authorization": f"Bearer {session['access_token']}"}
        customer_id = _create_customer(client, auth, private)

        path = f"/v1/customers/{customer_id}/udhaar"
        body = _udhaar_body()
        headers = _assertion_headers(private, method="POST", path=path, body=body)

        first = client.post(
            path,
            content=body,
            headers={**auth, "Content-Type": "application/json", **headers},
        )
        assert first.status_code == 201, first.text

        second = client.post(
            path,
            content=body,
            headers={**auth, "Content-Type": "application/json", **headers},
        )
        assert second.status_code == 401, second.text
        assert second.json()["error"]["code"] == "DEVICE_ASSERTION_INVALID"
        assert second.json()["error"]["details"]["reason"] == "nonce_replayed"

    def test_invalid_bearer_token_is_still_401_unaffected_by_this_change(
        self, client, otp_sender
    ):
        """The baseline this change must not disturb: a bad token fails the same way
        it always did, before the device-assertion check ever runs."""
        response = client.post(
            "/v1/customers/00000000-0000-7000-8000-000000000000/udhaar",
            json={
                "amount_paise": 1,
                "occurred_at": "2026-11-28T10:00:00+05:30",
                "business_date": "2026-11-28",
                "idempotency_key": str(uuid.uuid4()),
            },
            headers={"Authorization": "Bearer not-a-real-token"},
        )
        assert response.status_code == 401, response.text
        assert response.json()["error"]["code"] == "AUTH_INVALID"

    def test_cross_tenant_udhaar_is_blocked_despite_a_valid_signature(
        self, client, otp_sender
    ):
        """A correctly signed request from shop A's own device, aimed at shop B's
        customer, must still fail -- on tenant isolation, not on the signature.

        The signature proves the request came from shop A's bound device; it says
        nothing about which shop's data the request may touch. That is RLS's job,
        and it must hold regardless of how well-formed and well-signed the request
        otherwise is.
        """
        session_a, private_a = _onboard(client, otp_sender, "9877700015", "Shop A")
        session_b, private_b = _onboard(client, otp_sender, "9877700016", "Shop B")
        auth_b = {"Authorization": f"Bearer {session_b['access_token']}"}
        customer_b = _create_customer(client, auth_b, private_b, name="B's customer")

        auth_a = {"Authorization": f"Bearer {session_a['access_token']}"}
        path = f"/v1/customers/{customer_b}/udhaar"
        body = _udhaar_body()
        response = client.post(
            path,
            content=body,
            headers={
                **auth_a,
                "Content-Type": "application/json",
                # Signed by shop A's own device over this exact request: the
                # signature itself is entirely valid.
                **_assertion_headers(private_a, method="POST", path=path, body=body),
            },
        )
        assert response.status_code == 404, response.text
        assert response.json()["error"]["code"] == "NOT_FOUND"
