"""The speech-to-text port: what the stream route needs from any STT vendor.

Deliberately narrow, so a vendor swap touches one adapter file and one settings key
(D-004). Audio goes in as raw PCM16 little-endian mono bytes; transcript events come
out. Nothing here knows about tickets, shops or the database.

One `SttStream` is one push-to-talk utterance:

    stream = await provider.open(config)
    await stream.send_audio(chunk)      # any number of times
    await stream.finish()               # the user released the button
    async for event in stream.events(): # partials, then exactly one final
        ...
    await stream.aclose()               # always, also on error

`events()` ends after the `final` event. Vendor failures surface as `SttError` with a
vendor-neutral `code`; the vendor's own message is kept for the server log only and is
never sent to the phone.
"""

from __future__ import annotations

from collections.abc import AsyncIterator, Sequence
from dataclasses import dataclass, field
from typing import Literal, Protocol

__all__ = [
    "SttConfig",
    "SttError",
    "SttProvider",
    "SttStream",
    "TranscriptEvent",
]


@dataclass(frozen=True, slots=True)
class SttConfig:
    language_code: str = "hi-IN"
    sample_rate_hz: int = 16000
    # Biasing vocabulary: the shop's own customer and product names. Adapters that
    # cannot bias simply ignore it.
    keyterms: Sequence[str] = field(default_factory=tuple)


@dataclass(frozen=True, slots=True)
class TranscriptEvent:
    kind: Literal["partial", "final"]
    # For a partial: the whole utterance so far (not a delta), so the phone can simply
    # replace what it shows. For the final: the whole utterance.
    text: str
    language: str | None = None


class SttError(Exception):
    """A vendor failure, in vendor-neutral terms.

    `code` is one of "unavailable" (connect/auth/quota/internal) or "timeout". `detail`
    is for the server log -- it may quote the vendor -- and is never sent to a client.
    """

    def __init__(self, code: Literal["unavailable", "timeout"], detail: str = "") -> None:
        self.code = code
        self.detail = detail
        super().__init__(f"stt {code}: {detail}")


class SttStream(Protocol):
    async def send_audio(self, pcm16: bytes) -> None: ...

    async def finish(self) -> None: ...

    def events(self) -> AsyncIterator[TranscriptEvent]: ...

    async def aclose(self) -> None: ...


class SttProvider(Protocol):
    #: Short, stable vendor name recorded on the usage row ("sarvam").
    name: str

    async def open(self, config: SttConfig) -> SttStream: ...
