"""The signal steps the phone will copy: resampling, mixing, filterbank, keyword DTW.

Synthetic signals only -- no recorded voice is used in tests (CLAUDE.md rule 13).
"""

from __future__ import annotations

import numpy as np
import pytest

from voice_gate import SAMPLE_RATE
from voice_gate.audio import mix, resample, rms
from voice_gate.features import NUM_MEL, _mel, cmn, fbank
from voice_gate.kws import best_match, subsequence_dtw


def _sine(freq: float, seconds: float, rate: int) -> np.ndarray:
    t = np.arange(int(seconds * rate)) / rate
    return np.sin(2 * np.pi * freq * t)


@pytest.mark.parametrize("rate_in", [44_100, 48_000, 22_050, 16_000])
def test_resample_keeps_pitch_length_and_shape_across_chunks(rate_in: int) -> None:
    x = _sine(1000.0, 25.0, rate_in)          # 25 s crosses the 10 s chunk joins
    y = resample(x, rate_in, SAMPLE_RATE)
    assert y.size == round(x.size * SAMPLE_RATE / rate_in)
    ideal = _sine(1000.0, 25.0, SAMPLE_RATE)[: y.size]
    inner = slice(SAMPLE_RATE, y.size - SAMPLE_RATE)
    assert np.max(np.abs(y[inner] - ideal[inner])) < 1e-3


def test_mix_sets_the_ratio_against_the_spoken_part() -> None:
    rng = np.random.default_rng(0)
    word = _sine(300.0, 0.8, SAMPLE_RATE).astype(np.float32)
    speech = np.concatenate([np.zeros(SAMPLE_RATE), word, np.zeros(SAMPLE_RATE)])
    noise = rng.normal(size=speech.size)
    out = mix(speech, noise, 10.0, reference=word)
    added = out - speech
    assert 20 * np.log10(rms(word) / rms(added)) == pytest.approx(10.0, abs=0.01)


def test_fbank_frames_and_a_tone_lands_in_its_mel_bin() -> None:
    wave = 0.3 * _sine(1000.0, 1.0, SAMPLE_RATE)
    f = fbank(wave)
    assert f.shape == (1 + (SAMPLE_RATE - 400) // 160, NUM_MEL)
    peak = int(np.argmax(f.mean(axis=0)))
    lo, hi = _mel(20.0), _mel(SAMPLE_RATE / 2)
    center = lo + (peak + 1) * (hi - lo) / (NUM_MEL + 1)
    hz = 700 * (np.exp(center / 1127.0) - 1)
    assert 900 < hz < 1100
    assert np.allclose(cmn(f).mean(axis=0), 0.0, atol=1e-4)
    assert fbank(np.zeros(100)).shape == (0, NUM_MEL)


def _unit(rows: np.ndarray) -> np.ndarray:
    return rows / np.linalg.norm(rows, axis=1, keepdims=True)


def test_dtw_finds_a_slower_copy_of_the_word_inside_other_sound() -> None:
    rng = np.random.default_rng(1)
    word = _unit(rng.normal(size=(60, 80)))
    slow = word[np.minimum((np.arange(78) / 1.3).astype(int), 59)]   # said 1.3x slower
    query = np.concatenate([_unit(rng.normal(size=(100, 80))), slow,
                            _unit(rng.normal(size=(90, 80)))])
    m = subsequence_dtw(word, query)
    assert m is not None
    assert m.cost < 0.05
    assert abs(m.start - 100) <= 2 and abs(m.end - 177) <= 2
    other = _unit(rng.normal(size=(60, 80)))
    assert subsequence_dtw(other, query).cost > 0.5
    assert best_match([other, word], query) == m


def test_dtw_refuses_a_query_far_shorter_than_the_word() -> None:
    word = _unit(np.ones((60, 80)))
    assert subsequence_dtw(word, word[:20]) is None
