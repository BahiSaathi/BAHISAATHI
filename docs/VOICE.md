# Voice — V1: push-to-talk speech to text

Status: built on branch `voice-v1` on top of F7.4 (`6303811`); independently reviewed and
the review's findings fixed (D-057; decision entry proposed as D-059). V1 is **speech in,
live transcript on screen**. Nothing is parsed, nothing is proposed, nothing is written
to any business table. After a transcript the only way on is the manual entry form, with
a note saying that voice did not fill it.

## What it is

```
phone (Flutter)                                backend (FastAPI)                     Sarvam
───────────────                                ─────────────────                     ──────
hold mic ─► POST /v1/voice/ticket  (signed) ─► check limits, sign 60 s ticket
         ◄─ {ticket, max_utterance_ms, …}
open WS /v1/voice/stream
   + Authorization: Bearer <same device>
   + X-Voice-Ticket: <ticket>              ─► verify ticket = token's shop/user/device
                                               consume jti, reserve seconds     ─────► wss realtime STT
         ◄─ {"type":"ready"}                                                            (saaras:v4,
PCM16 16 kHz frames ≤ 500 ms ──────────────►  forward (≤ cap), never stored  ─────►     keyterms =
         ◄─ {"type":"partial","text":…}    ◄─ relay                           ◄─────     shop's names)
release ─► {"type":"end"}                  ─► stop reading; speech_end + end ─────►
         ◄─ {"type":"final","text":…}, close 1000                              ◄─────
```

- `backend/src/bahisaathi/voice/stt.py` — the provider-independent port.
- `backend/src/bahisaathi/voice/sarvam.py` — the Sarvam realtime adapter.
- `backend/src/bahisaathi/voice/service.py` — tickets, limits, vocabulary.
- `backend/src/bahisaathi/voice/models.py` + migration `0013_voice_ticket` (after
  `0012_owner_only_rules`) — `voice_usage`.
- `backend/src/bahisaathi/api/routes_voice.py` — the three endpoints.
- `backend/tests/factories/voice.py` — the deterministic fake STT (tests only, rule 10).
- `backend/tests/factories/sarvam_stand_in.py` — a local server speaking Sarvam's
  documented protocol, so the real adapter is tested end to end (tests only).
- `app/lib/core/voice/` — permission, microphone, socket, and the state machine.
- `app/lib/screens/voice_recording_screen.dart` — the push-to-talk screen.

## Setup

1. Put the key in the backend's environment file (the repo-root `.env` that
   `config.py` reads; `backend/.env.example` lists the name), under exactly this name:

   ```
   BAHI_SARVAM_API_KEY=…
   ```

   It is read into a `SecretStr` and used only to set the `Api-Subscription-Key` header
   of the server's own connection to Sarvam. It never reaches the app, a URL, a response
   or a log. Without it, `POST /v1/voice/ticket` answers `503 VOICE_NOT_CONFIGURED` and
   the app says "voice is not set up — please type".
2. `make migrate` (adds `voice_usage`).
3. Install nothing on the server. Pinned in `pyproject.toml`, both already installed:
   `websockets==17.4` (the Sarvam client) and `anyio==4.16.0` (shielded settlement;
   Starlette's own dependency; owner approved).
4. Run with a WebSocket message ceiling: `make run` passes `--ws-max-size 65536`
   (a voice frame is at most 16,000 bytes). Any production launch must pass the same.
5. App: `record` 7.2.0 and `web_socket_channel` 3.0.3 (resolved versions in
   `pubspec.lock`). `RECORD_AUDIO` is declared in `AndroidManifest.xml`.
6. Production hosting must pass WebSocket upgrades through to uvicorn.

Settings (all `BAHI_` environment variables, defaults in `config.py`):

| Setting | Default | Meaning |
|---|---|---|
| `SARVAM_STT_MODEL` | `saaras:v4` | keyterms work only on v4 |
| `SARVAM_STREAM_TYPE` | `balanced` | vendor default; `fast` trades accuracy for partial latency |
| `VOICE_TICKET_TTL_S` | 60 | ticket lifetime |
| `VOICE_MAX_UTTERANCE_S` | **60** | hard cap per recording (owner decision, 30 Nov 2026; raised from 15) |
| `VOICE_STREAM_GRACE_S` | 10 | wall clock allowed beyond the cap before the server cuts off a silent client |
| `VOICE_STREAMS_PER_MINUTE` | 12 | per shop, rolling 60 s |
| `VOICE_DAILY_SECONDS_CAP` | **1800** | per shop per Asia/Kolkata day — owner-approved budget |
| `VOICE_VENDOR_CONNECT_TIMEOUT_S` | 5 | |
| `VOICE_FINAL_TIMEOUT_S` | 10 | wait for the final after release |

Wall-clock bounds with the 60 s cap: a stream can stay open at most connect (5) + cap
(60) + grace (10) + final wait (10) + cleanup (5) = 90 s. That is also how long a crashed,
unsettled stream blocks its device (below). Sarvam's 60 s *inactivity* timeout never
fires during a recording, because audio flows the whole time.

## Limits and how they are enforced

- **Ticket:** a JWT signed with a key *derived* from `BAHI_JWT_SECRET`
  (HMAC "bahisaathi/voice-ticket/v1"), audience `bahisaathi:voice-stream`, carrying shop,
  user, device, language and a random `jti`, expiring after 60 s. A ticket is not an
  access token and an access token is not a ticket (different key). Issued only on a
  request signed by the device key (`verify_request_assertion`).
- **Canonical form only (review HIGH-1):** base64url has several spellings of the same
  bytes ('=' padding, spare low bits in the last character). A ticket whose segments are
  not the one canonical unpadded spelling is refused (`ticket_invalid`).
- **Single use, keyed on the signed `jti`:** consuming a ticket inserts a `START` row
  keyed by SHA-256 of the `jti` under a unique index, in the same transaction as the limit
  checks and under a per-shop advisory lock. No re-spelling of the string can be a
  second use. The ticket string itself is never stored.
- **Bound to the device:** the WebSocket must carry the bearer token of the same device;
  shop, user and device must all match the ticket.
- **Never in a URL (review L-1):** the ticket travels in the `X-Voice-Ticket` header.
  Chosen over a log filter because the request line is also written by proxies and load
  balancers we do not configure; a header is never part of it. Moving it into the first
  frame would have needed the socket open before authorisation.
- **One open stream per device (review L-6):** a START without a SETTLE younger than the
  longest possible stream lifetime blocks a second stream from the same phone
  (`409 VOICE_STREAM_OPEN`, close 4409). Other phones of the shop are unaffected.
- **60 s per recording:** the server counts bytes (32 bytes = 1 ms) and forwards nothing
  past the cap; it then sends `{"type":"limit","reason":"utterance_cap"}` and finishes.
- **Rate:** streams started per shop in the last 60 s; checked at ticket issue and again
  at stream start.
- **Daily seconds:** `SUM(voice_usage.audio_ms)` for the shop since Asia/Kolkata midnight
  (database clock). A stream reserves `min(60 s, what is left today)` when it starts and
  settles to the real duration when it ends. The SETTLE row is dated with its START
  row's time, so a stream crossing midnight is wholly on its start day (review L-3).
  Usage is counted *before* each vendor send, so a send that fails part-way is never
  settled as 0 (review L-2). A stream that never settles stays counted at its full
  reservation — fails closed.
- **Frames (review M-1):** a binary frame over 16,000 bytes (500 ms) is a protocol error
  (close 1008). The queue between the socket and the vendor holds at most 8 frames; a
  client faster than the vendor simply waits. After `end`, `cancel` or a cap the server
  stops reading the socket — nothing more is taken in.
- `voice_usage` is append-only (app role: SELECT, INSERT), tenant-scoped, RLS FORCEd,
  and written with the caller's verified role set, like every F7.4 request.
- **Not yet:** a global ceiling on concurrent vendor streams across all shops (deferred;
  the per-device and per-shop limits bound it per shop only).

## Protocol

`POST /v1/voice/ticket` — bearer + device assertion. Body `{"language_code": "hi-IN" | "en-IN"}`
(Hindi and Hinglish → `hi-IN`). Returns
`{ticket, expires_in_s, max_utterance_ms, sample_rate_hz: 16000, encoding: "pcm_s16le",
stream_path: "/v1/voice/stream"}`. Errors: 401 `DEVICE_ASSERTION_INVALID`,
429 `VOICE_RATE_LIMITED` / `VOICE_DAILY_LIMIT`, 503 `VOICE_NOT_CONFIGURED`.

`WS /v1/voice/stream` with headers `Authorization: Bearer <access token>` and
`X-Voice-Ticket: <ticket>`.

| Direction | Frame |
|---|---|
| phone → server | binary: PCM16 little-endian mono 16 kHz, even length, ≤ 16,000 bytes (the app sends 100 ms) |
| phone → server | `{"type":"end"}` — button released |
| phone → server | `{"type":"cancel"}` — abandon |
| server → phone | `{"type":"ready","stream_id","max_ms","sample_rate_hz"}` |
| server → phone | `{"type":"partial","text"}` — whole utterance so far |
| server → phone | `{"type":"limit","reason":"utterance_cap"\|"time_cap"}` |
| server → phone | `{"type":"final","text","language"}` then close 1000 |
| server → phone | `{"type":"error","code","message_en","message_hi","details"}` then close |

Close codes: 1000 done; 4401 ticket/auth refused (`VOICE_TICKET_INVALID` with
`reason` `ticket_expired` / `ticket_used` / `ticket_invalid` / `missing_ticket` /
`wrong_shop` / `device_mismatch`, or `AUTH_REQUIRED` / `AUTH_INVALID`); 4403
`DEVICE_REVOKED` / `FORBIDDEN`; 4409 `VOICE_STREAM_OPEN`; 4429 rate or daily limit; 4503
not configured; 1011 vendor failure (`VOICE_STT_UNAVAILABLE`), timeout
(`VOICE_STT_TIMEOUT`) or any unexpected server error (also `VOICE_STT_UNAVAILABLE`,
logged by exception type only — review L-4); 1008 protocol error. Vendor messages never
reach the phone; only the neutral code does.

`GET /v1/voice/vocabulary` — bearer. `{version, customers[], products[], keyterms[]}`:
names only, identical for owner and helper (never a balance, limit, price or phone), so
the F7.4 counter view holds. Archived products are left out. The server builds the same
keyterms itself when a stream starts.

The route census (`tests/test_roles.py`) now also lists WebSocket routes: all three voice
routes are "owner and helper". `docs/PERMISSIONS.md` has their rows.

## Logging

Nothing voice-related ever logs audio, a transcript, a ticket, a keyterm or the key:

- the adapter gives the websockets client its own logger, pinned to WARNING and not
  propagating — that library logs handshake headers (the key) and every frame at DEBUG
  (review M-2);
- `main.py` pins the `websockets` loggers to WARNING for the server side too;
- our own lines carry stream id, outcome, audio ms, latencies, vendor and error *types*.

uvicorn 0.34 with websockets 17 emits a `websockets.legacy` deprecation warning
(uvicorn's own WebSocket implementation). Harmless today; it goes away with a uvicorn
upgrade, which is a package change for the owner, not part of V1.

## Sarvam facts this relies on (read 30 Nov 2026)

- Realtime guide: https://docs.sarvam.ai/api/api-guides-tutorials/speech-to-text/realtime-streaming
- WebSocket reference: https://docs.sarvam.ai/api-reference/speech-to-text/transcribe/realtime/ws
- Keyterms: https://docs.sarvam.ai/api/api-guides-tutorials/speech-to-text/how-to/keyterms

`wss://api.sarvam.ai/speech-to-text-realtime/ws`, header `Api-Subscription-Key`, query
`language_code`, `model=saaras:v4`, `stream_type`, `encoding=linear16`, `sample_rate=16000`,
`endpointing` (`vad` or `manual`), `keyterms` (JSON array, ≤ 50 terms, ≤ 64 chars each,
v4 only). Client events `audio_input` (base64), `speech_start`, `speech_end`, `flush`,
`end`; server events `transcript.partial`, `transcript.final`, `session.end`
(`audio_duration_s` billed), `error` (`code`, `is_fatal`). One frame ≤ 500 ms; 60 s of
inactivity closes the session. **Keyterms are passed** — the shop's customer and product
names, newest first, interleaved, deduplicated, names over 64 characters dropped, cut
to 50. The adapter uses **manual endpointing** and joins several vendor finals into one.
If `speech_start` cannot be sent, the vendor socket and its reader are closed (review
L-5). The docs give no maximum session length or concurrency limit.

## App behaviour

- Hold to talk. The microphone starts only after permission, ticket and `ready`, and
  only if the button is still held; after every step the controller re-checks that the
  same press is current, not cancelled, not disposed and in the expected phase, and
  turns the microphone off if anything changed while it was starting (review HIGH-2).
- A release during the permission dialog counts: nothing is recorded until the next
  press. "Phir se anumati maangein" only asks for the permission; it never records.
- "Permanently denied" is concluded only with evidence (a rationale was showing before
  the request, or this session already saw a refusal); a dismissed dialog is "denied"
  (review L-8).
- The on-screen limit reads "0:07 / 1:00" (or less when the shop's day is nearly used).
- The tutorial sheet says what V1 does — voice writes down what you say, you fill the
  entry yourself — and no longer promises a bill (review L-9).

## Measured latency

**One live run, 30 Nov 2026**, after all review fixes passed: 10 clips, `saaras:v4`,
`stream_type=balanced`, manual endpointing, `language_code=en-IN`, streamed in real
time (100 ms frames) from the development machine through the production adapter.
Clips: synthetic English sentences of 2.5–4.7 s spoken by Windows SAPI "Zira"
(fictional names, kirana phrasing) — no Hindi voice is installed, so **this is not a
Hindi measurement**. 0 failures; every clip returned a non-empty final.

| Metric | n | p50 | p95 (nearest rank; = max at n=10) |
|---|---|---|---|
| time to first partial (first frame sent → first non-empty partial) | 10 | 2250 ms | 4391 ms |
| time to final (release → final transcript) | 10 | 304 ms | 1031 ms |

Read with care: n=10 is small, p95 at n=10 is just the slowest clip, and first-partial
time includes the speaker's own leading speech (partials on `balanced` came late, some
near the clip's end). It does confirm on the real service that the documented protocol
and manual endpointing (`speech_start` / `speech_end` / `end`) work. Accuracy was not
assessed (transcripts were counted, not read) and synthetic audio could not show it
anyway. `stream_type=fast` and Hindi speech remain unmeasured.

To measure again (paid; at most 20 clips per run):

```
cd backend
.venv/Scripts/python scripts/voice_latency.py [--language en-IN] [--env-file PATH] clip1.wav …  # 16 kHz mono 16-bit WAV
```

Use synthetic or generated speech only (rule 13). It streams each clip in real time
through the same adapter and prints time-to-first-partial and time-to-final, with p50,
p95 and the sample size. Synthesised audio says nothing about accuracy.

## Tests

- `backend/tests/test_voice.py` (real PostgreSQL): tickets (expiry, reuse, re-spelled
  tickets — padding and bit-flipped variants allow exactly one stream — jti-keyed single
  use, a five-way race on one ticket, cross-shop, wrong device, no bearer, forged and
  borrowed tokens, revoked device); the stream (partials → final, the 60 s cap, the
  wall-clock cap, rate and daily caps including concurrent starts from four phones,
  one open stream per device, unsettled streams counted, settlement on the start day,
  a failed send still billed, vendor failure / no connect / timeout, an unexpected
  exception, client disconnect, odd-length and oversized frames, nothing read after
  `end`, a bounded queue under a slow vendor); no audio or transcript in any table, file
  write or log line — with the fake and **through the real Sarvam adapter against the
  stand-in at DEBUG logging**; helper streaming; vocabulary for owner and helper.
- `backend/tests/test_voice_offline.py`: the adapter against the stand-in (protocol,
  multi-utterance join, fatal error, refused handshake, DEBUG logging leaks nothing,
  a failed `speech_start` closes everything), keyterm limits, settings repr, tickets vs
  access tokens.
- `backend/tests/test_roles.py`: the census includes the voice routes, WebSocket included.
- App: `voice_controller_test.dart`, `voice_mic_safety_test.dart` (the reviewer's probes
  A–D and dispose-during-start, frame splitting, the permanently-denied rule),
  `voice_ticket_test.dart` (signed request; ticket in a header, not the URL),
  `voice_recording_screen_test.dart`.

## Remaining gaps

- **Not run on a phone.** The Android SDK is not installed, so no APK was built: the
  `record` plugin, the permission dialog and the `MainActivity.kt` channel are untested on
  a device and the Kotlin has not been compiled.
- **One small live run only** (10 synthetic English clips, above). Manual endpointing and
  the close after `end` worked live; Hindi speech, `fast` mode and accuracy are unmeasured; if manual
  mode misbehaves, switch the adapter to `endpointing="vad"`.
- No global ceiling on concurrent vendor streams (deferred).
- Sarvam's pricing model (per-second vs monthly tiers) is unverified on its dashboard.
- No on-device silence trimming yet, so leading/trailing silence is billed.
- `voice_usage` rows are never pruned (no DELETE grant by design); retention clean-up
  belongs to the maintenance role, like nonces and OTP requests.
- `docs/API.md` still describes the older `POST /v1/voice/transcribe` contract; this
  document describes what is built.
