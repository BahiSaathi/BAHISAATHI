"""Measure Sarvam streaming latency on a few synthetic utterances. PAID: makes live calls.

    python scripts/voice_latency.py clip1.wav clip2.wav ...

Each clip must be a 16 kHz, mono, 16-bit PCM WAV of synthetic or generated speech
(CLAUDE.md rule 13: never a real customer's voice). At most 20 clips per run, so a
mistake cannot run up a bill. The clip is streamed in real time (100 ms frames every
100 ms) through the same `SarvamRealtimeStt` adapter the server uses, and two numbers
are measured per clip:

* time to first partial: first audio frame sent -> first non-empty partial
* time to final: `finish()` (the button released) -> the final transcript

Prints per-clip timings and p50/p95 with the sample size. Transcripts are printed only
as a character count -- the clips are synthetic, but the habit is the point. The key is
read through `Settings` and never printed. Refuses to run without it.
"""

from __future__ import annotations

import argparse
import asyncio
import statistics
import sys
import time
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from bahisaathi.config import Settings, get_settings
from bahisaathi.voice.sarvam import SarvamRealtimeStt
from bahisaathi.voice.stt import SttConfig, SttError

MAX_CLIPS = 20
FRAME_BYTES = 3200  # 100 ms of 16 kHz PCM16


def _pcm(path: Path) -> bytes:
    with wave.open(str(path), "rb") as w:
        if (w.getframerate(), w.getnchannels(), w.getsampwidth()) != (16000, 1, 2):
            raise SystemExit(f"{path}: must be 16 kHz mono 16-bit PCM")
        return w.readframes(w.getnframes())


def _pct(values: list[float], p: float) -> float:
    ordered = sorted(values)
    index = max(0, min(len(ordered) - 1, round(p / 100 * len(ordered) + 0.5) - 1))
    return ordered[index]


async def _one(stt_provider: SarvamRealtimeStt, pcm: bytes, language: str):
    stream = await stt_provider.open(SttConfig(language_code=language))
    first_partial: float | None = None
    final_text = ""
    sent_at: float | None = None
    finish_at = 0.0

    async def pump() -> None:
        nonlocal first_partial, final_text
        async for event in stream.events():
            if event.kind == "partial" and event.text and first_partial is None:
                first_partial = time.monotonic()
            if event.kind == "final":
                final_text = event.text

    task = asyncio.create_task(pump())
    try:
        for start in range(0, len(pcm), FRAME_BYTES):
            if sent_at is None:
                sent_at = time.monotonic()
            await stream.send_audio(pcm[start : start + FRAME_BYTES])
            await asyncio.sleep(0.1)
        await stream.finish()
        finish_at = time.monotonic()
        await asyncio.wait_for(task, 15)
        final_at = time.monotonic()
    finally:
        task.cancel()
        await stream.aclose()
    ttfp = None if first_partial is None or sent_at is None else first_partial - sent_at
    return ttfp, final_at - finish_at, len(final_text)


async def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("clips", nargs="+", type=Path)
    parser.add_argument("--language", default="hi-IN", choices=["hi-IN", "en-IN"])
    parser.add_argument(
        "--env-file",
        type=Path,
        help="read settings from this env file instead of the default (the key is never "
        "printed)",
    )
    args = parser.parse_args()
    if len(args.clips) > MAX_CLIPS:
        raise SystemExit(f"at most {MAX_CLIPS} clips per run")

    settings = Settings(_env_file=args.env_file) if args.env_file else get_settings()
    key = settings.sarvam_api_key.get_secret_value()
    if not key:
        print("BAHI_SARVAM_API_KEY is not set: no live measurement made.")
        return 2
    provider = SarvamRealtimeStt(
        api_key=key,
        url=settings.sarvam_stt_url,
        model=settings.sarvam_stt_model,
        stream_type=settings.sarvam_stream_type,
        connect_timeout_s=settings.voice_vendor_connect_timeout_s,
    )

    first, final, failures = [], [], 0
    for clip in args.clips:
        try:
            ttfp, ttf, chars = await _one(provider, _pcm(clip), args.language)
        except (SttError, TimeoutError) as exc:
            failures += 1
            print(f"{clip.name}: FAILED ({type(exc).__name__}: {exc})")
            continue
        final.append(ttf)
        if ttfp is not None:
            first.append(ttfp)
        shown = "none" if ttfp is None else f"{ttfp * 1000:.0f} ms"
        print(f"{clip.name}: first partial {shown}, final {ttf * 1000:.0f} ms, {chars} chars")

    print(f"stream_type={settings.sarvam_stream_type} model={settings.sarvam_stt_model}")
    for label, values in (("time to first partial", first), ("time to final", final)):
        if values:
            print(
                f"{label}: n={len(values)} p50={statistics.median(values) * 1000:.0f} ms "
                f"p95={_pct(values, 95) * 1000:.0f} ms"
            )
        else:
            print(f"{label}: no samples")
    print(f"failures: {failures}")
    return 0 if not failures else 1


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
