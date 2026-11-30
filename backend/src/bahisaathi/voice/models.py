"""`voice_usage`: the append-only record behind the voice limits.

Why a table at all: the per-shop daily seconds cap has to survive a restart and hold
across server processes, so it cannot live in memory, and no existing table can carry a
duration (`assertion_nonce` has no such column and no UPDATE grant). The ticket itself
needs no table -- it is a server-signed token -- but its single use is enforced here, by
a unique index on the SHA-256 of the ticket's signed `jti` claim (never of the ticket
string, which has several base64 spellings -- review HIGH-1), in the same transaction
that reserves the seconds. The ticket string itself is never stored.

Append-only, like the ledger. A stream writes two rows:

* `START`  when its ticket is consumed: `audio_ms` = the seconds *reserved* (the
  utterance cap, or what is left of today's cap if that is less).
* `SETTLE` when it ends: `audio_ms` = actual - reserved, so <= 0.

`SUM(audio_ms)` for a shop and day is therefore the audio actually streamed, plus the
full reservation of any stream still open -- or of one whose server died before it could
settle, which fails closed (counted, never forgiven). The app role has SELECT and INSERT
only; no row is ever updated or deleted.

No transcript, no audio and no vendor message is stored: only counts, an outcome code
and two latencies.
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
    String,
    text,
)
from sqlalchemy.dialects.postgresql import UUID as PgUUID
from sqlalchemy.orm import Mapped, mapped_column

from bahisaathi.db.base import Base, TZDateTime

__all__ = ["UsageKind", "VoiceOutcome", "VoiceUsage"]


class UsageKind:
    START = "START"
    SETTLE = "SETTLE"


class VoiceOutcome:
    """Why a stream ended. Stored on its SETTLE row."""

    COMPLETED = "COMPLETED"  # the user released; a final transcript was sent
    UTTERANCE_CAP = "UTTERANCE_CAP"  # audio reached the per-utterance cap
    TIME_CAP = "TIME_CAP"  # wall-clock limit while the client sent nothing more
    CLIENT_GONE = "CLIENT_GONE"  # the phone disconnected or cancelled
    VENDOR_ERROR = "VENDOR_ERROR"
    VENDOR_TIMEOUT = "VENDOR_TIMEOUT"
    PROTOCOL_ERROR = "PROTOCOL_ERROR"


class VoiceUsage(Base):
    __tablename__ = "voice_usage"
    __table_args__ = (
        ForeignKeyConstraint(["tenant_id"], ["shop.id"], name="fk_voice_usage_shop"),
        ForeignKeyConstraint(
            ["tenant_id", "user_id"],
            ["app_user.tenant_id", "app_user.id"],
            name="fk_voice_usage_user",
        ),
        ForeignKeyConstraint(
            ["tenant_id", "device_id"],
            ["device.tenant_id", "device.id"],
            name="fk_voice_usage_device",
        ),
        CheckConstraint("kind IN ('START','SETTLE')", name="ck_voice_usage_kind"),
        CheckConstraint(
            "(kind = 'START' AND audio_ms > 0 AND jti_sha256 IS NOT NULL)"
            " OR (kind = 'SETTLE' AND audio_ms <= 0 AND jti_sha256 IS NULL"
            " AND outcome IS NOT NULL)",
            name="ck_voice_usage_shape",
        ),
        # Single use of a ticket: a second START for the same ticket hash is refused by
        # the database, whatever the code does.
        Index(
            "uq_voice_usage_ticket",
            "tenant_id",
            "jti_sha256",
            unique=True,
            postgresql_where=text("jti_sha256 IS NOT NULL"),
        ),
        # One START and at most one SETTLE per stream.
        Index("uq_voice_usage_stream_kind", "tenant_id", "stream_id", "kind", unique=True),
        Index("ix_voice_usage_tenant_created", "tenant_id", "created_at"),
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    stream_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    kind: Mapped[str] = mapped_column(String(8), nullable=False)
    user_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    device_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    # SHA-256 of the ticket's signed `jti`. Not a credential: no ticket is rebuilt from it.
    jti_sha256: Mapped[bytes | None] = mapped_column(LargeBinary)
    audio_ms: Mapped[int] = mapped_column(Integer, nullable=False)
    outcome: Mapped[str | None] = mapped_column(String(24))
    vendor: Mapped[str | None] = mapped_column(String(24))
    first_partial_ms: Mapped[int | None] = mapped_column(Integer)
    final_ms: Mapped[int | None] = mapped_column(Integer)
    created_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )
