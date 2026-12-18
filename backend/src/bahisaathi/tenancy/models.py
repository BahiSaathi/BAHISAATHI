"""Shop, users and devices.

Every table here is tenant-scoped and protected by RLS. `shop` scopes on its own `id`;
everything else on `tenant_id`.
"""

from __future__ import annotations

import datetime as dt
import uuid

from sqlalchemy import (
    BigInteger,
    Boolean,
    CheckConstraint,
    ForeignKeyConstraint,
    Index,
    Integer,
    LargeBinary,
    SmallInteger,
    String,
    text,
)
from sqlalchemy.dialects.postgresql import UUID as PgUUID
from sqlalchemy.orm import Mapped, mapped_column

from bahisaathi.db.base import Base, TZDateTime

__all__ = [
    "AppUser",
    "AssertionNonce",
    "Device",
    "DeviceKind",
    "RefreshToken",
    "Role",
    "Shop",
    "ShopProfile",
    "UserStatus",
]


class Role:
    OWNER = "OWNER"
    HELPER = "HELPER"
    ALL = (OWNER, HELPER)


class UserStatus:
    ACTIVE = "ACTIVE"
    REMOVED = "REMOVED"


class DeviceKind:
    # Decision D1: the owner's own phone is fully trusted. Helpers share a counter
    # device and tap a profile plus PIN, so a SHARED device requires a PIN for every
    # write and its session user can change without re-running OTP.
    PERSONAL = "PERSONAL"
    SHARED = "SHARED"


class Shop(Base):
    __tablename__ = "shop"
    __table_args__ = (
        CheckConstraint(
            "day_cutover_hour >= 0 AND day_cutover_hour < 24", name="ck_shop_cutover"
        ),
        CheckConstraint(
            "default_credit_limit_paise >= 0", name="ck_shop_default_limit_nonneg"
        ),
        CheckConstraint("audio_retention_days >= 0", name="ck_shop_audio_retention"),
        {"comment": "One row per shop. This id is the tenant_id on every other table."},
    )

    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    name: Mapped[str] = mapped_column(String(200), nullable=False)
    timezone: Mapped[str] = mapped_column(
        String(64), nullable=False, server_default=text("'Asia/Kolkata'")
    )
    # Shops that close after midnight: a sale at 00:30 belongs to the previous business
    # day. The column exists from the start so a pilot shop asking for it is a setting
    # change, not a migration.
    day_cutover_hour: Mapped[int] = mapped_column(
        SmallInteger, nullable=False, server_default=text("0")
    )
    default_credit_limit_paise: Mapped[int] = mapped_column(
        BigInteger, nullable=False, server_default=text("0")
    )
    large_amount_threshold_paise: Mapped[int] = mapped_column(
        BigInteger, nullable=False, server_default=text("500000")
    )
    max_offline_days: Mapped[int] = mapped_column(
        SmallInteger, nullable=False, server_default=text("14")
    )
    speaker_id_enabled: Mapped[bool] = mapped_column(
        Boolean, nullable=False, server_default=text("false")
    )
    audio_retention_days: Mapped[int] = mapped_column(
        SmallInteger, nullable=False, server_default=text("0")
    )
    # The owner's recovery code, hashed (F7.4, migration 0012). NULL for shops created
    # before it was stored, until the owner makes a new code.
    recovery_salt: Mapped[bytes | None] = mapped_column(LargeBinary)
    recovery_hash: Mapped[bytes | None] = mapped_column(LargeBinary)
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


class ShopProfile(Base):
    """One version of a shop's business details (F6, migration 0010, D-052).

    Append-only (SELECT, INSERT): an edit is a new version, so a bill keeps showing the
    details it was issued with. The current profile is the highest version.
    """

    __tablename__ = "shop_profile"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_shop_profile_shop"),
        ForeignKeyConstraint(
            ["tenant_id", "created_by_user_id"],
            ["app_user.tenant_id", "app_user.id"],
            name="fk_shop_profile_user",
        ),
        CheckConstraint("version >= 1", name="ck_shop_profile_version_positive"),
        CheckConstraint("btrim(business_name) <> ''", name="ck_shop_profile_name_not_blank"),
        CheckConstraint(
            "pin_code IS NULL OR pin_code ~ '^[1-9][0-9]{5}$'", name="ck_shop_profile_pin_code"
        ),
        CheckConstraint(
            "gstin IS NULL OR gstin ~ '^[0-9]{2}[A-Z0-9]{13}$'", name="ck_shop_profile_gstin"
        ),
        {"comment": "Append-only versions of a shop's business details. SELECT, INSERT only."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    version: Mapped[int] = mapped_column(Integer, primary_key=True)
    business_name: Mapped[str] = mapped_column(String(120), nullable=False)
    owner_name: Mapped[str | None] = mapped_column(String(80))
    business_type: Mapped[str | None] = mapped_column(String(60))
    phone1: Mapped[str | None] = mapped_column(String(13))
    phone2: Mapped[str | None] = mapped_column(String(13))
    email: Mapped[str | None] = mapped_column(String(120))
    address_line: Mapped[str | None] = mapped_column(String(200))
    city: Mapped[str | None] = mapped_column(String(60))
    state: Mapped[str | None] = mapped_column(String(60))
    pin_code: Mapped[str | None] = mapped_column(String(6))
    licence_no: Mapped[str | None] = mapped_column(String(60))
    gstin: Mapped[str | None] = mapped_column(String(15))
    created_by_user_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


class AppUser(Base):
    __tablename__ = "app_user"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_app_user_shop"),
        CheckConstraint("role IN ('OWNER','HELPER')", name="ck_app_user_role"),
        CheckConstraint("status IN ('ACTIVE','REMOVED')", name="ck_app_user_status"),
        CheckConstraint("pin_fail_count >= 0", name="ck_app_user_pin_fail_count_nonneg"),
        # Exactly one active owner per shop, enforced by the database rather than by
        # whichever code path happens to create a user.
        Index(
            "uq_app_user_one_active_owner",
            "tenant_id",
            unique=True,
            postgresql_where=text("role = 'OWNER' AND status = 'ACTIVE'"),
        ),
        Index("ix_app_user_phone_bidx", "phone_bidx"),
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    role: Mapped[str] = mapped_column(String(16), nullable=False)
    display_name: Mapped[str] = mapped_column(String(120), nullable=False)
    phone_enc: Mapped[bytes | None] = mapped_column(LargeBinary)
    phone_bidx: Mapped[bytes | None] = mapped_column(LargeBinary)
    pin_hash: Mapped[str | None] = mapped_column(String(255))
    # Finding F2: consecutive wrong PINs since the last success or the last
    # lockout expiring. Mirrors OtpRequest.attempts/max_attempts.
    pin_fail_count: Mapped[int] = mapped_column(
        SmallInteger, nullable=False, server_default=text("0")
    )
    pin_locked_until: Mapped[dt.datetime | None] = mapped_column(TZDateTime)
    # F7.4 (migration 0012): the recovery code's own attempt counter, so wrong PINs --
    # anyone's -- never block recovery; and a pending no-code PIN reset (24 h, visible).
    recovery_fail_count: Mapped[int] = mapped_column(
        SmallInteger, nullable=False, server_default=text("0")
    )
    recovery_locked_until: Mapped[dt.datetime | None] = mapped_column(TZDateTime)
    pin_reset_requested_at: Mapped[dt.datetime | None] = mapped_column(TZDateTime)
    status: Mapped[str] = mapped_column(
        String(16), nullable=False, server_default=text("'ACTIVE'")
    )
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )
    removed_at: Mapped[dt.datetime | None] = mapped_column(TZDateTime)


class Device(Base):
    __tablename__ = "device"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_device_shop"),
        ForeignKeyConstraint(
            ["tenant_id", "user_id"],
            ["app_user.tenant_id", "app_user.id"],
            name="fk_device_user",
        ),
        CheckConstraint("kind IN ('PERSONAL','SHARED')", name="ck_device_kind"),
        CheckConstraint("seq_prefix ~ '^[A-Z]$'", name="ck_device_seq_prefix"),
        # Two offline devices must never mint the same bill number.
        Index("uq_device_seq_prefix", "tenant_id", "seq_prefix", unique=True),
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    # SubjectPublicKeyInfo DER, NIST P-256. See core.security.load_device_public_key
    # for why P-256 rather than Ed25519.
    public_key_der: Mapped[bytes] = mapped_column(LargeBinary, nullable=False)
    seq_prefix: Mapped[str] = mapped_column(String(1), nullable=False)
    kind: Mapped[str] = mapped_column(
        String(16), nullable=False, server_default=text("'PERSONAL'")
    )
    model: Mapped[str | None] = mapped_column(String(120))
    os_version: Mapped[str | None] = mapped_column(String(60))
    app_version: Mapped[str | None] = mapped_column(String(32))
    last_sync_at: Mapped[dt.datetime | None] = mapped_column(TZDateTime)
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )
    revoked_at: Mapped[dt.datetime | None] = mapped_column(TZDateTime)
    revoked_by_user_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    # F7.4: wrong PINs typed into "switch profile" on this phone lock this phone's
    # switching, never the account being switched to (migration 0012).
    switch_fail_count: Mapped[int] = mapped_column(
        SmallInteger, nullable=False, server_default=text("0")
    )
    switch_locked_until: Mapped[dt.datetime | None] = mapped_column(TZDateTime)


class AssertionNonce(Base):
    """Single-use nonces for device assertions.

    The +/-120s clock window in core.security narrows the replay opportunity; recording
    each nonce closes it. Rows older than the window are pruned by the worker.
    """

    __tablename__ = "assertion_nonce"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_nonce_shop"),
        Index("ix_assertion_nonce_used_at", "used_at"),
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    nonce: Mapped[str] = mapped_column(String(64), primary_key=True)
    device_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    used_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


class BiometricKeyState:
    ENROLLED = "ENROLLED"
    DISABLED = "DISABLED"
    ALL = (ENROLLED, DISABLED)


class BiometricKey(Base):
    """Fingerprint in place of the PIN check (D-065), on a person's own phone.

    The phone keeps a hardware Keystore key that signs only after a fingerprint; this
    table holds its public half, never anything about the finger. Append-only (SELECT,
    INSERT): turning fingerprint off is a DISABLED row, and the newest row for a
    (device, user) decides. Migration 0017.
    """

    __tablename__ = "biometric_key"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_biometric_key_shop"),
        ForeignKeyConstraint(
            ["tenant_id", "user_id"],
            ["app_user.tenant_id", "app_user.id"],
            name="fk_biometric_key_user",
        ),
        ForeignKeyConstraint(
            ["tenant_id", "device_id"],
            ["device.tenant_id", "device.id"],
            name="fk_biometric_key_device",
        ),
        CheckConstraint("state IN ('ENROLLED','DISABLED')", name="ck_biometric_key_state"),
        CheckConstraint(
            "(state = 'ENROLLED') = (public_key_der IS NOT NULL)",
            name="ck_biometric_key_shape",
        ),
        Index("ix_biometric_key_device_user", "tenant_id", "device_id", "user_id"),
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    device_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    state: Mapped[str] = mapped_column(String(16), nullable=False)
    # SubjectPublicKeyInfo DER, NIST P-256 (as for the device key). NULL when DISABLED.
    public_key_der: Mapped[bytes | None] = mapped_column(LargeBinary)
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


class RefreshToken(Base):
    """Refresh tokens, stored hashed and bound to a device.

    Rotated on every use. A *reused* rotated token means the token leaked, so the whole
    token family is revoked rather than merely refused — refusing one request while
    leaving the thief's copy valid would be the wrong trade.
    """

    __tablename__ = "refresh_token"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_refresh_shop"),
        ForeignKeyConstraint(
            ["tenant_id", "device_id"],
            ["device.tenant_id", "device.id"],
            name="fk_refresh_device",
        ),
        Index("ix_refresh_token_hash", "token_hash"),
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    device_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    user_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    token_hash: Mapped[bytes] = mapped_column(LargeBinary, nullable=False)
    family_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    generation: Mapped[int] = mapped_column(
        Integer, nullable=False, server_default=text("1")
    )
    issued_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )
    expires_at: Mapped[dt.datetime] = mapped_column(TZDateTime, nullable=False)
    rotated_at: Mapped[dt.datetime | None] = mapped_column(TZDateTime)
    revoked_at: Mapped[dt.datetime | None] = mapped_column(TZDateTime)
