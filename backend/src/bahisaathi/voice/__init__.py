"""Voice V1 (D-057): push-to-talk speech-to-text through the backend.

Speech in, transcript out -- nothing else. This package parses nothing, proposes
nothing and writes no business record (CLAUDE.md rule 1). Audio passes through memory
to the STT vendor and is dropped; it is never written to disk, the database or a log
(rule 12). The vendor key never leaves the server (rule 11).

* `stt`     -- the provider-independent port (`SttProvider`, `SttStream`, events).
* `sarvam`  -- the Sarvam `saaras:v4` realtime WebSocket adapter.
* `service` -- voice tickets, per-shop usage limits, the biasing vocabulary.
* `models`  -- `voice_usage`, the append-only usage record behind the limits.

The deterministic fake adapter lives in `tests/factories/voice.py`, never here
(rule 10: test doubles live only inside automated tests).
"""
