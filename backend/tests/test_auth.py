"""Sign-in, device binding, refresh rotation and PIN."""

from __future__ import annotations

import datetime as dt
import threading
import time
import traceback

import pytest
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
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
from bahisaathi.db.base import SCHEMA
from bahisaathi.db.session import system_session, tenant_session
from bahisaathi.tenancy.models import Device, DeviceKind, RefreshToken
from tests.factories import owner_session
from tests.factories import sign_assertion as _sign

# Needs a real PostgreSQL -- see conftest.py's `database` fixture (skipped by default;
# opt in with --run-db-tests or BAHI_RUN_DB_TESTS=1).
pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]


def _q(table: str) -> str:
    """Schema-qualify a table name for raw SQL text.

    Every table lives in `bahi`, not `public`; nothing sets `search_path` to include
    it, so an unqualified reference raises "relation does not exist" rather than
    testing anything about the actual table.
    """
    return f"{SCHEMA}.{table}"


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

    def test_expired_otp_is_refused(
        self, settings, make_shop, device_keypair, admin_session
    ) -> None:
        _, _, phone = make_shop()
        _, der = device_keypair()
        sender = RecordingOtpSender()
        with system_session() as db:
            requested = auth_service.request_otp(db, settings, sender, phone=phone)

        admin_session.execute(
            text(f"UPDATE {_q('otp_request')} SET expires_at = :past WHERE id = :id"),
            {
                "past": dt.datetime.now(dt.UTC) - dt.timedelta(seconds=1),
                "id": requested.request_id,
            },
        )
        admin_session.commit()

        with pytest.raises(AppError) as exc_info, system_session() as db:
            auth_service.verify_otp(
                db,
                settings,
                request_id=requested.request_id,
                code=sender.last_code(),
                phone=phone,
                device_public_key_der=der,
            )
        assert exc_info.value.code == ErrorCode.OTP_EXPIRED

    def test_otp_code_is_not_stored_in_plaintext(
        self, settings, make_shop, admin_session
    ) -> None:
        _, _, phone = make_shop()
        sender = RecordingOtpSender()
        with system_session() as db:
            requested = auth_service.request_otp(db, settings, sender, phone=phone)
        code = sender.last_code()

        stored = admin_session.execute(
            text(f"SELECT code_hash FROM {_q('otp_request')} WHERE id = :id"),
            {"id": requested.request_id},
        ).scalar_one()
        raw_stored = bytes(stored)
        assert len(raw_stored) == 32  # PBKDF2-HMAC-SHA256 digest length
        assert raw_stored != code.encode("utf-8")

    def test_concurrent_otp_verification_only_one_succeeds(
        self, settings, make_shop, device_keypair
    ) -> None:
        """The concurrent counterpart to `test_a_code_cannot_be_used_twice`.

        Two threads, two independent sessions/connections, racing the exact same
        valid code for the exact same request. Real PostgreSQL row locking is what
        this test actually exercises -- it would pass trivially and prove nothing
        under a mock or SQLite.
        """
        _, _, phone = make_shop()
        _, der_a = device_keypair()
        _, der_b = device_keypair()
        sender = RecordingOtpSender()
        with system_session() as db:
            requested = auth_service.request_otp(db, settings, sender, phone=phone)
        code = sender.last_code()

        results: dict[str, tuple] = {}
        barrier = threading.Barrier(2)

        def attempt(name: str, der: bytes) -> None:
            try:
                with system_session() as db:
                    barrier.wait(timeout=5)
                    result = auth_service.verify_otp(
                        db,
                        settings,
                        request_id=requested.request_id,
                        code=code,
                        phone=phone,
                        device_public_key_der=der,
                    )
                results[name] = ("success", result)
            except AppError as exc:
                results[name] = ("error", exc.code)
            except Exception:
                # Anything other than AppError (a deadlock, a broken barrier, a
                # connection error) must be surfaced, not lost: a bare `except
                # AppError` would leave `results[name]` unset and report a
                # misleading "did not complete in time" for what is actually an
                # unrelated crash.
                results[name] = ("unexpected", traceback.format_exc())

        t1 = threading.Thread(target=attempt, args=("A", der_a))
        t2 = threading.Thread(target=attempt, args=("B", der_b))
        t1.start()
        t2.start()
        t1.join(timeout=15)
        t2.join(timeout=15)

        outcomes = [results.get("A"), results.get("B")]
        assert all(outcomes), f"a thread did not complete in time: {outcomes}"
        unexpected = [o for o in outcomes if o[0] == "unexpected"]
        assert not unexpected, "unexpected exception in a thread:\n" + "\n".join(
            o[1] for o in unexpected
        )
        successes = [o for o in outcomes if o[0] == "success"]
        errors = [o for o in outcomes if o[0] == "error"]
        assert len(successes) == 1, f"expected exactly one success, got {outcomes}"
        assert len(errors) == 1, f"expected exactly one failure, got {outcomes}"
        assert errors[0][1] == ErrorCode.OTP_EXPIRED, (
            "the loser must see 'already consumed', same as the sequential-reuse case"
        )

        tenant_id = successes[0][1].tenant_id
        with tenant_session(tenant_id) as db:
            token_count = db.execute(
                select(RefreshToken).where(RefreshToken.tenant_id == tenant_id)
            ).scalars().all()
            device_count = db.execute(
                select(Device).where(Device.tenant_id == tenant_id)
            ).scalars().all()
        assert len(token_count) == 1, "only one authentication flow issued a token"
        assert len(device_count) == 1, "only one authentication flow bound a device"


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

        with owner_session(tenant_id) as db:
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

        with owner_session(tenant_id) as db:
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
    """Rotation, theft detection and the one-time lost-response grace (F7.2, D-055).

    The grace replaced the strict rule "any re-presented replaced token burns the family"
    by the owner's decision: a token re-presented once, from its own device, within
    REFRESH_REUSE_GRACE_S, while its replacement is still unused, is a lost renewal
    response, not theft. Every other re-presentation still burns the family -- each of
    those cases keeps its own test below.
    """

    @staticmethod
    def _renew(settings, tenant_id, raw, device_id):
        with tenant_session(tenant_id) as db:
            return auth_service.refresh_tokens(
                db, settings, tenant_id=tenant_id, raw_refresh=raw, device_id=device_id
            )

    @staticmethod
    def _usable(tenant_id):
        """Tokens that could still renew: neither replaced nor revoked."""
        with tenant_session(tenant_id) as db:
            return db.execute(
                select(RefreshToken).where(
                    RefreshToken.tenant_id == tenant_id,
                    RefreshToken.revoked_at.is_(None),
                    RefreshToken.rotated_at.is_(None),
                )
            ).scalars().all()

    @staticmethod
    def _live(tenant_id):
        """Tokens not revoked (a replaced token is not revoked until theft is detected)."""
        with tenant_session(tenant_id) as db:
            return db.execute(
                select(RefreshToken).where(
                    RefreshToken.tenant_id == tenant_id, RefreshToken.revoked_at.is_(None)
                )
            ).scalars().all()

    def _expect_family_burned(self, settings, tenant_id, raw, device_id, reason):
        with pytest.raises(AppError) as exc_info:
            self._renew(settings, tenant_id, raw, device_id)
        assert exc_info.value.code == ErrorCode.AUTH_INVALID
        assert exc_info.value.details["reason"] == reason
        assert self._live(tenant_id) == [], "no token of the family may survive theft"

    def test_refresh_rotates_and_the_new_token_works(
        self, settings, make_shop, device_keypair
    ):
        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)

        access, new_refresh = self._renew(
            settings, tenant_id, signed_in.refresh_token, signed_in.device_id
        )
        assert new_refresh != signed_in.refresh_token
        assert security.decode_access_token(access, settings.jwt_secret).tenant_id == tenant_id
        self._renew(settings, tenant_id, new_refresh, signed_in.device_id)

    def test_a_lost_response_is_reissued_once_and_the_unused_replacement_dies(
        self, settings, make_shop, device_keypair
    ):
        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)
        _, lost = self._renew(
            settings, tenant_id, signed_in.refresh_token, signed_in.device_id
        )

        # The phone never got `lost` and re-presents its old token within the window.
        _, fresh = self._renew(
            settings, tenant_id, signed_in.refresh_token, signed_in.device_id
        )
        assert fresh not in (lost, signed_in.refresh_token)
        with pytest.raises(AppError) as exc_info:  # the response nobody received
            self._renew(settings, tenant_id, lost, signed_in.device_id)
        assert exc_info.value.code == ErrorCode.AUTH_INVALID
        self._renew(settings, tenant_id, fresh, signed_in.device_id)  # the phone carries on
        with tenant_session(tenant_id) as db:
            graced = db.execute(text(
                f"SELECT count(*) FROM {_q('audit_log')} WHERE tenant_id = :t "
                "AND action = 'REFRESH_GRACE_REISSUED'"), {"t": tenant_id}).scalar_one()
        assert graced == 1

    def test_the_grace_is_one_time(self, settings, make_shop, device_keypair):
        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)
        self._renew(settings, tenant_id, signed_in.refresh_token, signed_in.device_id)
        # The lost-response grace, used once:
        self._renew(settings, tenant_id, signed_in.refresh_token, signed_in.device_id)
        self._expect_family_burned(
            settings, tenant_id, signed_in.refresh_token, signed_in.device_id,
            "token_reuse_detected",
        )

    def test_reusing_a_token_whose_replacement_was_used_burns_the_whole_family(
        self, settings, make_shop, device_keypair
    ):
        """The replacement was used, so the phone did receive it: an old copy coming back
        means the token leaked. Refusing only that call would leave the thief's copy
        usable, so the entire family is revoked and the device must sign in again."""
        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)
        _, second = self._renew(
            settings, tenant_id, signed_in.refresh_token, signed_in.device_id
        )
        self._renew(settings, tenant_id, second, signed_in.device_id)  # replacement used
        self._expect_family_burned(
            settings, tenant_id, signed_in.refresh_token, signed_in.device_id,
            "token_reuse_detected",
        )

    def test_reuse_after_the_grace_window_burns_the_whole_family(
        self, settings, make_shop, device_keypair
    ):
        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)
        self._renew(settings, tenant_id, signed_in.refresh_token, signed_in.device_id)
        with tenant_session(tenant_id) as db:
            db.execute(
                text(f"UPDATE {_q('refresh_token')} SET rotated_at = rotated_at - :late "
                     "WHERE rotated_at IS NOT NULL"),
                {"late": dt.timedelta(seconds=auth_service.REFRESH_REUSE_GRACE_S + 1)},
            )
        self._expect_family_burned(
            settings, tenant_id, signed_in.refresh_token, signed_in.device_id,
            "token_reuse_detected",
        )

    def test_a_token_presented_by_another_device_burns_the_family(
        self, settings, make_shop, device_keypair
    ):
        """Previously any enrolled device of the shop could renew another device's token."""
        tenant_id, _, phone = make_shop()
        _, der_a = device_keypair()
        _, der_b = device_keypair()
        phone_a = _sign_in(settings, phone, der_a)
        phone_b = _sign_in(settings, phone, der_b)
        assert phone_a.device_id != phone_b.device_id
        with pytest.raises(AppError) as exc_info:
            self._renew(settings, tenant_id, phone_a.refresh_token, phone_b.device_id)
        assert exc_info.value.details["reason"] == "device_mismatch"
        with pytest.raises(AppError):  # A's own token is dead too
            self._renew(settings, tenant_id, phone_a.refresh_token, phone_a.device_id)
        # B's own session (a different family) is untouched.
        self._renew(settings, tenant_id, phone_b.refresh_token, phone_b.device_id)

    def test_a_replaced_token_from_another_device_gets_no_grace(
        self, settings, make_shop, device_keypair
    ):
        tenant_id, _, phone = make_shop()
        _, der_a = device_keypair()
        _, der_b = device_keypair()
        phone_a = _sign_in(settings, phone, der_a)
        phone_b = _sign_in(settings, phone, der_b)
        self._renew(settings, tenant_id, phone_a.refresh_token, phone_a.device_id)
        with pytest.raises(AppError) as exc_info:
            self._renew(settings, tenant_id, phone_a.refresh_token, phone_b.device_id)
        assert exc_info.value.details["reason"] == "device_mismatch"

    def test_expired_refresh_is_refused(self, settings, make_shop, device_keypair):
        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)

        with tenant_session(tenant_id) as db:
            db.execute(
                text(f"UPDATE {_q('refresh_token')} SET expires_at = :past"),
                {"past": dt.datetime.now(dt.UTC) - dt.timedelta(days=1)},
            )
        with pytest.raises(AppError) as exc_info:
            self._renew(settings, tenant_id, signed_in.refresh_token, signed_in.device_id)
        assert exc_info.value.details["reason"] == "refresh_expired"

    def test_refresh_token_from_another_shop_is_invisible(
        self, settings, make_shop, device_keypair
    ):
        """RLS makes a cross-tenant refresh attempt a plain "invalid token"."""
        _, _, phone_a = make_shop("A")
        tenant_b, _, _ = make_shop("B")
        _, der = device_keypair()
        signed_in_a = _sign_in(settings, phone_a, der)

        with pytest.raises(AppError) as exc_info:
            self._renew(settings, tenant_b, signed_in_a.refresh_token, signed_in_a.device_id)
        assert exc_info.value.code == ErrorCode.AUTH_INVALID

    def test_revoked_refresh_token_cannot_refresh(
        self, settings, make_shop, device_keypair
    ) -> None:
        tenant_id, owner_id, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)

        with owner_session(tenant_id) as db:
            auth_service.revoke_device(
                db, tenant_id=tenant_id, device_id=signed_in.device_id, by_user_id=owner_id
            )

        with pytest.raises(AppError) as exc_info:
            self._renew(settings, tenant_id, signed_in.refresh_token, signed_in.device_id)
        assert exc_info.value.code == ErrorCode.AUTH_INVALID

    def test_two_concurrent_renewals_of_one_token_leave_exactly_one_live_token(
        self, settings, make_shop, device_keypair
    ) -> None:
        """Two threads present the same, still-unreplaced token at the same time.

        `SELECT ... FOR UPDATE` serialises them against real PostgreSQL row locking. The
        second sees a replacement that is unused and seconds old -- exactly the lost-
        response shape -- so it is reissued and the first's replacement revoked. What
        must hold: no error, no divergent chains (exactly one live token), and that one
        live token is the one the later request returned.
        """
        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)

        results: dict[str, tuple] = {}
        barrier = threading.Barrier(2)

        def attempt(name: str) -> None:
            try:
                with tenant_session(tenant_id) as db:
                    barrier.wait(timeout=5)
                    access, new_refresh = auth_service.refresh_tokens(
                        db,
                        settings,
                        tenant_id=tenant_id,
                        raw_refresh=signed_in.refresh_token,
                        device_id=signed_in.device_id,
                    )
                results[name] = ("success", access, new_refresh)
            except AppError as exc:
                results[name] = ("error", exc.code, exc.details)
            except Exception:
                results[name] = ("unexpected", traceback.format_exc())

        t1 = threading.Thread(target=attempt, args=("A",))
        t2 = threading.Thread(target=attempt, args=("B",))
        t1.start()
        t2.start()
        t1.join(timeout=15)
        t2.join(timeout=15)

        outcomes = [results.get("A"), results.get("B")]
        assert all(outcomes), f"a thread did not complete in time: {outcomes}"
        assert not [o for o in outcomes if o[0] != "success"], outcomes
        live = self._usable(tenant_id)
        assert len(live) == 1, "exactly one usable token: no divergent chains"
        returned = {o[2] for o in outcomes}
        live_ok = [
            raw for raw in returned
            if live[0].token_hash == auth_service._hash_token(raw)
        ]
        assert len(live_ok) == 1, "the surviving token is one a request actually returned"


class TestRefreshReviewFixes:
    """Fixes from the independent F7.2 review."""

    _renew = staticmethod(TestRefreshRotation._renew)

    def test_renewal_is_refused_once_the_device_belongs_to_another_user(
        self, settings, make_shop, device_keypair, admin_session
    ):
        from bahisaathi.tenancy import service as shop_service

        tenant_id, owner_id, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)
        with owner_session(tenant_id) as db:
            helper_id = shop_service.add_helper(
                db, settings, tenant_id=tenant_id, by_user_id=owner_id,
                phone="9811100042", display_name="Helper",
            )
        # A profile switch on a shared counter phone moves the device to the helper.
        admin_session.execute(
            text(f"UPDATE {_q('device')} SET user_id = :h WHERE id = :d"),
            {"h": helper_id, "d": signed_in.device_id},
        )
        admin_session.commit()
        with pytest.raises(AppError) as exc_info:
            self._renew(settings, tenant_id, signed_in.refresh_token, signed_in.device_id)
        assert exc_info.value.details["reason"] == "device_user_changed", (
            "renewal must never silently bring the owner back"
        )

    def test_the_grace_path_still_refuses_an_expired_token_and_a_revoked_device(
        self, settings, make_shop, device_keypair
    ):
        tenant_id, owner_id, phone = make_shop()
        _, der = device_keypair()
        signed_in = _sign_in(settings, phone, der)
        self._renew(settings, tenant_id, signed_in.refresh_token, signed_in.device_id)
        with tenant_session(tenant_id) as db:
            db.execute(
                text(f"UPDATE {_q('refresh_token')} SET expires_at = :past "
                     "WHERE generation = 1"),
                {"past": dt.datetime.now(dt.UTC) - dt.timedelta(seconds=1)},
            )
        with pytest.raises(AppError) as exc_info:
            self._renew(settings, tenant_id, signed_in.refresh_token, signed_in.device_id)
        assert exc_info.value.details.get("reason") == "refresh_expired"

        tenant_b, owner_b, phone_b = make_shop("B")
        _, der_b = device_keypair()
        signed_b = _sign_in(settings, phone_b, der_b)
        self._renew(settings, tenant_b, signed_b.refresh_token, signed_b.device_id)
        with owner_session(tenant_b) as db:
            auth_service.revoke_device(
                db, tenant_id=tenant_b, device_id=signed_b.device_id, by_user_id=owner_b
            )
        with pytest.raises(AppError):
            self._renew(settings, tenant_b, signed_b.refresh_token, signed_b.device_id)

    def test_the_audit_records_who_presented_and_what_the_grace_discarded(
        self, settings, make_shop, device_keypair
    ):
        tenant_id, _, phone = make_shop()
        _, der_a = device_keypair()
        _, der_b = device_keypair()
        a = _sign_in(settings, phone, der_a)
        b = _sign_in(settings, phone, der_b)
        self._renew(settings, tenant_id, b.refresh_token, b.device_id)
        self._renew(settings, tenant_id, b.refresh_token, b.device_id)  # grace
        with pytest.raises(AppError):
            self._renew(settings, tenant_id, a.refresh_token, b.device_id)  # mismatch
        with tenant_session(tenant_id) as db:
            rows = dict(db.execute(text(
                f"SELECT action, detail FROM {_q('audit_log')} WHERE tenant_id = :t "
                "AND action IN ('REFRESH_GRACE_REISSUED', 'REFRESH_REUSE_DETECTED')"),
                {"t": tenant_id}).all())
        assert {"revoked_replacement_id", "revoked_replacement_generation", "age_s"} <= set(
            rows["REFRESH_GRACE_REISSUED"])
        assert rows["REFRESH_REUSE_DETECTED"]["presented_by_device_id"] == str(b.device_id)

    def test_a_replaced_token_and_its_replacement_presented_together_do_not_deadlock(
        self, settings, make_shop, device_keypair
    ):
        """T's replacement (r1) was used, so T is always theft; r1's own replacement is
        unused and seconds old, so r1 alone would be a lost-response grace. Whichever runs
        first, locking the whole family in one order means they serialise rather than
        deadlock -- and T's theft leaves no usable token in the family."""
        tenant_id, _, phone = make_shop()
        _, der = device_keypair()
        s = _sign_in(settings, phone, der)
        _, r1 = self._renew(settings, tenant_id, s.refresh_token, s.device_id)
        self._renew(settings, tenant_id, r1, s.device_id)  # r1 used -> both rotated
        barrier = threading.Barrier(2)
        results: dict[str, object] = {}

        def go(name, raw):
            try:
                with tenant_session(tenant_id) as db:
                    barrier.wait(timeout=5)
                    auth_service.refresh_tokens(
                        db, settings, tenant_id=tenant_id, raw_refresh=raw,
                        device_id=s.device_id,
                    )
                results[name] = "success"
            except AppError as exc:
                results[name] = exc.code
            except Exception:
                results[name] = traceback.format_exc()

        threads = [threading.Thread(target=go, args=("T", s.refresh_token)),
                   threading.Thread(target=go, args=("R", r1))]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=20)
        assert results.get("T") == ErrorCode.AUTH_INVALID, results
        assert results.get("R") in ("success", ErrorCode.AUTH_INVALID), results  # no deadlock
        assert TestRefreshRotation._usable(tenant_id) == []


class TestPin:
    def test_set_and_verify(self, settings, make_shop, device_keypair):
        tenant_id, owner_id, phone = make_shop()
        _, der = device_keypair()
        _sign_in(settings, phone, der)

        with tenant_session(tenant_id) as db:
            auth_service.set_pin(db, tenant_id=tenant_id, user_id=owner_id, pin="2468")
        with tenant_session(tenant_id) as db:
            assert (
                auth_service.verify_pin_for_user(
                    db, tenant_id=tenant_id, user_id=owner_id, pin="2468"
                )
                is True
            )
        # Wrong PIN now raises, exactly like verify_otp's wrong-code branch,
        # rather than returning False -- see TestPinLockout below for the
        # attempt-limit-and-lockout behaviour this unlocks.
        with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
            auth_service.verify_pin_for_user(
                db, tenant_id=tenant_id, user_id=owner_id, pin="8642"
            )
        assert exc_info.value.code == ErrorCode.PIN_INVALID

    def test_pin_is_not_stored_in_plaintext(self, settings, make_shop):
        tenant_id, owner_id, _ = make_shop()
        with tenant_session(tenant_id) as db:
            auth_service.set_pin(db, tenant_id=tenant_id, user_id=owner_id, pin="1357")
        with tenant_session(tenant_id) as db:
            stored = db.execute(text(f"SELECT pin_hash FROM {_q('app_user')}")).scalar_one()
        assert "1357" not in stored
        assert stored.startswith("$argon2")

    # A new PIN is exactly 4 digits (owner decision, 18 Dec 2026, D-064).
    @pytest.mark.parametrize("bad", ["12", "abcd", "abcdef", "12345", "123456", "1234567890"])
    def test_weak_or_malformed_pins_are_refused(self, settings, make_shop, bad: str):
        tenant_id, owner_id, _ = make_shop()
        with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
            auth_service.set_pin(db, tenant_id=tenant_id, user_id=owner_id, pin=bad)
        assert exc_info.value.code == ErrorCode.VALIDATION_FAILED

    def test_a_longer_pin_set_before_the_4_digit_rule_still_works(
        self, settings, make_shop, admin_session
    ):
        """Owners who chose a 6-digit PIN earlier are not locked out by the new rule."""
        from bahisaathi.core.security import _ph

        tenant_id, owner_id, _ = make_shop()
        admin_session.execute(
            text(f"UPDATE {_q('app_user')} SET pin_hash = :h WHERE id = :id"),
            {"h": _ph.hash("135790"), "id": owner_id},
        )
        admin_session.commit()
        with tenant_session(tenant_id) as db:
            assert auth_service.verify_pin_for_user(
                db, tenant_id=tenant_id, user_id=owner_id, pin="135790"
            ) is True


class TestPinLockout:
    """Finding F2: PIN verification gets OTP's own attempt-limit-and-lockout shape."""

    def test_wrong_pins_below_threshold_stay_pin_invalid_not_locked(
        self, settings, make_shop
    ) -> None:
        tenant_id, owner_id, _ = make_shop()
        with tenant_session(tenant_id) as db:
            auth_service.set_pin(db, tenant_id=tenant_id, user_id=owner_id, pin="2468")

        for _ in range(settings.pin_max_attempts - 1):
            with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
                auth_service.verify_pin_for_user(
                    db, tenant_id=tenant_id, user_id=owner_id, pin="0000"
                )
            assert exc_info.value.code == ErrorCode.PIN_INVALID

    def test_nth_wrong_pin_locks_and_blocks_a_subsequently_correct_pin(
        self, settings, make_shop
    ) -> None:
        """The Nth wrong PIN reaches the threshold and locks the account. The very
        next attempt is refused as locked even though it uses the *correct* PIN --
        proving the lock actually blocks a login, not just that more wrong guesses
        keep failing.
        """
        tenant_id, owner_id, _ = make_shop()
        with tenant_session(tenant_id) as db:
            auth_service.set_pin(db, tenant_id=tenant_id, user_id=owner_id, pin="2468")

        for _ in range(settings.pin_max_attempts - 1):
            with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
                auth_service.verify_pin_for_user(
                    db, tenant_id=tenant_id, user_id=owner_id, pin="0000"
                )
            assert exc_info.value.code == ErrorCode.PIN_INVALID

        # The Nth wrong attempt is still reported as an ordinary wrong PIN ...
        with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
            auth_service.verify_pin_for_user(
                db, tenant_id=tenant_id, user_id=owner_id, pin="0000"
            )
        assert exc_info.value.code == ErrorCode.PIN_INVALID

        # ... but it already locked the account: the (N+1)th attempt is refused
        # before the PIN is even compared, correct or not.
        with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
            auth_service.verify_pin_for_user(
                db, tenant_id=tenant_id, user_id=owner_id, pin="2468"
            )
        assert exc_info.value.code == ErrorCode.PIN_LOCKED
        assert exc_info.value.details["retry_after_s"] > 0
        assert exc_info.value.details["locked_until"]

    def test_correct_pin_after_lockout_window_passes_succeeds_and_resets(
        self, settings, make_shop, admin_session
    ) -> None:
        tenant_id, owner_id, _ = make_shop()
        with tenant_session(tenant_id) as db:
            auth_service.set_pin(db, tenant_id=tenant_id, user_id=owner_id, pin="2468")

        for _ in range(settings.pin_max_attempts):
            with pytest.raises(AppError), tenant_session(tenant_id) as db:
                auth_service.verify_pin_for_user(
                    db, tenant_id=tenant_id, user_id=owner_id, pin="0000"
                )

        # Confirm it is actually locked before moving the clock.
        with pytest.raises(AppError) as exc_info, tenant_session(tenant_id) as db:
            auth_service.verify_pin_for_user(
                db, tenant_id=tenant_id, user_id=owner_id, pin="2468"
            )
        assert exc_info.value.code == ErrorCode.PIN_LOCKED

        # Same pattern test_expired_otp_is_refused already uses: move the
        # lockout's expiry into the past directly, rather than sleeping for real.
        admin_session.execute(
            text(f"UPDATE {_q('app_user')} SET pin_locked_until = :past WHERE id = :id"),
            {
                "past": dt.datetime.now(dt.UTC) - dt.timedelta(seconds=1),
                "id": owner_id,
            },
        )
        admin_session.commit()

        with tenant_session(tenant_id) as db:
            ok = auth_service.verify_pin_for_user(
                db, tenant_id=tenant_id, user_id=owner_id, pin="2468"
            )
        assert ok is True

        stored = admin_session.execute(
            text(
                f"SELECT pin_fail_count, pin_locked_until FROM {_q('app_user')} "
                "WHERE id = :id"
            ),
            {"id": owner_id},
        ).one()
        assert stored.pin_fail_count == 0
        assert stored.pin_locked_until is None

    def test_success_before_threshold_resets_fail_count(
        self, settings, make_shop, admin_session
    ) -> None:
        """A successful sign-in must not leave failures from an earlier, separate
        sign-in sitting in the counter -- they must not accumulate indefinitely
        across successes.
        """
        tenant_id, owner_id, _ = make_shop()
        with tenant_session(tenant_id) as db:
            auth_service.set_pin(db, tenant_id=tenant_id, user_id=owner_id, pin="2468")

        for _ in range(settings.pin_max_attempts - 1):
            with pytest.raises(AppError), tenant_session(tenant_id) as db:
                auth_service.verify_pin_for_user(
                    db, tenant_id=tenant_id, user_id=owner_id, pin="0000"
                )

        with tenant_session(tenant_id) as db:
            assert (
                auth_service.verify_pin_for_user(
                    db, tenant_id=tenant_id, user_id=owner_id, pin="2468"
                )
                is True
            )

        stored = admin_session.execute(
            text(f"SELECT pin_fail_count FROM {_q('app_user')} WHERE id = :id"),
            {"id": owner_id},
        ).scalar_one()
        assert stored == 0

    def test_concurrent_wrong_pin_attempts_each_increment_the_counter(
        self, settings, make_shop, admin_session
    ) -> None:
        """The concurrent counterpart to the threshold/lock tests above.

        Two threads, two independent sessions, racing the same wrong PIN for the
        same user -- mirroring `test_concurrent_otp_verification_only_one_succeeds`'s
        structure. The row lock `verify_pin_for_user` takes on `AppUser` must
        serialise them, same as `verify_otp`'s lock on `OtpRequest`: the final
        count must reflect exactly two increments, not one lost to both threads
        reading-then-incrementing from the same stale value.
        """
        tenant_id, owner_id, _ = make_shop()
        with tenant_session(tenant_id) as db:
            auth_service.set_pin(db, tenant_id=tenant_id, user_id=owner_id, pin="2468")

        results: dict[str, tuple] = {}
        barrier = threading.Barrier(2)

        def attempt(name: str) -> None:
            try:
                with tenant_session(tenant_id) as db:
                    barrier.wait(timeout=5)
                    auth_service.verify_pin_for_user(
                        db, tenant_id=tenant_id, user_id=owner_id, pin="0000"
                    )
                results[name] = ("success",)
            except AppError as exc:
                results[name] = ("error", exc.code)
            except Exception:
                # Anything other than AppError (a deadlock, a broken barrier, a
                # connection error) must be surfaced, not lost: a bare `except
                # AppError` would leave `results[name]` unset and report a
                # misleading "did not complete in time" for what is actually an
                # unrelated crash.
                results[name] = ("unexpected", traceback.format_exc())

        t1 = threading.Thread(target=attempt, args=("A",))
        t2 = threading.Thread(target=attempt, args=("B",))
        t1.start()
        t2.start()
        t1.join(timeout=15)
        t2.join(timeout=15)

        outcomes = [results.get("A"), results.get("B")]
        assert all(outcomes), f"a thread did not complete in time: {outcomes}"
        unexpected = [o for o in outcomes if o[0] == "unexpected"]
        assert not unexpected, "unexpected exception in a thread:\n" + "\n".join(
            o[1] for o in unexpected
        )
        errors = [o for o in outcomes if o[0] == "error"]
        assert len(errors) == 2, f"expected both wrong attempts to fail, got {outcomes}"
        assert all(code == ErrorCode.PIN_INVALID for _, code in errors)

        stored = admin_session.execute(
            text(f"SELECT pin_fail_count FROM {_q('app_user')} WHERE id = :id"),
            {"id": owner_id},
        ).scalar_one()
        assert stored == 2, (
            f"expected exactly 2 increments from the row lock serialising the "
            f"two racing attempts, got {stored}"
        )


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
                text(f"SELECT action FROM {_q('audit_log')} ORDER BY seq")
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
            text(f"UPDATE {_q('audit_log')} SET action = 'TAMPERED' WHERE tenant_id = :t"),
            {"t": tenant_id},
        )
        admin_session.commit()

        with tenant_session(tenant_id) as db:
            ok, bad_seq = audit.verify_chain(db, tenant_id)
        assert ok is False
        assert bad_seq == 1
