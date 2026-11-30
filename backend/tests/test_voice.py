"""Voice V1 (D-057): tickets, the transcript stream, limits, no audio kept, vocabulary.

Needs a real PostgreSQL. The STT vendor is the deterministic fake from
tests/factories/voice.py, injected through FastAPI's dependency override, so no test
here ever reaches Sarvam or spends money -- even on a machine whose environment holds a
real `BAHI_SARVAM_API_KEY`.
"""

from __future__ import annotations

import base64
import builtins
import dataclasses
import datetime as dt
import io
import json
import logging
import os
import threading
import time
import uuid

import jwt
import pytest
from pydantic import SecretStr
from sqlalchemy import text
from starlette.websockets import WebSocket, WebSocketDisconnect

from bahisaathi.api import routes_voice
from bahisaathi.api.deps import get_settings_dep
from bahisaathi.api.routes_voice import get_stt_provider
from bahisaathi.core import security
from bahisaathi.core.errors import AppError
from bahisaathi.db.session import tenant_session
from bahisaathi.inventory import service as inventory
from bahisaathi.ledger import service as ledger_service
from bahisaathi.main import app
from bahisaathi.voice import service as voice
from bahisaathi.voice.sarvam import SarvamRealtimeStt
from tests.factories import (
    assertion_headers,
    generate_keypair,
    next_phone,
    owner_session,
    signed_owner_post,
)
from tests.factories.sarvam_stand_in import KEY as STAND_IN_KEY
from tests.factories.sarvam_stand_in import StandIn, running_stand_in
from tests.factories.voice import FakeStt

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

SCRIPT = "Ramesh ko paanch sau udhaar"
FRAME_MS = 100
BYTES_PER_MS = 32  # 16 kHz x 2 bytes


# ------------------------------------------------------------------ helpers


def _pcm(ms: int, pattern: bytes = b"\x10\x00\xf0\xff") -> bytes:
    n = ms * BYTES_PER_MS
    return (pattern * (n // len(pattern) + 1))[:n]


def _sign_in(client, otp_sender, phone: str):
    private, der = generate_keypair()
    requested = client.post("/v1/auth/otp/request", json={"phone": phone})
    assert requested.status_code == 200, requested.text
    verified = client.post(
        "/v1/auth/otp/verify",
        json={
            "request_id": requested.json()["request_id"],
            "code": otp_sender.last_code(),
            "phone": phone,
            "device_public_key_b64": base64.b64encode(der).decode(),
            "device_kind": "PERSONAL",
        },
    )
    assert verified.status_code == 200, verified.text
    return verified.json(), private


class Phone:
    """One signed-in device: its access token and its private key."""

    def __init__(self, session: dict, private) -> None:
        self.session = session
        self.private = private
        self.token = session["access_token"]
        self.claims = security.decode_access_token(
            self.token, "test-secret-not-used-in-production"
        )

    @property
    def bearer(self) -> dict[str, str]:
        return {"Authorization": f"Bearer {self.token}"}


def _onboard(client, otp_sender, shop_name: str = "Voice Kirana") -> tuple[Phone, str]:
    phone = next_phone()
    created = client.post(
        "/v1/shops", json={"shop_name": shop_name, "owner_phone": phone, "owner_name": "Owner"}
    )
    assert created.status_code == 201, created.text
    return Phone(*_sign_in(client, otp_sender, phone)), phone


def _ticket_response(client, phone: Phone, language_code: str = "hi-IN"):
    body = json.dumps({"language_code": language_code}, separators=(",", ":")).encode()
    headers = {
        **phone.bearer,
        "Content-Type": "application/json",
        **assertion_headers(phone.private, method="POST", path="/v1/voice/ticket", body=body),
    }
    return client.post("/v1/voice/ticket", content=body, headers=headers)


def _ticket(client, phone: Phone) -> dict:
    response = _ticket_response(client, phone)
    assert response.status_code == 200, response.text
    return response.json()


def _connect(client, ticket: str, phone: Phone | None):
    headers = {**(phone.bearer if phone is not None else {}), "X-Voice-Ticket": ticket}
    return client.websocket_connect("/v1/voice/stream", headers=headers)


def _drain(ws) -> tuple[list[dict], int]:
    """Every frame the server sends, and the close code it ends with."""
    frames: list[dict] = []
    while True:
        try:
            frames.append(ws.receive_json())
        except WebSocketDisconnect as closed:
            return frames, closed.code


def _speak(client, ticket: str, phone: Phone, ms: int, *, pattern: bytes | None = None):
    """Open, wait for ready, send `ms` of audio in 100 ms frames, then "end"."""
    with _connect(client, ticket, phone) as ws:
        ready = ws.receive_json()
        assert ready["type"] == "ready", ready
        audio = _pcm(ms) if pattern is None else _pcm(ms, pattern)
        step = FRAME_MS * BYTES_PER_MS
        for start in range(0, len(audio), step):
            ws.send_bytes(audio[start : start + step])
        ws.send_json({"type": "end"})
        frames, code = _drain(ws)
    return ready, frames, code


def _refused(client, ticket: str, phone: Phone | None) -> tuple[dict, int]:
    with _connect(client, ticket, phone) as ws:
        frames, code = _drain(ws)
    assert len(frames) == 1, frames
    assert frames[0]["type"] == "error", frames
    return frames[0], code


def _usage(admin_session, tenant_id) -> list:
    admin_session.rollback()
    return admin_session.execute(
        text(
            "SELECT kind, audio_ms, outcome, first_partial_ms, final_ms "
            "FROM bahi.voice_usage WHERE tenant_id = :t ORDER BY created_at, kind DESC"
        ),
        {"t": tenant_id},
    ).all()


def _used_ms(admin_session, tenant_id) -> int:
    return sum(row.audio_ms for row in _usage(admin_session, tenant_id))


def _wait_for_settle(admin_session, tenant_id, count: int = 1, timeout: float = 5.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        rows = [r for r in _usage(admin_session, tenant_id) if r.kind == "SETTLE"]
        if len(rows) >= count:
            return rows
        time.sleep(0.05)
    raise AssertionError("the stream never settled")


@pytest.fixture
def fake_stt():
    fake = FakeStt(script=SCRIPT)
    app.dependency_overrides[get_stt_provider] = lambda: fake
    return fake


@pytest.fixture
def voice_settings(settings):
    """Override voice settings for one test; returns a function taking the overrides."""

    def _apply(**overrides):
        changed = settings.model_copy(update=overrides)
        app.dependency_overrides[get_settings_dep] = lambda: changed
        return changed

    return _apply


# ------------------------------------------------------------------ tickets


class TestTicket:
    def test_an_unsigned_ticket_request_is_refused(self, client, otp_sender, fake_stt):
        phone, _ = _onboard(client, otp_sender)
        response = client.post(
            "/v1/voice/ticket", json={"language_code": "hi-IN"}, headers=phone.bearer
        )
        assert response.status_code == 401
        assert response.json()["error"]["code"] == "DEVICE_ASSERTION_INVALID"

    def test_a_signed_request_gets_a_short_lived_ticket_and_nothing_is_stored(
        self, client, otp_sender, fake_stt, admin_session
    ):
        phone, _ = _onboard(client, otp_sender)
        body = _ticket(client, phone)
        assert body["expires_in_s"] == 60
        assert body["max_utterance_ms"] == 60_000
        assert body["sample_rate_hz"] == 16000
        assert body["encoding"] == "pcm_s16le"
        assert body["stream_path"] == "/v1/voice/stream"
        assert body["ticket"] != phone.token
        assert _usage(admin_session, phone.claims.tenant_id) == []

    def test_an_unknown_language_is_refused(self, client, otp_sender, fake_stt):
        phone, _ = _onboard(client, otp_sender)
        assert _ticket_response(client, phone, "or-IN").status_code == 422

    def test_without_a_vendor_key_voice_says_it_is_not_configured(
        self, client, otp_sender, voice_settings
    ):
        phone, _ = _onboard(client, otp_sender)
        voice_settings(sarvam_api_key=SecretStr(""))
        response = _ticket_response(client, phone)
        assert response.status_code == 503
        assert response.json()["error"]["code"] == "VOICE_NOT_CONFIGURED"

    def test_an_expired_ticket_is_refused(
        self, client, otp_sender, fake_stt, settings, admin_session
    ):
        phone, _ = _onboard(client, otp_sender)
        c = phone.claims
        stale, _ = voice.issue_ticket(
            settings, tenant_id=c.tenant_id, user_id=c.user_id, device_id=c.device_id,
            language_code="hi-IN", now=int(time.time()) - 61,
        )
        error, code = _refused(client, stale, phone)
        assert (error["code"], error["details"]["reason"], code) == (
            "VOICE_TICKET_INVALID", "ticket_expired", 4401,
        )
        # Inside its 60 seconds the same kind of ticket works.
        fresh, _ = voice.issue_ticket(
            settings, tenant_id=c.tenant_id, user_id=c.user_id, device_id=c.device_id,
            language_code="hi-IN", now=int(time.time()) - 50,
        )
        _, frames, code = _speak(client, fresh, phone, 200)
        assert code == 1000 and frames[-1]["type"] == "final"
        assert fake_stt.streams and len(fake_stt.streams) == 1

    def test_a_ticket_works_once(self, client, otp_sender, fake_stt, admin_session):
        phone, _ = _onboard(client, otp_sender)
        ticket = _ticket(client, phone)["ticket"]
        _, frames, code = _speak(client, ticket, phone, 200)
        assert code == 1000 and frames[-1]["type"] == "final"

        error, code = _refused(client, ticket, phone)
        assert (error["details"]["reason"], code) == ("ticket_used", 4401)
        assert len(fake_stt.streams) == 1, "a reused ticket must never reach the vendor"
        rows = _usage(admin_session, phone.claims.tenant_id)
        starts = [r for r in rows if r.kind == "START"]
        assert len(starts) == 1

    def test_a_ticket_cannot_be_used_from_another_shop(self, client, otp_sender, fake_stt):
        shop_a, _ = _onboard(client, otp_sender, "Shop A")
        shop_b, _ = _onboard(client, otp_sender, "Shop B")
        ticket_a = _ticket(client, shop_a)["ticket"]
        error, code = _refused(client, ticket_a, shop_b)
        assert (error["details"]["reason"], code) == ("wrong_shop", 4401)
        assert fake_stt.streams == []

    def test_a_ticket_is_bound_to_the_device_that_asked_for_it(
        self, client, otp_sender, fake_stt
    ):
        first, phone_number = _onboard(client, otp_sender)
        # The same owner, signed in on a second phone of the same shop.
        second = Phone(*_sign_in(client, otp_sender, phone_number))
        assert second.claims.device_id != first.claims.device_id
        ticket = _ticket(client, first)["ticket"]

        error, code = _refused(client, ticket, second)
        assert (error["details"]["reason"], code) == ("device_mismatch", 4401)
        # A ticket with no bearer token at all opens nothing either.
        error, code = _refused(client, ticket, None)
        assert (error["code"], code) == ("AUTH_REQUIRED", 4401)
        assert fake_stt.streams == []
        # The right device still can (the refusals did not consume it).
        _, frames, code = _speak(client, ticket, first, 200)
        assert code == 1000 and frames[-1]["type"] == "final"

    def test_forged_and_borrowed_tokens_are_not_tickets(
        self, client, otp_sender, fake_stt, settings
    ):
        phone, _ = _onboard(client, otp_sender)
        c = phone.claims
        # Same claims, signed with the access-token secret instead of the ticket key.
        forged = jwt.encode(
            {"aud": "bahisaathi:voice-stream", "tid": str(c.tenant_id),
             "sub": str(c.user_id), "did": str(c.device_id), "lang": "hi-IN",
             "iat": int(time.time()), "exp": int(time.time()) + 60, "jti": "x"},
            settings.jwt_secret, algorithm="HS256",
        )
        for bad in (forged, phone.token, _ticket(client, phone)["ticket"] + "x", ""):
            error, code = _refused(client, bad, phone)
            assert error["code"] == "VOICE_TICKET_INVALID" and code == 4401, bad
        assert fake_stt.streams == []

    def test_a_device_revoked_after_its_ticket_cannot_stream(
        self, client, otp_sender, fake_stt, admin_session
    ):
        phone, _ = _onboard(client, otp_sender)
        ticket = _ticket(client, phone)["ticket"]
        # Revocation is owner-only even for the migration role (0012's trigger).
        admin_session.execute(text("SELECT set_config('app.role', 'OWNER', true)"))
        admin_session.execute(
            text("UPDATE bahi.device SET revoked_at = now() WHERE tenant_id = :t AND id = :d"),
            {"t": phone.claims.tenant_id, "d": phone.claims.device_id},
        )
        admin_session.commit()
        error, code = _refused(client, ticket, phone)
        assert (error["code"], code) == ("DEVICE_REVOKED", 4403)
        assert fake_stt.streams == []


# ------------------------------------------------------------------ stream


class TestStream:
    def test_partials_then_one_final_then_a_clean_close(
        self, client, otp_sender, fake_stt, admin_session
    ):
        phone, _ = _onboard(client, otp_sender)
        ready, frames, code = _speak(client, _ticket(client, phone)["ticket"], phone, 500)
        assert ready["max_ms"] == 60_000 and ready["sample_rate_hz"] == 16000
        kinds = [f["type"] for f in frames]
        assert kinds == ["partial"] * 5 + ["final"], frames
        assert [f["text"] for f in frames[:3]] == ["Ramesh", "Ramesh ko", "Ramesh ko paanch"]
        assert frames[-1]["text"] == SCRIPT
        assert code == 1000
        assert fake_stt.last.bytes_received == 500 * BYTES_PER_MS
        assert fake_stt.last.finished and fake_stt.last.closed

        rows = _usage(admin_session, phone.claims.tenant_id)
        assert [(r.kind, r.outcome) for r in rows] == [
            ("START", None), ("SETTLE", "COMPLETED")
        ]
        assert rows[0].audio_ms == 60_000
        assert _used_ms(admin_session, phone.claims.tenant_id) == 500
        assert rows[1].final_ms is not None and rows[1].first_partial_ms is not None

    def test_audio_past_sixty_seconds_is_never_forwarded(
        self, client, otp_sender, fake_stt, admin_session
    ):
        phone, _ = _onboard(client, otp_sender)
        _, frames, code = _speak(client, _ticket(client, phone)["ticket"], phone, 61_000)
        assert {"type": "limit", "reason": "utterance_cap"} in frames
        assert frames[-1]["type"] == "final" and code == 1000
        assert fake_stt.last.bytes_received == 60_000 * BYTES_PER_MS
        assert _used_ms(admin_session, phone.claims.tenant_id) == 60_000
        assert _usage(admin_session, phone.claims.tenant_id)[-1].outcome == "UTTERANCE_CAP"

    def test_a_silent_client_is_cut_off_by_the_clock(
        self, client, otp_sender, fake_stt, voice_settings, admin_session
    ):
        voice_settings(voice_max_utterance_s=1, voice_stream_grace_s=0.3)
        phone, _ = _onboard(client, otp_sender)
        with _connect(client, _ticket(client, phone)["ticket"], phone) as ws:
            assert ws.receive_json()["type"] == "ready"
            frames, code = _drain(ws)
        assert frames[0] == {"type": "limit", "reason": "time_cap"}
        assert frames[-1]["type"] == "final" and code == 1000
        assert _usage(admin_session, phone.claims.tenant_id)[-1].outcome == "TIME_CAP"
        assert _used_ms(admin_session, phone.claims.tenant_id) == 0

    def test_the_per_shop_rate_limit(self, client, otp_sender, fake_stt, voice_settings):
        voice_settings(voice_streams_per_minute=2)
        phone, _ = _onboard(client, otp_sender)
        other, _ = _onboard(client, otp_sender, "Other Shop")
        tickets = [_ticket(client, phone)["ticket"] for _ in range(3)]
        for ticket in tickets[:2]:
            _, frames, code = _speak(client, ticket, phone, 100)
            assert code == 1000
        # Checked again when the stream starts, not only when the ticket is issued.
        error, code = _refused(client, tickets[2], phone)
        assert (error["code"], code) == ("VOICE_RATE_LIMITED", 4429)
        response = _ticket_response(client, phone)
        assert response.status_code == 429
        assert response.json()["error"]["code"] == "VOICE_RATE_LIMITED"
        # Another shop is unaffected.
        _, frames, code = _speak(client, _ticket(client, other)["ticket"], other, 100)
        assert code == 1000

    def test_the_per_shop_daily_cap(
        self, client, otp_sender, fake_stt, voice_settings, admin_session
    ):
        voice_settings(voice_daily_seconds_cap=65)
        phone, _ = _onboard(client, otp_sender)
        tenant = phone.claims.tenant_id
        early = _ticket(client, phone)
        late = _ticket(client, phone)
        assert early["max_utterance_ms"] == late["max_utterance_ms"] == 60_000

        _speak(client, early["ticket"], phone, 60_000)
        assert _used_ms(admin_session, tenant) == 60_000
        # The second ticket was issued with 60 s, but only 5 s are left today: the stream
        # reserves (and accepts) 5 s.
        ready, frames, _ = _speak(client, late["ticket"], phone, 6_000)
        assert ready["max_ms"] == 5_000
        assert {"type": "limit", "reason": "utterance_cap"} in frames
        assert fake_stt.last.bytes_received == 5_000 * BYTES_PER_MS
        assert _used_ms(admin_session, tenant) == 65_000

        response = _ticket_response(client, phone)
        assert response.status_code == 429
        assert response.json()["error"]["code"] == "VOICE_DAILY_LIMIT"

    def test_an_unsettled_stream_stays_counted(
        self, client, otp_sender, fake_stt, voice_settings, admin_session
    ):
        """A server that dies mid-stream leaves only its START row: the full reservation
        counts against the day. It fails closed."""
        s = voice_settings(voice_daily_seconds_cap=65)
        phone, _ = _onboard(client, otp_sender)
        c = phone.claims
        ticket = _ticket(client, phone)["ticket"]
        with tenant_session(c.tenant_id) as db:
            voice.begin_stream(s, db, voice.decode_ticket(s, ticket), vendor="fake")
        assert _used_ms(admin_session, c.tenant_id) == 60_000
        assert _ticket(client, phone)["max_utterance_ms"] == 5_000

    def test_a_vendor_failure_mid_stream_is_a_clean_error(
        self, client, otp_sender, fake_stt, admin_session
    ):
        fake_stt.fail_after_bytes = 2 * FRAME_MS * BYTES_PER_MS
        phone, _ = _onboard(client, otp_sender)
        _, frames, code = _speak(client, _ticket(client, phone)["ticket"], phone, 1000)
        error = frames[-1]
        assert error["type"] == "error" and error["code"] == "VOICE_STT_UNAVAILABLE"
        assert error["message_hi"] and "fake vendor" not in json.dumps(frames)
        assert code == 1011
        assert _usage(admin_session, phone.claims.tenant_id)[-1].outcome == "VENDOR_ERROR"

    def test_a_vendor_that_will_not_connect_is_a_clean_error(
        self, client, otp_sender, fake_stt, admin_session
    ):
        fake_stt.fail_on_open = True
        phone, _ = _onboard(client, otp_sender)
        error, code = _refused(client, _ticket(client, phone)["ticket"], phone)
        assert (error["code"], code) == ("VOICE_STT_UNAVAILABLE", 1011)
        assert _used_ms(admin_session, phone.claims.tenant_id) == 0

    def test_a_vendor_that_never_finalises_times_out(
        self, client, otp_sender, fake_stt, voice_settings, admin_session
    ):
        fake_stt.never_final = True
        voice_settings(voice_final_timeout_s=0.3)
        phone, _ = _onboard(client, otp_sender)
        _, frames, code = _speak(client, _ticket(client, phone)["ticket"], phone, 300)
        assert frames[-1]["code"] == "VOICE_STT_TIMEOUT" and code == 1011
        assert _usage(admin_session, phone.claims.tenant_id)[-1].outcome == "VENDOR_TIMEOUT"

    def test_a_client_that_disconnects_is_settled_for_what_it_sent(
        self, client, otp_sender, fake_stt, admin_session
    ):
        phone, _ = _onboard(client, otp_sender)
        with _connect(client, _ticket(client, phone)["ticket"], phone) as ws:
            assert ws.receive_json()["type"] == "ready"
            for _ in range(3):
                ws.send_bytes(_pcm(FRAME_MS))
            ws.receive_json()  # the first partial: the audio has arrived
        rows = _wait_for_settle(admin_session, phone.claims.tenant_id)
        assert rows[0].outcome == "CLIENT_GONE"
        assert _used_ms(admin_session, phone.claims.tenant_id) == 300
        assert fake_stt.last.closed and not fake_stt.last.finished

    def test_an_odd_length_frame_is_a_protocol_error(self, client, otp_sender, fake_stt):
        phone, _ = _onboard(client, otp_sender)
        with _connect(client, _ticket(client, phone)["ticket"], phone) as ws:
            assert ws.receive_json()["type"] == "ready"
            ws.send_bytes(b"\x01\x02\x03")
            frames, code = _drain(ws)
        assert frames[-1]["code"] == "VOICE_PROTOCOL" and code == 1008


# ------------------------------------------------------------ no audio kept


class TestNoAudioIsKept:
    def test_audio_reaches_no_table_no_file_and_no_log(
        self, client, otp_sender, fake_stt, admin_session, monkeypatch, caplog
    ):
        phone, _ = _onboard(client, otp_sender)
        ticket = _ticket(client, phone)["ticket"]
        marker = uuid.uuid4().bytes  # 16 random bytes: cannot occur by chance
        frame = _pcm(FRAME_MS, marker)

        writes: list[str] = []
        real_open, real_os_open, real_io_open = builtins.open, os.open, io.open

        def watched_open(file, mode="r", *args, **kwargs):
            if any(flag in mode for flag in "wax+"):
                writes.append(str(file))
            return real_open(file, mode, *args, **kwargs)

        def watched_io_open(file, mode="r", *args, **kwargs):
            if any(flag in mode for flag in "wax+"):
                writes.append(str(file))
            return real_io_open(file, mode, *args, **kwargs)

        def watched_os_open(path, flags, *args, **kwargs):
            if flags & (os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_APPEND):
                writes.append(str(path))
            return real_os_open(path, flags, *args, **kwargs)

        caplog.set_level(logging.DEBUG)
        monkeypatch.setattr(builtins, "open", watched_open)
        monkeypatch.setattr(io, "open", watched_io_open)
        monkeypatch.setattr(os, "open", watched_os_open)
        try:
            _, frames, code = _speak(client, ticket, phone, 1000, pattern=marker)
        finally:
            monkeypatch.undo()
        assert code == 1000 and frames[-1]["type"] == "final"
        assert fake_stt.last.received[: len(frame)] == frame  # the audio did go through

        assert writes == [], f"files opened for writing during a stream: {writes}"

        hex_marker = marker.hex()
        b64_frame = base64.b64encode(frame).decode()
        logged = "\n".join(r.getMessage() for r in caplog.records)
        assert hex_marker not in logged and b64_frame not in logged
        assert marker.decode("latin-1") not in logged
        # Nor is what was said.
        assert "paanch" not in logged

        admin_session.rollback()
        tables = admin_session.execute(
            text("SELECT tablename FROM pg_tables WHERE schemaname = 'bahi'")
        ).scalars().all()
        assert "voice_usage" in tables
        for table in tables:
            query = text(f'SELECT t::text FROM bahi."{table}" t')
            rows = admin_session.execute(query).scalars()
            for row in rows:
                assert hex_marker not in row and b64_frame not in row, table
                assert "paanch" not in row, f"transcript stored in {table}"


# ------------------------------------------------------------ vocabulary


def _seed_names(settings, phone: Phone, admin_session) -> None:
    c = phone.claims
    with owner_session(c.tenant_id) as db:
        for name, opening in (("Ramesh Kirana Wale", 50_000), ("Sunita Devi", 0)):
            ledger_service.create_customer(
                db, settings, tenant_id=c.tenant_id, actor_user_id=c.user_id,
                actor_device_id=c.device_id, name=name, opening_balance_paise=opening,
                credit_limit_paise=200_000, idempotency_key=uuid.uuid4(),
            )
        for name in ("Parle-G", "Tata Namak", "Purana Item"):
            inventory.create_product(
                db, tenant_id=c.tenant_id, actor_user_id=c.user_id,
                actor_device_id=c.device_id, name=name, unit="pcs",
                sale_price_paise=1000, purchase_price_paise=800, low_stock_qty=None,
                opening_stock_qty=None, occurred_at=dt.datetime.now(dt.UTC),
                business_date=dt.date.today(), idempotency_key=uuid.uuid4(),
            )
    # Product edits are owner-only even for the migration role (0012's trigger).
    admin_session.execute(text("SELECT set_config('app.role', 'OWNER', true)"))
    admin_session.execute(
        text("UPDATE bahi.product SET archived_at = now() WHERE tenant_id = :t AND name = :n"),
        {"t": c.tenant_id, "n": "Purana Item"},
    )
    admin_session.commit()


def _only_strings(value) -> bool:
    if isinstance(value, str):
        return True
    if isinstance(value, list):
        return all(_only_strings(v) for v in value)
    if isinstance(value, dict):
        return all(_only_strings(v) for v in value.values())
    return False


class TestVocabulary:
    def test_owner_and_helper_get_names_only_never_balances(
        self, client, otp_sender, fake_stt, settings, admin_session
    ):
        owner, _ = _onboard(client, otp_sender)
        _seed_names(settings, owner, admin_session)
        helper = _add_helper(client, otp_sender, owner)

        responses = {}
        for who, phone in (("owner", owner), ("helper", helper)):
            response = client.get("/v1/voice/vocabulary", headers=phone.bearer)
            assert response.status_code == 200, response.text
            body = response.json()
            assert set(body) == {"version", "customers", "products", "keyterms"}, who
            # Names only: no number anywhere, so no balance, limit or price can be in it.
            assert _only_strings(body), body
            raw = response.text.lower()
            assert "paise" not in raw and "balance" not in raw and "limit" not in raw
            responses[who] = body

        assert responses["owner"] == responses["helper"]
        body = responses["helper"]
        assert sorted(body["customers"]) == ["Ramesh Kirana Wale", "Sunita Devi"]
        assert sorted(body["products"]) == ["Parle-G", "Tata Namak"]  # archived left out
        assert set(body["keyterms"]) == {
            "Ramesh Kirana Wale", "Sunita Devi", "Parle-G", "Tata Namak"
        }

    def test_the_vocabulary_is_this_shops_and_biases_the_vendor(
        self, client, otp_sender, fake_stt, settings, admin_session
    ):
        shop_a, _ = _onboard(client, otp_sender, "Shop A")
        shop_b, _ = _onboard(client, otp_sender, "Shop B")
        _seed_names(settings, shop_a, admin_session)
        body_b = client.get("/v1/voice/vocabulary", headers=shop_b.bearer).json()
        assert body_b["customers"] == [] and body_b["products"] == []

        _speak(client, _ticket(client, shop_a)["ticket"], shop_a, 100)
        assert set(fake_stt.last.config.keyterms) == {
            "Ramesh Kirana Wale", "Sunita Devi", "Parle-G", "Tata Namak"
        }
        assert fake_stt.last.config.language_code == "hi-IN"

    def test_vocabulary_needs_a_signed_in_caller(self, client):
        assert client.get("/v1/voice/vocabulary").status_code == 401


# ------------------------------------------------------------ review fixes (V1 review)

_B64URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"


def _respellings(ticket: str) -> list[str]:
    """Other spellings of the same signed bytes: '=' padding, and the 2 spare low bits of
    the signature's last base64url character (32 bytes -> 43 chars)."""
    head, body, sig = ticket.split(".")
    out = [f"{head}.{body}.{sig}=", f"{head}.{body}=.{sig}"]
    i = _B64URL.index(sig[-1])
    for k in range(1, 4):
        out.append(f"{head}.{body}.{sig[:-1]}{_B64URL[(i & ~3) | ((i + k) & 3)]}")
    return out


def _add_helper(client, otp_sender, owner: Phone) -> Phone:
    number = next_phone()
    added = signed_owner_post(
        client, owner.session, owner.private, "/v1/users",
        {"phone": number, "display_name": "Helper"},
    )
    assert added.status_code == 201, added.text
    helper = Phone(*_sign_in(client, otp_sender, number))
    assert helper.claims.role == "HELPER"
    return helper


class TestReviewFixes:
    def test_a_respelled_ticket_is_never_a_second_use(
        self, client, otp_sender, fake_stt, admin_session
    ):
        """HIGH-1: padding or spare bits change the string, not the signed ticket."""
        phone, _ = _onboard(client, otp_sender)
        ticket = _ticket(client, phone)["ticket"]
        _, frames, code = _speak(client, ticket, phone, 200)
        assert code == 1000 and frames[-1]["type"] == "final"
        for variant in _respellings(ticket):
            error, code = _refused(client, variant, phone)
            assert (error["details"]["reason"], code) == ("ticket_invalid", 4401), variant
        rows = _usage(admin_session, phone.claims.tenant_id)
        starts = [r for r in rows if r.kind == "START"]
        assert len(starts) == 1 and len(fake_stt.streams) == 1

    def test_respellings_first_still_allow_exactly_one_stream(
        self, client, otp_sender, fake_stt
    ):
        phone, _ = _onboard(client, otp_sender)
        ticket = _ticket(client, phone)["ticket"]
        allowed = 0
        for candidate in [*_respellings(ticket), ticket, *_respellings(ticket), ticket]:
            with _connect(client, candidate, phone) as ws:
                first = ws.receive_json()
                if first["type"] == "ready":
                    allowed += 1
                    ws.send_json({"type": "end"})
                    _drain(ws)
        assert allowed == 1 and len(fake_stt.streams) == 1

    def test_single_use_is_keyed_on_the_signed_jti(
        self, client, otp_sender, fake_stt, voice_settings
    ):
        """Two different strings carrying the same jti are one ticket."""
        s = voice_settings()
        phone, _ = _onboard(client, otp_sender)
        c = phone.claims
        claims = voice.TicketClaims(c.tenant_id, c.user_id, c.device_id, "hi-IN", "same-jti")
        grant = routes_voice._begin(s, claims, "fake")
        with tenant_session(c.tenant_id) as db:
            voice.settle_stream(
                db, grant, audio_ms=0, outcome="COMPLETED", vendor="fake",
                first_partial_ms=None, final_ms=None,
            )
        with pytest.raises(AppError) as caught:
            routes_voice._begin(s, claims, "fake")
        assert caught.value.details["reason"] == "ticket_used"

    def test_the_same_ticket_raced_from_five_connections_starts_once(
        self, client, otp_sender, fake_stt, voice_settings
    ):
        s = voice_settings()
        phone, _ = _onboard(client, otp_sender)
        ticket = _ticket(client, phone)["ticket"]
        results: list[str] = []

        def go():
            try:
                routes_voice._begin(s, voice.decode_ticket(s, ticket), "fake")
                results.append("ok")
            except AppError as exc:
                results.append(exc.details.get("reason", exc.code))

        threads = [threading.Thread(target=go) for _ in range(5)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        assert results.count("ok") == 1, results
        assert set(results) - {"ok"} == {"ticket_used"}

    def test_concurrent_starts_never_exceed_the_daily_cap(
        self, client, otp_sender, fake_stt, voice_settings, admin_session
    ):
        s = voice_settings(voice_daily_seconds_cap=65, voice_streams_per_minute=100)
        first, number = _onboard(client, otp_sender)
        phones = [first] + [Phone(*_sign_in(client, otp_sender, number)) for _ in range(3)]
        tickets = [_ticket(client, p)["ticket"] for p in phones]
        results: list[object] = []

        def go(ticket):
            try:
                grant = routes_voice._begin(s, voice.decode_ticket(s, ticket), "fake")
                results.append(grant.reserved_ms)
            except AppError as exc:
                results.append(exc.code)

        threads = [threading.Thread(target=go, args=(t,)) for t in tickets]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        assert sorted(r for r in results if isinstance(r, int)) == [5_000, 60_000], results
        assert results.count("VOICE_DAILY_LIMIT") == 2
        assert _used_ms(admin_session, first.claims.tenant_id) == 65_000

    def test_one_open_stream_per_device(self, client, otp_sender, fake_stt):
        """L-6: a phone cannot hold two vendor streams at once; another phone can."""
        first, number = _onboard(client, otp_sender)
        second = Phone(*_sign_in(client, otp_sender, number))
        with _connect(client, _ticket(client, first)["ticket"], first) as ws:
            assert ws.receive_json()["type"] == "ready"
            error, code = _refused(client, _ticket(client, first)["ticket"], first)
            assert (error["code"], code) == ("VOICE_STREAM_OPEN", 4409)
            _, frames, code = _speak(client, _ticket(client, second)["ticket"], second, 100)
            assert code == 1000
            ws.send_json({"type": "end"})
            _drain(ws)
        # Settled: the first phone may record again.
        _, frames, code = _speak(client, _ticket(client, first)["ticket"], first, 100)
        assert code == 1000

    def test_nothing_is_read_from_the_phone_after_end(
        self, client, otp_sender, fake_stt, voice_settings, monkeypatch
    ):
        """M-1: after "end" the server stops reading; frames sent after it are not taken
        in, so they cannot pile up in server memory."""
        fake_stt.never_final = True
        voice_settings(voice_final_timeout_s=0.5)
        received: list[str] = []
        real_receive = WebSocket.receive

        async def counting_receive(self):
            message = await real_receive(self)
            if message.get("text"):
                received.append("text")
            elif message.get("bytes") is not None:
                received.append("bytes")
            else:
                received.append(message["type"])
            return message

        monkeypatch.setattr(WebSocket, "receive", counting_receive)
        phone, _ = _onboard(client, otp_sender)
        with _connect(client, _ticket(client, phone)["ticket"], phone) as ws:
            assert ws.receive_json()["type"] == "ready"
            ws.send_bytes(_pcm(100))
            ws.send_json({"type": "end"})
            for _ in range(20):
                ws.send_bytes(_pcm(100))
            frames, code = _drain(ws)
        end_at = received.index("text")
        assert received[end_at + 1:] == [], received
        assert fake_stt.last.bytes_received == 100 * BYTES_PER_MS
        assert frames[-1]["code"] == "VOICE_STT_TIMEOUT" and code == 1011

    def test_a_slow_vendor_does_not_make_the_server_buffer(
        self, client, otp_sender, fake_stt, monkeypatch
    ):
        """M-1: the queue between the phone's socket and the vendor is bounded."""
        received: list[int] = []
        real_receive = WebSocket.receive

        async def counting_receive(self):
            message = await real_receive(self)
            received.append(1)
            return message

        monkeypatch.setattr(WebSocket, "receive", counting_receive)
        phone, _ = _onboard(client, otp_sender)
        with _connect(client, _ticket(client, phone)["ticket"], phone) as ws:
            assert ws.receive_json()["type"] == "ready"
            fake_stt.hold_audio.set()
            for _ in range(40):
                ws.send_bytes(_pcm(100))
            time.sleep(0.5)
            taken_while_stuck = len(received)
            fake_stt.hold_audio.clear()
            ws.send_json({"type": "end"})
            frames, code = _drain(ws)
        # One frame is with the vendor, at most INBOX_FRAMES queued, one being put.
        assert taken_while_stuck <= routes_voice.INBOX_FRAMES + 3, taken_while_stuck
        assert code == 1000 and fake_stt.last.bytes_received == 40 * 100 * BYTES_PER_MS

    def test_an_oversized_frame_is_refused(self, client, otp_sender, fake_stt):
        phone, _ = _onboard(client, otp_sender)
        with _connect(client, _ticket(client, phone)["ticket"], phone) as ws:
            assert ws.receive_json()["type"] == "ready"
            ws.send_bytes(_pcm(500))  # exactly 16,000 bytes: allowed
            ws.send_bytes(_pcm(500) + b"\x00\x00")
            frames, code = _drain(ws)
        assert frames[-1]["code"] == "VOICE_PROTOCOL" and code == 1008
        assert frames[-1]["details"]["reason"] == "frame_too_large"
        assert fake_stt.last.bytes_received == routes_voice.MAX_FRAME_BYTES

    def test_an_unexpected_exception_is_a_neutral_error(
        self, client, otp_sender, admin_session, caplog
    ):
        """L-4: a bug is a clean VOICE_STT_UNAVAILABLE + 1011, logged by type only."""

        class Boom(FakeStt):
            async def open(self, config):
                raise RuntimeError("secret detail from a bug")

        boom = Boom()
        app.dependency_overrides[get_stt_provider] = lambda: boom
        phone, _ = _onboard(client, otp_sender)
        error, code = _refused(client, _ticket(client, phone)["ticket"], phone)
        assert (error["code"], code) == ("VOICE_STT_UNAVAILABLE", 1011)
        logged = "\n".join(r.getMessage() for r in caplog.records)
        assert "RuntimeError" in logged and "secret detail" not in logged
        rows = _wait_for_settle(admin_session, phone.claims.tenant_id)
        assert rows[0].outcome == "VENDOR_ERROR"

    def test_a_send_that_fails_mid_frame_is_still_billed(
        self, client, otp_sender, fake_stt, admin_session
    ):
        """L-2: usage is counted before each vendor send, so it is never settled as 0."""
        fake_stt.fail_send_at_bytes = 2 * FRAME_MS * BYTES_PER_MS
        phone, _ = _onboard(client, otp_sender)
        _, frames, code = _speak(client, _ticket(client, phone)["ticket"], phone, 500)
        assert frames[-1]["code"] == "VOICE_STT_UNAVAILABLE" and code == 1011
        assert _used_ms(admin_session, phone.claims.tenant_id) == 2 * FRAME_MS

    def test_settlement_lands_on_the_day_the_stream_started(
        self, client, otp_sender, fake_stt, voice_settings, admin_session
    ):
        """L-3: a stream that crosses midnight settles against its START day."""
        s = voice_settings()
        phone, _ = _onboard(client, otp_sender)
        c = phone.claims
        ticket = _ticket(client, phone)["ticket"]
        grant = routes_voice._begin(s, voice.decode_ticket(s, ticket), "fake")
        yesterday = grant.started_at - dt.timedelta(days=1)
        admin_session.execute(
            text("UPDATE bahi.voice_usage SET created_at = :y WHERE tenant_id = :t"),
            {"y": yesterday, "t": c.tenant_id},
        )
        admin_session.commit()
        with tenant_session(c.tenant_id) as db:
            voice.settle_stream(
                db, dataclasses.replace(grant, started_at=yesterday), audio_ms=1_000,
                outcome="COMPLETED", vendor="fake", first_partial_ms=None, final_ms=None,
            )
        admin_session.rollback()
        stamps = admin_session.execute(
            text("SELECT kind, created_at FROM bahi.voice_usage WHERE tenant_id = :t"),
            {"t": c.tenant_id},
        ).all()
        assert {k for k, _ in stamps} == {"START", "SETTLE"}
        assert len({at for _, at in stamps}) == 1
        assert _ticket(client, phone)["max_utterance_ms"] == 60_000  # today untouched

    def test_settle_stream_dates_the_settle_row_with_the_start(
        self, client, otp_sender, fake_stt, voice_settings, admin_session
    ):
        s = voice_settings()
        phone, _ = _onboard(client, otp_sender)
        ticket = _ticket(client, phone)["ticket"]
        grant = routes_voice._begin(s, voice.decode_ticket(s, ticket), "fake")
        time.sleep(1.1)
        with tenant_session(phone.claims.tenant_id) as db:
            voice.settle_stream(
                db, grant, audio_ms=500, outcome="COMPLETED", vendor="fake",
                first_partial_ms=None, final_ms=None,
            )
        admin_session.rollback()
        stamps = admin_session.execute(
            text("SELECT created_at FROM bahi.voice_usage WHERE tenant_id = :t"),
            {"t": phone.claims.tenant_id},
        ).scalars().all()
        assert len(stamps) == 2 and len(set(stamps)) == 1

    def test_a_helper_can_stream_and_its_usage_is_recorded(
        self, client, otp_sender, fake_stt, admin_session
    ):
        """F7.4: voice runs with the helper's role set; voice_usage takes the rows."""
        owner, _ = _onboard(client, otp_sender)
        helper = _add_helper(client, otp_sender, owner)
        _, frames, code = _speak(client, _ticket(client, helper)["ticket"], helper, 300)
        assert code == 1000 and frames[-1]["type"] == "final"
        admin_session.rollback()
        rows = admin_session.execute(
            text("SELECT kind, user_id FROM bahi.voice_usage WHERE tenant_id = :t"),
            {"t": owner.claims.tenant_id},
        ).all()
        assert sorted(k for k, _ in rows) == ["SETTLE", "START"]
        assert {u for _, u in rows} == {helper.claims.user_id}

    def test_no_key_name_audio_or_transcript_leaks_through_the_sarvam_adapter(
        self, client, otp_sender, settings, admin_session, monkeypatch, caplog
    ):
        """The no-retention test again, through the REAL Sarvam adapter against the local
        stand-in, with every logger at DEBUG -- so the log assertions mean something."""
        owner, _ = _onboard(client, otp_sender)
        _seed_names(settings, owner, admin_session)
        stand_in = StandIn(final_text="Sunita ko paanch sau")
        marker = uuid.uuid4().bytes
        frame = _pcm(FRAME_MS, marker)
        writes: list[str] = []
        real_open = builtins.open

        def watched_open(file, mode="r", *args, **kwargs):
            if any(flag in mode for flag in "wax+"):
                writes.append(str(file))
            return real_open(file, mode, *args, **kwargs)

        caplog.set_level(logging.DEBUG)
        for name in ("websockets", "websockets.client", "websockets.server"):
            caplog.set_level(logging.DEBUG, logger=name)
        with running_stand_in(stand_in) as url:
            adapter = SarvamRealtimeStt(
                api_key=STAND_IN_KEY, url=url, model="saaras:v4",
                stream_type="balanced", connect_timeout_s=2,
            )
            app.dependency_overrides[get_stt_provider] = lambda: adapter
            ticket = _ticket(client, owner)["ticket"]
            monkeypatch.setattr(builtins, "open", watched_open)
            try:
                _, frames, code = _speak(client, ticket, owner, 1000, pattern=marker)
            finally:
                monkeypatch.undo()
        assert code == 1000 and frames[-1]["text"] == "Sunita ko paanch sau"
        assert bytes(stand_in.audio[: len(frame)]) == frame  # it really went through
        assert "Sunita Devi" in stand_in.query["keyterms"][0]  # and was biased
        assert stand_in.headers.get("api-subscription-key") == STAND_IN_KEY
        assert writes == [], writes

        logged = "\n".join(r.getMessage() for r in caplog.records)
        assert "voice_stream" in logged  # the logs were captured at all
        for secret in (STAND_IN_KEY, marker.hex(), base64.b64encode(frame).decode()[:40],
                       "Sunita", "Parle-G", "paanch", ticket):
            assert secret not in logged, secret

        admin_session.rollback()
        tables = admin_session.execute(
            text("SELECT tablename FROM pg_tables WHERE schemaname = 'bahi'")
        ).scalars().all()
        for table in tables:
            query = text(f'SELECT t::text FROM bahi."{table}" t')
            for row in admin_session.execute(query).scalars():
                assert marker.hex() not in row and "paanch" not in row, table
