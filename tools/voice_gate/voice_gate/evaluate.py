"""B1 gate: measure the wake word + voice match on the owner's recordings.

    python -m voice_gate.evaluate --data C:/Users/<you>/bahisaathi_voice_gate

The data folder (outside the repo; deleted after the gate) holds:
    wake/       "BahiSaathi" said again and again, a pause of ~2 s between each
    sentences/  the owner talking normally, shop commands -- never "BahiSaathi"
    noise/      shop and TV sound with nobody saying "BahiSaathi"

The first 6 wake words (and the first 3 sentences) are the enrolment, as the phone's
calibration screen would take them; everything else is test data. Only numbers are
written (report.json next to the data); no audio is saved anywhere (rule 12).
"""

from __future__ import annotations

import argparse
import json
import sys
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from voice_gate import SAMPLE_RATE
from voice_gate.audio import load, mix
from voice_gate.kws import best_match, frames
from voice_gate.speaker import Speaker, enrol, score
from voice_gate.vad import Vad, segments

MODELS = Path(__file__).resolve().parent.parent / "models"

# Owner's targets (plan, Phase B / B1).
MAX_FALSE_WAKES_PER_HOUR = 0.25     # <= 1 per 4 h
MAX_MISS = 0.10
MAX_WRONG_PERSON = 0.02

ENROL_WAKES = 6
ENROL_SENTENCES = 3
MIN_TEST_WAKES = 10
SNRS: tuple[float | None, ...] = (None, 20.0, 10.0, 5.0)   # None = as recorded
WINDOW_S, HOP_S = 3.0, 1.5
REFRACTORY_S = 2.0


class GateError(Exception):
    """The data cannot give a meaningful answer; says what is missing."""


@dataclass(frozen=True)
class Candidate:
    cost: float      # keyword distance (lower = more like the owner's "BahiSaathi")
    voice: float     # cosine to the owner's voiceprint (higher = more like the owner)
    t: float         # seconds into the recording


def _wavs(folder: Path) -> list[Path]:
    return sorted(p for p in folder.glob("*") if p.suffix.lower() in (".wav", ".flac"))


def _utterances(vad: Vad, wave: np.ndarray, *, lo_s: float, hi_s: float) -> list[np.ndarray]:
    segs = segments(vad.probs(wave), total=wave.size)
    return [wave[s.start:s.end] for s in segs
            if lo_s * SAMPLE_RATE <= s.end - s.start <= hi_s * SAMPLE_RATE]


class Detector:
    def __init__(self, vad: Vad, speaker: Speaker, templates: list[np.ndarray],
                 voiceprint: np.ndarray) -> None:
        self.vad, self.speaker = vad, speaker
        self.templates, self.voiceprint = templates, voiceprint

    def candidates(self, wave: np.ndarray) -> list[Candidate]:
        """One candidate per speech window: the best keyword placement in it, and how
        much the voice at that placement sounds like the owner."""
        out = []
        win, hop = int(WINDOW_S * SAMPLE_RATE), int(HOP_S * SAMPLE_RATE)
        for seg in segments(self.vad.probs(wave), total=wave.size):
            starts = range(seg.start, max(seg.start + 1, seg.end - win + hop), hop)
            for s in starts:
                piece = wave[s:min(seg.end, s + win)]
                m = best_match(self.templates, frames(piece))
                if m is None:
                    continue
                a = max(0, m.start * 160 - 1600)
                b = min(piece.size, (m.end + 1) * 160 + 400 + 1600)
                voice = score(self.voiceprint, self.speaker.embed(piece[a:b]))
                out.append(Candidate(m.cost, voice, (s + m.start * 160) / SAMPLE_RATE))
        return out


def _wakes(cands: list[Candidate], k: float, v: float) -> int:
    """Wake events: candidates past both thresholds, closer than REFRACTORY_S merged."""
    times = sorted(c.t for c in cands if c.cost <= k and c.voice >= v)
    count, last = 0, -1e9
    for t in times:
        if t - last >= REFRACTORY_S:
            count += 1
            last = t
    return count


def run(data: Path, *, seed: int = 7) -> dict:
    for name in ("silero_vad.onnx", "voxceleb_resnet34.onnx"):
        if not (MODELS / name).exists():
            raise GateError(f"model {name} missing -- run: python fetch_models.py")
    vad, speaker = Vad(MODELS / "silero_vad.onnx"), Speaker(MODELS / "voxceleb_resnet34.onnx")

    wake_waves = [load(p) for p in _wavs(data / "wake")]
    sentence_waves = [load(p) for p in _wavs(data / "sentences")]
    noise_waves = [load(p) for p in _wavs(data / "noise")]
    wakes = [u for w in wake_waves for u in _utterances(vad, w, lo_s=0.3, hi_s=2.5)]
    sentences = [u for w in sentence_waves for u in _utterances(vad, w, lo_s=0.5, hi_s=30)]
    if len(wakes) < ENROL_WAKES + MIN_TEST_WAKES:
        raise GateError(f"found {len(wakes)} wake words in wake/; need at least "
                        f"{ENROL_WAKES + MIN_TEST_WAKES} (pause ~2 s between each)")
    if len(sentences) < ENROL_SENTENCES + 1:
        raise GateError(f"found {len(sentences)} sentences in sentences/; need at least "
                        f"{ENROL_SENTENCES + 1}")
    if not noise_waves:
        raise GateError("no noise recordings in noise/")

    enrol_wakes, test_wakes = wakes[:ENROL_WAKES], wakes[ENROL_WAKES:]
    enrol_sent, test_sent = sentences[:ENROL_SENTENCES], sentences[ENROL_SENTENCES:]
    templates = [frames(w) for w in enrol_wakes]
    voiceprint = enrol([speaker.embed(w) for w in enrol_wakes + enrol_sent])
    det = Detector(vad, speaker, templates, voiceprint)

    rng = np.random.default_rng(seed)
    noise_bed = np.concatenate(noise_waves)
    pad = SAMPLE_RATE  # 1 s of context before and after each test wake word

    def placed(clip: np.ndarray, snr: float | None) -> np.ndarray:
        """The test word with 1 s either side, alone or over a random stretch of noise."""
        speech = np.concatenate([np.zeros(pad), clip, np.zeros(pad)])
        if snr is None:
            return speech.astype(np.float32)
        at = int(rng.integers(0, max(1, noise_bed.size - speech.size)))
        return mix(speech, noise_bed[at:at + speech.size], snr, reference=clip)

    positives = {str(snr): [det.candidates(placed(c, snr)) for c in test_wakes] for snr in SNRS}
    owner_talk = [det.candidates(s) for s in test_sent]
    noise_cands = [det.candidates(w) for w in noise_waves]
    noise_hours = sum(w.size for w in noise_waves) / SAMPLE_RATE / 3600
    owner_hours = sum(s.size for s in test_sent) / SAMPLE_RATE / 3600
    other_voices = [c for cs in noise_cands for c in cs]

    pos_costs = [c.cost for cs in positives["None"] for c in cs]
    k_grid = np.unique(np.quantile(pos_costs + [c.cost for c in other_voices] or [0.5],
                                   np.linspace(0, 1, 60)))
    v_grid = np.round(np.arange(-0.2, 0.92, 0.02), 2)

    rows = []
    for k in k_grid:
        for v in v_grid:
            miss = {snr: float(np.mean([_wakes(cs, k, v) == 0 for cs in runs]))
                    for snr, runs in positives.items()}
            fa_noise = sum(_wakes(cs, k, v) for cs in noise_cands) / noise_hours
            fa_owner = (sum(_wakes(cs, k, v) for cs in owner_talk) / owner_hours
                        if owner_hours else 0.0)
            wrong = (float(np.mean([c.voice >= v for c in other_voices]))
                     if other_voices else 0.0)
            rows.append({"k": float(k), "v": float(v), "miss": miss,
                         "false_wakes_per_hour_noise": fa_noise,
                         "false_wakes_per_hour_owner_talk": fa_owner,
                         "wrong_person": wrong})

    ok = [r for r in rows if r["false_wakes_per_hour_noise"] <= MAX_FALSE_WAKES_PER_HOUR
          and r["false_wakes_per_hour_owner_talk"] <= MAX_FALSE_WAKES_PER_HOUR
          and r["wrong_person"] <= MAX_WRONG_PERSON]
    best = min(ok, key=lambda r: (r["miss"]["10.0"], r["miss"]["None"])) if ok else None
    passed = bool(best and all(m <= MAX_MISS for s, m in best["miss"].items() if s != "5.0"))

    return {
        "data": {
            "wake_words_found": len(wakes), "enrolment_wakes": ENROL_WAKES,
            "test_wakes": len(test_wakes), "test_sentences": len(test_sent),
            "noise_hours": round(noise_hours, 3), "owner_talk_hours": round(owner_hours, 3),
            "other_voice_windows": len(other_voices),
        },
        "targets": {"max_false_wakes_per_hour": MAX_FALSE_WAKES_PER_HOUR,
                    "max_miss": MAX_MISS, "max_wrong_person": MAX_WRONG_PERSON},
        # 0 events in h hours still allows a true rate up to ~3/h at 95% (rule of three).
        "false_wake_rate_95pct_upper_bound_if_zero": round(3 / noise_hours, 2),
        "operating_point": best,
        "passed": passed,
        "note": ("Wrong-person is measured against TV and shop voices only; no second real "
                 "person was recorded (owner decision). 5 dB is reported, not required."),
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--data", type=Path, required=True)
    args = ap.parse_args(argv)
    try:
        report = run(args.data)
    except GateError as e:
        print(f"GATE NOT RUN: {e}")
        return 2
    out = args.data / "report.json"
    out.write_text(json.dumps(report, indent=2))
    print(json.dumps({k: report[k] for k in ("data", "operating_point", "passed")}, indent=2))
    print(f"\nfull report: {out}")
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
