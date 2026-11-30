"""Configuration. Nothing secret is defaulted to a usable value in production."""

from __future__ import annotations

import base64
from functools import lru_cache
from pathlib import Path

from pydantic import SecretStr, field_validator
from pydantic_settings import BaseSettings, SettingsConfigDict

# A relative env_file is resolved against the current working directory, which is
# not the same thing every caller uses: `make` runs from backend/, but nothing stops
# a different invocation running from the repo root. Resolving this from the file's
# own location instead removes that dependency entirely. The owner's .env lives at
# the repo root, three levels up from backend/src/bahisaathi/.
_ENV_FILE = Path(__file__).resolve().parents[3] / ".env"

# Substrings that mark a value as template boilerplate rather than a real generated
# secret -- this project's own .env.example ships "CHANGE_ME" and "YOUR_GENERATED_...".
# A real secret from secrets.token_urlsafe() or random base64 is astronomically
# unlikely to contain any English word, so this is a safety net, not a format rule.
_PLACEHOLDER_MARKERS = ("your_", "change", "generate", "placeholder", "todo", "xxx")


def _looks_like_unfilled_placeholder(value: str) -> bool:
    """Whether `value` still reads like a template rather than a filled-in secret.

    `assert_production_safe()` used to check only for one specific legacy string
    ("dev-only-change-me"), which caught exactly that default and nothing else -- a
    different unfilled placeholder, such as this project's own documented
    "YOUR_GENERATED_JWT_SECRET", passed the check silently. This generalises the
    check instead of adding a second hard-coded literal for every new template value
    anyone happens to write into .env.example in the future.
    """
    lowered = value.lower()
    return not value or any(marker in lowered for marker in _PLACEHOLDER_MARKERS)


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_prefix="BAHI_", env_file=_ENV_FILE, extra="ignore", populate_by_name=True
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

    # Finding F2: PIN verification gets the same attempt-limit-and-lockout shape
    # OTP already has.
    pin_max_attempts: int = 5
    pin_lockout_duration_s: int = 300

    # F7.4 re-review (owner decisions): wrong PINs typed into "switch profile" lock that
    # counter phone's switching, never the target's account; the recovery code has its
    # own counter, so a helper's attempts can never block the owner's recovery; and an
    # owner with no code can reset the PIN by OTP after a visible 24-hour wait.
    switch_max_attempts: int = 5
    switch_lockout_duration_s: int = 900
    recovery_max_attempts: int = 5
    recovery_lockout_duration_s: int = 900
    pin_reset_wait_s: int = 86_400

    # OtpSenderPort implementation. "console" writes the code to the server log and is
    # refused in production: it delivers nothing to a real phone, and a sign-in that
    # looks like it worked but sent no SMS would be exactly the simulated success the
    # project constraints forbid.
    otp_sender: str = "console"

    # Google OAuth client IDs accepted by the backend. The mobile app sends Google's
    # signed ID token; the backend validates its signature and audience before looking
    # up a shop. Client IDs are public identifiers, never client secrets.
    google_client_ids: str = ""
    google_client_id: str = ""

    max_offline_days: int = 14
    reauth_window_s: int = 300

    # ---- Voice V1 (D-057): push-to-talk speech-to-text through this backend.
    # The vendor key lives only here, in the server's environment (rule 11). SecretStr
    # keeps it out of reprs, tracebacks and logs; only the Sarvam adapter reads it, to
    # send it to the vendor. Empty means voice is not configured, and the ticket
    # endpoint then says so (VOICE_NOT_CONFIGURED) instead of pretending (rule 10).
    sarvam_api_key: SecretStr = SecretStr("")
    # Voice V2 (prototype): Gemini turns a transcript into a PROPOSED typed command; it
    # never writes or computes money (rule 1). Key server-side only, sent in a header.
    gemini_api_key: SecretStr = SecretStr("")
    # Spoken replies: Sarvam Bulbul. Uses the Sarvam key unless a separate one is set.
    sarvam_tts_api_key: SecretStr = SecretStr("")
    sarvam_tts_model: str = "bulbul:v3"
    sarvam_tts_speaker: str = ""
    # Fast, non-thinking models first (measured 30 Nov 2026: flash-lite-latest ~2 s);
    # the next is tried only if one is unavailable.
    gemini_models: str = "gemini-flash-lite-latest,gemini-3.1-flash-lite,gemini-3.8-flash"
    sarvam_stt_url: str = "wss://api.sarvam.ai/speech-to-text-realtime/ws"
    sarvam_stt_model: str = "saaras:v4"
    # "balanced" is the vendor default; "fast" lowers partial latency at some cost in
    # accuracy. See docs/VOICE.md for what was measured.
    sarvam_stream_type: str = "balanced"
    voice_ticket_ttl_s: int = 60
    # Hard cap per recording -- 60 s, owner decision of 30 Nov 2026 (raised from the 15 s
    # in ARCHITECTURE section 5). Audio past it is never forwarded or billed.
    voice_max_utterance_s: int = 60
    # Wall-clock time a stream may stay open beyond its audio cap, so a client that
    # stops sending cannot hold a vendor connection open.
    voice_stream_grace_s: float = 10.0
    # Per shop: streams started in any rolling 60 seconds.
    voice_streams_per_minute: int = 12
    # Per shop per Asia/Kolkata day, in seconds of audio -- the cost ceiling. 1800 s is
    # the owner's approved budget (30 Nov 2026).
    voice_daily_seconds_cap: int = 1800
    voice_vendor_connect_timeout_s: float = 5.0
    # How long to wait for the final transcript after the user releases the button.
    voice_final_timeout_s: float = 10.0
    # Hackathon/demo only: sign up and sign in with a login ID + PIN, no Google and no
    # SMS. Off unless set; refused outright in production (assert_production_safe).
    demo_login: bool = False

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

    @property
    def google_client_id_set(self) -> frozenset[str]:
        return frozenset(
            item.strip()
            for item in f"{self.google_client_ids},{self.google_client_id}".split(",")
            if item.strip()
        )

    def assert_production_safe(self) -> None:
        """Fail fast rather than run production on development secrets."""
        if self.environment != "production":
            return
        problems: list[str] = []
        if self.demo_login:
            problems.append("BAHI_DEMO_LOGIN must not be enabled in production")
        if _looks_like_unfilled_placeholder(self.jwt_secret):
            problems.append(
                "BAHI_JWT_SECRET is still a development or unfilled template value"
            )
        if _looks_like_unfilled_placeholder(self.blind_index_key_b64):
            problems.append(
                "BAHI_BLIND_INDEX_KEY_B64 is still a development or unfilled template value"
            )
        elif b"dev-only" in base64.b64decode(self.blind_index_key_b64):
            problems.append("BAHI_BLIND_INDEX_KEY_B64 is still the development value")
        if not self.google_client_id_set:
            problems.append("BAHI_GOOGLE_CLIENT_IDS is required for Google sign-in")
        if problems:
            raise RuntimeError("unsafe production configuration: " + "; ".join(problems))


@lru_cache
def get_settings() -> Settings:
    return Settings()
