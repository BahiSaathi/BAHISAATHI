"""VAD segmentation, the two ONNX models, and the gate's own refusals.

Tests that need the model files are skipped (with the reason) until
`python fetch_models.py` has been run.
"""

from __future__ import annotations

from pathlib import Path

import numpy as np
import pytest
import soundfile as sf

from voice_gate import SAMPLE_RATE
from voice_gate.evaluate import MODELS, Candidate, GateError, _wakes, run
from voice_gate.vad import CHUNK, Vad, segments

needs_models = pytest.mark.skipif(
    not (MODELS / "silero_vad.onnx").exists()
    or not (MODELS / "voxceleb_resnet34.onnx").exists(),
    reason="models not downloaded: run python fetch_models.py",
)


def test_segments_with_hysteresis_padding_and_short_bursts_dropped() -> None:
    probs = np.array([0.0] * 10 + [0.9] * 20 + [0.4] * 3 + [0.9] * 5 + [0.0] * 20
                     + [0.9] * 3 + [0.0] * 20, dtype=np.float32)
    segs = segments(probs, pad_ms=0, min_speech_ms=200, min_silence_ms=300)
    # 0.4 stays above `off` (0.35), so the dip does not split the speech; the 3-chunk
    # (96 ms) burst later is too short to count.
    assert [(s.start // CHUNK, s.end // CHUNK) for s in segs] == [(10, 38)]
    padded = segments(probs, pad_ms=100, total=probs.size * CHUNK)
    assert padded[0].start == 10 * CHUNK - 1600


def test_wake_events_merge_within_two_seconds() -> None:
    cands = [Candidate(0.1, 0.8, 1.0), Candidate(0.1, 0.8, 2.0), Candidate(0.1, 0.8, 5.0),
             Candidate(0.9, 0.8, 9.0), Candidate(0.1, 0.1, 12.0)]
    assert _wakes(cands, k=0.2, v=0.5) == 2          # 1.0+2.0 merge; 5.0; others fail


@needs_models
def test_vad_hears_no_speech_in_silence_or_a_steady_hum() -> None:
    vad = Vad(MODELS / "silero_vad.onnx")
    silence = np.zeros(3 * SAMPLE_RATE, dtype=np.float32)
    hum = (0.05 * np.sin(2 * np.pi * 50 * np.arange(3 * SAMPLE_RATE) / SAMPLE_RATE))
    for wave in (silence, hum.astype(np.float32)):
        probs = vad.probs(wave)
        assert probs.size == wave.size // CHUNK
        assert segments(probs, total=wave.size) == []


@needs_models
def test_voice_embedding_is_unit_length_and_repeatable() -> None:
    from voice_gate.speaker import Speaker, enrol, score

    spk = Speaker(MODELS / "voxceleb_resnet34.onnx")
    rng = np.random.default_rng(3)
    a = (0.1 * rng.normal(size=SAMPLE_RATE)).astype(np.float32)
    e1, e2 = spk.embed(a), spk.embed(a)
    assert e1.shape == (256,)
    assert np.linalg.norm(e1) == pytest.approx(1.0, abs=1e-6)
    assert score(e1, e2) == pytest.approx(1.0, abs=1e-5)
    assert spk.embed(a[:2000]).shape == (256,)       # short input is padded, not refused
    assert np.linalg.norm(enrol([e1, e2])) == pytest.approx(1.0)


@needs_models
def test_the_gate_says_what_is_missing_instead_of_a_result(tmp_path: Path) -> None:
    for sub in ("wake", "sentences", "noise"):
        (tmp_path / sub).mkdir()
        sf.write(tmp_path / sub / "a.wav", np.zeros(2 * SAMPLE_RATE), SAMPLE_RATE)
    with pytest.raises(GateError, match="found 0 wake words"):
        run(tmp_path)
    assert not (tmp_path / "report.json").exists()
