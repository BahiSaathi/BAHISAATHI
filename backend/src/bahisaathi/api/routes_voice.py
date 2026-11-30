"""Voice V1 (D-057): ticket, streaming transcript relay, biasing vocabulary.

Speech in, transcript out. Nothing here parses, proposes or writes a business record
(CLAUDE.md rule 1); the only rows written are `voice_usage` counts. Audio is held in
memory only long enough to forward it to the STT vendor (rule 12) -- it is never
written to disk, the database or a log, and neither is any transcript.

Stream protocol (`WS /v1/voice/stream`, headers `Authorization: Bearer <access>` and
`X-Voice-Ticket: <ticket>`). The ticket travels in a header, never in the URL, so it
cannot appear in an access log or a proxy log (review L-1).

    phone -> server   binary frames: PCM16 little-endian mono 16 kHz audio, each at
                      most 16,000 bytes (500 ms); a bigger frame is a protocol error
                      {"type": "end"}     the user released the button
                      {"type": "cancel"}  abandon; nothing more is sent
                      Nothing is read after "end" or a cap.
    server -> phone   {"type": "ready", "stream_id", "max_ms", "sample_rate_hz"}
                      {"type": "partial", "text"}     whole utterance so far
                      {"type": "limit", "reason": "utterance_cap" | "time_cap"}
                      {"type": "final", "text", "language"}   then close 1000
                      {"type": "error", "code", "message_en", "message_hi", "details"}
                      then close 4401/4403/4409/4429/4503 (refused) or 1011 (vendor or
                      unexpected) or 1008 (protocol)
"""

from __future__ import annotations

import asyncio
import contextlib
import json
import logging
import time
from typing import Any

import anyio
from fastapi import APIRouter, Depends, WebSocket
from sqlalchemy.exc import IntegrityError
from starlette.concurrency import run_in_threadpool
from starlette.websockets import WebSocketState

from bahisaathi.api import schemas as s
from bahisaathi.api.deps import (
    Caller,
    current_caller,
    get_settings_dep,
    verify_request_assertion,
)
from bahisaathi.config import Settings
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.db.session import tenant_session
from bahisaathi.voice import service as voice
from bahisaathi.voice.models import VoiceOutcome
from bahisaathi.voice.sarvam import SarvamRealtimeStt
from bahisaathi.voice.stt import SttConfig, SttError, SttProvider, SttStream

__all__ = ["MAX_FRAME_BYTES", "TICKET_HEADER", "get_stt_provider", "router"]

logger = logging.getLogger("bahisaathi.voice")

router = APIRouter(prefix="/v1", tags=["voice"])

STREAM_PATH = "/v1/voice/stream"
TICKET_HEADER = "x-voice-ticket"
# 500 ms of 16 kHz PCM16 -- also Sarvam's documented per-frame ceiling. The app sends
# 100 ms frames; anything bigger is refused rather than buffered (review M-1).
MAX_FRAME_BYTES = 16_000
# Frames waiting between the socket reader and the relay. Bounded, so a client that
# floods cannot grow server memory: the reader simply waits (review M-1).
INBOX_FRAMES = 8


def get_stt_provider(settings: Settings = Depends(get_settings_dep)) -> SttProvider | None:
    """The configured STT vendor, or None when the server has no key.

    A dependency so tests substitute the deterministic fake (tests/factories/voice.py)
    through FastAPI's override mechanism; production code holds no fake (rule 10).
    """
    key = settings.sarvam_api_key.get_secret_value()
    if not key:
        return None
    return SarvamRealtimeStt(
        api_key=key,
        url=settings.sarvam_stt_url,
        model=settings.sarvam_stt_model,
        stream_type=settings.sarvam_stream_type,
        connect_timeout_s=settings.voice_vendor_connect_timeout_s,
    )


# ------------------------------------------------------------------ HTTP


@router.post("/voice/ticket", response_model=s.VoiceTicketOut)
def issue_voice_ticket(
    payload: s.VoiceTicketIn,
    caller: Caller = Depends(verify_request_assertion),
    settings: Settings = Depends(get_settings_dep),
    provider: SttProvider | None = Depends(get_stt_provider),
) -> s.VoiceTicketOut:
    if provider is None:
        raise AppError(ErrorCode.VOICE_NOT_CONFIGURED)
    max_ms = voice.check_limits(settings, caller.session, caller.tenant_id)
    ticket, ttl = voice.issue_ticket(
        settings,
        tenant_id=caller.tenant_id,
        user_id=caller.user_id,
        device_id=caller.device_id,
        language_code=payload.language_code,
    )
    return s.VoiceTicketOut(
        ticket=ticket,
        expires_in_s=ttl,
        max_utterance_ms=max_ms,
        sample_rate_hz=voice.SAMPLE_RATE_HZ,
        encoding="pcm_s16le",
        stream_path=STREAM_PATH,
    )


@router.post("/voice/interpret")
def interpret_command(
    payload: s.VoiceInterpretIn,
    caller: Caller = Depends(current_caller),
    settings: Settings = Depends(get_settings_dep),
) -> dict[str, Any]:
    """Voice V2: understand one command and return a PROPOSAL (rule 1). Read-only: the
    app reads it back and only on the user's "Haan" calls the usual signed endpoints."""
    from bahisaathi.voice.interpret import interpret

    return interpret(
        caller.session, settings, tenant_id=caller.tenant_id, is_owner=caller.is_owner,
        transcript=payload.transcript, history=payload.history, pending=payload.pending,
    )


@router.post("/voice/speak")
def speak_reply(
    payload: s.VoiceSpeakIn,
    caller: Caller = Depends(current_caller),
    settings: Settings = Depends(get_settings_dep),
) -> dict[str, Any]:
    """Voice V2: BahiSaathi's reply as speech (Sarvam Bulbul). Not stored."""
    from bahisaathi.voice.interpret import speak

    return speak(settings, text=payload.text, language=payload.language)


@router.post("/voice/fill")
def fill_form(
    payload: s.VoiceFillIn,
    caller: Caller = Depends(current_caller),
    settings: Settings = Depends(get_settings_dep),
) -> dict[str, Any]:
    """Voice V2: the fields for one form from what was said. Read-only."""
    from bahisaathi.voice.interpret import fill_form as fill

    return fill(caller.session, settings, tenant_id=caller.tenant_id, form=payload.form,
                transcript=payload.transcript)


@router.post("/voice/scan")
def scan_bill(
    payload: s.BillScanIn,
    caller: Caller = Depends(current_caller),
    settings: Settings = Depends(get_settings_dep),
) -> dict[str, Any]:
    """A bill photo -> New Sale lines. Read-only; the photo is not stored."""
    from bahisaathi.voice.interpret import scan_bill as scan

    return scan(caller.session, settings, tenant_id=caller.tenant_id,
                image_b64=payload.image_b64, mime=payload.mime)


@router.get("/voice/vocabulary", response_model=s.VoiceVocabularyOut)
def get_voice_vocabulary(caller: Caller = Depends(current_caller)) -> s.VoiceVocabularyOut:
    vocab = voice.vocabulary(caller.session, caller.tenant_id)
    return s.VoiceVocabularyOut(
        version=voice.vocabulary_version(vocab),
        customers=vocab["customers"],
        products=vocab["products"],
        keyterms=voice.keyterms_for(vocab),
    )


# ------------------------------------------------------------- WebSocket


_CLOSE_FOR_STATUS = {
    401: 4401, 403: 4403, 409: 4409, 429: 4429, 503: 4503, 502: 1011, 504: 1011,
}


def _error_frame(error: AppError) -> dict[str, Any]:
    return {"type": "error", **error.to_dict()["error"]}


def _begin(settings: Settings, claims: voice.TicketClaims, vendor: str) -> voice.StreamGrant:
    try:
        with tenant_session(claims.tenant_id) as db:
            return voice.begin_stream(settings, db, claims, vendor=vendor)
    except IntegrityError as exc:
        # Two connections raced with one ticket; the unique index let only one through.
        raise AppError(
            ErrorCode.VOICE_TICKET_INVALID, details={"reason": "ticket_used"}
        ) from exc


def _settle(grant: voice.StreamGrant, **kwargs: Any) -> None:
    with tenant_session(grant.tenant_id, role=grant.role) as db:
        voice.settle_stream(db, grant, **kwargs)


def _authorise(
    settings: Settings, ticket: str | None, authorization: str | None
) -> voice.TicketClaims:
    """The ticket must be valid AND match the bearer token's shop, user and device."""
    claims = voice.decode_ticket(settings, ticket or "")
    if not authorization or not authorization.lower().startswith("bearer "):
        raise AppError(ErrorCode.AUTH_REQUIRED)
    try:
        access = security.decode_access_token(authorization[7:].strip(), settings.jwt_secret)
    except security.TokenError as exc:
        raise AppError(ErrorCode.AUTH_INVALID, details={"reason": str(exc)}) from exc
    if access.tenant_id != claims.tenant_id:
        raise AppError(ErrorCode.VOICE_TICKET_INVALID, details={"reason": "wrong_shop"})
    if access.device_id != claims.device_id or access.user_id != claims.user_id:
        raise AppError(ErrorCode.VOICE_TICKET_INVALID, details={"reason": "device_mismatch"})
    return claims


@router.websocket("/voice/stream")
async def voice_stream(
    websocket: WebSocket,
    settings: Settings = Depends(get_settings_dep),
    provider: SttProvider | None = Depends(get_stt_provider),
) -> None:
    await websocket.accept()
    try:
        claims = _authorise(
            settings,
            websocket.headers.get(TICKET_HEADER),
            websocket.headers.get("authorization"),
        )
        if provider is None:
            raise AppError(ErrorCode.VOICE_NOT_CONFIGURED)
        grant = await run_in_threadpool(_begin, settings, claims, provider.name)
    except AppError as error:
        logger.info("voice_refused code=%s reason=%s", error.code, error.details.get("reason"))
        await _send_and_close(websocket, _error_frame(error), _close_code(error))
        return
    await _Relay(websocket, settings, provider, grant).run()


def _close_code(error: AppError) -> int:
    if error.code == ErrorCode.VOICE_PROTOCOL:
        return 1008
    return _CLOSE_FOR_STATUS.get(error.status_code, 4400)


async def _send_and_close(
    websocket: WebSocket, frame: dict[str, Any] | None, code: int
) -> None:
    with contextlib.suppress(Exception):
        if frame is not None and websocket.application_state == WebSocketState.CONNECTED:
            await websocket.send_json(frame)
    with contextlib.suppress(Exception):
        if websocket.application_state == WebSocketState.CONNECTED:
            await websocket.close(code=code)


class _ClientGone(Exception):
    pass


class _Relay:
    """One push-to-talk utterance: phone audio -> STT vendor, transcripts -> phone."""

    def __init__(
        self,
        websocket: WebSocket,
        settings: Settings,
        provider: SttProvider,
        grant: voice.StreamGrant,
    ) -> None:
        self.ws = websocket
        self.settings = settings
        self.provider = provider
        self.grant = grant
        self.max_bytes = grant.reserved_ms * voice.BYTES_PER_MS
        self.audio_bytes = 0
        self.peak = 0  # loudest PCM16 sample seen (a number only; no audio kept)
        self.first_audio_at: float | None = None
        self.finish_at: float | None = None
        self.first_partial_ms: int | None = None
        self.final_ms: int | None = None
        self.client_gone = False

    async def _send(self, frame: dict[str, Any]) -> None:
        if self.client_gone:
            return
        try:
            await self.ws.send_json(frame)
        except Exception:
            self.client_gone = True

    async def _pump(self, stt: SttStream) -> None:
        """Relay vendor events to the phone until the final transcript."""
        async for event in stt.events():
            now = time.monotonic()
            if event.kind == "partial":
                if self.first_partial_ms is None and event.text and self.first_audio_at:
                    self.first_partial_ms = int((now - self.first_audio_at) * 1000)
                await self._send({"type": "partial", "text": event.text})
            else:
                if self.finish_at is not None:
                    self.final_ms = int((now - self.finish_at) * 1000)
                await self._send(
                    {"type": "final", "text": event.text, "language": event.language}
                )
                return

    async def _read_client(self, inbox: asyncio.Queue[dict[str, Any]]) -> None:
        while True:
            message = await self.ws.receive()
            # Bounded queue: when the relay is busy this waits instead of buffering.
            await inbox.put(message)
            # Every text frame ends the reading: "end", "cancel", or something that is a
            # protocol error. Nothing after it is ever taken in (review M-1).
            if message["type"] == "websocket.disconnect" or message.get("text") is not None:
                return

    async def _relay_audio(
        self, stt: SttStream, inbox: asyncio.Queue[dict[str, Any]], pump: asyncio.Task[None]
    ) -> str:
        """Forward audio until the user stops, a cap is hit, or the vendor ends.

        Returns the outcome so far. Raises _ClientGone, AppError (protocol) or SttError.
        """
        loop = asyncio.get_running_loop()
        deadline = (
            loop.time() + self.grant.reserved_ms / 1000 + self.settings.voice_stream_grace_s
        )
        while True:
            remaining = deadline - loop.time()
            if remaining <= 0:
                await self._send({"type": "limit", "reason": "time_cap"})
                return VoiceOutcome.TIME_CAP
            getter = asyncio.ensure_future(inbox.get())
            done, _ = await asyncio.wait(
                {getter, pump}, timeout=remaining, return_when=asyncio.FIRST_COMPLETED
            )
            if getter not in done:
                getter.cancel()
                if pump in done:
                    pump.result()  # re-raises a vendor error
                    raise SttError("unavailable", "vendor finished before the user did")
                continue  # deadline: handled at the top of the loop
            message = getter.result()
            if message["type"] == "websocket.disconnect":
                raise _ClientGone
            data = message.get("bytes")
            if data is not None:
                if len(data) > MAX_FRAME_BYTES:
                    raise AppError(
                        ErrorCode.VOICE_PROTOCOL, details={"reason": "frame_too_large"}
                    )
                if len(data) % 2:
                    raise AppError(
                        ErrorCode.VOICE_PROTOCOL, details={"reason": "odd_frame_length"}
                    )
                chunk = data[: self.max_bytes - self.audio_bytes]
                if chunk:
                    if self.first_audio_at is None:
                        self.first_audio_at = time.monotonic()
                    # Counted before it is sent, so a send that fails part-way is still
                    # settled as used, never as 0 (review L-2).
                    self.audio_bytes += len(chunk)
                    if len(chunk) >= 2:
                        self.peak = max(self.peak, max(abs(v) for v in memoryview(chunk[: len(chunk) - len(chunk) % 2]).cast('h')))
                    await stt.send_audio(chunk)
                # Nothing past the cap is ever forwarded (or billed).
                if self.audio_bytes >= self.max_bytes:
                    await self._send({"type": "limit", "reason": "utterance_cap"})
                    return VoiceOutcome.UTTERANCE_CAP
                continue
            try:
                command = json.loads(message.get("text") or "")
            except ValueError:
                command = None
            kind = command.get("type") if isinstance(command, dict) else None
            if kind == "end":
                return VoiceOutcome.COMPLETED
            if kind == "cancel":
                raise _ClientGone
            raise AppError(ErrorCode.VOICE_PROTOCOL, details={"reason": "unknown_message"})

    async def run(self) -> None:
        grant = self.grant
        outcome = VoiceOutcome.VENDOR_ERROR
        close_frame: dict[str, Any] | None = None
        close_code = 1000
        stt: SttStream | None = None
        tasks: list[asyncio.Task[Any]] = []
        try:
            stt = await self.provider.open(
                SttConfig(
                    language_code=grant.language_code,
                    sample_rate_hz=voice.SAMPLE_RATE_HZ,
                    keyterms=grant.keyterms,
                )
            )
            await self._send(
                {
                    "type": "ready",
                    "stream_id": str(grant.stream_id),
                    "max_ms": grant.reserved_ms,
                    "sample_rate_hz": voice.SAMPLE_RATE_HZ,
                }
            )
            inbox: asyncio.Queue[dict[str, Any]] = asyncio.Queue(maxsize=INBOX_FRAMES)
            reader = asyncio.create_task(self._read_client(inbox))
            pump = asyncio.create_task(self._pump(stt))
            tasks = [reader, pump]
            outcome = await self._relay_audio(stt, inbox, pump)
            # Stop reading the phone: after "end" or a cap nothing it sends is wanted,
            # and nothing it sends is queued (review M-1).
            reader.cancel()
            await stt.finish()
            self.finish_at = time.monotonic()
            try:
                await asyncio.wait_for(
                    asyncio.shield(pump), self.settings.voice_final_timeout_s
                )
            except TimeoutError as exc:
                raise SttError("timeout", "no final transcript in time") from exc
        except _ClientGone:
            outcome = VoiceOutcome.CLIENT_GONE
            self.client_gone = True
        except SttError as exc:
            # The vendor's detail goes to the log; the phone gets a neutral code.
            logger.warning("voice_vendor_error code=%s detail=%s", exc.code, exc.detail)
            timeout = exc.code == "timeout"
            outcome = VoiceOutcome.VENDOR_TIMEOUT if timeout else VoiceOutcome.VENDOR_ERROR
            error = AppError(
                ErrorCode.VOICE_STT_TIMEOUT if timeout else ErrorCode.VOICE_STT_UNAVAILABLE
            )
            close_frame, close_code = _error_frame(error), 1011
        except AppError as error:
            outcome = VoiceOutcome.PROTOCOL_ERROR
            close_frame, close_code = _error_frame(error), _close_code(error)
        except asyncio.CancelledError:
            # The server is shutting down or the transport went away underneath us.
            outcome = VoiceOutcome.CLIENT_GONE
            self.client_gone = True
            raise
        except Exception as exc:
            # A bug, not a vendor answer. Type only in the log -- an exception's text can
            # quote data -- and the phone gets the same neutral frame (review L-4).
            logger.error("voice_unexpected_error type=%s", type(exc).__name__)
            outcome = VoiceOutcome.VENDOR_ERROR
            close_frame = _error_frame(AppError(ErrorCode.VOICE_STT_UNAVAILABLE))
            close_code = 1011
        finally:
            # Shielded, with its own deadline: settling must happen even when this task
            # is being cancelled, or the shop is billed its full reservation.
            with anyio.CancelScope(shield=True, deadline=anyio.current_time() + 5):
                await self._clean_up(tasks, stt, outcome, close_frame, close_code)

    async def _clean_up(
        self,
        tasks: list[asyncio.Task[Any]],
        stt: SttStream | None,
        outcome: str,
        close_frame: dict[str, Any] | None,
        close_code: int,
    ) -> None:
        grant = self.grant
        for task in tasks:
            task.cancel()
        for task in tasks:
            with contextlib.suppress(BaseException):
                await task
        if stt is not None:
            with contextlib.suppress(Exception):
                await stt.aclose()
        audio_ms = voice.ms_of_pcm16(self.audio_bytes)
        try:
            await run_in_threadpool(
                _settle,
                grant,
                audio_ms=audio_ms,
                outcome=outcome,
                vendor=self.provider.name,
                first_partial_ms=self.first_partial_ms,
                final_ms=self.final_ms,
            )
        except Exception as exc:
            # The START row's full reservation stays counted: fails closed.
            logger.error(
                "voice_settle_failed stream=%s type=%s", grant.stream_id, type(exc).__name__
            )
        logger.info(
            "voice_stream stream=%s outcome=%s audio_ms=%s first_partial_ms=%s "
            "final_ms=%s vendor=%s peak=%s",
            grant.stream_id,
            outcome,
            audio_ms,
            self.first_partial_ms,
            self.final_ms,
            self.provider.name,
            self.peak,
        )
        if not self.client_gone:
            await _send_and_close(self.ws, close_frame, close_code)
