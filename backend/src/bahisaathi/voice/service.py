"""Voice tickets, per-shop limits and the biasing vocabulary.

**The ticket.** `POST /v1/voice/ticket` is an ordinary signed request (bearer token and
device assertion). It returns a short token -- a JWT signed with a key *derived* from
the server secret, so an access token can never pass as a ticket or the reverse -- that
names the shop, user, device and language, carries a random `jti`, and expires in
`voice_ticket_ttl_s` (60 s). Nothing is stored at issue time.

**Canonical form only.** base64url has more than one spelling of the same bytes
(trailing `=` padding, spare low bits in the last character), so the same signed ticket
can be written several ways. A ticket must be in the one canonical, unpadded form, or
it is refused; and single use is keyed on the signed `jti`, not on the string, so no
re-spelling can be used twice (review HIGH-1).

**Opening the stream.** `WS /v1/voice/stream` carries the ticket in an `X-Voice-Ticket`
header and the same device's bearer token in `Authorization`. The ticket's tenant, user
and device must equal the token's, so a ticket alone opens nothing, and a token alone
cannot skip the signed ticket request. Then, in one transaction under a per-shop
advisory lock (`begin_stream`):

1. the device and user are re-checked (revoked device, inactive user, offline limit);
2. single use: a START row keyed by SHA-256 of the ticket's `jti`, behind a unique
   index -- a second use is refused by the database even if two arrive at once;
3. one open stream per device (review L-6);
4. the per-shop rate (streams started in the last 60 s) and daily seconds cap;
5. the seconds reserved = min(per-recording cap, what is left of today's cap).

**Settling.** When the stream ends, a SETTLE row records actual - reserved (<= 0),
dated with its START row's time so both land on the same shop day (review L-3). The
daily total is `SUM(audio_ms)`, so a stream still open counts at its full reservation,
and one whose server died before settling stays counted -- it fails closed.

The day is the shop's day, Asia/Kolkata, by the database clock.
"""

from __future__ import annotations

import base64
import binascii
import datetime as dt
import hashlib
import hmac
import json
import re
import secrets
import time
import uuid
from collections.abc import Sequence
from dataclasses import dataclass

import jwt
from sqlalchemy import func, or_, select, text
from sqlalchemy.orm import Session, aliased

from bahisaathi.config import Settings
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.db.session import set_role
from bahisaathi.inventory.models import Product
from bahisaathi.ledger.models import AccountKind, Customer, LedgerLine
from bahisaathi.tenancy.models import AppUser, Device, UserStatus
from bahisaathi.voice.models import UsageKind, VoiceUsage
from bahisaathi.voice.sarvam import clean_keyterms

__all__ = [
    "LANGUAGE_CODES",
    "SAMPLE_RATE_HZ",
    "StreamGrant",
    "TicketClaims",
    "begin_stream",
    "check_limits",
    "decode_ticket",
    "issue_ticket",
    "jti_sha256",
    "keyterms_for",
    "settle_stream",
    "vocabulary",
]

SAMPLE_RATE_HZ = 16000
# PCM16 mono: 2 bytes per sample.
BYTES_PER_MS = SAMPLE_RATE_HZ * 2 // 1000
# The app's languages (D-057 / C9): Hindi, Hinglish (spoken as hi-IN) and English.
# Odia and others stay out until the owner adds them.
LANGUAGE_CODES = frozenset({"hi-IN", "en-IN"})

_TICKET_AUDIENCE = "bahisaathi:voice-stream"
_TICKET_ALG = "HS256"
_VOICE_LOCK_NAMESPACE = 0x564F_4943  # "VOIC", like the other lock tags
_IST_MIDNIGHT = (
    "date_trunc('day', now() AT TIME ZONE 'Asia/Kolkata') AT TIME ZONE 'Asia/Kolkata'"
)
_B64URL_SEGMENT = re.compile(r"^[A-Za-z0-9_-]+$")


# ---------------------------------------------------------------- tickets


@dataclass(frozen=True, slots=True)
class TicketClaims:
    tenant_id: uuid.UUID
    user_id: uuid.UUID
    device_id: uuid.UUID
    language_code: str
    jti: str


def _ticket_key(settings: Settings) -> bytes:
    """A key used for nothing but voice tickets.

    Derived, not reused: tickets signed with `jwt_secret` itself would be valid access
    tokens' siblings -- a ticket carries `tid`/`sub`/`did` -- and the reverse.
    """
    return hmac.new(
        settings.jwt_secret.encode("utf-8"), b"bahisaathi/voice-ticket/v1", hashlib.sha256
    ).digest()


def issue_ticket(
    settings: Settings,
    *,
    tenant_id: uuid.UUID,
    user_id: uuid.UUID,
    device_id: uuid.UUID,
    language_code: str,
    now: int | None = None,
) -> tuple[str, int]:
    """A signed, expiring ticket. Returns (ticket, expires_in_s). `now` is for tests."""
    issued = int(time.time()) if now is None else now
    ttl = settings.voice_ticket_ttl_s
    payload = {
        "aud": _TICKET_AUDIENCE,
        "tid": str(tenant_id),
        "sub": str(user_id),
        "did": str(device_id),
        "lang": language_code,
        "iat": issued,
        "exp": issued + ttl,
        "jti": secrets.token_urlsafe(16),
    }
    return jwt.encode(payload, _ticket_key(settings), algorithm=_TICKET_ALG), ttl


def _ticket_refused(reason: str) -> AppError:
    return AppError(ErrorCode.VOICE_TICKET_INVALID, details={"reason": reason})


def _is_canonical_b64url(segment: str) -> bool:
    """True only for the one unpadded spelling of some bytes."""
    if not _B64URL_SEGMENT.match(segment):
        return False
    try:
        raw = base64.urlsafe_b64decode(segment + "=" * (-len(segment) % 4))
    except (binascii.Error, ValueError):
        return False
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii") == segment


def decode_ticket(settings: Settings, ticket: str) -> TicketClaims:
    if not ticket or len(ticket) > 2048:
        raise _ticket_refused("missing_ticket")
    segments = ticket.split(".")
    if len(segments) != 3 or not all(_is_canonical_b64url(seg) for seg in segments):
        raise _ticket_refused("ticket_invalid")
    try:
        payload = jwt.decode(
            ticket,
            _ticket_key(settings),
            algorithms=[_TICKET_ALG],
            audience=_TICKET_AUDIENCE,
            options={"require": ["exp", "iat", "jti", "tid", "sub", "did", "lang", "aud"]},
        )
    except jwt.ExpiredSignatureError as exc:
        raise _ticket_refused("ticket_expired") from exc
    except jwt.InvalidTokenError as exc:
        raise _ticket_refused("ticket_invalid") from exc
    try:
        claims = TicketClaims(
            tenant_id=uuid.UUID(payload["tid"]),
            user_id=uuid.UUID(payload["sub"]),
            device_id=uuid.UUID(payload["did"]),
            language_code=str(payload["lang"]),
            jti=str(payload["jti"]),
        )
    except (KeyError, ValueError) as exc:
        raise _ticket_refused("ticket_invalid") from exc
    if claims.language_code not in LANGUAGE_CODES or not claims.jti:
        raise _ticket_refused("ticket_invalid")
    return claims


def jti_sha256(jti: str) -> bytes:
    """The single-use key: a hash of the signed `jti`, never the ticket string."""
    return hashlib.sha256(jti.encode("utf-8")).digest()


# ----------------------------------------------------------------- limits


def _lock_shop(session: Session, tenant_id: uuid.UUID) -> None:
    """Serialise stream starts within one shop, so two cannot both take the last seconds."""
    folded = hashlib.sha256(b"voice" + tenant_id.bytes).digest()
    key = int.from_bytes(folded[:4], "big") & 0x7FFF_FFFF
    session.execute(
        text("SELECT pg_advisory_xact_lock(:ns, :key)"),
        {"ns": _VOICE_LOCK_NAMESPACE, "key": key},
    )


def _usage(session: Session, tenant_id: uuid.UUID) -> tuple[int, int]:
    """(streams started in the last 60 s, audio ms used today) for one shop."""
    started = session.execute(
        select(func.count())
        .select_from(VoiceUsage)
        .where(
            VoiceUsage.tenant_id == tenant_id,
            VoiceUsage.kind == UsageKind.START,
            VoiceUsage.created_at > func.now() - text("interval '60 seconds'"),
        )
    ).scalar_one()
    used_ms = session.execute(
        select(func.coalesce(func.sum(VoiceUsage.audio_ms), 0)).where(
            VoiceUsage.tenant_id == tenant_id,
            VoiceUsage.created_at >= text(_IST_MIDNIGHT),
        )
    ).scalar_one()
    return int(started), int(used_ms)


def check_limits(settings: Settings, session: Session, tenant_id: uuid.UUID) -> int:
    """Refuse if the shop is over its rate or daily cap; else the ms a stream may use.

    Called when a ticket is issued (so the phone hears "limit reached" before it opens
    the microphone) and again, under the lock, when the stream starts.
    """
    started, used_ms = _usage(session, tenant_id)
    if started >= settings.voice_streams_per_minute:
        raise AppError(
            ErrorCode.VOICE_RATE_LIMITED,
            details={"per_minute": settings.voice_streams_per_minute},
        )
    remaining_ms = settings.voice_daily_seconds_cap * 1000 - used_ms
    if remaining_ms < 1000:
        raise AppError(
            ErrorCode.VOICE_DAILY_LIMIT,
            details={"daily_seconds": settings.voice_daily_seconds_cap},
        )
    return min(settings.voice_max_utterance_s * 1000, remaining_ms)


def max_stream_lifetime_s(settings: Settings) -> float:
    """The longest a stream can possibly stay open: connect, cap, grace, final wait."""
    return (
        settings.voice_vendor_connect_timeout_s
        + settings.voice_max_utterance_s
        + settings.voice_stream_grace_s
        + settings.voice_final_timeout_s
        + 5  # cleanup's own shielded deadline
    )


def _device_has_open_stream(
    settings: Settings, session: Session, tenant_id: uuid.UUID, device_id: uuid.UUID
) -> bool:
    """A START with no SETTLE, young enough that its stream may still be running.

    A stream whose server died never settles; after the longest possible lifetime it
    stops blocking the device (its reservation still counts against the day).
    """
    settle = aliased(VoiceUsage)
    lifetime = max_stream_lifetime_s(settings)
    row = session.execute(
        select(VoiceUsage.id)
        .where(
            VoiceUsage.tenant_id == tenant_id,
            VoiceUsage.device_id == device_id,
            VoiceUsage.kind == UsageKind.START,
            VoiceUsage.created_at
            > func.now() - func.make_interval(0, 0, 0, 0, 0, 0, lifetime),
            ~select(settle.id)
            .where(
                settle.tenant_id == VoiceUsage.tenant_id,
                settle.stream_id == VoiceUsage.stream_id,
                settle.kind == UsageKind.SETTLE,
            )
            .exists(),
        )
        .limit(1)
    ).first()
    return row is not None


# ----------------------------------------------------------------- streams


@dataclass(frozen=True, slots=True)
class StreamGrant:
    stream_id: uuid.UUID
    tenant_id: uuid.UUID
    user_id: uuid.UUID
    device_id: uuid.UUID
    role: str
    language_code: str
    reserved_ms: int
    keyterms: tuple[str, ...]
    # The START row's time; its SETTLE row carries the same, so both count on one day.
    started_at: dt.datetime


def begin_stream(
    settings: Settings, session: Session, claims: TicketClaims, *, vendor: str
) -> StreamGrant:
    """Consume the ticket and reserve the seconds. `session` is scoped to the ticket's shop.

    Raises AppError for every refusal; the caller turns it into an error frame.
    """
    device = session.get(Device, (claims.tenant_id, claims.device_id))
    if device is None or device.user_id != claims.user_id:
        raise _ticket_refused("device_mismatch")
    if device.revoked_at is not None:
        raise AppError(ErrorCode.DEVICE_REVOKED)
    user = session.get(AppUser, (claims.tenant_id, claims.user_id))
    if user is None or user.status != UserStatus.ACTIVE:
        raise AppError(ErrorCode.FORBIDDEN, details={"reason": "user_not_active"})
    # The verified role from the database, as every other request carries it (F7.4).
    set_role(session, user.role)

    from bahisaathi.auth.service import offline_limit_exceeded

    exceeded, days = offline_limit_exceeded(
        session, tenant_id=claims.tenant_id, device_id=claims.device_id
    )
    if exceeded:
        raise AppError(
            ErrorCode.AUTH_INVALID, details={"reason": "offline_limit_exceeded", "days": days}
        )

    _lock_shop(session, claims.tenant_id)
    digest = jti_sha256(claims.jti)
    used = session.execute(
        select(VoiceUsage.id).where(
            VoiceUsage.tenant_id == claims.tenant_id, VoiceUsage.jti_sha256 == digest
        )
    ).first()
    if used is not None:
        raise _ticket_refused("ticket_used")
    if _device_has_open_stream(settings, session, claims.tenant_id, claims.device_id):
        raise AppError(ErrorCode.VOICE_STREAM_OPEN)
    reserved_ms = check_limits(settings, session, claims.tenant_id)

    started_at = session.execute(select(func.now())).scalar_one()
    stream_id = uuid7()
    session.add(
        VoiceUsage(
            tenant_id=claims.tenant_id,
            id=uuid7(),
            stream_id=stream_id,
            kind=UsageKind.START,
            user_id=claims.user_id,
            device_id=claims.device_id,
            jti_sha256=digest,
            audio_ms=reserved_ms,
            vendor=vendor,
            created_at=started_at,
        )
    )
    # The unique index is the real guarantee; flushing here turns a concurrent second
    # use into an error now, inside this transaction, rather than at commit.
    session.flush()
    terms = keyterms_for(vocabulary(session, claims.tenant_id))
    return StreamGrant(
        stream_id=stream_id,
        tenant_id=claims.tenant_id,
        user_id=claims.user_id,
        device_id=claims.device_id,
        role=user.role,
        language_code=claims.language_code,
        reserved_ms=reserved_ms,
        keyterms=tuple(terms),
        started_at=started_at,
    )


def settle_stream(
    session: Session,
    grant: StreamGrant,
    *,
    audio_ms: int,
    outcome: str,
    vendor: str,
    first_partial_ms: int | None,
    final_ms: int | None,
) -> None:
    """Record how much of the reservation was used. Appends; never updates."""
    used = max(0, min(audio_ms, grant.reserved_ms))
    session.add(
        VoiceUsage(
            tenant_id=grant.tenant_id,
            id=uuid7(),
            stream_id=grant.stream_id,
            kind=UsageKind.SETTLE,
            user_id=grant.user_id,
            device_id=grant.device_id,
            jti_sha256=None,
            audio_ms=used - grant.reserved_ms,
            outcome=outcome,
            vendor=vendor,
            first_partial_ms=first_partial_ms,
            final_ms=final_ms,
            # Same shop day as the START row, even if the stream crossed midnight.
            created_at=grant.started_at,
        )
    )


# ------------------------------------------------------------- vocabulary


def vocabulary(session: Session, tenant_id: uuid.UUID) -> dict[str, list[str]]:
    """The shop's customer and product names. Names only -- never a balance, a limit, a
    price or a phone number -- so it is the same for an owner and a helper.

    Newest first, so when the vendor's 50-term limit bites, recently added names win.
    Archived products, and customers the owner took off the list, are left out.
    """
    owed = (
        select(func.coalesce(func.sum(LedgerLine.amount_paise), 0))
        .where(
            LedgerLine.tenant_id == tenant_id,
            LedgerLine.account_kind == AccountKind.AR,
            LedgerLine.party_id == Customer.id,
        )
        .scalar_subquery()
    )
    customers = session.execute(
        select(Customer.name)
        .where(
            Customer.tenant_id == tenant_id,
            Customer.merged_into_id.is_(None),
            # The same rule as the list (D-072): never hidden while money is owed.
            or_(Customer.archived_at.is_(None), owed != 0),
        )
        .order_by(Customer.created_at.desc(), Customer.id)
    ).scalars().all()
    products = session.execute(
        select(Product.name)
        .where(Product.tenant_id == tenant_id, Product.archived_at.is_(None))
        .order_by(Product.created_at.desc(), Product.id)
    ).scalars().all()
    return {"customers": list(customers), "products": list(products)}


def keyterms_for(vocab: dict[str, list[str]]) -> list[str]:
    """Customers and products interleaved, then cut to the vendor's documented limits."""
    customers, products = vocab["customers"], vocab["products"]
    merged: list[str] = []
    for i in range(max(len(customers), len(products))):
        if i < len(customers):
            merged.append(customers[i])
        if i < len(products):
            merged.append(products[i])
    return clean_keyterms(merged)


def vocabulary_version(vocab: dict[str, Sequence[str]]) -> str:
    encoded = json.dumps(vocab, sort_keys=True, ensure_ascii=False).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()[:16]


def ms_of_pcm16(n_bytes: int) -> int:
    return n_bytes // BYTES_PER_MS
