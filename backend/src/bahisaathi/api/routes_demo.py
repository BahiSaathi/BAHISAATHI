"""Demo login (hackathon judges, `docker compose up`): login ID + PIN, no Google, no SMS.

Only when `BAHI_DEMO_LOGIN=true`; otherwise every route here answers 404, and production
refuses to start with it on (`Settings.assert_production_safe`).

It is a different way to *prove who you are*, nothing more. After sign-in the session is
the ordinary one -- a bound device key, short-lived tokens, the same roles, RLS and
policy. The PIN is hashed and checked with the existing attempt limit and lockout; the
login ID is stored only as a keyed blind index, in its own `login:` key space.
"""

from __future__ import annotations

import base64
import re

from fastapi import APIRouter, Depends
from pydantic import Field, field_validator
from sqlalchemy import select
from sqlalchemy.orm import Session

from bahisaathi.api import schemas as s
from bahisaathi.api.deps import get_settings_dep, system_db
from bahisaathi.audit.models import AuditAction
from bahisaathi.auth import service as auth_service
from bahisaathi.auth.models import PhoneDirectory
from bahisaathi.config import Settings
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.security import ACCESS_TOKEN_TTL_S
from bahisaathi.db.session import set_role, set_tenant
from bahisaathi.tenancy import service as shop_service
from bahisaathi.tenancy.models import AppUser

router = APIRouter(prefix="/v1/auth/demo", tags=["auth"])

_LOGIN_RE = re.compile(r"^[a-z0-9_.]{3,32}$")


class _DemoDeviceIn(s.Strict):
    login_id: str = Field(min_length=3, max_length=32)
    pin: str = Field(min_length=4, max_length=6)
    device_public_key_b64: str
    device_kind: str = "PERSONAL"
    model: str | None = None
    os_version: str | None = None
    app_version: str | None = None

    @field_validator("login_id")
    @classmethod
    def _login(cls, value: str) -> str:
        value = value.strip().lower()
        if not _LOGIN_RE.match(value):
            raise ValueError("login_id: 3-32 of a-z, 0-9, _ and .")
        return value

    @field_validator("pin")
    @classmethod
    def _pin(cls, value: str) -> str:
        # Signing in accepts 4-6 digits (PINs chosen earlier); a NEW PIN at sign-up is
        # held to exactly 4 by set_pin -> security.hash_pin (D-064).
        if not value.isdigit():
            raise ValueError("pin must be digits")
        return value

    @field_validator("device_public_key_b64")
    @classmethod
    def _key(cls, value: str) -> str:
        try:
            base64.b64decode(value, validate=True)
        except Exception as exc:
            raise ValueError("device_public_key_b64 is not valid base64") from exc
        return value

    @field_validator("device_kind")
    @classmethod
    def _kind(cls, value: str) -> str:
        if value not in {"PERSONAL", "SHARED"}:
            raise ValueError("device_kind must be PERSONAL or SHARED")
        return value

    @property
    def device_public_key_der(self) -> bytes:
        return base64.b64decode(self.device_public_key_b64)

    @property
    def device_info(self) -> dict[str, str | None]:
        return {"model": self.model, "os_version": self.os_version,
                "app_version": self.app_version}


class DemoSignUpIn(_DemoDeviceIn):
    shop_name: str = Field(min_length=1, max_length=120)
    owner_name: str = Field(min_length=1, max_length=120)


class DemoSignInIn(_DemoDeviceIn):
    pass


def _enabled(settings: Settings) -> None:
    if not settings.demo_login or settings.environment == "production":
        raise AppError(ErrorCode.NOT_FOUND)


def _login_bidx(login_id: str, settings: Settings) -> bytes:
    return security.blind_index(f"login:{login_id}", settings.blind_index_key)


def _out(r: auth_service.SignInResult) -> s.SignInOut:
    return s.SignInOut(
        access_token=r.access_token, refresh_token=r.refresh_token,
        expires_in_s=ACCESS_TOKEN_TTL_S, tenant_id=r.tenant_id, user_id=r.user_id,
        device_id=r.device_id, role=r.role, seq_prefix=r.seq_prefix,
        needs_pin_setup=r.needs_pin_setup,
    )


@router.get("/enabled")
def demo_enabled(settings: Settings = Depends(get_settings_dep)) -> dict[str, bool]:
    """Lets the app show the login-ID form only where it works."""
    return {"enabled": bool(settings.demo_login and settings.environment != "production")}


@router.post("/signup", response_model=s.SignInOut, status_code=201)
def demo_sign_up(
    payload: DemoSignUpIn,
    db: Session = Depends(system_db),
    settings: Settings = Depends(get_settings_dep),
) -> s.SignInOut:
    """New shop + owner, the owner's PIN, and a signed-in session, in one step."""
    _enabled(settings)
    created = shop_service.create_shop_with_owner(
        db, settings, shop_name=payload.shop_name, owner_phone=None,
        owner_name=" ".join(payload.owner_name.split()),
        login_bidx=_login_bidx(payload.login_id, settings),
    )
    auth_service.set_pin(db, tenant_id=created.tenant_id, user_id=created.owner_user_id,
                         pin=payload.pin)
    result = auth_service.issue_google_session(
        db, settings, tenant_id=created.tenant_id, user_id=created.owner_user_id,
        device_public_key_der=payload.device_public_key_der,
        device_kind=payload.device_kind, device_info=payload.device_info,
        action=AuditAction.DEMO_SIGN_IN,
    )
    return _out(result)


@router.post("/signin", response_model=s.SignInOut)
def demo_sign_in(
    payload: DemoSignInIn,
    db: Session = Depends(system_db),
    settings: Settings = Depends(get_settings_dep),
) -> s.SignInOut:
    """Login ID + PIN. A wrong ID and a wrong PIN look the same from outside."""
    _enabled(settings)
    entry = db.execute(
        select(PhoneDirectory).where(
            PhoneDirectory.phone_bidx == _login_bidx(payload.login_id, settings)
        )
    ).scalar_one_or_none()
    if entry is None:
        raise AppError(ErrorCode.PIN_INVALID)
    set_tenant(db, entry.tenant_id)
    user = db.get(AppUser, (entry.tenant_id, entry.user_id))
    if user is None:
        raise AppError(ErrorCode.PIN_INVALID)
    set_role(db, user.role)
    # Counts attempts and locks out exactly like every other PIN check.
    auth_service.verify_pin_for_user(db, tenant_id=entry.tenant_id, user_id=entry.user_id,
                                     pin=payload.pin)
    result = auth_service.issue_google_session(
        db, settings, tenant_id=entry.tenant_id, user_id=entry.user_id,
        device_public_key_der=payload.device_public_key_der,
        device_kind=payload.device_kind, device_info=payload.device_info,
        action=AuditAction.DEMO_SIGN_IN,
    )
    return _out(result)
