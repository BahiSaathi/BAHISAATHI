"""Writing the audit chain.

Each row's hash covers the previous row's hash, so `seq` must be allocated and the
predecessor read without another writer interleaving. A per-tenant transaction-level
advisory lock does that: it serialises audit writes within one shop while leaving other
shops completely unaffected, which a table lock would not.
"""

from __future__ import annotations

import datetime as dt
import uuid
from typing import Any

from sqlalchemy import select, text
from sqlalchemy.orm import Session

from bahisaathi.audit.models import AuditLog, Decision, row_hash

__all__ = ["record", "verify_chain"]

# Arbitrary but fixed namespace, so these advisory locks cannot collide with another
# feature's locks on the same tenant.
_LOCK_NAMESPACE = 0x4241_4849  # "BAHI"


def _lock_tenant(session: Session, tenant_id: uuid.UUID) -> None:
    # Advisory locks take int4/int8, so the uuid is folded down. A collision between
    # two tenants would only mean they briefly serialise against each other, never a
    # correctness problem.
    key = int.from_bytes(tenant_id.bytes[:4], "big") & 0x7FFF_FFFF
    session.execute(
        text("SELECT pg_advisory_xact_lock(:ns, :key)"),
        {"ns": _LOCK_NAMESPACE, "key": key},
    )


def record(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    action: str,
    channel: str = "APP",
    decision: str = Decision.ALLOW,
    actor_user_id: uuid.UUID | None = None,
    actor_device_id: uuid.UUID | None = None,
    speaker_hint_user_id: uuid.UUID | None = None,
    speaker_hint_score: str | None = None,
    deny_reason: str | None = None,
    target_type: str | None = None,
    target_id: str | None = None,
    risk_flags: list[str] | None = None,
    detail: dict[str, Any] | None = None,
    occurred_at: dt.datetime | None = None,
) -> AuditLog:
    """Append one row to this tenant's audit chain."""
    _lock_tenant(session, tenant_id)

    previous = session.execute(
        select(AuditLog.seq, AuditLog.row_hash)
        .where(AuditLog.tenant_id == tenant_id)
        .order_by(AuditLog.seq.desc())
        .limit(1)
    ).first()
    next_seq = 1 if previous is None else previous[0] + 1
    prev_hash = None if previous is None else previous[1]

    when = occurred_at or dt.datetime.now(dt.UTC)
    entry = AuditLog(
        tenant_id=tenant_id,
        seq=next_seq,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        speaker_hint_user_id=speaker_hint_user_id,
        speaker_hint_score=speaker_hint_score,
        action=action,
        channel=channel,
        decision=decision,
        deny_reason=deny_reason,
        target_type=target_type,
        target_id=target_id,
        risk_flags=risk_flags,
        detail=detail,
        prev_hash=prev_hash,
        row_hash=row_hash(
            tenant_id=tenant_id,
            seq=next_seq,
            action=action,
            decision=decision,
            actor_user_id=actor_user_id,
            actor_device_id=actor_device_id,
            target_type=target_type,
            target_id=target_id,
            occurred_at=when,
            prev_hash=prev_hash,
        ),
        occurred_at=when,
    )
    session.add(entry)
    session.flush()
    return entry


def verify_chain(session: Session, tenant_id: uuid.UUID) -> tuple[bool, int | None]:
    """Recompute the whole chain. Returns (ok, first_bad_seq).

    Run by the restore drill and by the Milestone 9 security review. A broken chain
    means a row was altered or removed after it was written.
    """
    rows = session.execute(
        select(AuditLog).where(AuditLog.tenant_id == tenant_id).order_by(AuditLog.seq)
    ).scalars()
    prev_hash: bytes | None = None
    expected_seq = 1
    for entry in rows:
        if entry.seq != expected_seq:
            return False, entry.seq
        expected = row_hash(
            tenant_id=entry.tenant_id,
            seq=entry.seq,
            action=entry.action,
            decision=entry.decision,
            actor_user_id=entry.actor_user_id,
            actor_device_id=entry.actor_device_id,
            target_type=entry.target_type,
            target_id=entry.target_id,
            occurred_at=entry.occurred_at,
            prev_hash=prev_hash,
        )
        if entry.row_hash != expected or entry.prev_hash != prev_hash:
            return False, entry.seq
        prev_hash = entry.row_hash
        expected_seq += 1
    return True, None
