"""Configuration. Nothing secret is defaulted to a usable value in production."""

from __future__ import annotations

import base64
from functools import lru_cache

from pydantic import field_validator
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_prefix="BAHI_", env_file=".env", extra="ignore"
    )

    environment: str = "dev"  # dev | test | production

    # Migrations run as the owner; the app runs as a role that cannot bypass RLS.
    database_url: str = "postgresql+psycopg://postgres@127.0.0.1:5433/bahisaathi"
    app_database_url: str = (
        "postgresql+psycopg://bahisaathi_app:app@127.0.0.1:5433/bahisaathi"
    )

    jwt_secret: str = "dev-only-change-me"
    blind_index_key_b64: str = base64.b64encode(b"dev-only-blind-index-key-32bytes").decode()

    otp_ttl_s: int = 300
    otp_max_attempts: int = 5
    otp_requests_per_hour_per_phone: int = 5

    # OtpSenderPort implementation. "console" writes the code to the server log and is
    # refused in production: it delivers nothing to a real phone, and a sign-in that
    # looks like it worked but sent no SMS would be exactly the simulated success the
    # project constraints forbid.
    otp_sender: str = "console"

    max_offline_days: int = 14
    reauth_window_s: int = 300

    @field_validator("environment")
    @classmethod
    def _known_environment(cls, v: str) -> str:
        if v not in {"dev", "test", "production"}:
            raise ValueError(f"unknown environment {v!r}")
        return v

    @property
    def blind_index_key(self) -> bytes:
        key = base64.b64decode(self.blind_index_key_b64)
        if len(key) < 32:
            raise ValueError("blind_index_key must be at least 32 bytes")
        return key

    def assert_production_safe(self) -> None:
        """Fail fast rather than run production on development secrets."""
        if self.environment != "production":
            return
        problems: list[str] = []
        if self.jwt_secret == "dev-only-change-me":
            problems.append("BAHI_JWT_SECRET is still the development value")
        if b"dev-only" in base64.b64decode(self.blind_index_key_b64):
            problems.append("BAHI_BLIND_INDEX_KEY_B64 is still the development value")
        if self.otp_sender == "console":
            problems.append(
                "BAHI_OTP_SENDER=console delivers no SMS; configure a real provider"
            )
        if problems:
            raise RuntimeError("unsafe production configuration: " + "; ".join(problems))


@lru_cache
def get_settings() -> Settings:
    return Settings()
