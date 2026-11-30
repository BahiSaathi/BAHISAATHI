"""The Sarvam adapter against a local stand-in server, plus the pure voice helpers.

Offline: no database and no network beyond 127.0.0.1. The stand-in speaks the message
schema documented by Sarvam (see voice/sarvam.py for the URLs) so the adapter's
protocol handling is exercised without a key or a paid call. It proves the adapter
follows the documented protocol; it does not prove Sarvam behaves as documented --
that is what the live measurement in docs/VOICE.md is for.
"""

from __future__ import annotations

import asyncio
import json
import logging

import pytest
from websockets.asyncio.server import serve

from bahisaathi.config import Settings
from bahisaathi.voice import service as voice
from bahisaathi.voice.sarvam import SarvamRealtimeStt, clean_keyterms
from bahisaathi.voice.stt import SttConfig, SttError
from tests.factories.sarvam_stand_in import KEY, SILENT, StandIn


def _adapter(url: str) -> SarvamRealtimeStt:
    return SarvamRealtimeStt(
        api_key=KEY, url=url, model="saaras:v4", stream_type="balanced", connect_timeout_s=2
    )


async def _run(stand_in: StandIn, audio: bytes, *, keyterms=()) -> list:
    async with serve(stand_in.handler, "127.0.0.1", 0, logger=SILENT) as server:
        port = server.sockets[0].getsockname()[1]
        stt = await _adapter(f"ws://127.0.0.1:{port}/speech-to-text-realtime/ws").open(
            SttConfig(language_code="hi-IN", keyterms=keyterms)
        )
        events = []
        try:
            await stt.send_audio(audio)
            await stt.finish()
            async for event in stt.events():
                events.append(event)
        finally:
            await stt.aclose()
        return events


def test_the_adapter_speaks_the_documented_protocol():
    stand_in = StandIn()
    audio = bytes(range(256)) * 50  # 12,800 bytes = 400 ms: split into frames <= 500 ms
    events = asyncio.run(_run(stand_in, audio, keyterms=["Ramesh Kirana", "Parle-G"]))

    assert stand_in.headers.get("api-subscription-key") == KEY
    assert stand_in.query["model"] == ["saaras:v4"]
    assert stand_in.query["language_code"] == ["hi-IN"]
    assert stand_in.query["sample_rate"] == ["16000"]
    assert stand_in.query["encoding"] == ["linear16"]
    assert stand_in.query["endpointing"] == ["manual"]
    assert json.loads(stand_in.query["keyterms"][0]) == ["Ramesh Kirana", "Parle-G"]
    assert KEY not in json.dumps(stand_in.query), "the key must never be in the URL"

    assert stand_in.events[0] == "speech_start"
    assert stand_in.events[-2:] == ["speech_end", "end"]
    assert set(stand_in.events[1:-2]) == {"audio_input"}
    assert bytes(stand_in.audio) == audio

    assert events[0].kind == "partial" and events[0].text == "Ramesh"
    assert events[-1].kind == "final" and events[-1].text == "Ramesh ko paanch sau"
    assert events[-1].language == "hi-IN"


def test_several_vendor_utterances_become_one_final():
    events = asyncio.run(_run(StandIn("two_utterances"), b"\x00\x00" * 1600))
    assert events[-1].kind == "final"
    assert events[-1].text == "Ramesh ko paanch sau"


def test_a_fatal_vendor_error_is_a_neutral_stt_error():
    with pytest.raises(SttError) as caught:
        asyncio.run(_run(StandIn("fatal"), b"\x00\x00" * 3200))
    assert caught.value.code == "unavailable"
    assert "must not reach" not in str(caught.value)


def test_a_refused_handshake_is_unavailable_and_does_not_echo_the_body():
    async def go():
        def refuse(conn, request):
            return conn.respond(403, "secret vendor body")

        async with serve(lambda c: None, "127.0.0.1", 0, process_request=refuse) as server:
            port = server.sockets[0].getsockname()[1]
            await _adapter(f"ws://127.0.0.1:{port}/ws").open(SttConfig())

    with pytest.raises(SttError) as caught:
        asyncio.run(go())
    assert caught.value.code == "unavailable"
    assert "403" in caught.value.detail and "secret vendor body" not in caught.value.detail


def test_nothing_listening_is_unavailable():
    async def go():
        await _adapter("ws://127.0.0.1:9/ws").open(SttConfig())

    with pytest.raises(SttError):
        asyncio.run(go())


def test_keyterms_follow_the_documented_limits():
    terms = [f"Naam {i}" for i in range(80)] + ["x" * 65, "naam 1", "  Naam   2 "]
    cleaned = clean_keyterms(terms)
    assert len(cleaned) == 50
    assert all(len(t) <= 64 for t in cleaned)
    assert len({t.casefold() for t in cleaned}) == 50
    assert "x" * 65 not in cleaned


def test_keyterms_interleave_customers_and_products():
    vocab = {"customers": ["A", "B", "C"], "products": ["p"]}
    assert voice.keyterms_for(vocab) == ["A", "p", "B", "C"]


def test_the_key_never_appears_in_settings_repr():
    settings = Settings(sarvam_api_key="sk_live_never_printed")
    assert "sk_live_never_printed" not in repr(settings)
    assert "sk_live_never_printed" not in str(settings.model_dump())


def test_a_ticket_is_not_an_access_token_and_vice_versa():
    import uuid

    from bahisaathi.core import security
    from bahisaathi.core.errors import AppError

    settings = Settings(jwt_secret="offline-test-secret")
    ids = dict(tenant_id=uuid.uuid4(), user_id=uuid.uuid4(), device_id=uuid.uuid4())
    ticket, ttl = voice.issue_ticket(settings, language_code="hi-IN", **ids)
    assert ttl == 60
    claims = voice.decode_ticket(settings, ticket)
    assert (claims.tenant_id, claims.user_id, claims.device_id) == tuple(ids.values())
    with pytest.raises(security.TokenError):
        security.decode_access_token(ticket, settings.jwt_secret)
    access = security.issue_access_token(
        security.AccessClaims(role="OWNER", reauth_at=None, **ids), settings.jwt_secret
    )
    with pytest.raises(AppError):
        voice.decode_ticket(settings, access)


def test_debug_logging_never_writes_the_key_names_audio_or_transcript(caplog):
    """Review M-2: websockets logs handshake headers and every frame at DEBUG. With the
    most verbose logging switched on, none of the key, a keyterm, the audio or the
    transcript may reach a log record."""
    caplog.set_level(logging.DEBUG)
    # As verbose as anyone could make the library's client side; the stand-in (the
    # test's own server) logs to a silenced logger of its own.
    for name in ("websockets", "websockets.client"):
        caplog.set_level(logging.DEBUG, logger=name)
    audio = bytes(range(256)) * 25
    events = asyncio.run(_run(StandIn(), audio, keyterms=["Ramesh Kirana", "Parle-G"]))
    assert events[-1].text == "Ramesh ko paanch sau"
    logged = "\n".join(r.getMessage() for r in caplog.records)
    assert KEY not in logged
    assert "Kirana" not in logged and "Parle" not in logged
    assert "paanch" not in logged
    assert "audio_input" not in logged
    import base64

    assert base64.b64encode(audio[:300]).decode()[:40] not in logged


def test_a_failed_speech_start_closes_the_vendor_socket_and_reader():
    """Review L-5: if the first message cannot be sent, nothing is left open."""
    closed = asyncio.Event()

    async def go():
        async def handler(conn):
            await conn.close()  # hang up straight after the handshake
            closed.set()

        async with serve(handler, "127.0.0.1", 0) as server:
            port = server.sockets[0].getsockname()[1]
            adapter = _adapter(f"ws://127.0.0.1:{port}/ws")
            opened = []
            original = adapter.open

            # Delay speech_start until the server has hung up, so the send fails.
            from bahisaathi.voice import sarvam

            real_start = sarvam._SarvamStream.start

            async def late_start(self):
                await closed.wait()
                await asyncio.sleep(0.05)
                opened.append(self)
                await real_start(self)

            sarvam._SarvamStream.start = late_start
            try:
                with pytest.raises(SttError):
                    await original(SttConfig())
            finally:
                sarvam._SarvamStream.start = real_start
            stream = opened[0]
            assert stream._reader is not None and stream._reader.done()
            assert stream._ws.state.name == "CLOSED"

    asyncio.run(go())
