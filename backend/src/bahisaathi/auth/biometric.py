"""Fingerprint in place of the PIN check (D-065).

On a person's own (PERSONAL) phone, the app can make a P-256 key in the hardware
Keystore that signs only after a fingerprint. Turning it on needs the PIN (a fresh
re-auth stamp) and the phone's signature; its public half is kept here.

A check is: the server issues a one-minute challenge bound to the shop, person, phone
and key; the phone signs it after a fingerprint; the server verifies the signature with
the stored key and records the challenge's nonce so it works once. Success opens the
same re-auth window a PIN opens -- nothing more.

What it is not: speaker or finger identity. Android accepts any finger enrolled on the
phone, which is why only PERSONAL phones may use it (owner decision, D-065), and why the
PIN always remains. Nothing about the finger reaches the server.
"""

from __future__ import annotations

import uuid
from typing import Any

from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from bahisaathi.audit import service as audit
from bahisaathi.audit.models import AuditAction, Decision
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.tenancy.models import (
    AssertionNonce,
    BiometricKey,
    BiometricKeyState,
    Device,
    DeviceKind,
)

__all__ = [
    "active_key",
    "disable",
    "enroll",
    "issue_challenge",
    "status",
    "verify",
]


def _device(session: Session, tenant_id: uuid.UUID, device_id: uuid.UUID) -> Device:
    device = session.get(Device, (tenant_id, device_id))
    if device is None or device.revoked_at is not None:
        raise AppError(ErrorCode.DEVICE_UNKNOWN)
    return device


def active_key(
    session: Session, *, tenant_id: uuid.UUID, device_id: uuid.UUID, user_id: uuid.UUID
) -> BiometricKey | None:
    """The newest row for this person on this phone decides; None when off."""
    newest = session.execute(
        select(BiometricKey)
        .where(
            BiometricKey.tenant_id == tenant_id,
            BiometricKey.device_id == device_id,
            BiometricKey.user_id == user_id,
        )
        .order_by(BiometricKey.created_at.desc(), BiometricKey.id.desc())
        .limit(1)
    ).scalar_one_or_none()
    if newest is None or newest.state != BiometricKeyState.ENROLLED:
        return None
    return newest


def status(
    session: Session, *, tenant_id: uuid.UUID, device_id: uuid.UUID, user_id: uuid.UUID
) -> dict[str, Any]:
    device = _device(session, tenant_id, device_id)
    key = active_key(session, tenant_id=tenant_id, device_id=device_id, user_id=user_id)
    return {
        "allowed": device.kind == DeviceKind.PERSONAL,
        "enabled": key is not None,
        "key_id": key.id if key else None,
    }


def enroll(
    session: Session, *, tenant_id: uuid.UUID, device_id: uuid.UUID, user_id: uuid.UUID,
    public_key_der: bytes,
) -> uuid.UUID:
    """Turn fingerprint on for this person on this phone (the route checks the PIN and
    the phone's signature). A new key replaces any earlier one."""
    device = _device(session, tenant_id, device_id)
    if device.kind != DeviceKind.PERSONAL:
        raise AppError(ErrorCode.FORBIDDEN, details={"reason": "shared_device"})
    try:
        security.load_device_public_key(public_key_der)
    except security.DeviceAssertionError as exc:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "public_key"}) from exc
    if public_key_der == device.public_key_der:
        # The fingerprint key must be its own hardware key, not the phone's signing key.
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "public_key"})
    key_id = uuid7()
    session.add(BiometricKey(
        tenant_id=tenant_id, id=key_id, user_id=user_id, device_id=device_id,
        state=BiometricKeyState.ENROLLED, public_key_der=public_key_der,
    ))
    session.flush()
    audit.record(
        session, tenant_id=tenant_id, action=AuditAction.BIOMETRIC_ENROLLED,
        actor_user_id=user_id, actor_device_id=device_id,
        target_type="biometric_key", target_id=str(key_id),
    )
    return key_id


def disable(
    session: Session, *, tenant_id: uuid.UUID, device_id: uuid.UUID, user_id: uuid.UUID
) -> None:
    """Turn fingerprint off (a DISABLED row). Doing it twice changes nothing."""
    _device(session, tenant_id, device_id)
    if active_key(session, tenant_id=tenant_id, device_id=device_id, user_id=user_id) is None:
        return
    session.add(BiometricKey(
        tenant_id=tenant_id, id=uuid7(), user_id=user_id, device_id=device_id,
        state=BiometricKeyState.DISABLED, public_key_der=None,
    ))
    session.flush()
    audit.record(
        session, tenant_id=tenant_id, action=AuditAction.BIOMETRIC_DISABLED,
        actor_user_id=user_id, actor_device_id=device_id, target_type="device",
        target_id=str(device_id),
    )


def issue_challenge(
    session: Session, *, tenant_id: uuid.UUID, device_id: uuid.UUID, user_id: uuid.UUID,
    secret: str,
) -> str:
    device = _device(session, tenant_id, device_id)
    key = active_key(session, tenant_id=tenant_id, device_id=device_id, user_id=user_id)
    if device.kind != DeviceKind.PERSONAL or key is None:
        raise AppError(ErrorCode.BIOMETRIC_INVALID, details={"reason": "not_enabled"})
    return security.issue_biometric_challenge(
        tenant_id=tenant_id, user_id=user_id, device_id=device_id, key_id=key.id,
        secret=secret,
    )


def verify(
    session: Session, *, tenant_id: uuid.UUID, device_id: uuid.UUID, user_id: uuid.UUID,
    challenge: str, signature: bytes, secret: str,
) -> None:
    """Accept a fingerprint-signed challenge, or raise BIOMETRIC_INVALID with a reason.
    The caller mints the token with a fresh re-auth stamp on success."""

    def refuse(reason: str) -> None:
        audit.record(
            session, tenant_id=tenant_id, action=AuditAction.BIOMETRIC_FAILED,
            decision=Decision.DENY, deny_reason=reason[:64],
            actor_user_id=user_id, actor_device_id=device_id,
        )
        # The audit row must outlive the refusal it records.
        session.commit()
        raise AppError(ErrorCode.BIOMETRIC_INVALID, details={"reason": reason})

    try:
        claims = security.decode_biometric_challenge(challenge, secret)
    except security.BiometricError as exc:
        refuse(str(exc))  # "expired" or "invalid"
        return
    if (claims.tenant_id, claims.user_id, claims.device_id) != (tenant_id, user_id, device_id):
        refuse("other_session")
    device = _device(session, tenant_id, device_id)
    if device.kind != DeviceKind.PERSONAL:
        refuse("shared_device")
    key = active_key(session, tenant_id=tenant_id, device_id=device_id, user_id=user_id)
    if key is None or key.id != claims.key_id or key.public_key_der is None:
        refuse("not_enabled")
        return
    try:
        security.verify_biometric_signature(
            key.public_key_der, challenge.encode("utf-8"), signature
        )
    except security.BiometricError:
        refuse("signature")
    # Single use: the nonce goes where device-assertion nonces go.
    session.add(AssertionNonce(tenant_id=tenant_id, nonce=f"bio:{claims.nonce}",
                               device_id=device_id))
    try:
        session.flush()
    except IntegrityError:
        session.rollback()
        raise AppError(ErrorCode.BIOMETRIC_INVALID, details={"reason": "replayed"}) from None
    audit.record(
        session, tenant_id=tenant_id, action=AuditAction.BIOMETRIC_VERIFIED,
        actor_user_id=user_id, actor_device_id=device_id,
        target_type="biometric_key", target_id=str(key.id),
    )
