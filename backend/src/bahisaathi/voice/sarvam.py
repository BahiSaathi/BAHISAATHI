"""Sarvam `saaras:v4` realtime speech-to-text over WebSocket.

Protocol as documented by Sarvam (read 30 Nov 2026):

* https://docs.sarvam.ai/api/api-guides-tutorials/speech-to-text/realtime-streaming
* https://docs.sarvam.ai/api-reference/speech-to-text/transcribe/realtime/ws
* https://docs.sarvam.ai/api/api-guides-tutorials/speech-to-text/how-to/keyterms

Summary of what this adapter relies on:

* `wss://api.sarvam.ai/speech-to-text-realtime/ws`, header `Api-Subscription-Key`.
* Query: `language_code`, `model=saaras:v4`, `stream_type`, `encoding=linear16`,
  `sample_rate=16000`, `endpointing`, and `keyterms` -- a JSON array, at most 50 terms of
  at most 64 characters, `saaras:v4` only.
* Client messages are flat JSON keyed by `event`: `{"event":"audio_input","audio":
  "<base64>"}`, `speech_start` / `speech_end` / `flush` (manual endpointing), `end`.
  One audio frame may carry at most 500 ms (16,000 bytes at 16 kHz) on `fast`.
* Server messages: `session.begin`, `transcript.partial` / `transcript.final`
  (`text`, `utterance_idx`, optional `language`), `session.end` (`audio_duration_s`,
  the billed audio), `error` (`code`, `message`, `is_fatal`).

Push-to-talk already marks the utterance (D-003), so this uses **manual endpointing**:
`speech_start` when the stream opens, `speech_end` when the user releases, then `end`.
If the vendor still splits the speech into several utterances, their finals are joined
in order into the one final this adapter emits.

The API key is read from `SecretStr` only at connect time and only into the request
header. Audio is base64-encoded in memory and sent; it is never logged or stored, and
neither is any transcript. Vendor error *codes* are logged; vendor messages are not
forwarded to the phone.
"""

from __future__ import annotations

import asyncio
import base64
import contextlib
import json
import logging
import urllib.parse
from collections.abc import AsyncIterator, Sequence

from websockets.asyncio.client import ClientConnection, connect
from websockets.exceptions import ConnectionClosed, InvalidHandshake, InvalidStatus

from bahisaathi.voice.stt import SttConfig, SttError, TranscriptEvent

__all__ = ["MAX_KEYTERMS", "MAX_KEYTERM_CHARS", "SarvamRealtimeStt"]

logger = logging.getLogger("bahisaathi.voice.sarvam")

# The websockets library logs the whole handshake (request headers, so the API key) and
# every frame (base64 audio, keyterms in the URL, transcripts) at DEBUG. The connection
# gets its own logger, pinned to WARNING and not propagating, so no logging
# configuration -- however verbose -- can make it write any of that (review M-2).
# The library's own top-level loggers are pinned too, for the server side (main.py).
_WIRE_LOGGER = logging.getLogger("bahisaathi.voice.sarvam.wire")
_WIRE_LOGGER.setLevel(logging.WARNING)
_WIRE_LOGGER.propagate = False
_WIRE_LOGGER.addHandler(logging.NullHandler())

# Documented keyterm limits.
MAX_KEYTERMS = 50
MAX_KEYTERM_CHARS = 64
# 250 ms of PCM16 at 16 kHz: comfortably under the documented 500 ms frame limit.
_MAX_FRAME_BYTES = 8000


class SarvamRealtimeStt:
    """`SttProvider` for Sarvam's realtime endpoint."""

    name = "sarvam"

    def __init__(
        self,
        *,
        api_key: str,
        url: str,
        model: str,
        stream_type: str,
        connect_timeout_s: float,
        endpointing: str = "manual",
    ) -> None:
        if not api_key:
            raise ValueError("SarvamRealtimeStt needs an API key")
        self._api_key = api_key
        self._url = url
        self._model = model
        self._stream_type = stream_type
        self._connect_timeout_s = connect_timeout_s
        self._endpointing = endpointing

    def build_url(self, config: SttConfig) -> str:
        """The connection URL. Public so a test can check the query without a network."""
        query: dict[str, str] = {
            "language_code": config.language_code,
            "model": self._model,
            "stream_type": self._stream_type,
            "encoding": "linear16",
            "sample_rate": str(config.sample_rate_hz),
            "endpointing": self._endpointing,
        }
        terms = clean_keyterms(config.keyterms)
        if terms:
            query["keyterms"] = json.dumps(terms, ensure_ascii=False)
        return f"{self._url}?{urllib.parse.urlencode(query)}"

    async def open(self, config: SttConfig) -> _SarvamStream:
        url = self.build_url(config)
        try:
            ws = await connect(
                url,
                additional_headers={"Api-Subscription-Key": self._api_key},
                open_timeout=self._connect_timeout_s,
                max_size=2**20,
                # Our own 60 s cap is far below the vendor's 60 s *inactivity* timeout
                # concern: audio flows the whole time, so no keepalive is needed.
                ping_interval=None,
                logger=_WIRE_LOGGER,
            )
        except InvalidStatus as exc:
            # The status only (401/403/429...), never the response body.
            raise SttError(
                "unavailable", f"handshake status {exc.response.status_code}"
            ) from exc
        except TimeoutError as exc:
            raise SttError("timeout", "connect timed out") from exc
        except (InvalidHandshake, OSError) as exc:
            raise SttError("unavailable", f"connect failed: {type(exc).__name__}") from exc
        stream = _SarvamStream(ws, manual=self._endpointing == "manual")
        try:
            await stream.start()
        except BaseException:
            # Never leave the vendor socket or its reader behind (review L-5).
            await stream.aclose()
            raise
        return stream


def clean_keyterms(terms: Sequence[str]) -> list[str]:
    """Apply the documented limits: <= 50 distinct terms of <= 64 characters.

    A name longer than 64 characters is dropped rather than cut: a truncated name is a
    different word, and biasing towards it would be worse than not biasing.
    """
    out: list[str] = []
    seen: set[str] = set()
    for raw in terms:
        term = " ".join(raw.split())
        key = term.casefold()
        if not term or len(term) > MAX_KEYTERM_CHARS or key in seen:
            continue
        seen.add(key)
        out.append(term)
        if len(out) == MAX_KEYTERMS:
            break
    return out


class _SarvamStream:
    def __init__(self, ws: ClientConnection, *, manual: bool) -> None:
        self._ws = ws
        self._manual = manual
        self._queue: asyncio.Queue[TranscriptEvent | SttError | None] = asyncio.Queue()
        self._reader: asyncio.Task[None] | None = None
        self._finals: list[str] = []
        self._finished = False
        self._language: str | None = None

    async def start(self) -> None:
        self._reader = asyncio.create_task(self._read())
        if self._manual:
            await self._send({"event": "speech_start"})

    async def _send(self, message: dict[str, str]) -> None:
        try:
            await self._ws.send(json.dumps(message))
        except ConnectionClosed as exc:
            raise SttError("unavailable", f"vendor closed: {exc.rcvd}") from exc

    async def send_audio(self, pcm16: bytes) -> None:
        for start in range(0, len(pcm16), _MAX_FRAME_BYTES):
            chunk = pcm16[start : start + _MAX_FRAME_BYTES]
            await self._send(
                {"event": "audio_input", "audio": base64.b64encode(chunk).decode("ascii")}
            )

    async def finish(self) -> None:
        if self._finished:
            return
        self._finished = True
        if self._manual:
            await self._send({"event": "speech_end"})
        await self._send({"event": "end"})

    def _joined(self, current: str = "") -> str:
        parts = [*self._finals, current] if current else list(self._finals)
        return " ".join(p.strip() for p in parts if p.strip())

    async def _read(self) -> None:
        """Turn vendor messages into port events. Runs until the vendor closes."""
        clean_end = False
        try:
            async for raw in self._ws:
                if isinstance(raw, bytes):
                    continue
                try:
                    message = json.loads(raw)
                except ValueError:
                    logger.warning("sarvam: non-JSON message ignored")
                    continue
                event = message.get("event")
                if event == "transcript.partial":
                    self._language = message.get("language") or self._language
                    await self._queue.put(
                        TranscriptEvent(
                            "partial", self._joined(message.get("text") or ""), self._language
                        )
                    )
                elif event == "transcript.final":
                    self._language = message.get("language") or self._language
                    text = (message.get("text") or "").strip()
                    if text:
                        self._finals.append(text)
                    await self._queue.put(
                        TranscriptEvent("partial", self._joined(), self._language)
                    )
                elif event == "session.end":
                    clean_end = True
                    logger.info(
                        "sarvam: session.end audio_duration_s=%s utterances=%s",
                        message.get("audio_duration_s"),
                        message.get("total_utterances"),
                    )
                    break
                elif event == "error":
                    code = str(message.get("code") or "unknown")
                    if message.get("is_fatal", True):
                        logger.warning("sarvam: fatal error code=%s", code)
                        await self._queue.put(SttError("unavailable", f"vendor error {code}"))
                        return
                    logger.info("sarvam: non-fatal error code=%s", code)
                # session.begin, vad.*, config.updated, pong: nothing to relay.
        except ConnectionClosed as exc:
            if not self._finished or exc.rcvd is None or exc.rcvd.code != 1000:
                code = exc.rcvd.code if exc.rcvd else None
                logger.warning("sarvam: connection closed code=%s", code)
                await self._queue.put(SttError("unavailable", f"vendor closed {code}"))
                return
            clean_end = True
        if not self._finished and not clean_end:
            await self._queue.put(SttError("unavailable", "vendor ended the stream early"))
            return
        await self._queue.put(TranscriptEvent("final", self._joined(), self._language))
        await self._queue.put(None)

    async def events(self) -> AsyncIterator[TranscriptEvent]:
        while True:
            item = await self._queue.get()
            if item is None:
                return
            if isinstance(item, SttError):
                raise item
            yield item
            if item.kind == "final":
                return

    async def aclose(self) -> None:
        if self._reader is not None:
            self._reader.cancel()
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await self._reader
        with contextlib.suppress(Exception):
            await self._ws.close()
