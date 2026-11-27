"""Sign-in, device binding, refresh rotation and PIN."""

from __future__ import annotations

import datetime as dt
import hashlib
import time

import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import Prehashed
from sqlalchemy import select, text

from bahisaathi.auth import service as auth_service
from bahisaathi.auth.otp import (
    ConsoleOtpSender,
    RecordingOtpSender,
    UnconfiguredOtpSender,
    build_otp_sender,
)
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.db.session import system_session, tenant_session
from bahisaathi.tenancy.models import Device, DeviceKind, RefreshToken


def _sign(private_key, *, method: str, path: str, body: bytes, timestamp: int, nonce: str):
    payload = security.assertion_payload(
        method=method, path=path, body=body, timestamp=timestamp, nonce=nonce
    )
    digest = hashlib.sha256(payload).digest()
    return private_key.sign(digest, ec.ECDSA(Prehashed(hashes.SHA256())))


def _sign_in(settings, phone: str, der: bytes, kind: str = DeviceKind.PERSONAL):
    sender = RecordingOtpSender()
    with system_session() as db:
        requested = auth_service.request_otp(db, settings, sender, phone=phone)
    with system_session() as db:
        return auth_service.verify_otp(
            db,
            settings,
            request_id=requested.request_id,
            code=sender.last_code(),
            phone=phone,
            device_public_key_der=der,
            device_kind=kind,
        )


class TestOtpSenders:
    def test_console_sender_does_not_claim_delivery(self) -> None:
        """A development sender must never report that an SMS reached a phone.

        Reporting delivery for a message that was only logged is precisely the
        "simulate success" the project constraints forbid.
        """
        result = ConsoleOtpSender().send("+919876500001", "123456", purpose="SIGN_IN")
        assert result.delivered_to_phone is False
        assert result.delivery_ref.startswith("NOT_SENT:")

    def test_console_sender_is_refused_in_production(self) -> None:
        with pytest.raises(RuntimeError, match="refused in production"):
            build_otp_sender("console", environment="production")

    def test_recording_sender_is_refused_outside_tests(self) -> None:
        with pytest.raises(RuntimeError, match="tests only"):
            build_otp_sender("recording", environment="dev")

    def test_unknown_provider_fails_loudly_rather_than_silently(self) -> None:
        """No credentials means a 503, not a sign-in that quietly sends nothing."""
        sender = build_otp_sender("msg91", environment="dev")
        assert isinstance(sender, UnconfiguredOtpSender)
        with pytest.raises(AppError) as exc_info:
            sender.send("+919876500001", "123456", purpose="SIGN_IN")
        assert exc_info.value.code == ErrorCode.SMS_NOT_CONFIGURED
        assert exc_info.value.status_code == 503
        # The error says what is actually missing, including DLT registration.
        assert any("DLT" in need for need in exc_info.value.details["needs"])


class TestPhoneNormalisation:
    @pytest.mark.parametrize(
        "raw",
        ["9876543210", "+919876543210", "919876543210", "09876543210", "+91 98765 43210"],
    )
    def test_equivalent_forms_normalise_together(self, raw: str) -> None:
        """All of these are one customer. The blind index is a hash, so if they
        normalised differently they would become different people."""
        assert security.normalise_phone(raw) == "+919876543210"

    @pytest.mark.parametrize("raw", ["12345", "5876543210", "+12025550123"])
    def test_rejects_non_indian_mobile(self, raw: str) -> None:
        with pytest.raises(ValueError):
            security.normalise_phone(raw)


class TestSignIn:
    def test_owner_can_sign_in_and_bind_a_device(self, settings, make_shop, device_keypair):
        tenant_id, owner_id, phone = make_shop()
        _, der = device_keypair()

        result = _sign_in(settings, phone, der)

        assert result.tenant_id == tenant_id
        assert result.user_id == owner_id
        assert result.role == "OWNER"
        assert result.seq_prefix == "A"  # first device on this shop
        assert result.needs_pin_setup is True
        claims = security.decode_access_token(result.access_token, settings.jwt_secret)
        assert claims.tenant_id == tenant_id
        assert claims.reauth_at is not None  # OTP is an authentication event

    def test_wrong_code_is_refused_and_counted(self, settings, make_shop, device_keypair):
        _, _, phone = make_shop()
        _, der = device_keypair()
        sender = RecordingOtpSender()
        with system_session() as db:
            requested = auth_service.request_otp(db, settings, sender, phone=phone)

        with pytest.raises(AppError) as exc_info, system_session() as db:
            auth_service.verify_otp(
                db,
                settings,
                request_id=requested.request_id,
                code="000000" if sender.last_code() != "000000" else "111111",
                phone=phone,
                device_public_key_der=der,
            )
        assert exc_info.value.code == ErrorCode.OTP_INVALID
        assert exc_info.value.details["attempts_left"] == 4

    def test_attempts_are_capped(self, settings, make_shop, device_keypair):
        """A six-digit code must not be brute-forceable through retries."""
        _, _, phone = make_shop()
        _, der = device_keypair()
        sender = RecordingOtpSender()
        with system_session() as db:
            requested = auth_service.request_otp(db, settings, sender, phone=phone)
        real_code = sender.last_code()
        wrong = "000000" if real_code != "000000" else "111111"

        for _ in range(settings.otp_max_attempts):
            with pytest.raises(AppError), system_session() as db:
                auth_service.verify_otp(
                    db,
                    settings,
                    request_id=requested.request_id,
                    code=wrong,
                    phone=phone,
                    device_public_key_der=der,
                )

        # Even the correct code is now refused: the request is spent.
        with pytest.raises(AppError) as exc_info, system_session() as db:
            auth_service.verify_otp(
                db,
                settings,
                request_id=requested.request_id,
                code=real_code,
                phone=phone,
                device_public_key_der=der,
            )
        assert exc_info.value.code == ErrorCode.OTP_ATTEMPTS_EXCEEDED

    def test_a_code_cannot_be_used_twice(self, settings, make_shop, device_keypair):
        _, _, phone = make_shop()
        _, der = device_keypair()
        sender = RecordingOtpSender()
        with system_session() as db:
            requested = auth_service.request_otp(db, settings, sender, phone=phone)
        code = sender.last_code()

        with system_session() as db:
            auth_service.verify_otp(
                db,
                settings,
                request_id=requested.request_id,
                code=code,
                phone=phone,
                device_public_key_der=der,
            )
        with pytest.raises(AppError) as exc_info, system_session() as db:
            auth_service.verify_otp(
                db,
                settings,
                request_id=requested.request_id,
                code=code,
                phone=phone,
                device_public_key_der=der,
            )
        assert exc_info.value.code == ErrorCode.OTP_EXPIRED

    def test_hourly_request_limit(self, settings, make_shop):
        _, _, phone = make_shop()
        sender = RecordingOtpSender()
        for _ in range(settings.otp_requests_per_hour_per_phone):
            with system_session() as db:
                auth_service.request_otp(db, settings, sender, phone=phone)
        with pytest.raises(AppError) as exc_info, system_session() as db:
            auth_service.request_otp(db, settings, sender, phone=phone)
        assert exc_info.value.code == ErrorCode.OTP_RATE_LIMITED

    def test_unregistered_phone_gives_a_request_id_anyway(self, settings):
        """Enumeration protection: the request endpoint must look the same either way.

        If an unregistered number failed here, anyone could discover which numbers
        belong to shops.
        """
        sender = RecordingOtpSender()
        with system_session() as db:
            requested = auth_service.request_otp(
                db, settings, sender, phone="9000000001"
            )
        assert requested.request_id is not None

    def test_unregistered_phone_fails_at_verify_without_revealing_why(
        self, settings, device_keypair
    ):
        _, der = device_keypair()
        sender = RecordingOtpSender()
        with system_session() as db:
            requested = auth_service.request_otp(
                db, settings, sender, phone="9000000002"
            )
        with pytest.raises(AppError) as exc_info, system_session() as db:
            auth_service.verify_otp(
                db,
                settings,
                request_id=requested.request_id,
                code=sender.last_code(),
                phone="9000000002",
                device_public_key_der=der,
            )
        # Generic OTP_INVALID, not "no such user".
        assert exc_info.value.code == ErrorCode.OTP_INVALID


class TestDeviceBinding:
    def test_non_p256_key_is_rejected(self, settings, make_shop):
        """P-384 is a fine curve, but Android Keystore support is what decides this.

        Accepting other curves would let a software-held key masquerade as a
        hardware-backed one.
        """
        _, _, phone = make_shop()
        wrong_curve = ec.generate_private_key(ec.SECP384R1())
        der = wrong_curve.public_key().public_bytes(
            serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo
        )
        with pytest.raises(security.DeviceAssertionError, match="P-256"):
            _sign_in(settings, phone, der)

    def test_same_key_reuses_the_device_row_and_prefix(
        self, settings, make_shop, device_keypair
    ):
        """Reinstalling the app on the same phone must not consume a new prefix."""
        _, _, phone = make_shop()
        _, der = device_keypair()
        first = _sign_in(settings, phone, der)
        second = _sign_in(settings, phone, der)
        assert first.device_id == second.device_id
        assert second.seq_prefix == first.seq_prefix

    def test_second_device_gets_a_different_prefix(
        self, settings, make_shop, device_keypair
    ):
        """Two offline devices must not be able to mint the same bill number."""
        _, _, phone = make_shop()
        _, der_one = device_keypair()
        _, der_two = device_keypair()
        first = _sign_in(settings, phone, der_one)
        second = _sign_in(settings, phone, der_two)
        assert first.seq_prefix != second.seq_prefix
        assert {first.seq_prefix, second.seq_prefix} == {"A", "B"}

    def test_revoked_device_cannot_sign_in_again(
        self, settings, make_shop, device_keypair
    ):
        """Revocation is a decision, not a rate limit: re-registering must not undo it."""
        tenant_id, owner_id, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)

        with tenant_session(tenant_id) as db:
            auth_service.revoke_device(
                db, tenant_id=tenant_id, device_id=signed_in.device_id, by_user_id=owner_id
            )

        with pytest.raises(AppError) as exc_info:
            _sign_in(settings, phone, der)
        assert exc_info.value.code == ErrorCode.DEVICE_REVOKED

    def test_revoking_a_device_revokes_its_refresh_tokens(
        self, settings, make_shop, device_keypair
    ):
        tenant_id, owner_id, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)

        with tenant_session(tenant_id) as db:
            auth_service.revoke_device(
                db, tenant_id=tenant_id, device_id=signed_in.device_id, by_user_id=owner_id
            )
        with tenant_session(tenant_id) as db:
            live = db.execute(
                select(RefreshToken).where(RefreshToken.revoked_at.is_(None))
            ).scalars().all()
        assert live == []


class TestDeviceAssertions:
    def test_valid_assertion_passes(self, device_keypair):
        private, der = device_keypair()
        now = int(time.time())
        body = b'{"a":1}'
        signature = _sign(
            private, method="POST", path="/v1/x", body=body, timestamp=now, nonce="n1"
        )
        security.verify_device_assertion(
            der,
            signature,
            method="POST",
            path="/v1/x",
            body=body,
            timestamp=now,
            nonce="n1",
        )

    @pytest.mark.parametrize(
        ("field", "changed"),
        [("method", "GET"), ("path", "/v1/y"), ("body", b'{"a":2}'), ("nonce", "n2")],
    )
    def test_assertion_is_bound_to_the_exact_request(
        self, device_keypair, field: str, changed
    ):
        """An assertion captured from one request must not work on another.

        This is why method, path and a body hash are all inside the signed payload.
        """
        private, der = device_keypair()
        now = int(time.time())
        original = {
            "method": "POST",
            "path": "/v1/x",
            "body": b'{"a":1}',
            "timestamp": now,
            "nonce": "n1",
        }
        signature = _sign(private, **original)
        tampered = {**original, field: changed}
        with pytest.raises(security.DeviceAssertionError):
            security.verify_device_assertion(der, signature, **tampered)

    def test_stale_assertion_is_rejected(self, device_keypair):
        private, der = device_keypair()
        old = int(time.time()) - (security.ASSERTION_SKEW_S + 60)
        signature = _sign(
            private, method="POST", path="/v1/x", body=b"", timestamp=old, nonce="n1"
        )
        with pytest.raises(security.DeviceAssertionError, match="window"):
            security.verify_device_assertion(
                der,
                signature,
                method="POST",
                path="/v1/x",
                body=b"",
                timestamp=old,
                nonce="n1",
            )

    def test_another_devices_key_cannot_sign(self, device_keypair):
        private_one, _ = device_keypair()
        _, der_two = device_keypair()
        now = int(time.time())
        signature = _sign(
            private_one, method="POST", path="/v1/x", body=b"", timestamp=now, nonce="n1"
        )
        with pytest.raises(security.DeviceAssertionError, match="signature invalid"):
            security.verify_device_assertion(
                der_two,
                signature,
                method="POST",
                path="/v1/x",
                body=b"",
                timestamp=now,
                nonce="n1",
            )


class TestRefreshRotation:
    def test_refresh_rotates_and_the_old_token_stops_working(
        self, settings, make_shop, device_keypair
    ):
        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)

        with tenant_session(tenant_id) as db:
            access, new_refresh = auth_service.refresh_tokens(
                db, settings, tenant_id=tenant_id, raw_refresh=signed_in.refresh_token
            )
        assert new_refresh != signed_in.refresh_token
        assert security.decode_access_token(access, settings.jwt_secret).tenant_id == tenant_id

        # The new one works.
        with tenant_session(tenant_id) as db:
            auth_service.refresh_tokens(
                db, settings, tenant_id=tenant_id, raw_refresh=new_refresh
            )

    def test_reusing_a_rotated_token_burns_the_whole_family(
        self, settings, make_shop, device_keypair
    ):
        """Reuse means the token leaked.

        Refusing only that one call would leave the thief's copy usable, so the entire
        family is revoked and the legitimate device has to sign in again. That is the
        right trade: an inconvenience against a live session in someone else's hands.
        """
        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)

        with tenant_session(tenant_id) as db:
            _, second = auth_service.refresh_tokens(
                db, settings, tenant_id=tenant_id, raw_refresh=signed_in.refresh_token
            )

        # Replay the first (already rotated) token.
        with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
            auth_service.refresh_tokens(
                db, settings, tenant_id=tenant_id, raw_refresh=signed_in.refresh_token
            )
        assert exc_info.value.details["reason"] == "token_reuse_detected"

        # And the honest device's current token is now dead too.
        with pytest.raises(AppError), tenant_session(tenant_id) as db:
            auth_service.refresh_tokens(
                db, settings, tenant_id=tenant_id, raw_refresh=second
            )

    def test_expired_refresh_is_refused(self, settings, make_shop, device_keypair):
        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)

        with tenant_session(tenant_id) as db:
            db.execute(
                text("UPDATE refresh_token SET expires_at = :past"),
                {"past": dt.datetime.now(dt.UTC) - dt.timedelta(days=1)},
            )
        with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
            auth_service.refresh_tokens(
                db, settings, tenant_id=tenant_id, raw_refresh=signed_in.refresh_token
            )
        assert exc_info.value.details["reason"] == "refresh_expired"

    def test_refresh_token_from_another_shop_is_invisible(
        self, settings, make_shop, device_keypair
    ):
        """RLS makes a cross-tenant refresh attempt a plain "invalid token"."""
        _, _, phone_a = make_shop("A")
        tenant_b, _, _ = make_shop("B")
        _, der = device_keypair()
        signed_in_a = _sign_in(settings, phone_a, der)

        with pytest.raises(AppError) as exc_info, tenant_session(tenant_b) as db:
            auth_service.refresh_tokens(
                db, settings, tenant_id=tenant_b, raw_refresh=signed_in_a.refresh_token
            )
        assert exc_info.value.code == ErrorCode.AUTH_INVALID


class TestPin:
    def test_set_and_verify(self, settings, make_shop, device_keypair):
        tenant_id, owner_id, phone = make_shop()
        _, der = device_keypair()
        _sign_in(settings, phone, der)

        with tenant_session(tenant_id) as db:
            auth_service.set_pin(db, tenant_id=tenant_id, user_id=owner_id, pin="123456")
        with tenant_session(tenant_id) as db:
            assert (
                auth_service.verify_pin_for_user(
                    db, tenant_id=tenant_id, user_id=owner_id, pin="123456"
                )
                is True
            )
        with tenant_session(tenant_id) as db:
            assert (
                auth_service.verify_pin_for_user(
                    db, tenant_id=tenant_id, user_id=owner_id, pin="654321"
                )
                is False
            )

    def test_pin_is_not_stored_in_plaintext(self, settings, make_shop):
        tenant_id, owner_id, _ = make_shop()
        with tenant_session(tenant_id) as db:
            auth_service.set_pin(db, tenant_id=tenant_id, user_id=owner_id, pin="135790")
        with tenant_session(tenant_id) as db:
            stored = db.execute(text("SELECT pin_hash FROM app_user")).scalar_one()
        assert "135790" not in stored
        assert stored.startswith("$argon2")

    @pytest.mark.parametrize("bad", ["12", "abcdef", "1234567890"])
    def test_weak_or_malformed_pins_are_refused(self, settings, make_shop, bad: str):
        tenant_id, owner_id, _ = make_shop()
        with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
            auth_service.set_pin(db, tenant_id=tenant_id, user_id=owner_id, pin=bad)
        assert exc_info.value.code == ErrorCode.VALIDATION_FAILED


class TestSharedDevice:
    def test_shared_device_session_starts_without_a_reauth_stamp(
        self, settings, make_shop, device_keypair
    ):
        """Decision D1: the counter device is shared, so possession is not authority.

        A PERSONAL device gets a re-auth stamp from the OTP itself. A SHARED one does
        not, so a helper must enter a PIN before anything above a lookup.
        """
        _, _, phone = make_shop()
        _, der = device_keypair()
        result = _sign_in(settings, phone, der, kind=DeviceKind.SHARED)
        claims = security.decode_access_token(result.access_token, settings.jwt_secret)
        assert claims.reauth_at is None

        with tenant_session(result.tenant_id) as db:
            device = db.get(Device, (result.tenant_id, result.device_id))
            assert device is not None
            assert device.kind == DeviceKind.SHARED


class TestAuditChain:
    def test_sign_in_is_audited_and_the_chain_verifies(
        self, settings, make_shop, device_keypair
    ):
        from bahisaathi.audit import service as audit

        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        _sign_in(settings, phone, der)

        with tenant_session(tenant_id) as db:
            actions = db.execute(
                text("SELECT action FROM audit_log ORDER BY seq")
            ).scalars().all()
            ok, bad_seq = audit.verify_chain(db, tenant_id)
        assert "OTP_VERIFIED" in actions
        assert "DEVICE_REGISTERED" in actions
        assert ok is True and bad_seq is None

    def test_tampering_breaks_the_chain(self, settings, make_shop, admin_session):
        """The chain's purpose: an alteration made outside the app is detectable.

        The app role has no UPDATE grant, so this tampers as the owner role — which is
        the threat the hash chain exists for, since an attacker with database access
        would not be using the app's credentials.
        """
        from bahisaathi.audit import service as audit

        tenant_id, _, _ = make_shop()
        admin_session.execute(
            text("UPDATE audit_log SET action = 'TAMPERED' WHERE tenant_id = :t"),
            {"t": tenant_id},
        )
        admin_session.commit()

        with tenant_session(tenant_id) as db:
            ok, bad_seq = audit.verify_chain(db, tenant_id)
        assert ok is False
        assert bad_seq == 1
