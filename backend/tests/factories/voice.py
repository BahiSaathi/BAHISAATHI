"""A deterministic speech-to-text double, for automated tests only (CLAUDE.md rule 10).

It "recognises" a fixed script: after every `partial_every_bytes` of audio it emits a
partial with one more word of `script`, and on `finish()` the final is the whole script.
It never looks at what the audio contains. Failure modes are switched on per instance,
so a test can make the vendor refuse to connect, fail mid-stream, or never finalise.

It keeps a count of the bytes it received (and, for the no-retention test, the bytes
themselves, in this test process's memory only).
"""

from __future__ import annotations

import asyncio
import threading
from collections.abc import AsyncIterator
from dataclasses import dataclass, field

from bahisaathi.voice.stt import SttConfig, SttError, TranscriptEvent

__all__ = ["FakeStt", "FakeSttStream"]


@dataclass
class FakeStt:
    script: str = "Ramesh ko paanch sau udhaar"
    partial_every_bytes: int = 3200  # 100 ms of 16 kHz PCM16
    fail_on_open: bool = False
    fail_after_bytes: int | None = None
    never_final: bool = False
    # Raise on the send that would take the total past this many bytes (the bytes of
    # that send are not "received"): a vendor that dies in the middle of a frame.
    fail_send_at_bytes: int | None = None
    # While set, every send waits: a slow vendor, to show the server does not buffer.
    hold_audio: threading.Event = field(default_factory=threading.Event)
    name: str = "fake"
    streams: list[FakeSttStream] = field(default_factory=list)

    async def open(self, config: SttConfig) -> FakeSttStream:
        if self.fail_on_open:
            raise SttError("unavailable", "fake vendor refused the connection")
        stream = FakeSttStream(self, config)
        self.streams.append(stream)
        return stream

    @property
    def last(self) -> FakeSttStream:
        return self.streams[-1]


class FakeSttStream:
    def __init__(self, owner: FakeStt, config: SttConfig) -> None:
        self.owner = owner
        self.config = config
        self.received = bytearray()
        self.finished = False
        self.closed = False
        self._words = owner.script.split()
        self._emitted = 0
        self._queue: asyncio.Queue[TranscriptEvent | SttError] = asyncio.Queue()

    @property
    def bytes_received(self) -> int:
        return len(self.received)

    async def send_audio(self, pcm16: bytes) -> None:
        while self.owner.hold_audio.is_set():
            await asyncio.sleep(0.01)
        fail_at = self.owner.fail_send_at_bytes
        if fail_at is not None and len(self.received) + len(pcm16) >= fail_at:
            raise SttError("unavailable", "fake vendor dropped mid-frame")
        before = len(self.received)
        self.received.extend(pcm16)
        limit = self.owner.fail_after_bytes
        if limit is not None and len(self.received) >= limit > before:
            await self._queue.put(SttError("unavailable", "fake vendor failed mid-stream"))
            return
        every = self.owner.partial_every_bytes
        while (self._emitted + 1) * every <= len(self.received) and self._emitted < len(
            self._words
        ):
            self._emitted += 1
            await self._queue.put(
                TranscriptEvent("partial", " ".join(self._words[: self._emitted]))
            )

    async def finish(self) -> None:
        self.finished = True
        if not self.owner.never_final:
            await self._queue.put(TranscriptEvent("final", self.owner.script, "hi-IN"))

    async def events(self) -> AsyncIterator[TranscriptEvent]:
        while True:
            item = await self._queue.get()
            if isinstance(item, SttError):
                raise item
            yield item
            if item.kind == "final":
                return

    async def aclose(self) -> None:
        self.closed = True
