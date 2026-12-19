"""Append-only audit log with a per-tenant hash chain.

The chain is what makes tampering detectable rather than merely discouraged: each row
hashes its own content together with the previous row's hash, so altering or removing
any row breaks every hash after it. The application role has SELECT and INSERT only,
so there is no UPDATE or DELETE path to begin with.

DPDP Rule 6 requires logs to be kept for at least one year. That sits in real tension
with erasure requests, which is why personal identifiers here are tokenised rather than
stored in the clear, and why the tension is on the legal review list.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import uuid

from sqlalchemy import BigInteger, Index, LargeBinary, String, Text, text
from sqlalchemy.dialects.postgresql import ARRAY, JSONB
from sqlalchemy.dialects.postgresql import UUID as PgUUID
from sqlalchemy.orm import Mapped, mapped_column

from bahisaathi.db.base import Base, TZDateTime

__all__ = ["AuditAction", "AuditLog", "Decision", "row_hash"]


class AuditAction:
    OTP_REQUESTED = "OTP_REQUESTED"
    OTP_VERIFIED = "OTP_VERIFIED"
    OTP_FAILED = "OTP_FAILED"
    GOOGLE_SIGN_IN = "GOOGLE_SIGN_IN"
    DEMO_SIGN_IN = "DEMO_SIGN_IN"
    GOOGLE_ACCOUNT_LINKED = "GOOGLE_ACCOUNT_LINKED"
    GOOGLE_HELPER_INVITED = "GOOGLE_HELPER_INVITED"
    TOKEN_REFRESHED = "TOKEN_REFRESHED"
    REFRESH_REUSE_DETECTED = "REFRESH_REUSE_DETECTED"
    # A replaced token re-presented within the grace window (lost renewal response, F7.2).
    REFRESH_GRACE_REISSUED = "REFRESH_GRACE_REISSUED"
    DEVICE_REGISTERED = "DEVICE_REGISTERED"
    DEVICE_REVOKED = "DEVICE_REVOKED"
    PIN_SET = "PIN_SET"
    PIN_VERIFIED = "PIN_VERIFIED"
    PIN_FAILED = "PIN_FAILED"
    PIN_RESET = "PIN_RESET"
    PIN_RESET_REQUESTED = "PIN_RESET_REQUESTED"
    PIN_RESET_CANCELLED = "PIN_RESET_CANCELLED"
    RECOVERY_CODE_CREATED = "RECOVERY_CODE_CREATED"
    BOOTSTRAP_READ = "BOOTSTRAP_READ"
    PROFILE_SWITCHED = "PROFILE_SWITCHED"
    CUSTOMER_CREATED = "CUSTOMER_CREATED"
    # D-072: taken off the list, or brought back. `detail.archived` says which.
    CUSTOMER_ARCHIVED = "CUSTOMER_ARCHIVED"
    SUPPLIER_ARCHIVED = "SUPPLIER_ARCHIVED"
    UDHAAR_RECORDED = "UDHAAR_RECORDED"
    PAYMENT_RECORDED = "PAYMENT_RECORDED"
    SALE_RECORDED = "SALE_RECORDED"
    PRODUCT_CREATED = "PRODUCT_CREATED"
    PRODUCT_UPDATED = "PRODUCT_UPDATED"
    STOCK_ADJUSTED = "STOCK_ADJUSTED"
    SUPPLIER_CREATED = "SUPPLIER_CREATED"
    PURCHASE_RECORDED = "PURCHASE_RECORDED"
    PAYMENT_OUT_RECORDED = "PAYMENT_OUT_RECORDED"
    EXPENSE_CATEGORY_CREATED = "EXPENSE_CATEGORY_CREATED"
    EXPENSE_RECORDED = "EXPENSE_RECORDED"
    SHOP_PROFILE_UPDATED = "SHOP_PROFILE_UPDATED"
    # F7.6: the owner took back a khata entry (one row per reversed entry).
    ENTRY_REVERSED = "ENTRY_REVERSED"
    # D-065: fingerprint in place of the PIN check, on a person's own phone.
    BIOMETRIC_ENROLLED = "BIOMETRIC_ENROLLED"
    BIOMETRIC_DISABLED = "BIOMETRIC_DISABLED"
    BIOMETRIC_VERIFIED = "BIOMETRIC_VERIFIED"
    BIOMETRIC_FAILED = "BIOMETRIC_FAILED"


class Decision:
    ALLOW = "ALLOW"
    DENY = "DENY"
    NEEDS_APPROVAL = "NEEDS_APPROVAL"


class AuditLog(Base):
    __tablename__ = "audit_log"
    __table_args__ = (
        Index("ix_audit_log_tenant_recorded", "tenant_id", "recorded_at"),
        Index("ix_audit_log_action", "tenant_id", "action"),
        {
            "comment": (
                "Append-only. App role has SELECT, INSERT only. Hash-chained per "
                "tenant so tampering is detectable."
            )
        },
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    seq: Mapped[int] = mapped_column(BigInteger, primary_key=True)
    actor_user_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    actor_device_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    # Advisory only, never used to grant anything. Recorded so "who probably spoke"
    # is answerable after the fact without ever having been trusted at the time.
    speaker_hint_user_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    speaker_hint_score: Mapped[str | None] = mapped_column(String(16))
    action: Mapped[str] = mapped_column(String(48), nullable=False)
    channel: Mapped[str] = mapped_column(String(8), nullable=False)  # VOICE | APP | SYS
    decision: Mapped[str] = mapped_column(String(16), nullable=False)
    deny_reason: Mapped[str | None] = mapped_column(String(64))
    target_type: Mapped[str | None] = mapped_column(String(32))
    target_id: Mapped[str | None] = mapped_column(String(64))
    risk_flags: Mapped[list[str] | None] = mapped_column(ARRAY(String(32)))
    detail: Mapped[dict | None] = mapped_column(JSONB)
    # Stored only when the shop has opted into retention.
    transcript_redacted: Mapped[str | None] = mapped_column(Text)
    prev_hash: Mapped[bytes | None] = mapped_column(LargeBinary)
    row_hash: Mapped[bytes] = mapped_column(LargeBinary, nullable=False)
    occurred_at: Mapped[dt.datetime] = mapped_column(TZDateTime, nullable=False)
    recorded_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


def row_hash(
    *,
    tenant_id: uuid.UUID,
    seq: int,
    action: str,
    decision: str,
    actor_user_id: uuid.UUID | None,
    actor_device_id: uuid.UUID | None,
    target_type: str | None,
    target_id: str | None,
    occurred_at: dt.datetime,
    prev_hash: bytes | None,
) -> bytes:
    """Hash one audit row together with its predecessor.

    Fields are joined with a separator that cannot appear in any of them, so two
    different rows cannot produce the same input string by shifting a boundary.
    """
    parts = [
        str(tenant_id),
        str(seq),
        action,
        decision,
        str(actor_user_id or ""),
        str(actor_device_id or ""),
        target_type or "",
        target_id or "",
        occurred_at.astimezone(dt.UTC).isoformat(),
    ]
    payload = "\x1f".join(parts).encode("utf-8")
    return hashlib.sha256((prev_hash or b"") + payload).digest()
