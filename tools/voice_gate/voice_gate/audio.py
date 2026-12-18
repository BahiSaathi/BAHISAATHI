"""Reading recordings as mono 16 kHz float32, and mixing speech into noise."""

from __future__ import annotations

from math import gcd
from pathlib import Path

import numpy as np
import soundfile as sf

from voice_gate import SAMPLE_RATE


def load(path: Path) -> np.ndarray:
    """A recording as mono float32 in [-1, 1] at 16 kHz."""
    data, rate = sf.read(str(path), dtype="float32", always_2d=True)
    mono = data.mean(axis=1)
    return resample(mono, rate, SAMPLE_RATE)


def resample(x: np.ndarray, rate_in: int, rate_out: int) -> np.ndarray:
    """Band-limited resampling by FFT, in overlapping chunks so long noise files fit.

    Each chunk is an exact multiple of the rate ratio, so the output length is exact; the
    padding on both sides absorbs the FFT's wrap-around and is cut away.
    """
    x = np.asarray(x, dtype=np.float64)
    if rate_in == rate_out or x.size == 0:
        return x.astype(np.float32)
    g = gcd(rate_in, rate_out)
    step_in, step_out = rate_in // g, rate_out // g
    core = step_in * max(1, (10 * rate_in) // step_in)     # ~10 s per chunk
    pad = step_in * max(1, (rate_in // 4) // step_in)       # ~0.25 s each side
    n_total = x.size
    padded_len = -(-n_total // step_in) * step_in
    xp = np.concatenate([np.zeros(pad), x, np.zeros(padded_len - n_total + pad)])
    out = []
    for start in range(0, padded_len, core):
        seg = xp[start:start + core + 2 * pad]
        n_in = seg.size
        n_out = n_in * step_out // step_in
        spec = np.fft.rfft(seg)
        keep = min(spec.size, n_out // 2 + 1)
        new = np.zeros(n_out // 2 + 1, dtype=complex)
        new[:keep] = spec[:keep]
        y = np.fft.irfft(new, n_out) * (n_out / n_in)
        p_out = pad * step_out // step_in
        body = (min(core, padded_len - start)) * step_out // step_in
        out.append(y[p_out:p_out + body])
    y = np.concatenate(out)[: round(n_total * rate_out / rate_in)]
    return y.astype(np.float32)


def rms(x: np.ndarray) -> float:
    return float(np.sqrt(np.mean(np.square(x, dtype=np.float64)) + 1e-12))


def mix(speech: np.ndarray, noise: np.ndarray, snr_db: float,
        reference: np.ndarray | None = None) -> np.ndarray:
    """Speech over a noise bed of the same length at `snr_db`. The speech level is taken
    from `reference` (the spoken word alone) when given, not from silence around it."""
    noise = np.asarray(noise[: speech.size], dtype=np.float64)
    level = rms(speech if reference is None else reference)
    gain = level / (rms(noise) * 10 ** (snr_db / 20))
    return (np.asarray(speech, dtype=np.float64) + noise * gain).astype(np.float32)
