"""The pull feed and the idempotency record.

Created in Milestone 2 rather than Milestone 3 (decision D-013): both tables are
referenced by the bootstrap contract, and creating them once avoids a migration that
rewrites the ledger's neighbours later.
"""

from __future__ import annotations

import datetime as dt
import uuid

from sqlalchemy import BigInteger, Index, LargeBinary, String, text
from sqlalchemy.dialects.postgresql import JSONB
from sqlalchemy.dialects.postgresql import UUID as PgUUID
from sqlalchemy.orm import Mapped, mapped_column

from bahisaathi.db.base import Base, TZDateTime

__all__ = ["ChangeLog", "EnvelopeResult", "SyncEnvelope"]


class EnvelopeResult:
    ACCEPTED = "ACCEPTED"
    DUPLICATE = "DUPLICATE"
    CONFLICT = "CONFLICT"
    NEEDS_APPROVAL = "NEEDS_APPROVAL"
    REJECTED = "REJECTED"


class ChangeLog(Base):
    """Ordered feed of changes for `GET /v1/sync/pull`.

    `server_seq` comes from a sequence, and sequence values are claimed *before*
    commit. So a transaction holding seq 5 can commit after one holding seq 6, and a
    client that has already read up to 6 would never see 5. The pull endpoint therefore
    serves only up to a safe high-water mark rather than the maximum. `committed_at`
    exists to compute that mark. See ARCHITECTURE.md section 6 and decision D-017.
    """

    __tablename__ = "change_log"
    __table_args__ = (
        Index("ix_change_log_tenant_seq", "tenant_id", "server_seq"),
        Index("ix_change_log_committed", "committed_at"),
        {
            "comment": (
                "Pull feed. Serve only up to the safe high-water mark; sequence "
                "values are claimed before commit."
            )
        },
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    server_seq: Mapped[int] = mapped_column(BigInteger, primary_key=True)
    entity_type: Mapped[str] = mapped_column(String(40), nullable=False)
    entity_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    op: Mapped[str] = mapped_column(String(16), nullable=False)
    payload: Mapped[dict] = mapped_column(JSONB, nullable=False)
    committed_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )


class SyncEnvelope(Base):
    """One pushed envelope, keyed by the client's idempotency key.

    Same key and same `content_hash` returns the stored result, so a replay is a no-op
    (Milestone 3's gate). Same key with a *different* hash is a conflict surfaced to
    the user, never a silent choice between two versions of a money record.

    `customer_id` (migration 0005) is how `ledger.service.create_customer` recovers
    the customer a replay already created -- set on every `CREATE_CUSTOMER` envelope,
    whether or not an opening balance was posted. `txn_id` alone could not do that
    job: a zero-opening-balance create posts no txn at all, so there was nothing to
    recover the customer from, and idempotency was skipped for that case entirely
    until this column existed. `record_udhaar`/`record_payment` envelopes never set
    it -- they post against a customer that already exists.
    """

    __tablename__ = "sync_envelope"
    __table_args__ = (
        Index("ix_sync_envelope_device", "tenant_id", "device_id"),
        {"comment": "Idempotency record for sync/push."},
    )

    tenant_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    idempotency_key: Mapped[uuid.UUID] = mapped_column(
        PgUUID(as_uuid=True), primary_key=True
    )
    device_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), nullable=False)
    envelope_type: Mapped[str] = mapped_column(String(40), nullable=False)
    content_hash: Mapped[bytes] = mapped_column(LargeBinary, nullable=False)
    result: Mapped[str] = mapped_column(String(20), nullable=False)
    txn_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    customer_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    # Set by create_product (migration 0007), for the same reason as customer_id.
    product_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    # Set by create_supplier (migration 0008), for the same reason as customer_id.
    supplier_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    reason: Mapped[str | None] = mapped_column(String(64))
    received_at: Mapped[dt.datetime] = mapped_column(
        TZDateTime, nullable=False, server_default=text("now()")
    )
