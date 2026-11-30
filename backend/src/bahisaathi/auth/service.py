"""Sign-in, device binding, token refresh and PIN.

Shape of a sign-in:

    request_otp(phone)      -> no tenant known yet; uses system_session
    verify_otp(...)         -> resolves tenant, binds device, issues tokens
    refresh(...)            -> rotates the refresh token, requires a device assertion

Deliberate choices worth not undoing:

* `request_otp` returns the same shape whether or not the phone is registered, so the
  endpoint cannot be used to find out which numbers belong to shops.
* The OTP code is never stored, only a PBKDF2 hash with a per-request salt.
* Refresh tokens rotate on every use and carry a family id. A *reused* rotated token
  means the token leaked, so the whole family is revoked rather than that one request
  refused — refusing one call while leaving the thief's copy valid would be the wrong
  trade.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import secrets
import uuid
from dataclasses import dataclass
from typing import Any

from sqlalchemy import func, select, text, update
from sqlalchemy.orm import Session

from bahisaathi.audit import service as audit
from bahisaathi.audit.models import AuditAction, Decision
from bahisaathi.auth.google import GoogleClaims
from bahisaathi.auth.models import GoogleIdentity, OtpRequest, PhoneDirectory
from bahisaathi.auth.otp import OtpSenderPort
from bahisaathi.config import Settings, get_settings
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.db.base import SCHEMA, utcnow
from bahisaathi.db.session import set_role, set_tenant
from bahisaathi.tenancy.models import (
    AppUser,
    Device,
    DeviceKind,
    RefreshToken,
    Role,
    Shop,
    UserStatus,
)

__all__ = [
    "REFRESH_TTL_DAYS",
    "GoogleSignInResult",
    "OtpRequested",
    "SignInResult",
    "google_sign_in",
    "issue_google_session",
    "link_google_identity",
    "refresh_tokens",
    "request_otp",
    "revoke_device",
    "set_pin",
    "verify_otp",
    "verify_pin_for_user",
]

REFRESH_TTL_DAYS = 60
# A lost renewal response (owner decision D-055, F7.2): the token just replaced may be
# re-presented once, from its own device, within this window, while its replacement is
# still unused. Anything else that re-presents a replaced token is treated as theft.
REFRESH_REUSE_GRACE_S = 60


def offline_limit_exceeded(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    device_id: uuid.UUID,
    as_of: dt.datetime | None = None,
) -> tuple[bool, int]:
    """Has this device gone longer than the shop's `max_offline_days` without contact?

    (F7.3, D-056.) Contact = a successful sign-in or token renewal, recorded in
    `device.last_sync_at` by the DATABASE clock; a device that has never renewed counts
    from when it was registered. The limit is exceeded when
    `now() - last contact > max_offline_days x 24 h` -- exactly at the limit is still
    allowed. Both sides of the comparison are database time, so neither the phone's
    clock nor the app server's can move it. `as_of` exists for boundary tests only.
    Returns (exceeded, max_offline_days).
    """
    row = session.execute(
        text(
            "SELECT (COALESCE(CAST(:as_of AS timestamptz), now()) "
            "        - COALESCE(d.last_sync_at, d.created_at)) "
            "       > make_interval(days => s.max_offline_days), s.max_offline_days "
            f"FROM {SCHEMA}.device d JOIN {SCHEMA}.shop s ON s.id = d.tenant_id "
            "WHERE d.tenant_id = :t AND d.id = :d"
        ),
        {"t": tenant_id, "d": device_id, "as_of": as_of},
    ).one_or_none()
    if row is None:
        return True, 0
    return bool(row[0]), int(row[1])


@dataclass(frozen=True, slots=True)
class OtpRequested:
    request_id: uuid.UUID
    expires_in_s: int
    # Honest about whether an SMS actually went to a phone. The API surfaces this so
    # the app can tell a developer "check the server log" instead of "check your SMS".
    delivered_to_phone: bool
    sender: str


@dataclass(frozen=True, slots=True)
class SignInResult:
    access_token: str
    refresh_token: str
    tenant_id: uuid.UUID
    user_id: uuid.UUID
    device_id: uuid.UUID
    role: str
    seq_prefix: str
    needs_pin_setup: bool


@dataclass(frozen=True, slots=True)
class GoogleSignInResult:
    session: SignInResult | None
    signup_required: bool


def _hash_token(raw: str) -> bytes:
    return hashlib.sha256(raw.encode("utf-8")).digest()


def _persist_then_fail(session: Session, error: AppError) -> None:
    """Commit the work done so far, then raise.

    Security counters and revocations must survive the failure they describe. The
    session wrappers roll back on exception, so an increment or a revocation written
    just before `raise` would be discarded — which silently removes the protection:

    * a wrong-OTP counter that rolls back makes a six-digit code unlimited-retry;
    * a token-family revocation that rolls back detects theft and then does nothing
      about it.

    Both were caught by the test suite rather than reasoned about, which is the
    argument for having the tests assert on persisted state and not just on the
    exception. Committing here leaves an empty transaction for the wrapper's rollback,
    so the state stands and the caller still sees the error.
    """
    session.commit()
    raise error


# ------------------------------------------------------------------ OTP


def request_otp(
    session: Session,
    settings: Settings,
    sender: OtpSenderPort,
    *,
    phone: str,
    purpose: str = "SIGN_IN",
    ip: str | None = None,
) -> OtpRequested:
    """Issue a sign-in code. Runs with no tenant set."""
    try:
        normalised = security.normalise_phone(phone)
    except ValueError as exc:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "phone"}) from exc

    bidx = security.blind_index(normalised, settings.blind_index_key)
    now = utcnow()
    window_start = now - dt.timedelta(hours=1)

    recent = session.execute(
        select(func.count())
        .select_from(OtpRequest)
        .where(OtpRequest.phone_bidx == bidx, OtpRequest.created_at >= window_start)
    ).scalar_one()
    if recent >= settings.otp_requests_per_hour_per_phone:
        raise AppError(
            ErrorCode.OTP_RATE_LIMITED, details={"retry_after_s": settings.otp_ttl_s}
        )

    code = security.generate_otp_code()
    salt = secrets.token_bytes(16)
    request = OtpRequest(
        id=uuid7(),
        phone_bidx=bidx,
        code_salt=salt,
        code_hash=security.hash_otp_code(code, salt),
        max_attempts=settings.otp_max_attempts,
        expires_at=now + dt.timedelta(seconds=settings.otp_ttl_s),
        sender=sender.name,
        purpose=purpose,
        ip_hash=hashlib.sha256(ip.encode()).digest() if ip else None,
        requests_in_window=recent + 1,
    )

    # Send before persisting the row, so a provider failure does not consume one of the
    # caller's five hourly attempts.
    result = sender.send(normalised, code, purpose=purpose)
    request.delivery_ref = result.delivery_ref
    session.add(request)
    session.flush()

    return OtpRequested(
        request_id=request.id,
        expires_in_s=settings.otp_ttl_s,
        delivered_to_phone=result.delivered_to_phone,
        sender=result.sender,
    )


def verify_otp(
    session: Session,
    settings: Settings,
    *,
    request_id: uuid.UUID,
    code: str,
    phone: str,
    device_public_key_der: bytes,
    device_info: dict[str, str | None] | None = None,
    device_kind: str = DeviceKind.PERSONAL,
) -> SignInResult:
    """Verify a code, bind the device and issue tokens.

    The session arrives with no tenant set; the tenant is discovered here and applied
    with `set_tenant` before any tenant-scoped table is touched.

    `with_for_update=True` below closes the concurrent counterpart to the sequential
    replay protection `consumed_at` already gives: two simultaneous requests for the
    same `request_id` could otherwise both read `consumed_at IS NULL` before either
    wrote it, and both pass verification -- two device-binding/token-issuance flows
    from one code. The lock makes the second request's read block until the first
    request's transaction ends, and on unblocking it sees the *committed* row, not
    its original snapshot -- so it correctly finds `consumed_at` already set (or the
    attempt counter already incremented, for a wrong-code race) and takes the
    existing "already handled" branch rather than proceeding. This table is
    deliberately outside RLS and tenant scoping (no tenant is known yet), which this
    lock does not change -- it locks a row by its own primary key, same as the
    unlocked `session.get()` it replaces.
    """
    normalised = security.normalise_phone(phone)
    bidx = security.blind_index(normalised, settings.blind_index_key)

    request = session.get(OtpRequest, request_id, with_for_update=True)
    if request is None or request.phone_bidx != bidx:
        raise AppError(ErrorCode.OTP_INVALID)
    if request.consumed_at is not None:
        raise AppError(ErrorCode.OTP_EXPIRED)
    if request.expires_at <= utcnow():
        raise AppError(ErrorCode.OTP_EXPIRED)
    # Checked before verifying, so a wrong-code loop cannot brute force six digits.
    if request.attempts >= request.max_attempts:
        raise AppError(ErrorCode.OTP_ATTEMPTS_EXCEEDED)

    if not security.verify_otp_code(code, request.code_salt, request.code_hash):
        request.attempts += 1
        session.flush()
        # Must outlive the error: a counter that rolls back is no limit at all.
        _persist_then_fail(
            session,
            AppError(
                ErrorCode.OTP_INVALID,
                details={
                    "attempts_left": max(0, request.max_attempts - request.attempts)
                },
            ),
        )

    directory = session.execute(
        select(PhoneDirectory).where(PhoneDirectory.phone_bidx == bidx)
    ).scalar_one_or_none()
    if directory is None:
        # A correct code for a number that belongs to no shop. Consume the request so
        # it cannot be retried, and give the generic error: confirming "no such user"
        # here would undo the enumeration protection in request_otp. The consumption
        # has to persist, or the code stays live.
        request.consumed_at = utcnow()
        session.flush()
        _persist_then_fail(session, AppError(ErrorCode.OTP_INVALID))

    request.consumed_at = utcnow()
    session.flush()

    set_tenant(session, directory.tenant_id)

    user = session.get(AppUser, (directory.tenant_id, directory.user_id))
    if user is None or user.status != UserStatus.ACTIVE:
        raise AppError(ErrorCode.FORBIDDEN, details={"reason": "user_not_active"})

    security.load_device_public_key(device_public_key_der)  # validates P-256
    device = _bind_device(
        session,
        tenant_id=directory.tenant_id,
        user=user,
        public_key_der=device_public_key_der,
        device_info=device_info or {},
        kind=device_kind,
    )

    access, refresh_raw = _issue_token_pair(
        session,
        settings,
        tenant_id=directory.tenant_id,
        user=user,
        device=device,
        # Verifying an OTP starts the session inside its re-auth window only for
        # someone who has no PIN yet. Once there is a PIN, the OTP proves only that this
        # phone receives the SMS -- which anyone holding the owner's phone can do -- so
        # owner-only actions still need the PIN (F7.4 review HIGH-2, owner decision).
        # A SHARED counter device never gets the window.
        reauth_at=(
            int(utcnow().timestamp())
            if device.kind == DeviceKind.PERSONAL and user.pin_hash is None
            else None
        ),
        family_id=uuid7(),
        generation=1,
    )

    audit.record(
        session,
        tenant_id=directory.tenant_id,
        action=AuditAction.OTP_VERIFIED,
        channel="APP",
        actor_user_id=user.id,
        actor_device_id=device.id,
        target_type="device",
        target_id=str(device.id),
        detail={"sender": request.sender, "device_kind": device.kind},
    )

    return SignInResult(
        access_token=access,
        refresh_token=refresh_raw,
        tenant_id=directory.tenant_id,
        user_id=user.id,
        device_id=device.id,
        role=user.role,
        seq_prefix=device.seq_prefix,
        needs_pin_setup=user.pin_hash is None,
    )


# ------------------------------------------------------ Google sign-in


def _email_bidx(claims: GoogleClaims, settings: Settings) -> bytes:
    email = claims.normalised_email
    if "@" not in email or len(email) > 320:
        raise AppError(ErrorCode.GOOGLE_TOKEN_INVALID)
    return security.blind_index(email, settings.blind_index_key)


def link_google_identity(
    session: Session,
    settings: Settings,
    *,
    tenant_id: uuid.UUID,
    user_id: uuid.UUID,
    claims: GoogleClaims,
) -> None:
    """Link a verified Google account to exactly one existing app user."""
    bidx = _email_bidx(claims, settings)
    by_sub = session.execute(
        select(GoogleIdentity).where(GoogleIdentity.google_sub == claims.sub).with_for_update()
    ).scalar_one_or_none()
    if by_sub is not None:
        if by_sub.tenant_id != tenant_id or by_sub.user_id != user_id:
            raise AppError(ErrorCode.GOOGLE_ACCOUNT_ALREADY_LINKED)
        return

    by_email = session.execute(
        select(GoogleIdentity).where(GoogleIdentity.email_bidx == bidx).with_for_update()
    ).scalar_one_or_none()
    if by_email is not None:
        if by_email.tenant_id != tenant_id or by_email.user_id != user_id:
            raise AppError(ErrorCode.GOOGLE_ACCOUNT_ALREADY_LINKED)
        if by_email.google_sub not in (None, claims.sub):
            raise AppError(ErrorCode.GOOGLE_ACCOUNT_ALREADY_LINKED)
        by_email.google_sub = claims.sub
    else:
        session.add(
            GoogleIdentity(
                id=uuid7(),
                google_sub=claims.sub,
                email_bidx=bidx,
                tenant_id=tenant_id,
                user_id=user_id,
            )
        )
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.GOOGLE_ACCOUNT_LINKED,
        actor_user_id=user_id,
        target_type="app_user",
        target_id=str(user_id),
    )
    session.flush()


def issue_google_session(
    session: Session,
    settings: Settings,
    *,
    tenant_id: uuid.UUID,
    user_id: uuid.UUID,
    device_public_key_der: bytes,
    device_kind: str,
    device_info: dict[str, str | None],
    action: str = AuditAction.GOOGLE_SIGN_IN,
) -> SignInResult:
    """Bind the device and issue the normal app session for a Google identity (or,
    with `action=DEMO_SIGN_IN`, a demo login ID already checked against its PIN)."""
    set_tenant(session, tenant_id)
    user = session.get(AppUser, (tenant_id, user_id))
    if user is None or user.status != UserStatus.ACTIVE:
        raise AppError(ErrorCode.AUTH_INVALID)
    set_role(session, user.role)
    security.load_device_public_key(device_public_key_der)
    device = _bind_device(
        session,
        tenant_id=tenant_id,
        user=user,
        public_key_der=device_public_key_der,
        device_info=device_info,
        kind=device_kind,
    )
    access, refresh_raw = _issue_token_pair(
        session,
        settings,
        tenant_id=tenant_id,
        user=user,
        device=device,
        reauth_at=(
            int(utcnow().timestamp())
            if device.kind == DeviceKind.PERSONAL and user.pin_hash is None
            else None
        ),
        family_id=uuid7(),
        generation=1,
    )
    audit.record(
        session,
        tenant_id=tenant_id,
        action=action,
        actor_user_id=user.id,
        actor_device_id=device.id,
        target_type="device",
        target_id=str(device.id),
        detail={"device_kind": device.kind},
    )
    return SignInResult(
        access_token=access,
        refresh_token=refresh_raw,
        tenant_id=tenant_id,
        user_id=user.id,
        device_id=device.id,
        role=user.role,
        seq_prefix=device.seq_prefix,
        needs_pin_setup=user.pin_hash is None,
    )


def google_sign_in(
    session: Session,
    settings: Settings,
    *,
    claims: GoogleClaims,
    device_public_key_der: bytes,
    device_kind: str,
    device_info: dict[str, str | None],
) -> GoogleSignInResult:
    """Sign in a linked user or bind an owner-created email invitation.

    An unknown verified Google account gets no shop token. It may only proceed through
    the separate create-shop flow, which creates a new tenant owned by that identity.
    """
    row = session.execute(
        select(GoogleIdentity)
        .where(GoogleIdentity.google_sub == claims.sub)
        .with_for_update()
    ).scalar_one_or_none()
    if row is None:
        bidx = _email_bidx(claims, settings)
        row = session.execute(
            select(GoogleIdentity)
            .where(GoogleIdentity.email_bidx == bidx)
            .with_for_update()
        ).scalar_one_or_none()
        if row is None:
            return GoogleSignInResult(session=None, signup_required=True)
        if row.google_sub not in (None, claims.sub):
            raise AppError(ErrorCode.GOOGLE_ACCOUNT_ALREADY_LINKED)
        row.google_sub = claims.sub
        session.flush()
    result = issue_google_session(
        session,
        settings,
        tenant_id=row.tenant_id,
        user_id=row.user_id,
        device_public_key_der=device_public_key_der,
        device_kind=device_kind,
        device_info=device_info,
    )
    return GoogleSignInResult(session=result, signup_required=False)


def claim_google_owner(
    session: Session,
    settings: Settings,
    *,
    claims: GoogleClaims,
    phone: str,
    recovery_code: str,
    device_public_key_der: bytes,
    device_kind: str,
    device_info: dict[str, str | None],
) -> tuple[SignInResult, str]:
    """Claim a legacy owner account with its recovery code, then rotate that code."""
    try:
        phone_bidx = security.blind_index(
            security.normalise_phone(phone), settings.blind_index_key
        )
    except ValueError:
        raise AppError(ErrorCode.GOOGLE_ACCOUNT_NOT_LINKED) from None
    directory = session.execute(
        select(PhoneDirectory).where(PhoneDirectory.phone_bidx == phone_bidx)
    ).scalar_one_or_none()
    if directory is None:
        raise AppError(ErrorCode.GOOGLE_ACCOUNT_NOT_LINKED)
    set_tenant(session, directory.tenant_id)
    user = session.get(
        AppUser, (directory.tenant_id, directory.user_id), with_for_update=True
    )
    shop = session.get(Shop, directory.tenant_id, with_for_update=True)
    if (
        user is None
        or user.role != Role.OWNER
        or user.status != UserStatus.ACTIVE
        or shop is None
        or shop.recovery_hash is None
        or shop.recovery_salt is None
    ):
        raise AppError(ErrorCode.GOOGLE_ACCOUNT_NOT_LINKED)
    set_role(session, Role.OWNER)

    now = utcnow()
    if user.recovery_locked_until is not None:
        if user.recovery_locked_until > now:
            raise AppError(
                ErrorCode.PIN_LOCKED,
                details={"reason": "recovery_locked", "retry_after_s": max(
                    0, int((user.recovery_locked_until - now).total_seconds())
                )},
            )
        user.recovery_locked_until = None
        user.recovery_fail_count = 0
    if not security.verify_recovery_code(
        recovery_code, shop.recovery_salt, shop.recovery_hash
    ):
        user.recovery_fail_count += 1
        if user.recovery_fail_count >= settings.recovery_max_attempts:
            user.recovery_locked_until = now + dt.timedelta(
                seconds=settings.recovery_lockout_duration_s
            )
        session.flush()
        audit.record(
            session,
            tenant_id=directory.tenant_id,
            action=AuditAction.PIN_FAILED,
            decision=Decision.DENY,
            deny_reason="recovery_code_mismatch",
            actor_user_id=user.id,
        )
        _persist_then_fail(session, AppError(ErrorCode.GOOGLE_ACCOUNT_NOT_LINKED))

    link_google_identity(
        session,
        settings,
        tenant_id=directory.tenant_id,
        user_id=user.id,
        claims=claims,
    )
    user.recovery_fail_count = 0
    user.recovery_locked_until = None
    from bahisaathi.tenancy.service import set_recovery_code

    replacement_code = security.generate_recovery_code()
    set_recovery_code(shop, replacement_code)
    session.flush()
    result = issue_google_session(
        session,
        settings,
        tenant_id=directory.tenant_id,
        user_id=user.id,
        device_public_key_der=device_public_key_der,
        device_kind=device_kind,
        device_info=device_info,
    )
    return result, replacement_code


# --------------------------------------------------------------- devices


def _next_seq_prefix(session: Session, tenant_id: uuid.UUID) -> str:
    """Allocate an unused A-Z bill-number prefix for this shop.

    Prefixes stop two offline devices minting the same bill number. Twenty-six is far
    more than the three profiles a shop has, but a device re-registered after a factory
    reset consumes one, so exhaustion is reported rather than wrapping around and
    producing duplicates.
    """
    used = set(
        session.execute(
            select(Device.seq_prefix).where(Device.tenant_id == tenant_id)
        ).scalars()
    )
    for letter in "ABCDEFGHIJKLMNOPQRSTUVWXYZ":
        if letter not in used:
            return letter
    raise AppError(
        ErrorCode.VALIDATION_FAILED, details={"reason": "no_device_prefix_available"}
    )


def _bind_device(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    user: AppUser,
    public_key_der: bytes,
    device_info: dict[str, str | None],
    kind: str,
) -> Device:
    """Register a device, or re-activate the same physical device.

    Matching on the public key means re-installing the app on the same phone reuses the
    row and its bill-number prefix. A revoked device signing in again is deliberately
    refused rather than quietly re-activated: the owner removed it on purpose.
    """
    existing = session.execute(
        select(Device).where(
            Device.tenant_id == tenant_id, Device.public_key_der == public_key_der
        )
    ).scalar_one_or_none()

    if existing is not None:
        if existing.revoked_at is not None:
            raise AppError(ErrorCode.DEVICE_REVOKED)
        existing.user_id = user.id
        existing.model = device_info.get("model") or existing.model
        existing.os_version = device_info.get("os_version") or existing.os_version
        existing.app_version = device_info.get("app_version") or existing.app_version
        # A fresh OTP sign-in is contact: it restarts the offline clock (F7.3).
        existing.last_sync_at = func.now()
        session.flush()
        return existing

    device = Device(
        tenant_id=tenant_id,
        id=uuid7(),
        user_id=user.id,
        public_key_der=public_key_der,
        seq_prefix=_next_seq_prefix(session, tenant_id),
        kind=kind,
        model=device_info.get("model"),
        os_version=device_info.get("os_version"),
        app_version=device_info.get("app_version"),
        last_sync_at=func.now(),
    )
    session.add(device)
    session.flush()
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.DEVICE_REGISTERED,
        actor_user_id=user.id,
        actor_device_id=device.id,
        target_type="device",
        target_id=str(device.id),
        detail={"seq_prefix": device.seq_prefix, "kind": kind},
    )
    return device


def revoke_device(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    device_id: uuid.UUID,
    by_user_id: uuid.UUID,
) -> None:
    """Owner-only. Revokes the device and every refresh token it holds."""
    device = session.get(Device, (tenant_id, device_id))
    if device is None:
        raise AppError(ErrorCode.NOT_FOUND)
    now = utcnow()
    device.revoked_at = now
    device.revoked_by_user_id = by_user_id
    session.execute(
        update(RefreshToken)
        .where(
            RefreshToken.tenant_id == tenant_id,
            RefreshToken.device_id == device_id,
            RefreshToken.revoked_at.is_(None),
        )
        .values(revoked_at=now)
    )
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.DEVICE_REVOKED,
        actor_user_id=by_user_id,
        target_type="device",
        target_id=str(device_id),
    )
    session.flush()


# ---------------------------------------------------------------- tokens


def _issue_token_pair(
    session: Session,
    settings: Settings,
    *,
    tenant_id: uuid.UUID,
    user: AppUser,
    device: Device,
    reauth_at: int | None,
    family_id: uuid.UUID,
    generation: int,
) -> tuple[str, str]:
    raw_refresh = secrets.token_urlsafe(48)
    session.add(
        RefreshToken(
            tenant_id=tenant_id,
            id=uuid7(),
            device_id=device.id,
            user_id=user.id,
            token_hash=_hash_token(raw_refresh),
            family_id=family_id,
            generation=generation,
            expires_at=utcnow() + dt.timedelta(days=REFRESH_TTL_DAYS),
        )
    )
    session.flush()
    access = security.issue_access_token(
        security.AccessClaims(
            tenant_id=tenant_id,
            user_id=user.id,
            device_id=device.id,
            role=user.role,
            reauth_at=reauth_at,
        ),
        settings.jwt_secret,
    )
    return access, raw_refresh


def refresh_tokens(
    session: Session,
    settings: Settings,
    *,
    tenant_id: uuid.UUID,
    raw_refresh: str,
    device_id: uuid.UUID,
) -> tuple[str, str]:
    """Rotate a refresh token. The caller must already have verified the device assertion.

    `device_id` is the device whose signature the caller verified. A token is only ever
    renewed by the device it was issued to; one presented by any other device has leaked,
    and the whole family is revoked (F7.2, D-055).

    **Lost renewal response (D-055).** If this token was already replaced, but the
    replacement has never been used, was issued within `REFRESH_REUSE_GRACE_S`, and this
    is the same device, the phone most likely never received the replacement: the unused
    replacement is revoked and a fresh pair is issued, once (the fresh pair takes the
    next generation, so the replaced token's replacement can never qualify again). Every
    other re-presentation of a replaced token is theft, as before.

    The session must arrive scoped to `tenant_id`, which the caller takes from the
    presented token.

    `SELECT ... FOR UPDATE` below closes a real race: two concurrent requests
    presenting the same not-yet-rotated token could otherwise both read
    `rotated_at IS NULL` before either wrote it, and both rotate -- two divergent
    live chains from one token, defeating the reuse detection this function exists
    to provide. Under READ COMMITTED, `FOR UPDATE` makes the second request's read
    block until the first request's transaction ends; when it unblocks, it re-reads
    the row's *latest committed* state rather than the snapshot it would otherwise
    have seen -- so the second request correctly observes whatever the first one
    just committed (rotated, or revoked-as-a-family) before this function's own
    checks run. Every check below, and the eventual write, happen while this
    transaction holds that lock, so nothing else can touch this exact row until we
    commit or roll back. Only one row is ever locked here, so there is no lock-
    ordering concern between concurrent calls.

    An atomic conditional `UPDATE ... WHERE rotated_at IS NULL RETURNING ...` would
    also be race-free, but was rejected: it cannot, in one statement, also check
    revocation and expiry *before* deciding whether to flip `rotated_at`, which
    would mean either accepting a window where an expired/revoked token could still
    be marked rotated, or decomposing it back into multiple statements -- at which
    point it has the same shape as this fix without the benefit. `FOR UPDATE` keeps
    every existing check and branch exactly as it was; only the initial read changed.
    """
    token = session.execute(
        select(RefreshToken).where(
            RefreshToken.tenant_id == tenant_id,
            RefreshToken.token_hash == _hash_token(raw_refresh),
        )
    ).scalar_one_or_none()
    if token is None:
        raise AppError(ErrorCode.AUTH_INVALID)
    # Lock the WHOLE family, in one fixed order (generation), before deciding anything:
    # renewal, the lost-response grace and theft revocation all touch several rows of a
    # family, and taking them in one order means two of them can never deadlock
    # (independent review, F7.2). Then re-read this token's latest committed state.
    session.execute(
        select(RefreshToken.id)
        .where(
            RefreshToken.tenant_id == tenant_id,
            RefreshToken.family_id == token.family_id,
        )
        .order_by(RefreshToken.generation, RefreshToken.id)
        .with_for_update()
    ).all()
    session.refresh(token)

    own_device = (
        session.get(Device, (tenant_id, token.device_id))
        if token.device_id == device_id
        else None
    )
    if own_device is not None and own_device.revoked_at is None:
        # Presented by its own live device. The offline limit is decided FIRST -- before
        # revocation, reuse or expiry -- so a phone past `max_offline_days` always hears
        # `offline_limit_exceeded`, which is what lets the app keep its device key: also
        # when its refresh token has meanwhile expired, or when it retries after the
        # refusal's response was lost and the family is already revoked (F7.3 review).
        # Every other refusal keeps its own order and response below.
        exceeded, max_days = offline_limit_exceeded(
            session, tenant_id=tenant_id, device_id=own_device.id
        )
        if exceeded:
            # Gone longer than the shop allows without contact: only a fresh OTP
            # sign-in may continue (D-056). The family is revoked and that is
            # committed, so retries, a lost-response grace or a stolen copy of any
            # token in it cannot continue either; a refusal never touches
            # `last_sync_at`, so trying again cannot extend anything.
            _revoke_family(session, token, reason="offline_limit_exceeded")
            _persist_then_fail(
                session,
                AppError(
                    ErrorCode.AUTH_INVALID,
                    details={"reason": "offline_limit_exceeded", "days": max_days},
                ),
            )

    if token.revoked_at is not None:
        raise AppError(ErrorCode.AUTH_INVALID)

    if token.device_id != device_id:
        # Signed by a different device than the one this token belongs to: it leaked.
        _revoke_family(
            session,
            token,
            reason="token_presented_by_another_device",
            presented_by=device_id,
        )
        _persist_then_fail(
            session,
            AppError(ErrorCode.AUTH_INVALID, details={"reason": "device_mismatch"}),
        )

    grace_from: RefreshToken | None = None
    if token.rotated_at is not None:
        replacement = session.execute(
            select(RefreshToken)
            .where(
                RefreshToken.tenant_id == tenant_id,
                RefreshToken.family_id == token.family_id,
                RefreshToken.generation == token.generation + 1,
            )
            .with_for_update()
        ).scalar_one_or_none()
        if (
            replacement is not None
            and replacement.rotated_at is None
            and replacement.revoked_at is None
            and replacement.device_id == token.device_id
            and utcnow() - token.rotated_at <= dt.timedelta(seconds=REFRESH_REUSE_GRACE_S)
        ):
            grace_from = replacement

    if token.rotated_at is not None and grace_from is None:
        # This token was already exchanged. Someone is using an old copy, which means
        # it leaked. Burn the whole family rather than refusing just this call.
        session.execute(
            update(RefreshToken)
            .where(
                RefreshToken.tenant_id == tenant_id,
                RefreshToken.family_id == token.family_id,
                RefreshToken.revoked_at.is_(None),
            )
            .values(revoked_at=utcnow())
        )
        audit.record(
            session,
            tenant_id=tenant_id,
            action=AuditAction.REFRESH_REUSE_DETECTED,
            decision=Decision.DENY,
            deny_reason="rotated_token_reused",
            actor_user_id=token.user_id,
            actor_device_id=token.device_id,
            target_type="refresh_family",
            target_id=str(token.family_id),
        )
        # The revocation is the whole response to detected theft, so it must persist
        # even though this request fails.
        _persist_then_fail(
            session,
            AppError(ErrorCode.AUTH_INVALID, details={"reason": "token_reuse_detected"}),
        )

    if token.expires_at <= utcnow():
        raise AppError(ErrorCode.AUTH_INVALID, details={"reason": "refresh_expired"})

    device = session.get(Device, (tenant_id, token.device_id))
    if device is None:
        raise AppError(ErrorCode.DEVICE_UNKNOWN)
    if device.revoked_at is not None:
        raise AppError(ErrorCode.DEVICE_REVOKED)

    user = session.get(AppUser, (tenant_id, token.user_id))
    if user is None or user.status != UserStatus.ACTIVE:
        raise AppError(ErrorCode.FORBIDDEN, details={"reason": "user_not_active"})
    if device.user_id != token.user_id:
        # The device now belongs to someone else (a profile switch on a shared counter
        # phone). Renewing would silently bring the token's original user back -- with
        # their permissions and no PIN. The session ends instead (F7.2 review).
        raise AppError(ErrorCode.AUTH_INVALID, details={"reason": "device_user_changed"})

    # Contact recorded by the database clock (F7.3), only after every check passed.
    device.last_sync_at = func.now()
    grace_detail: dict[str, Any] = {}
    if grace_from is not None:
        # The replacement the phone never received is discarded, so it cannot be used by
        # anyone who did receive it; the fresh pair skips its generation.
        grace_from.revoked_at = utcnow()
        generation = grace_from.generation + 1
        grace_detail = {
            "revoked_replacement_id": str(grace_from.id),
            "revoked_replacement_generation": grace_from.generation,
            "age_s": int((utcnow() - token.rotated_at).total_seconds()),
        }
    else:
        token.rotated_at = utcnow()
        generation = token.generation + 1
    access, new_raw = _issue_token_pair(
        session,
        settings,
        tenant_id=tenant_id,
        user=user,
        device=device,
        reauth_at=None,  # a refresh is not an authentication event
        family_id=token.family_id,
        generation=generation,
    )
    audit.record(
        session,
        tenant_id=tenant_id,
        action=(
            AuditAction.REFRESH_GRACE_REISSUED
            if grace_from is not None
            else AuditAction.TOKEN_REFRESHED
        ),
        actor_user_id=user.id,
        actor_device_id=device.id,
        detail={"generation": generation, **grace_detail},
    )
    return access, new_raw


def _revoke_family(
    session: Session,
    token: RefreshToken,
    *,
    reason: str,
    presented_by: uuid.UUID | None = None,
) -> None:
    """Revoke every live token of this token's family and audit why (theft)."""
    session.execute(
        update(RefreshToken)
        .where(
            RefreshToken.tenant_id == token.tenant_id,
            RefreshToken.family_id == token.family_id,
            RefreshToken.revoked_at.is_(None),
        )
        .values(revoked_at=utcnow())
    )
    audit.record(
        session,
        tenant_id=token.tenant_id,
        action=AuditAction.REFRESH_REUSE_DETECTED,
        decision=Decision.DENY,
        deny_reason=reason,
        actor_user_id=token.user_id,
        actor_device_id=token.device_id,
        target_type="refresh_family",
        target_id=str(token.family_id),
        detail={"presented_by_device_id": str(presented_by)} if presented_by else None,
    )


# ------------------------------------------------------------------- PIN


def set_pin(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    user_id: uuid.UUID,
    pin: str,
    current_pin: str | None = None,
) -> None:
    """Set this person's PIN. The first one needs nothing more; replacing one needs the
    current PIN, checked with the same attempt counting and lockout as any PIN check
    (F7.4 review MEDIUM-1, owner decision) -- otherwise a phone left unlocked could
    simply choose a new PIN and pass every PIN check after it."""
    user = session.get(AppUser, (tenant_id, user_id))
    if user is None:
        raise AppError(ErrorCode.NOT_FOUND)
    if user.pin_hash is not None:
        if current_pin:
            verify_pin_for_user(session, tenant_id=tenant_id, user_id=user_id, pin=current_pin)
        elif not _pin_reset_ready(user):
            raise AppError(ErrorCode.PIN_INVALID, details={"reason": "current_pin_required"})
    # Whichever way it was allowed, a new PIN ends any pending reset and lockout.
    user.pin_reset_requested_at = None
    user.pin_fail_count = 0
    user.pin_locked_until = None
    try:
        user.pin_hash = security.hash_pin(pin)
    except ValueError as exc:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "pin"}) from exc
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.PIN_SET,
        actor_user_id=user_id,
        target_type="app_user",
        target_id=str(user_id),
    )
    session.flush()


def reset_pin_with_recovery_code(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    user_id: uuid.UUID,
    recovery_code: str,
    new_pin: str,
) -> None:
    """The owner forgot the PIN: the shop's recovery code sets a new one (F7.4, owner
    decision). Wrong codes count against the same attempts and lockout as wrong PINs, so
    the code cannot be guessed faster than a PIN. The new PIN is not itself a PIN check:
    the app verifies it next, as for any PIN."""
    user = session.get(AppUser, (tenant_id, user_id), with_for_update=True)
    if user is None:
        raise AppError(ErrorCode.NOT_FOUND)
    if user.role != Role.OWNER:
        raise AppError(ErrorCode.FORBIDDEN, details={"required_role": Role.OWNER})
    shop = session.get(Shop, tenant_id)
    if shop is None or shop.recovery_hash is None or shop.recovery_salt is None:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"reason": "no_recovery_code"})

    # The code has its own counter (re-review, owner decision): wrong PINs -- including a
    # helper's on a counter phone -- can never stop the owner recovering.
    now = utcnow()
    if user.recovery_locked_until is not None:
        if user.recovery_locked_until > now:
            raise AppError(
                ErrorCode.PIN_LOCKED,
                details={
                    "reason": "recovery_locked",
                    "locked_until": user.recovery_locked_until.isoformat(),
                    "retry_after_s": max(
                        0, int((user.recovery_locked_until - now).total_seconds())
                    ),
                },
            )
        user.recovery_locked_until = None
        user.recovery_fail_count = 0

    if not security.verify_recovery_code(
        recovery_code, shop.recovery_salt, shop.recovery_hash
    ):
        settings = get_settings()
        user.recovery_fail_count += 1
        if user.recovery_fail_count >= settings.recovery_max_attempts:
            user.recovery_locked_until = now + dt.timedelta(
                seconds=settings.recovery_lockout_duration_s
            )
        session.flush()
        audit.record(
            session,
            tenant_id=tenant_id,
            action=AuditAction.PIN_FAILED,
            decision=Decision.DENY,
            deny_reason="recovery_code_mismatch",
            actor_user_id=user_id,
        )
        # The counter must outlive the error, as for a wrong PIN.
        _persist_then_fail(
            session,
            AppError(ErrorCode.PIN_INVALID, details={"reason": "recovery_code_invalid"}),
        )

    try:
        user.pin_hash = security.hash_pin(new_pin)
    except ValueError as exc:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "new_pin"}) from exc
    user.pin_fail_count = 0
    user.pin_locked_until = None
    user.recovery_fail_count = 0
    user.recovery_locked_until = None
    user.pin_reset_requested_at = None
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.PIN_RESET,
        actor_user_id=user_id,
        target_type="app_user",
        target_id=str(user_id),
    )
    session.flush()


def _pin_reset_ready(user: AppUser) -> bool:
    requested = user.pin_reset_requested_at
    wait = dt.timedelta(seconds=get_settings().pin_reset_wait_s)
    return requested is not None and utcnow() - requested >= wait


def pin_reset_state(user: AppUser) -> dict[str, Any] | None:
    """A pending no-code PIN reset, as every phone of the shop is shown it."""
    if user.pin_reset_requested_at is None:
        return None
    wait = dt.timedelta(seconds=get_settings().pin_reset_wait_s)
    return {
        "user_id": str(user.id),
        "requested_at": user.pin_reset_requested_at.isoformat(),
        "effective_at": (user.pin_reset_requested_at + wait).isoformat(),
        "ready": _pin_reset_ready(user),
    }


def request_pin_reset(
    session: Session, *, tenant_id: uuid.UUID, user_id: uuid.UUID, device_id: uuid.UUID
) -> dict[str, Any]:
    """The owner has forgotten the PIN and has no recovery code (re-review, owner
    decision): after a 24-hour wait, visible on every phone of the shop and cancellable by
    the owner from any of them, a new PIN can be set without the old one. Asking again
    does not restart the wait. The wait is the protection: anyone holding the owner's
    phone can ask, and everyone sees it for a day."""
    user = session.get(AppUser, (tenant_id, user_id), with_for_update=True)
    if user is None:
        raise AppError(ErrorCode.NOT_FOUND)
    if user.role != Role.OWNER:
        raise AppError(ErrorCode.FORBIDDEN, details={"required_role": Role.OWNER})
    if user.pin_hash is None:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"reason": "no_pin_set"})
    if user.pin_reset_requested_at is None:
        user.pin_reset_requested_at = utcnow()
        audit.record(
            session,
            tenant_id=tenant_id,
            action=AuditAction.PIN_RESET_REQUESTED,
            actor_user_id=user_id,
            actor_device_id=device_id,
            target_type="app_user",
            target_id=str(user_id),
        )
        session.flush()
    state = pin_reset_state(user)
    assert state is not None
    return state


def cancel_pin_reset(
    session: Session, *, tenant_id: uuid.UUID, user_id: uuid.UUID, device_id: uuid.UUID
) -> None:
    """The owner, from any phone, stops a pending reset they did not ask for."""
    user = session.get(AppUser, (tenant_id, user_id), with_for_update=True)
    if user is None:
        raise AppError(ErrorCode.NOT_FOUND)
    if user.role != Role.OWNER:
        raise AppError(ErrorCode.FORBIDDEN, details={"required_role": Role.OWNER})
    if user.pin_reset_requested_at is None:
        return
    user.pin_reset_requested_at = None
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.PIN_RESET_CANCELLED,
        actor_user_id=user_id,
        actor_device_id=device_id,
        target_type="app_user",
        target_id=str(user_id),
    )
    session.flush()


def check_switch_pin(
    session: Session, *, tenant_id: uuid.UUID, device: Device, target: AppUser, pin: str
) -> None:
    """A profile switch on a SHARED counter phone: the target's PIN, with wrong attempts
    counted against THIS PHONE, never the target's account (re-review MEDIUM-A, owner
    decision) -- so nobody at the counter can lock the owner out of their own PIN."""
    settings = get_settings()
    now = utcnow()
    if device.switch_locked_until is not None:
        if device.switch_locked_until > now:
            raise AppError(
                ErrorCode.PIN_LOCKED,
                details={
                    "reason": "switch_locked",
                    "locked_until": device.switch_locked_until.isoformat(),
                    "retry_after_s": max(
                        0, int((device.switch_locked_until - now).total_seconds())
                    ),
                },
            )
        device.switch_locked_until = None
        device.switch_fail_count = 0
    if target.pin_hash is not None and security.verify_pin(target.pin_hash, pin):
        device.switch_fail_count = 0
        return
    device.switch_fail_count += 1
    if device.switch_fail_count >= settings.switch_max_attempts:
        device.switch_locked_until = now + dt.timedelta(
            seconds=settings.switch_lockout_duration_s
        )
    session.flush()
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.PIN_FAILED,
        decision=Decision.DENY,
        deny_reason="profile_switch_mismatch",
        actor_user_id=device.user_id,
        actor_device_id=device.id,
        target_type="app_user",
        target_id=str(target.id),
    )
    _persist_then_fail(session, AppError(ErrorCode.PIN_INVALID))


def new_recovery_code(session: Session, *, tenant_id: uuid.UUID, user_id: uuid.UUID) -> str:
    """A fresh recovery code for the owner, replacing the old one (which stops working).
    Returned once; only its hash is kept. The route requires the owner and a fresh PIN."""
    from bahisaathi.tenancy.service import set_recovery_code  # local: import cycle

    shop = session.get(Shop, tenant_id)
    if shop is None:
        raise AppError(ErrorCode.NOT_FOUND)
    code = security.generate_recovery_code()
    set_recovery_code(shop, code)
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.RECOVERY_CODE_CREATED,
        actor_user_id=user_id,
        target_type="shop",
        target_id=str(tenant_id),
    )
    session.flush()
    return code


def verify_pin_for_user(
    session: Session, *, tenant_id: uuid.UUID, user_id: uuid.UUID, pin: str
) -> bool:
    """Verify a PIN, now with OTP's own attempt-limit-and-lockout shape (Finding F2).

    `with_for_update=True` closes the same race `verify_otp`'s lock closes for the
    OTP counter: without it, two concurrent requests presenting the same wrong PIN
    could both read `pin_fail_count` before either wrote its increment back, and
    both commit an increment computed from the same stale value -- losing one of
    the two increments, so a sustained brute-force loop could run past
    `pin_max_attempts` without the stored count ever reaching the threshold that
    locks it. The lock makes the second request's read block until the first
    request's transaction ends, so it observes the first request's committed
    count (or lock), not its own stale snapshot, before deciding what to do.

    On success this still returns `True`, unchanged. Every failure path -- wrong
    PIN or locked out -- now raises `AppError` instead of returning `False`,
    exactly mirroring `verify_otp`: there the wrong-code branch raises
    `OTP_INVALID` via `_persist_then_fail` rather than returning a sentinel, for
    the same reason it does here -- the attempt count (and any lock it triggers)
    must survive the raised error, and a plain `return False` gives the caller no
    occasion to use `_persist_then_fail` at all.
    """
    user = session.get(AppUser, (tenant_id, user_id), with_for_update=True)
    if user is None or user.pin_hash is None:
        raise AppError(ErrorCode.NOT_FOUND)

    now = utcnow()
    if user.pin_locked_until is not None:
        if user.pin_locked_until > now:
            # Refused before the PIN is even compared, so a locked account never
            # leaks whether the PIN offered this time would have been correct.
            raise AppError(
                ErrorCode.PIN_LOCKED,
                details={
                    "locked_until": user.pin_locked_until.isoformat(),
                    "retry_after_s": max(
                        0, int((user.pin_locked_until - now).total_seconds())
                    ),
                },
            )
        # The lockout window has passed. A fresh start, not an eternal
        # half-locked state.
        user.pin_locked_until = None
        user.pin_fail_count = 0

    if not security.verify_pin(user.pin_hash, pin):
        settings = get_settings()
        user.pin_fail_count += 1
        if user.pin_fail_count >= settings.pin_max_attempts:
            user.pin_locked_until = now + dt.timedelta(
                seconds=settings.pin_lockout_duration_s
            )
        session.flush()
        audit.record(
            session,
            tenant_id=tenant_id,
            action=AuditAction.PIN_FAILED,
            decision=Decision.DENY,
            deny_reason="pin_mismatch",
            actor_user_id=user_id,
        )
        # Must outlive the error: a counter that rolls back is no limit at all,
        # same as the OTP counter in verify_otp's wrong-code branch.
        _persist_then_fail(session, AppError(ErrorCode.PIN_INVALID))

    user.pin_fail_count = 0
    user.pin_locked_until = None
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.PIN_VERIFIED,
        decision=Decision.ALLOW,
        deny_reason=None,
        actor_user_id=user_id,
    )
    session.flush()
    return True


def ensure_owner(role: str) -> None:
    if role != Role.OWNER:
        raise AppError(ErrorCode.FORBIDDEN, details={"required_role": Role.OWNER})
