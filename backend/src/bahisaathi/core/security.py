"""PIN hashing, blind indexes, access tokens and device assertions."""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import secrets
import time
import uuid
from dataclasses import dataclass
from typing import Any, Final

import jwt
from argon2 import PasswordHasher
from argon2.exceptions import InvalidHashError, VerifyMismatchError
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import Prehashed

__all__ = [
    "AccessClaims",
    "DeviceAssertionError",
    "TokenError",
    "assertion_payload",
    "blind_index",
    "content_hash",
    "decode_access_token",
    "generate_otp_code",
    "generate_recovery_code",
    "hash_otp_code",
    "hash_pin",
    "hash_recovery_code",
    "issue_access_token",
    "load_device_public_key",
    "normalise_phone",
    "normalise_recovery_code",
    "verify_device_assertion",
    "verify_otp_code",
    "verify_pin",
    "verify_recovery_code",
]

_ph = PasswordHasher(time_cost=3, memory_cost=65536, parallelism=4)

ACCESS_TOKEN_TTL_S: Final[int] = 15 * 60
_ALGORITHM: Final[str] = "HS256"
# Assertions are accepted inside this window. Wide enough for a bad mobile connection,
# narrow enough that a captured assertion is not reusable for long.
ASSERTION_SKEW_S: Final[int] = 120


class TokenError(Exception):
    pass


class DeviceAssertionError(Exception):
    pass


# ---------------------------------------------------------------- PIN


# A new or changed PIN is exactly this long (owner decision, 18 Dec 2026, D-064). PINs
# set earlier with 4-8 digits keep working: `verify_pin` checks whatever was stored.
NEW_PIN_LENGTH: Final[int] = 4


def hash_pin(pin: str) -> str:
    """Hash a NEW PIN. Only ever called when a PIN is set or replaced."""
    if not pin.isdigit() or len(pin) != NEW_PIN_LENGTH:
        raise ValueError(f"PIN must be exactly {NEW_PIN_LENGTH} digits")
    return _ph.hash(pin)


def verify_pin(pin_hash: str, pin: str) -> bool:
    try:
        return _ph.verify(pin_hash, pin)
    except (VerifyMismatchError, InvalidHashError):
        return False


# ------------------------------------------------- phone + blind index


def normalise_phone(phone: str) -> str:
    """Normalise an Indian mobile number to +91XXXXXXXXXX.

    One stored form matters: the blind index is a hash, so "9876543210" and
    "+91 98765 43210" would otherwise be two different customers.
    """
    digits = "".join(c for c in phone if c.isdigit())
    if len(digits) == 10:
        digits = "91" + digits
    elif len(digits) == 11 and digits.startswith("0"):
        digits = "91" + digits[1:]
    elif len(digits) == 12 and digits.startswith("91"):
        pass
    else:
        raise ValueError(f"cannot normalise phone {phone!r}")
    if digits[2] not in "6789":
        raise ValueError(f"not an Indian mobile number: {phone!r}")
    return "+" + digits


def blind_index(value: str, key: bytes) -> bytes:
    """Deterministic HMAC so an encrypted column is still searchable.

    Keyed, not a bare hash: a bare SHA-256 of a 10-digit phone number is trivially
    brute-forced from a stolen database dump.
    """
    if not key:
        raise ValueError("blind_index: empty key")
    return hmac.new(key, value.encode("utf-8"), hashlib.sha256).digest()


# ---------------------------------------------------------------- OTP


def generate_otp_code(digits: int = 6) -> str:
    return "".join(str(secrets.randbelow(10)) for _ in range(digits))


def hash_otp_code(code: str, salt: bytes) -> bytes:
    return hashlib.pbkdf2_hmac("sha256", code.encode("utf-8"), salt, 100_000)


def verify_otp_code(code: str, salt: bytes, expected: bytes) -> bool:
    return hmac.compare_digest(hash_otp_code(code, salt), expected)


def normalise_recovery_code(code: str) -> str:
    """As typed: any case, spaces or hyphens. Letters I/O are read as 1/0's lookalikes
    are not in the alphabet, so nothing else is guessed."""
    return "".join(ch for ch in code.upper() if ch.isalnum())


def hash_recovery_code(code: str, salt: bytes) -> bytes:
    return hashlib.pbkdf2_hmac(
        "sha256", normalise_recovery_code(code).encode("utf-8"), salt, 200_000
    )


def verify_recovery_code(code: str, salt: bytes, expected: bytes) -> bool:
    return hmac.compare_digest(hash_recovery_code(code, salt), expected)


def generate_recovery_code() -> str:
    """20 chars from an unambiguous alphabet, grouped for reading over the phone."""
    alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"  # no I, O, 0, 1
    raw = "".join(secrets.choice(alphabet) for _ in range(20))
    return "-".join(raw[i : i + 5] for i in range(0, 20, 5))


# ------------------------------------------------------- access tokens


@dataclass(frozen=True, slots=True)
class AccessClaims:
    tenant_id: uuid.UUID
    user_id: uuid.UUID
    device_id: uuid.UUID
    role: str
    reauth_at: int | None  # unix seconds of last PIN/biometric check


def issue_access_token(
    claims: AccessClaims, secret: str, *, ttl_s: int = ACCESS_TOKEN_TTL_S
) -> str:
    now = int(time.time())
    payload: dict[str, Any] = {
        "sub": str(claims.user_id),
        "tid": str(claims.tenant_id),
        "did": str(claims.device_id),
        "role": claims.role,
        "iat": now,
        "exp": now + ttl_s,
        "jti": secrets.token_urlsafe(8),
    }
    if claims.reauth_at is not None:
        payload["rea"] = claims.reauth_at
    return jwt.encode(payload, secret, algorithm=_ALGORITHM)


def decode_access_token(token: str, secret: str) -> AccessClaims:
    try:
        payload = jwt.decode(
            token,
            secret,
            algorithms=[_ALGORITHM],
            options={"require": ["exp", "iat", "sub", "tid", "did"]},
        )
    except jwt.ExpiredSignatureError as exc:
        raise TokenError("access token expired") from exc
    except jwt.InvalidTokenError as exc:
        raise TokenError(f"invalid access token: {exc}") from exc
    try:
        return AccessClaims(
            tenant_id=uuid.UUID(payload["tid"]),
            user_id=uuid.UUID(payload["sub"]),
            device_id=uuid.UUID(payload["did"]),
            role=payload["role"],
            reauth_at=payload.get("rea"),
        )
    except (KeyError, ValueError) as exc:
        raise TokenError("malformed access token claims") from exc


# --------------------------------------------------- device assertions


def load_device_public_key(der_bytes: bytes) -> ec.EllipticCurvePublicKey:
    """Load a SubjectPublicKeyInfo DER key and require NIST P-256.

    P-256/ECDSA rather than Ed25519: Android Keystore has supported EC P-256 since API
    23, while Ed25519 only arrived in API 33. With a minimum of Android 8 we cannot use
    Ed25519 and still have the key live in hardware, and hardware-backed is the whole
    point of device binding.
    """
    try:
        key = serialization.load_der_public_key(der_bytes)
    except Exception as exc:
        raise DeviceAssertionError("device public key is not valid DER") from exc
    if not isinstance(key, ec.EllipticCurvePublicKey):
        raise DeviceAssertionError("device public key must be EC")
    if not isinstance(key.curve, ec.SECP256R1):
        raise DeviceAssertionError(
            f"device public key must be P-256, got {key.curve.name}"
        )
    return key


def assertion_payload(
    *, method: str, path: str, body: bytes, timestamp: int, nonce: str
) -> bytes:
    """Canonical bytes the device signs.

    Method, path and a hash of the body are bound in so an assertion captured from one
    request cannot be replayed against a different one.
    """
    body_digest = hashlib.sha256(body).hexdigest()
    return "\n".join(
        [method.upper(), path, body_digest, str(timestamp), nonce]
    ).encode("utf-8")


def verify_device_assertion(
    public_key_der: bytes,
    signature: bytes,
    *,
    method: str,
    path: str,
    body: bytes,
    timestamp: int,
    nonce: str,
    now: int | None = None,
) -> None:
    """Verify an assertion or raise DeviceAssertionError.

    Replay protection is twofold: this clock window, and a single-use nonce the caller
    records. The window alone is not enough.
    """
    current = int(time.time()) if now is None else now
    if abs(current - timestamp) > ASSERTION_SKEW_S:
        raise DeviceAssertionError(
            f"assertion timestamp outside +/-{ASSERTION_SKEW_S}s window"
        )
    key = load_device_public_key(public_key_der)
    payload = assertion_payload(
        method=method, path=path, body=body, timestamp=timestamp, nonce=nonce
    )
    digest = hashlib.sha256(payload).digest()
    try:
        key.verify(signature, digest, ec.ECDSA(Prehashed(hashes.SHA256())))
    except InvalidSignature as exc:
        raise DeviceAssertionError("device assertion signature invalid") from exc


# ------------------------------------------- fingerprint challenges (D-065)

BIOMETRIC_CHALLENGE_TTL_S: Final[int] = 60
# A distinct audience: `decode_access_token` passes no audience, so PyJWT refuses any
# token that carries one -- a challenge can never be used as an access token.
_BIOMETRIC_AUD: Final[str] = "bahisaathi-biometric-challenge"


class BiometricError(Exception):
    pass


@dataclass(frozen=True, slots=True)
class BiometricChallenge:
    tenant_id: uuid.UUID
    user_id: uuid.UUID
    device_id: uuid.UUID
    key_id: uuid.UUID
    nonce: str


def issue_biometric_challenge(
    *, tenant_id: uuid.UUID, user_id: uuid.UUID, device_id: uuid.UUID, key_id: uuid.UUID,
    secret: str, ttl_s: int = BIOMETRIC_CHALLENGE_TTL_S,
) -> str:
    """The text the phone signs after a fingerprint: bound to this shop, person, phone
    and key, valid for a minute, and single-use (the caller records `nonce`)."""
    now = int(time.time())
    payload = {
        "aud": _BIOMETRIC_AUD,
        "bt": str(tenant_id),
        "bu": str(user_id),
        "bd": str(device_id),
        "bk": str(key_id),
        "bn": secrets.token_hex(16),
        "iat": now,
        "exp": now + ttl_s,
    }
    return jwt.encode(payload, secret, algorithm=_ALGORITHM)


def decode_biometric_challenge(token: str, secret: str) -> BiometricChallenge:
    try:
        payload = jwt.decode(
            token, secret, algorithms=[_ALGORITHM], audience=_BIOMETRIC_AUD,
            options={"require": ["exp", "iat", "aud", "bt", "bu", "bd", "bk", "bn"]},
        )
        return BiometricChallenge(
            tenant_id=uuid.UUID(payload["bt"]),
            user_id=uuid.UUID(payload["bu"]),
            device_id=uuid.UUID(payload["bd"]),
            key_id=uuid.UUID(payload["bk"]),
            nonce=str(payload["bn"]),
        )
    except jwt.ExpiredSignatureError as exc:
        raise BiometricError("expired") from exc
    except (jwt.InvalidTokenError, KeyError, ValueError) as exc:
        raise BiometricError("invalid") from exc


def verify_biometric_signature(
    public_key_der: bytes, message: bytes, signature: bytes
) -> None:
    """ECDSA P-256 / SHA-256 over `message`, as Android's `SHA256withECDSA` produces
    (DER-encoded signature). Raises BiometricError."""
    try:
        key = load_device_public_key(public_key_der)
        key.verify(signature, message, ec.ECDSA(hashes.SHA256()))
    except (DeviceAssertionError, InvalidSignature, ValueError) as exc:
        raise BiometricError("signature") from exc


def content_hash(payload: object) -> bytes:
    """Stable hash of a sync envelope payload.

    Sorted keys and separators with no whitespace, so the same logical payload always
    hashes the same. This is what distinguishes a harmless replay (same key, same hash)
    from a conflict (same key, different hash) in sync/push.
    """
    encoded = json.dumps(
        payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False, default=str
    ).encode("utf-8")
    return hashlib.sha256(encoded).digest()


def b64e(raw: bytes) -> str:
    return base64.b64encode(raw).decode("ascii")


def b64d(text: str) -> bytes:
    return base64.b64decode(text.encode("ascii"))
