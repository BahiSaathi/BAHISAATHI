"""End-to-end HTTP tests, including cross-tenant attempts through the real API."""

from __future__ import annotations

import base64
import json
import uuid

import pytest
from pydantic import ValidationError

from bahisaathi.api import schemas
from bahisaathi.core import security
from tests.factories import assertion_headers as _assertion_headers
from tests.factories import generate_keypair as _keypair

# Needs a real PostgreSQL -- see conftest.py's `database` fixture (skipped by default;
# opt in with --run-db-tests or BAHI_RUN_DB_TESTS=1).
pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]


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
        assert body["schema_version"] == "0008_suppliers_purchases"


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

    def test_a_pydantic_422_uses_the_same_envelope_as_every_other_error(
        self, client, otp_sender
    ):
        """One error shape, including for malformed fields.

        FastAPI's default 422 body is `{"detail": [...]}`, which a client parsing the
        documented `{"error": {...}}` envelope cannot read -- so the float rejection
        that guards rule 2 was reporting in a shape the app would choke on.
        """
        response = client.post(
            "/v1/auth/otp/request", json={"phone": "9876500001", "surprise": 1}
        )
        assert response.status_code == 422
        body = response.json()
        assert "detail" not in body, "FastAPI's raw shape leaked through"
        error = body["error"]
        assert error["code"] == "VALIDATION_FAILED"
        assert error["message_hi"]
        assert "surprise" in [f["field"] for f in error["details"]["fields"]]

    def test_a_rejected_value_is_not_echoed_back(self, client, otp_sender):
        """The 422 body names the bad field but never repeats what was sent.

        It renders to the user and lands in client logs, so echoing the input would
        put a wrong OTP code or PIN there.
        """
        response = client.post(
            "/v1/auth/otp/verify",
            json={
                "request_id": "01a221de-0000-7000-8000-000000000000",
                "code": "sup3rsecret",  # too long: 4-8 chars
                "phone": "9876500001",
                "device_public_key_b64": "",
            },
        )
        assert response.status_code == 422
        assert "sup3rsecret" not in response.text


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

    def test_wrong_pin_is_refused_without_a_token(self, client, otp_sender):
        """Finding F2: wrong-PIN failure now raises `PIN_INVALID`, exactly like a
        wrong OTP code does, instead of returning `ok: false` with a 200 -- the
        attempt counter behind the new lockout needs a raised error to persist
        through (see `verify_pin_for_user` and `TestPinLockout` in test_auth.py).
        """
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
        assert response.status_code == 400
        assert response.json()["error"]["code"] == "PIN_INVALID"


class TestMoneyIsNeverAJsonFloat:
    """CLAUDE.md rule 2 and decision D-019, enforced at the HTTP boundary.

    These are model-level checks on purpose: the hole was in Pydantic's lax `int`
    coercion, which turned `500.0` into `500` *before* `core.money.ensure_paise`
    could object, so `ensure_paise` never saw a float and the request was accepted
    silently. `500.5` was rejected the whole time, which is what made the gap easy
    to miss -- the boundary rejected the obviously-wrong float and waved through the
    one that had already lost its fractional part. The last test here drives the same
    payload through the real endpoint, to prove the rejection reaches the client as a
    422 rather than being caught somewhere that turns it into a 500.
    """

    def _udhaar_payload(self, amount):
        return {
            "amount_paise": amount,
            "note": "milk",
            "occurred_at": "2026-11-28T10:00:00+05:30",
            "business_date": "2026-11-28",
            "idempotency_key": str(uuid.uuid4()),
        }

    def test_integer_paise_is_still_accepted(self):
        payload = self._udhaar_payload(500)
        assert schemas.RecordUdhaarIn(**payload).amount_paise == 500

    def test_float_amount_paise_is_rejected_on_udhaar(self):
        """`500.0` -- a whole rupee amount that a JSON client sent as a double."""
        with pytest.raises(ValidationError) as exc_info:
            schemas.RecordUdhaarIn(**self._udhaar_payload(500.0))
        assert "amount_paise" in str(exc_info.value)
        assert "integer number of paise" in str(exc_info.value)

    def test_fractional_amount_paise_is_rejected_on_udhaar(self):
        with pytest.raises(ValidationError):
            schemas.RecordUdhaarIn(**self._udhaar_payload(500.5))

    def test_float_amount_paise_is_rejected_on_payment(self):
        payload = {
            "amount_paise": 500.0,
            "method": "CASH",
            "note": None,
            "occurred_at": "2026-11-28T10:00:00+05:30",
            "business_date": "2026-11-28",
            "idempotency_key": str(uuid.uuid4()),
        }
        with pytest.raises(ValidationError):
            schemas.RecordPaymentIn(**payload)
        payload["amount_paise"] = 500
        assert schemas.RecordPaymentIn(**payload).amount_paise == 500

    @pytest.mark.parametrize("field", ["credit_limit_paise", "opening_balance_paise"])
    def test_float_money_is_rejected_on_create_customer(self, field):
        base = {"name": "Suresh", "idempotency_key": str(uuid.uuid4())}
        with pytest.raises(ValidationError) as exc_info:
            schemas.CreateCustomerIn(**{**base, field: 500.0})
        assert field in str(exc_info.value)
        assert schemas.CreateCustomerIn(**{**base, field: 500}).model_dump()[
            field
        ] == 500

    def test_bool_money_is_rejected_too(self):
        """`true` is also coerced to `1` by lax `int`, for the same reason.

        `ensure_paise` refuses a bool explicitly ("True silently becoming 1 paisa is
        the kind of thing that only shows up in a customer's ledger") and could not
        here, because coercion had already made it a `1`.
        """
        with pytest.raises(ValidationError):
            schemas.RecordUdhaarIn(**self._udhaar_payload(True))

    def test_response_models_reject_a_float_too(self):
        """Not only inputs: a float in an outgoing money field is a server-side bug.

        The validator is declared once on `Strict` and keyed on the `_paise` suffix,
        so it covers response models as well -- which is the point of putting it
        there rather than listing fields per request model.
        """
        with pytest.raises(ValidationError):
            schemas.DashboardSummaryOut(
                business_date="2026-11-28",
                total_paise=500.0,
                money_in_paise=0,
                money_out_paise=0,
            )

    def test_non_money_fields_are_untouched(self):
        """The wildcard validator must not start rejecting legitimate values."""
        parsed = schemas.CreateCustomerIn(
            name="Suresh", phone="9876612345", idempotency_key=uuid.uuid4()
        )
        assert parsed.name == "Suresh"
        assert parsed.credit_limit_paise == 0

    def test_a_float_amount_is_a_422_through_the_real_endpoint(
        self, client, otp_sender
    ):
        session, private = _onboard(client, otp_sender, "9876666666", "Float Kirana")
        auth = {"Authorization": f"Bearer {session['access_token']}"}

        create_body = json.dumps(
            {"name": "Suresh", "idempotency_key": str(uuid.uuid4())},
            separators=(",", ":"),
        ).encode()
        created = client.post(
            "/v1/customers",
            content=create_body,
            headers={
                **auth,
                "Content-Type": "application/json",
                **_assertion_headers(
                    private, method="POST", path="/v1/customers", body=create_body
                ),
            },
        )
        assert created.status_code == 201, created.text
        customer_id = created.json()["id"]

        # json.dumps renders this as `500.0`, exactly what a JS client sending a
        # Number would put on the wire.
        body = json.dumps(
            {
                "amount_paise": 500.0,
                "note": "milk",
                "occurred_at": "2026-11-28T10:00:00+05:30",
                "business_date": "2026-11-28",
                "idempotency_key": str(uuid.uuid4()),
            },
            separators=(",", ":"),
        ).encode()
        assert b"500.0" in body
        udhaar_path = f"/v1/customers/{customer_id}/udhaar"
        rejected = client.post(
            udhaar_path,
            content=body,
            headers={
                **auth,
                "Content-Type": "application/json",
                **_assertion_headers(private, method="POST", path=udhaar_path, body=body),
            },
        )
        assert rejected.status_code == 422, rejected.text

        # Nothing was written: the balance is still zero.
        fetched = client.get(f"/v1/customers/{customer_id}", headers=auth)
        assert fetched.json()["balance_paise"] == 0

        # And the integer form of the same amount still works.
        accepted_body = json.dumps(
            {
                "amount_paise": 500,
                "note": "milk",
                "occurred_at": "2026-11-28T10:00:00+05:30",
                "business_date": "2026-11-28",
                "idempotency_key": str(uuid.uuid4()),
            },
            separators=(",", ":"),
        ).encode()
        accepted = client.post(
            udhaar_path,
            content=accepted_body,
            headers={
                **auth,
                "Content-Type": "application/json",
                **_assertion_headers(
                    private, method="POST", path=udhaar_path, body=accepted_body
                ),
            },
        )
        assert accepted.status_code == 201, accepted.text
        assert accepted.json()["new_balance_paise"] == 500


class TestUnhandledExceptions:
    def test_an_unexpected_exception_keeps_the_error_envelope_and_leaks_nothing(
        self, monkeypatch
    ):
        """A non-AppError must still come back in the documented envelope.

        Without the catch-all handler this was FastAPI's own
        `{"detail": "Internal Server Error"}`, which no client in this project knows
        how to read. The leak assertions are the other half: a database error's text
        routinely quotes the constraint and the values that broke it, so the
        exception message stands in here for a phone number that must not reach the
        shopkeeper's screen.
        """
        from fastapi.testclient import TestClient

        from bahisaathi import main as main_module

        secret = 'duplicate key value violates unique constraint "x" phone=9812345678'

        def boom():
            raise RuntimeError(secret)

        # `ready()` resolves `app_engine` from this module's globals at call time, so
        # patching it there makes a real route raise a real unexpected exception --
        # no fake endpoint, and the handler is reached through the whole ASGI stack.
        monkeypatch.setattr(main_module, "app_engine", boom)

        # raise_server_exceptions=False: Starlette's ServerErrorMiddleware sends the
        # handler's response and then re-raises, so that the server logs the fault.
        # The default TestClient would re-raise it into this test instead of letting
        # us look at the response the client would actually have received.
        with TestClient(main_module.app, raise_server_exceptions=False) as raw_client:
            response = raw_client.get("/v1/health/ready")

        assert response.status_code == 500
        error = response.json()["error"]
        assert error["code"] == "INTERNAL_ERROR"
        assert error["message_en"]
        # Devanagari actually present, same check as TestErrorEnvelope.
        assert any("ऀ" <= ch <= "ॿ" for ch in error["message_hi"])
        assert error["details"] == {}

        leaked = response.text
        assert secret not in leaked
        assert "9812345678" not in leaked
        assert "RuntimeError" not in leaked
        assert "Traceback" not in leaked
        assert "app_engine" not in leaked
