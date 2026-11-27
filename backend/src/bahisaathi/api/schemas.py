"""Request and response models.

Money crosses the wire as an integer field named `*_paise`. Quantities cross as a
decimal *string*. Neither is ever a JSON float: JSON numbers decode to IEEE doubles in
most clients, which is exactly the float CLAUDE.md rule 2 bans.
"""

from __future__ import annotations

import base64
import uuid

from pydantic import BaseModel, ConfigDict, Field, field_validator


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid")


class OtpRequestIn(Strict):
    phone: str = Field(min_length=10, max_length=20)


class OtpRequestOut(Strict):
    request_id: uuid.UUID
    expires_in_s: int
    # True only when an SMS actually reached a phone. The console development sender
    # returns False, so the app can say "check the server log" rather than implying a
    # message is on its way.
    delivered_to_phone: bool
    sender: str


class OtpVerifyIn(Strict):
    request_id: uuid.UUID
    code: str = Field(min_length=4, max_length=8)
    phone: str = Field(min_length=10, max_length=20)
    # SubjectPublicKeyInfo DER, base64, NIST P-256, generated in the Android Keystore.
    device_public_key_b64: str
    device_kind: str = "PERSONAL"
    model: str | None = None
    os_version: str | None = None
    app_version: str | None = None

    @field_validator("device_public_key_b64")
    @classmethod
    def _decodable(cls, v: str) -> str:
        try:
            base64.b64decode(v, validate=True)
        except Exception as exc:
            raise ValueError("device_public_key_b64 is not valid base64") from exc
        return v

    @field_validator("device_kind")
    @classmethod
    def _known_kind(cls, v: str) -> str:
        if v not in {"PERSONAL", "SHARED"}:
            raise ValueError("device_kind must be PERSONAL or SHARED")
        return v

    @property
    def device_public_key_der(self) -> bytes:
        return base64.b64decode(self.device_public_key_b64)


class SignInOut(Strict):
    access_token: str
    refresh_token: str
    expires_in_s: int
    tenant_id: uuid.UUID
    user_id: uuid.UUID
    device_id: uuid.UUID
    role: str
    seq_prefix: str
    needs_pin_setup: bool


class RefreshIn(Strict):
    refresh_token: str


class RefreshOut(Strict):
    access_token: str
    refresh_token: str
    expires_in_s: int


class PinSetIn(Strict):
    pin: str = Field(min_length=4, max_length=8)


class PinVerifyIn(Strict):
    pin: str = Field(min_length=4, max_length=8)


class PinVerifyOut(Strict):
    ok: bool
    access_token: str | None = None
    expires_in_s: int | None = None


class CreateShopIn(Strict):
    shop_name: str = Field(min_length=1, max_length=200)
    owner_phone: str = Field(min_length=10, max_length=20)
    owner_name: str = Field(min_length=1, max_length=120)


class CreateShopOut(Strict):
    tenant_id: uuid.UUID
    owner_user_id: uuid.UUID
    # Shown once, never retrievable. Only its hash is kept.
    recovery_code: str


class AddHelperIn(Strict):
    phone: str = Field(min_length=10, max_length=20)
    display_name: str = Field(min_length=1, max_length=120)


class AddHelperOut(Strict):
    user_id: uuid.UUID


class DeviceOut(Strict):
    id: uuid.UUID
    kind: str
    seq_prefix: str
    model: str | None
    last_sync_at: str | None
    revoked_at: str | None
