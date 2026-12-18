"""Request dependencies: the authenticated caller, and device-assertion checks.

Two rules this file exists to enforce:

* The tenant is taken from the verified token and never from the request. A client
  cannot ask to act on another shop because there is no field in which to ask.
* A bearer token alone cannot write. Mutating requests additionally require a
  signature from the device's hardware-held key over this exact request, so a stolen
  token is not enough.
"""

from __future__ import annotations

import base64
import datetime as dt
import uuid
from collections.abc import Iterator
from dataclasses import dataclass
from zoneinfo import ZoneInfo

from fastapi import Depends, Header, Request
from sqlalchemy.orm import Session

from bahisaathi.config import Settings, get_settings
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.db.base import utcnow
from bahisaathi.db.session import set_role, set_tenant, system_session
from bahisaathi.db.session import tenant_session as _tenant_session
from bahisaathi.tenancy.models import AppUser, AssertionNonce, Device, Role, UserStatus

__all__ = [
    "Caller",
    "CounterScope",
    "counter_scope",
    "current_caller",
    "get_otp_sender",
    "get_settings_dep",
    "require_owner",
    "require_owner_reauth",
    "require_owner_reauth_signed",
    "require_reauth",
    "require_reauth_signed",
    "system_db",
    "verify_request_assertion",
]


_IST = ZoneInfo("Asia/Kolkata")


@dataclass(slots=True)
class Caller:
    tenant_id: uuid.UUID
    user_id: uuid.UUID
    device_id: uuid.UUID
    role: str
    reauth_at: int | None
    session: Session

    @property
    def is_owner(self) -> bool:
        return self.role == Role.OWNER

    def reauth_fresh(self, window_s: int) -> bool:
        if self.reauth_at is None:
            return False
        return (int(utcnow().timestamp()) - self.reauth_at) <= window_s


def get_settings_dep() -> Settings:
    return get_settings()


def get_otp_sender(settings: Settings = Depends(get_settings_dep)):
    """The OtpSenderPort for this request.

    A dependency rather than a module-level singleton so tests can substitute a
    recording sender through FastAPI's override mechanism. The alternative — having
    tests recover the code from its stored hash — would mean brute-forcing PBKDF2,
    and storing the code in a recoverable form just to make testing easier would be a
    real weakness introduced for a test's convenience.
    """
    from bahisaathi.auth.otp import build_otp_sender

    return build_otp_sender(settings.otp_sender, environment=settings.environment)


def system_db() -> Iterator[Session]:
    """A session with no tenant set, for pre-authentication endpoints only."""
    with system_session() as session:
        yield session


def _bearer(authorization: str | None) -> str:
    if not authorization or not authorization.lower().startswith("bearer "):
        raise AppError(ErrorCode.AUTH_REQUIRED)
    return authorization[7:].strip()


def current_caller(
    authorization: str | None = Header(default=None),
    settings: Settings = Depends(get_settings_dep),
) -> Iterator[Caller]:
    """Verify the access token and open a session scoped to its tenant.

    Device and user state are re-checked on every request, not just at sign-in: that is
    what makes remote revocation take effect within the 15-minute access-token lifetime
    rather than whenever the token happens to expire.
    """
    token = _bearer(authorization)
    try:
        claims = security.decode_access_token(token, settings.jwt_secret)
    except security.TokenError as exc:
        raise AppError(ErrorCode.AUTH_INVALID, details={"reason": str(exc)}) from exc

    with _tenant_session(claims.tenant_id) as session:
        device = session.get(Device, (claims.tenant_id, claims.device_id))
        if device is None:
            raise AppError(ErrorCode.DEVICE_UNKNOWN)
        if device.revoked_at is not None:
            raise AppError(ErrorCode.DEVICE_REVOKED)

        user = session.get(AppUser, (claims.tenant_id, claims.user_id))
        if user is None or user.status != UserStatus.ACTIVE:
            raise AppError(ErrorCode.FORBIDDEN, details={"reason": "user_not_active"})
        # The role comes from the database, not the token: a role changed by the owner
        # takes effect immediately instead of waiting for the token to expire.
        if user.role != claims.role:
            claims = security.AccessClaims(
                tenant_id=claims.tenant_id,
                user_id=claims.user_id,
                device_id=claims.device_id,
                role=user.role,
                reauth_at=claims.reauth_at,
            )

        _assert_within_offline_grace(session, device)
        # The verified role, for the database's owner-only rules (F7.4, migration 0012).
        set_role(session, user.role)

        yield Caller(
            tenant_id=claims.tenant_id,
            user_id=claims.user_id,
            device_id=claims.device_id,
            role=user.role,
            reauth_at=claims.reauth_at,
            session=session,
        )


def _assert_within_offline_grace(session: Session, device: Device) -> None:
    """A device that has not synced for too long loses access.

    This is how revocation reaches a device that simply stays offline: it cannot be
    told it was revoked, so instead its own silence expires it. The same rule, by the
    same database clock, as token renewal (`auth.service.offline_limit_exceeded`, F7.3).
    """
    from bahisaathi.auth.service import offline_limit_exceeded

    exceeded, days = offline_limit_exceeded(
        session, tenant_id=device.tenant_id, device_id=device.id
    )
    if exceeded:
        raise AppError(
            ErrorCode.AUTH_INVALID,
            details={"reason": "offline_limit_exceeded", "days": days},
        )


def require_owner(caller: Caller = Depends(current_caller)) -> Caller:
    if not caller.is_owner:
        raise AppError(ErrorCode.FORBIDDEN, details={"required_role": Role.OWNER})
    return caller


@dataclass(frozen=True, slots=True)
class CounterScope:
    """What a list read may show this caller (counter view, owner decision D-053).

    The owner: everything, as asked. A helper: only their own entries, and only today's
    (by the shop's calendar, Asia/Kolkata, on the server's clock) -- whatever dates the
    request asked for.
    """

    actor_user_id: uuid.UUID | None
    date_from: dt.date | None
    date_to: dt.date | None


def counter_scope(
    caller: Caller, date_from: dt.date | None, date_to: dt.date | None
) -> CounterScope:
    if caller.is_owner:
        return CounterScope(None, date_from, date_to)
    today = dt.datetime.now(_IST).date()
    return CounterScope(caller.user_id, today, today)


def require_reauth(
    caller: Caller = Depends(current_caller),
    settings: Settings = Depends(get_settings_dep),
) -> Caller:
    """For actions the spec puts behind a PIN or biometric re-check.

    Reports REAUTH_REQUIRED rather than a generic 403 so the app can prompt for the PIN
    instead of signing the user out.
    """
    if not caller.reauth_fresh(settings.reauth_window_s):
        raise AppError(
            ErrorCode.REAUTH_REQUIRED, details={"window_s": settings.reauth_window_s}
        )
    return caller


def require_owner_reauth(
    caller: Caller = Depends(require_owner),
    settings: Settings = Depends(get_settings_dep),
) -> Caller:
    """Owner only, and the PIN re-entered within the re-check window (F7.4, D-058):
    adding a user and revoking a device. Role first, so a helper hears FORBIDDEN rather
    than being asked for a PIN that could never be enough."""
    return require_reauth(caller, settings)


async def verify_request_assertion(
    request: Request,
    caller: Caller = Depends(current_caller),
    x_device_assertion: str | None = Header(default=None),
    x_device_timestamp: str | None = Header(default=None),
    x_device_nonce: str | None = Header(default=None),
) -> Caller:
    """Require a hardware-signed assertion over this exact request.

    The signature covers method, path and a hash of the body, so an assertion captured
    from one request cannot be replayed against another. The nonce is recorded, which
    closes the replay window that the timestamp check alone only narrows.
    """
    if not (x_device_assertion and x_device_timestamp and x_device_nonce):
        raise AppError(
            ErrorCode.DEVICE_ASSERTION_INVALID, details={"reason": "missing_headers"}
        )
    try:
        timestamp = int(x_device_timestamp)
        signature = base64.b64decode(x_device_assertion)
    except (ValueError, TypeError) as exc:
        raise AppError(
            ErrorCode.DEVICE_ASSERTION_INVALID, details={"reason": "malformed_headers"}
        ) from exc

    if len(x_device_nonce) > 64:
        raise AppError(
            ErrorCode.DEVICE_ASSERTION_INVALID, details={"reason": "nonce_too_long"}
        )

    device = caller.session.get(Device, (caller.tenant_id, caller.device_id))
    if device is None:
        raise AppError(ErrorCode.DEVICE_UNKNOWN)

    body = await request.body()
    try:
        security.verify_device_assertion(
            device.public_key_der,
            signature,
            method=request.method,
            path=request.url.path,
            body=body,
            timestamp=timestamp,
            nonce=x_device_nonce,
        )
    except security.DeviceAssertionError as exc:
        raise AppError(
            ErrorCode.DEVICE_ASSERTION_INVALID, details={"reason": str(exc)}
        ) from exc

    # Single-use: the primary key rejects a second attempt with the same nonce.
    existing = caller.session.get(AssertionNonce, (caller.tenant_id, x_device_nonce))
    if existing is not None:
        raise AppError(
            ErrorCode.DEVICE_ASSERTION_INVALID, details={"reason": "nonce_replayed"}
        )
    caller.session.add(
        AssertionNonce(
            tenant_id=caller.tenant_id, nonce=x_device_nonce, device_id=caller.device_id
        )
    )
    caller.session.flush()
    return caller


def tenant_scoped(session: Session, tenant_id: uuid.UUID) -> None:
    """Re-apply the tenant GUC. Exposed for tests that build sessions by hand."""
    set_tenant(session, tenant_id)


def require_owner_reauth_signed(
    caller: Caller = Depends(verify_request_assertion),
    settings: Settings = Depends(get_settings_dep),
) -> Caller:
    """Owner only, a fresh PIN check, AND a hardware-signed request: adding a user,
    revoking a device, making a recovery code (F7.4 re-review LOW-1). A stolen bearer
    token, even one with a fresh PIN stamp, cannot do these without the phone's key."""
    if not caller.is_owner:
        raise AppError(ErrorCode.FORBIDDEN, details={"required_role": Role.OWNER})
    return require_reauth(caller, settings)


def require_reauth_signed(
    caller: Caller = Depends(verify_request_assertion),
    settings: Settings = Depends(get_settings_dep),
) -> Caller:
    """Anyone, for their own account: a fresh PIN check AND a hardware-signed request.
    Turning fingerprint on (D-065) -- the fingerprint must never be set up with a token
    alone, or without the PIN it stands in for."""
    return require_reauth(caller, settings)
