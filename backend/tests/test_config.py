"""Pure, offline tests for config.py's placeholder detection and production guard.

No database. Every test builds its own `Settings` instance with explicit values --
explicit constructor kwargs outrank the real root `.env` in pydantic-settings'
precedence order, so this suite is unaffected by whatever that file actually contains.
"""

from __future__ import annotations

import base64

import pytest

from bahisaathi.config import Settings, _looks_like_unfilled_placeholder

# A valid, non-placeholder blind-index key: 32 bytes, base64 encoded. Fixed rather
# than randomly generated so the test is deterministic -- its only job is to decode
# to >= 32 bytes and not trip the placeholder check.
_REAL_BLIND_INDEX_KEY = base64.b64encode(b"0123456789abcdef0123456789abcdef").decode()


def _settings(**overrides: object) -> Settings:
    defaults: dict[str, object] = {
        "environment": "production",
        "jwt_secret": "a-real-looking-random-secret-value-abc123xyz987",
        "blind_index_key_b64": _REAL_BLIND_INDEX_KEY,
        "google_client_ids": "test-client.apps.googleusercontent.com",
        "google_client_id": "",
    }
    defaults.update(overrides)
    return Settings(**defaults)


class TestLooksLikeUnfilledPlaceholder:
    @pytest.mark.parametrize(
        "value",
        [
            "",
            "YOUR_GENERATED_JWT_SECRET",
            "YOUR_GENERATED_BASE64_KEY",
            "CHANGE_ME",
            "dev-only-change-me",
            "CHANGE_ME_APP_PASSWORD",
            "please-generate-a-real-value",
            "TODO-fill-this-in",
            "PLACEHOLDER",
            "xxx",
        ],
    )
    def test_recognised_placeholders(self, value: str) -> None:
        assert _looks_like_unfilled_placeholder(value) is True

    @pytest.mark.parametrize(
        "value",
        [
            "a-real-looking-random-secret-value-abc123xyz987",
            _REAL_BLIND_INDEX_KEY,
            "xK9mP2vQ8rT5wY1nL4jH7sD0fG3bN6cE",
        ],
    )
    def test_real_looking_values_pass(self, value: str) -> None:
        assert _looks_like_unfilled_placeholder(value) is False


class TestAssertProductionSafe:
    def test_singular_google_client_id_environment_name_is_supported(
        self, monkeypatch
    ) -> None:
        monkeypatch.delenv("BAHI_GOOGLE_CLIENT_IDS", raising=False)
        monkeypatch.setenv("BAHI_GOOGLE_CLIENT_ID", "web-client.apps.googleusercontent.com")
        assert Settings(_env_file=None).google_client_id_set == frozenset(
            {"web-client.apps.googleusercontent.com"}
        )

    def test_fully_configured_production_settings_pass(self) -> None:
        _settings().assert_production_safe()  # must not raise

    def test_non_production_environment_is_never_checked(self) -> None:
        """Dev keeps its own placeholders without this guard firing -- it is a
        production gate, not a general validator."""
        Settings(
            environment="dev",
            jwt_secret="YOUR_GENERATED_JWT_SECRET",
            blind_index_key_b64="YOUR_GENERATED_BASE64_KEY",
        ).assert_production_safe()  # must not raise

    def test_unfilled_jwt_secret_is_refused(self) -> None:
        with pytest.raises(RuntimeError, match="BAHI_JWT_SECRET"):
            _settings(jwt_secret="YOUR_GENERATED_JWT_SECRET").assert_production_safe()

    def test_legacy_dev_default_jwt_secret_is_still_refused(self) -> None:
        with pytest.raises(RuntimeError, match="BAHI_JWT_SECRET"):
            _settings(jwt_secret="dev-only-change-me").assert_production_safe()

    def test_unfilled_blind_index_key_is_refused_without_crashing(self) -> None:
        """The actual bug found during the hosted-Supabase review: this used to reach
        `base64.b64decode()` on a non-base64 placeholder and raise a raw
        `binascii.Error` instead of a clear configuration message."""
        with pytest.raises(
            RuntimeError, match="BAHI_BLIND_INDEX_KEY_B64"
        ) as exc_info:
            _settings(
                blind_index_key_b64="YOUR_GENERATED_BASE64_KEY"
            ).assert_production_safe()
        assert "binascii" not in str(exc_info.value).lower()

    def test_legacy_dev_default_blind_index_key_is_still_refused(self) -> None:
        dev_key = base64.b64encode(b"dev-only-blind-index-key-32bytes").decode()
        with pytest.raises(RuntimeError, match="BAHI_BLIND_INDEX_KEY_B64"):
            _settings(blind_index_key_b64=dev_key).assert_production_safe()

    def test_google_client_ids_required_in_production(self) -> None:
        with pytest.raises(RuntimeError, match="BAHI_GOOGLE_CLIENT_IDS"):
            _settings(google_client_ids="").assert_production_safe()

    def test_multiple_problems_are_all_reported_together(self) -> None:
        with pytest.raises(RuntimeError) as exc_info:
            _settings(
                jwt_secret="YOUR_GENERATED_JWT_SECRET", google_client_ids=""
            ).assert_production_safe()
        message = str(exc_info.value)
        assert "BAHI_JWT_SECRET" in message
        assert "BAHI_GOOGLE_CLIENT_IDS" in message
