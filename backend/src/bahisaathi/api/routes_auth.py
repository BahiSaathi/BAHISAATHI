"""Authentication endpoints."""

from __future__ import annotations

import uuid

from fastapi import APIRouter, Depends, Request
from sqlalchemy import select
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.orm import Session

from bahisaathi.api import schemas as s
from bahisaathi.api.deps import (
    Caller,
    current_caller,
    get_otp_sender,
    get_settings_dep,
    require_owner,
    require_owner_reauth_signed,
    require_reauth_signed,
    system_db,
    verify_request_assertion,
)
from bahisaathi.audit import service as audit
from bahisaathi.audit.models import AuditAction
from bahisaathi.auth import biometric
from bahisaathi.auth import google as google_auth
from bahisaathi.auth import service as auth_service
from bahisaathi.auth.otp import OtpSenderPort
from bahisaathi.config import Settings
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.security import ACCESS_TOKEN_TTL_S
from bahisaathi.db.base import utcnow
from bahisaathi.db.session import tenant_session
from bahisaathi.tenancy.models import AssertionNonce, Device

router = APIRouter(prefix="/v1/auth", tags=["auth"])


@router.post("/otp/request", response_model=s.OtpRequestOut)
def request_otp(
    payload: s.OtpRequestIn,
    request: Request,
    db: Session = Depends(system_db),
    settings: Settings = Depends(get_settings_dep),
    sender: OtpSenderPort = Depends(get_otp_sender),
) -> s.OtpRequestOut:
    """Issue a sign-in code.

    The response is identical whether or not the phone belongs to a shop, so this
    endpoint cannot be used to find out which numbers are registered.
    """
    if settings.environment != "test":
        raise AppError(ErrorCode.NOT_FOUND)
    result = auth_service.request_otp(
        db,
        settings,
        sender,
        phone=payload.phone,
        ip=request.client.host if request.client else None,
    )
    return s.OtpRequestOut(
        request_id=result.request_id,
        expires_in_s=result.expires_in_s,
        delivered_to_phone=result.delivered_to_phone,
        sender=result.sender,
    )


@router.post("/otp/verify", response_model=s.SignInOut)
def verify_otp(
    payload: s.OtpVerifyIn,
    db: Session = Depends(system_db),
    settings: Settings = Depends(get_settings_dep),
) -> s.SignInOut:
    if settings.environment != "test":
        raise AppError(ErrorCode.NOT_FOUND)
    result = auth_service.verify_otp(
        db,
        settings,
        request_id=payload.request_id,
        code=payload.code,
        phone=payload.phone,
        device_public_key_der=payload.device_public_key_der,
        device_kind=payload.device_kind,
        device_info={
            "model": payload.model,
            "os_version": payload.os_version,
            "app_version": payload.app_version,
        },
    )
    return _sign_in_out(result)


def _sign_in_out(result: auth_service.SignInResult) -> s.SignInOut:
    return s.SignInOut(
        access_token=result.access_token,
        refresh_token=result.refresh_token,
        expires_in_s=ACCESS_TOKEN_TTL_S,
        tenant_id=result.tenant_id,
        user_id=result.user_id,
        device_id=result.device_id,
        role=result.role,
        seq_prefix=result.seq_prefix,
        needs_pin_setup=result.needs_pin_setup,
    )


@router.post("/google", response_model=s.GoogleSignInOut)
def sign_in_with_google(
    payload: s.GoogleDeviceIn,
    db: Session = Depends(system_db),
    settings: Settings = Depends(get_settings_dep),
) -> s.GoogleSignInOut:
    """Verify a Google account and issue an app session only for a linked user."""
    claims = google_auth.verify_id_token(payload.id_token, settings)
    result = auth_service.google_sign_in(
        db,
        settings,
        claims=claims,
        device_public_key_der=payload.device_public_key_der,
        device_kind=payload.device_kind,
        device_info=payload.device_info,
    )
    if result.signup_required:
        return s.GoogleSignInOut(status="SIGNUP_REQUIRED")
    assert result.session is not None
    return s.GoogleSignInOut(status="SIGNED_IN", session=_sign_in_out(result.session))


@router.post("/google/claim", response_model=s.GoogleOwnerClaimOut)
def claim_legacy_owner_with_google(
    payload: s.GoogleOwnerClaimIn,
    db: Session = Depends(system_db),
    settings: Settings = Depends(get_settings_dep),
) -> s.GoogleOwnerClaimOut:
    """Migrate a legacy owner using the shop recovery code, without SMS or OTP."""
    claims = google_auth.verify_id_token(payload.id_token, settings)
    result, replacement_code = auth_service.claim_google_owner(
        db,
        settings,
        claims=claims,
        phone=payload.phone,
        recovery_code=payload.recovery_code,
        device_public_key_der=payload.device_public_key_der,
        device_kind=payload.device_kind,
        device_info=payload.device_info,
    )
    return s.GoogleOwnerClaimOut(
        session=_sign_in_out(result), recovery_code=replacement_code
    )


@router.post("/google/link", status_code=204, response_model=None)
def link_google_to_current_user(
    payload: s.GoogleIdentityIn,
    caller: Caller = Depends(verify_request_assertion),
    settings: Settings = Depends(get_settings_dep),
) -> None:
    """Link from an authenticated device only after a fresh PIN re-check."""
    if not caller.reauth_fresh(settings.reauth_window_s):
        raise AppError(ErrorCode.REAUTH_REQUIRED)
    claims = google_auth.verify_id_token(payload.id_token, settings)
    auth_service.link_google_identity(
        caller.session,
        settings,
        tenant_id=caller.tenant_id,
        user_id=caller.user_id,
        claims=claims,
    )


@router.post("/refresh", response_model=s.RefreshOut)
async def refresh(
    payload: s.RefreshIn,
    request: Request,
    settings: Settings = Depends(get_settings_dep),
) -> s.RefreshOut:
    """Rotate the token pair.

    Refresh does not use `current_caller`: the access token is expired by definition at
    this point. Instead the tenant is read from the *refresh* token's device assertion
    path — the assertion is verified against the device named by the refresh token, so
    possession of the refresh token alone is not enough.
    """
    assertion_b64 = request.headers.get("x-device-assertion")
    timestamp_raw = request.headers.get("x-device-timestamp")
    nonce = request.headers.get("x-device-nonce")
    device_id_raw = request.headers.get("x-device-id")
    tenant_raw = request.headers.get("x-tenant-id")
    if not (assertion_b64 and timestamp_raw and nonce and device_id_raw and tenant_raw):
        raise AppError(
            ErrorCode.DEVICE_ASSERTION_INVALID, details={"reason": "missing_headers"}
        )
    try:
        tenant_id = uuid.UUID(tenant_raw)
        device_id = uuid.UUID(device_id_raw)
        timestamp = int(timestamp_raw)
        signature = security.b64d(assertion_b64)
    except (ValueError, TypeError) as exc:
        raise AppError(
            ErrorCode.DEVICE_ASSERTION_INVALID, details={"reason": "malformed_headers"}
        ) from exc

    body = await request.body()

    with tenant_session(tenant_id) as db:
        # RLS means a wrong tenant id simply finds no device, so a caller cannot probe
        # another shop's device ids through this endpoint.
        device = db.get(Device, (tenant_id, device_id))
        if device is None:
            raise AppError(ErrorCode.DEVICE_UNKNOWN)
        if device.revoked_at is not None:
            raise AppError(ErrorCode.DEVICE_REVOKED)
        try:
            security.verify_device_assertion(
                device.public_key_der,
                signature,
                method=request.method,
                path=request.url.path,
                body=body,
                timestamp=timestamp,
                nonce=nonce,
            )
        except security.DeviceAssertionError as exc:
            raise AppError(
                ErrorCode.DEVICE_ASSERTION_INVALID, details={"reason": str(exc)}
            ) from exc

        # Single-use nonce, as for every signed write: a captured renewal request
        # cannot be replayed (which would otherwise look like a lost response).
        if len(nonce) > 64:
            raise AppError(
                ErrorCode.DEVICE_ASSERTION_INVALID, details={"reason": "nonce_too_long"}
            )
        recorded = db.execute(
            pg_insert(AssertionNonce)
            .values(tenant_id=tenant_id, nonce=nonce, device_id=device_id)
            .on_conflict_do_nothing()
            .returning(AssertionNonce.nonce)
        ).scalar_one_or_none()
        if recorded is None:
            raise AppError(
                ErrorCode.DEVICE_ASSERTION_INVALID, details={"reason": "nonce_replayed"}
            )

        access, new_refresh = auth_service.refresh_tokens(
            db,
            settings,
            tenant_id=tenant_id,
            raw_refresh=payload.refresh_token,
            device_id=device_id,
        )
        return s.RefreshOut(
            access_token=access,
            refresh_token=new_refresh,
            expires_in_s=ACCESS_TOKEN_TTL_S,
        )


@router.post("/pin/set", status_code=204, response_model=None)
def set_pin(
    payload: s.PinSetIn,
    caller: Caller = Depends(verify_request_assertion),
) -> None:
    auth_service.set_pin(
        caller.session,
        tenant_id=caller.tenant_id,
        user_id=caller.user_id,
        pin=payload.pin,
        current_pin=payload.current_pin,
    )


@router.post("/pin/reset", status_code=204, response_model=None)
def reset_pin(
    payload: s.PinResetIn,
    caller: Caller = Depends(verify_request_assertion),
) -> None:
    """The owner forgot the PIN: the recovery code sets a new one (F7.4). Device-signed;
    attempts and lockout shared with PIN checks."""
    auth_service.reset_pin_with_recovery_code(
        caller.session,
        tenant_id=caller.tenant_id,
        user_id=caller.user_id,
        recovery_code=payload.recovery_code,
        new_pin=payload.new_pin,
    )


@router.post("/pin/reset-request", response_model=s.PinResetStateOut, status_code=201)
def request_pin_reset(
    caller: Caller = Depends(verify_request_assertion),
) -> s.PinResetStateOut:
    """No PIN and no recovery code: a reset that takes effect after 24 hours, shown on
    every phone of the shop and cancellable by the owner (F7.4, owner decision)."""
    return s.PinResetStateOut(
        **auth_service.request_pin_reset(
            caller.session,
            tenant_id=caller.tenant_id,
            user_id=caller.user_id,
            device_id=caller.device_id,
        )
    )


@router.post("/pin/reset-cancel", status_code=204, response_model=None)
def cancel_pin_reset(caller: Caller = Depends(verify_request_assertion)) -> None:
    auth_service.cancel_pin_reset(
        caller.session,
        tenant_id=caller.tenant_id,
        user_id=caller.user_id,
        device_id=caller.device_id,
    )


@router.post("/recovery-code", response_model=s.RecoveryCodeOut, status_code=201)
def create_recovery_code(
    caller: Caller = Depends(require_owner_reauth_signed),
) -> s.RecoveryCodeOut:
    """A new recovery code, shown once; the old one stops working. Owner only, with a
    fresh PIN check (F7.4)."""
    return s.RecoveryCodeOut(
        recovery_code=auth_service.new_recovery_code(
            caller.session, tenant_id=caller.tenant_id, user_id=caller.user_id
        )
    )


@router.post("/pin/verify", response_model=s.PinVerifyOut)
def verify_pin(
    payload: s.PinVerifyIn,
    caller: Caller = Depends(current_caller),
    settings: Settings = Depends(get_settings_dep),
) -> s.PinVerifyOut:
    """Verify the PIN and, on success, mint a token carrying a fresh re-auth stamp.

    This is what opens the 5-minute window that owner-only actions require, so the
    owner is not re-entering a PIN for every tap while reviewing reports.
    """
    ok = auth_service.verify_pin_for_user(
        caller.session, tenant_id=caller.tenant_id, user_id=caller.user_id, pin=payload.pin
    )
    if not ok:
        return s.PinVerifyOut(ok=False)
    token = security.issue_access_token(
        security.AccessClaims(
            tenant_id=caller.tenant_id,
            user_id=caller.user_id,
            device_id=caller.device_id,
            role=caller.role,
            reauth_at=int(utcnow().timestamp()),
        ),
        settings.jwt_secret,
    )
    return s.PinVerifyOut(
        ok=True, access_token=token, expires_in_s=ACCESS_TOKEN_TTL_S
    )


# ------------------------------------------------- fingerprint for the PIN (D-065)


def _reauthenticated(caller: Caller, settings: Settings) -> str:
    """A token like this one, stamped with a fresh re-auth -- what a PIN check mints."""
    return security.issue_access_token(
        security.AccessClaims(
            tenant_id=caller.tenant_id,
            user_id=caller.user_id,
            device_id=caller.device_id,
            role=caller.role,
            reauth_at=int(utcnow().timestamp()),
        ),
        settings.jwt_secret,
    )


@router.get("/biometric", response_model=s.BiometricStatusOut)
def biometric_status(caller: Caller = Depends(current_caller)) -> s.BiometricStatusOut:
    """May this phone use fingerprint for this person (only their own PERSONAL phone),
    and is it on. Read-only."""
    return s.BiometricStatusOut(**biometric.status(
        caller.session, tenant_id=caller.tenant_id, device_id=caller.device_id,
        user_id=caller.user_id,
    ))


@router.post("/biometric/enroll", response_model=s.BiometricEnrollOut, status_code=201)
def biometric_enroll(
    payload: s.BiometricEnrollIn,
    caller: Caller = Depends(require_reauth_signed),
) -> s.BiometricEnrollOut:
    """Turn fingerprint on: the PIN re-entered within the window, device-signed, and only
    on a PERSONAL phone. The key's public half only -- nothing about the finger."""
    try:
        der = security.b64d(payload.public_key_b64)
    except ValueError as exc:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "public_key"}) from exc
    key_id = biometric.enroll(
        caller.session, tenant_id=caller.tenant_id, device_id=caller.device_id,
        user_id=caller.user_id, public_key_der=der,
    )
    return s.BiometricEnrollOut(key_id=key_id)


@router.post("/biometric/disable", status_code=204, response_model=None)
def biometric_disable(caller: Caller = Depends(verify_request_assertion)) -> None:
    """Turn fingerprint off on this phone. Device-signed; no PIN needed to switch off."""
    biometric.disable(
        caller.session, tenant_id=caller.tenant_id, device_id=caller.device_id,
        user_id=caller.user_id,
    )


@router.post("/biometric/challenge", response_model=s.BiometricChallengeOut)
def biometric_challenge(
    caller: Caller = Depends(current_caller),
    settings: Settings = Depends(get_settings_dep),
) -> s.BiometricChallengeOut:
    challenge = biometric.issue_challenge(
        caller.session, tenant_id=caller.tenant_id, device_id=caller.device_id,
        user_id=caller.user_id, secret=settings.jwt_secret,
    )
    return s.BiometricChallengeOut(
        challenge=challenge, expires_in_s=security.BIOMETRIC_CHALLENGE_TTL_S
    )


@router.post("/biometric/verify", response_model=s.PinVerifyOut)
def biometric_verify(
    payload: s.BiometricVerifyIn,
    caller: Caller = Depends(current_caller),
    settings: Settings = Depends(get_settings_dep),
) -> s.PinVerifyOut:
    """A fingerprint-signed challenge in place of the PIN: on success, the same token
    with a fresh re-auth stamp that `/pin/verify` mints. The signature by the phone's
    fingerprint-bound key is the proof; it works once."""
    try:
        signature = security.b64d(payload.signature_b64)
    except ValueError as exc:
        raise AppError(ErrorCode.BIOMETRIC_INVALID, details={"reason": "signature"}) from exc
    biometric.verify(
        caller.session, tenant_id=caller.tenant_id, device_id=caller.device_id,
        user_id=caller.user_id, challenge=payload.challenge, signature=signature,
        secret=settings.jwt_secret,
    )
    return s.PinVerifyOut(
        ok=True, access_token=_reauthenticated(caller, settings),
        expires_in_s=ACCESS_TOKEN_TTL_S,
    )


@router.get("/devices", response_model=list[s.DeviceOut])
def list_devices(caller: Caller = Depends(require_owner)) -> list[s.DeviceOut]:
    """Owner only: device management (D-053)."""
    devices = caller.session.execute(
        select(Device).where(Device.tenant_id == caller.tenant_id).order_by(Device.created_at)
    ).scalars()
    return [
        s.DeviceOut(
            id=d.id,
            kind=d.kind,
            seq_prefix=d.seq_prefix,
            model=d.model,
            last_sync_at=d.last_sync_at.isoformat() if d.last_sync_at else None,
            revoked_at=d.revoked_at.isoformat() if d.revoked_at else None,
            switch_fail_count=d.switch_fail_count,
            switch_locked_until=(
                d.switch_locked_until.isoformat() if d.switch_locked_until else None
            ),
        )
        for d in devices
    ]


@router.post("/devices/{device_id}/revoke", status_code=204, response_model=None)
def revoke_device(
    device_id: uuid.UUID,
    caller: Caller = Depends(require_owner_reauth_signed),
) -> None:
    """Owner only, with the PIN re-entered within the re-check window (F7.4, D-058), and
    device-signed: a bearer token alone never writes."""
    auth_service.revoke_device(
        caller.session,
        tenant_id=caller.tenant_id,
        device_id=device_id,
        by_user_id=caller.user_id,
    )


@router.post("/profile/switch", response_model=s.SignInOut)
def switch_profile(
    payload: s.PinVerifyIn,
    target_user_id: uuid.UUID,
    caller: Caller = Depends(current_caller),
    settings: Settings = Depends(get_settings_dep),
) -> s.SignInOut:
    """Switch the active user on a SHARED counter device, with that user's PIN.

    Decision D1: the shop has the owner's own phone plus one shared counter device.
    Switching requires the target user's PIN, so possession of the counter phone is not
    enough to act as someone else. Refused on a PERSONAL device, where the bound user
    is the only legitimate operator.
    """
    from bahisaathi.tenancy.models import AppUser, DeviceKind, UserStatus

    device = caller.session.get(Device, (caller.tenant_id, caller.device_id))
    if device is None:
        raise AppError(ErrorCode.DEVICE_UNKNOWN)
    if device.kind != DeviceKind.SHARED:
        raise AppError(
            ErrorCode.FORBIDDEN, details={"reason": "profile_switch_needs_shared_device"}
        )

    target = caller.session.get(AppUser, (caller.tenant_id, target_user_id))
    if target is None or target.status != UserStatus.ACTIVE:
        raise AppError(ErrorCode.NOT_FOUND)
    if target.pin_hash is None:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"reason": "target_has_no_pin"})

    auth_service.check_switch_pin(
        caller.session,
        tenant_id=caller.tenant_id,
        device=device,
        target=target,
        pin=payload.pin,
    )

    device.user_id = target_user_id
    audit.record(
        caller.session,
        tenant_id=caller.tenant_id,
        action=AuditAction.PROFILE_SWITCHED,
        actor_user_id=target_user_id,
        actor_device_id=device.id,
        target_type="app_user",
        target_id=str(target_user_id),
        detail={"from_user_id": str(caller.user_id)},
    )

    token = security.issue_access_token(
        security.AccessClaims(
            tenant_id=caller.tenant_id,
            user_id=target_user_id,
            device_id=device.id,
            role=target.role,
            reauth_at=int(utcnow().timestamp()),
        ),
        settings.jwt_secret,
    )
    # No new refresh token: the shared device keeps the one it signed in with, so
    # switching profiles cannot be used to mint long-lived credentials for someone else.
    return s.SignInOut(
        access_token=token,
        refresh_token="",
        expires_in_s=ACCESS_TOKEN_TTL_S,
        tenant_id=caller.tenant_id,
        user_id=target_user_id,
        device_id=device.id,
        role=target.role,
        seq_prefix=device.seq_prefix,
        needs_pin_setup=False,
    )
