"""A local stand-in for Sarvam's realtime STT WebSocket, for automated tests only (rule 10).

It speaks the message schema Sarvam documents (see `voice/sarvam.py` for the URLs), so
the real `SarvamRealtimeStt` adapter can be exercised end to end -- handshake header,
query, base64 audio frames, partials, finals -- without a key, a network or a paid call.
It proves the adapter follows the documented protocol, not that Sarvam does.

`StandIn` runs inside whatever event loop the test uses; `running_stand_in()` runs one
on its own thread and loop, for tests where the adapter lives inside the app under a
TestClient.
"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
import threading
import urllib.parse
from collections.abc import Iterator
from contextlib import contextmanager

from websockets.asyncio.server import serve

__all__ = ["KEY", "SILENT", "StandIn", "running_stand_in"]

# Not a real key: only ever sent to 127.0.0.1.
KEY = "test-key-not-real"

# The stand-in's own server log, silenced: it is the *test's* server, and its handshake
# log (which would show the headers it received) must not be mistaken for ours.
SILENT = logging.getLogger("tests.sarvam_stand_in")
SILENT.setLevel(logging.CRITICAL)
SILENT.propagate = False


class StandIn:
    """Records what the adapter sent; answers per `behaviour`."""

    def __init__(
        self, behaviour: str = "ok", final_text: str = "Ramesh ko paanch sau"
    ) -> None:
        self.behaviour = behaviour
        self.final_text = final_text
        self.events: list[str] = []
        self.audio = bytearray()
        self.headers: dict[str, str] = {}
        self.query: dict[str, list[str]] = {}

    async def handler(self, conn) -> None:
        self.headers = dict(conn.request.headers)
        self.query = urllib.parse.parse_qs(urllib.parse.urlsplit(conn.request.path).query)
        await conn.send(json.dumps({"event": "session.begin", "request_id": "r1"}))
        async for raw in conn:
            message = json.loads(raw)
            event = message["event"]
            self.events.append(event)
            if event == "audio_input":
                self.audio.extend(base64.b64decode(message["audio"]))
                if self.behaviour == "fatal" and len(self.audio) >= 3200:
                    await conn.send(json.dumps(
                        {"event": "error", "code": "internal", "is_fatal": True,
                         "message": "vendor text that must not reach the phone"}
                    ))
                    return
                await conn.send(json.dumps(
                    {"event": "transcript.partial", "utterance_idx": 0, "text": "Ramesh"}
                ))
            elif event == "speech_end":
                if self.behaviour == "two_utterances":
                    await conn.send(json.dumps(
                        {"event": "transcript.final", "utterance_idx": 0, "text": "Ramesh ko"}
                    ))
                    await conn.send(json.dumps(
                        {"event": "transcript.final", "utterance_idx": 1, "text": "paanch sau"}
                    ))
                else:
                    await conn.send(json.dumps(
                        {"event": "transcript.final", "utterance_idx": 0,
                         "text": self.final_text, "language": "hi-IN"}
                    ))
            elif event == "end":
                await conn.send(json.dumps(
                    {"event": "session.end", "audio_duration_s": 0.2, "total_utterances": 1}
                ))
                return


@contextmanager
def running_stand_in(stand_in: StandIn) -> Iterator[str]:
    """Serve `stand_in` on 127.0.0.1 from a background thread; yields its ws:// URL."""
    ready = threading.Event()
    stop: dict[str, object] = {}

    def run() -> None:
        loop = asyncio.new_event_loop()
        stop["loop"] = loop

        async def main() -> None:
            done = asyncio.Event()
            stop["done"] = done
            async with serve(stand_in.handler, "127.0.0.1", 0, logger=SILENT) as server:
                stop["port"] = server.sockets[0].getsockname()[1]
                ready.set()
                await done.wait()

        loop.run_until_complete(main())
        loop.close()

    thread = threading.Thread(target=run, daemon=True)
    thread.start()
    if not ready.wait(5):
        raise RuntimeError("stand-in server did not start")
    try:
        yield f"ws://127.0.0.1:{stop['port']}/speech-to-text-realtime/ws"
    finally:
        loop: asyncio.AbstractEventLoop = stop["loop"]  # type: ignore[assignment]
        loop.call_soon_threadsafe(stop["done"].set)  # type: ignore[union-attr]
        thread.join(5)
