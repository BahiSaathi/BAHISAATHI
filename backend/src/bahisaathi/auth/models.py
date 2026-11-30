"""Pre-authentication tables.

These two are the **deliberate RLS exceptions**, and the only ones. Sign-in starts from
a phone number, before any tenant is known, so the lookup from phone to shop cannot
itself be tenant-scoped — a chicken-and-egg that no policy can resolve.

The exposure is contained by keeping the data minimal:

* `phone_directory` holds a keyed blind index, a tenant id and a user id. No name, no
  plaintext number. A stolen copy tells an attacker that some number belongs to some
  shop, and the HMAC key lives outside the database.
* `otp_request` holds a blind index, a PBKDF2 hash of the code, and counters.

`tests/test_rls_coverage.py` carries exactly these two names in its allowlist, so a
third table added without RLS fails the build.
"""

from __future__ import annotations

import datetime as dt
import uuid

from sqlalchemy import (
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

__all__ = ["RLS_EXEMPT_TABLES", "GoogleIdentity", "OtpRequest", "PhoneDirectory"]

RLS_EXEMPT_TABLES: frozenset[str] = frozenset(
    {"phone_directory", "otp_request", "google_identity"}
)


class GoogleIdentity(Base):
    """Pre-authentication Google subject or owner-created email invite.

    Email is stored only as a keyed blind index. A row is linked to an existing user
    before it can issue a session; an unlisted Google account can only create its own
    shop. This table is intentionally outside RLS for the pre-auth lookup, like the
    legacy phone directory.
    """

    __tablename__ = "google_identity"
    __table_args__ = (
        Index("uq_google_identity_sub", "google_sub", unique=True),
        Index("uq_google_identity_email_bidx", "email_bidx", unique=True),
        ForeignKeyConstraint(
            ["tenant_id", "user_id"],
            ["bahi.app_user.tenant_id", "bahi.app_user.id"],
            name="fk_google_identity_user",
        ),
        CheckConstraint(
            "google_sub IS NOT NULL OR email_bidx IS NOT NULL",
            name="ck_google_identity_has_claim",
        ),
        {"comment": "Pre-auth map from verified Google subject or invited email to one user."},
    )

    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    google_sub: Mapped[str | None] = mapped_column(String(255))
    email_bidx: Mapped[bytes | None] = mapped_column(LargeBinary)
    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    user_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


class PhoneDirectory(Base):
    """Phone blind index -> (tenant, user). Not tenant-scoped; see module docstring."""

    __tablename__ = "phone_directory"
    __table_args__ = (
        Index("uq_phone_directory_bidx", "phone_bidx", unique=True),
        {
            "comment": (
                "Pre-auth lookup. Deliberately outside RLS because sign-in must "
                "resolve a phone to a shop before any tenant is known."
            )
        },
    )

    phone_bidx: Mapped[bytes] = mapped_column(LargeBinary, primary_key=True)
    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    user_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


class OtpRequest(Base):
    """One sign-in code request.

    The code is never stored in plaintext. `attempts` is checked before verification so
    a wrong-code loop cannot be used to brute force six digits.
    """

    __tablename__ = "otp_request"
    __table_args__ = (
        CheckConstraint("attempts >= 0", name="ck_otp_attempts_nonneg"),
        Index("ix_otp_request_phone_created", "phone_bidx", "created_at"),
        {"comment": "Pre-auth. Deliberately outside RLS; holds no plaintext."},
    )

    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    phone_bidx: Mapped[bytes] = mapped_column(LargeBinary, nullable=False)
    code_salt: Mapped[bytes] = mapped_column(LargeBinary, nullable=False)
    code_hash: Mapped[bytes] = mapped_column(LargeBinary, nullable=False)
    attempts: Mapped[int] = mapped_column(
        SmallInteger, nullable=False, server_default=text("0")
    )
    max_attempts: Mapped[int] = mapped_column(
        SmallInteger, nullable=False, server_default=text("5")
    )
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )
    expires_at: Mapped[dt.datetime] = mapped_column(TZDateTime, nullable=False)
    consumed_at: Mapped[dt.datetime | None] = mapped_column(TZDateTime)
    # Recorded so the console sender can be told apart from a real SMS in the audit
    # trail. A sign-in that never actually sent an SMS must be visible as such.
    sender: Mapped[str] = mapped_column(String(32), nullable=False)
    delivery_ref: Mapped[str | None] = mapped_column(String(120))
    purpose: Mapped[str] = mapped_column(
        String(24), nullable=False, server_default=text("'SIGN_IN'")
    )
    ip_hash: Mapped[bytes | None] = mapped_column(LargeBinary)
    requests_in_window: Mapped[int] = mapped_column(
        Integer, nullable=False, server_default=text("1")
    )
