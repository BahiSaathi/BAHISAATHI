"""Kaldi-style 80-bin log-mel filterbank, as WeSpeaker was trained on.

Written out in numpy (not torchaudio) because the same steps must later be ported to
Kotlin for the phone: 25 ms Povey windows every 10 ms, DC removal, pre-emphasis 0.97,
512-point power spectrum, 80 triangular mel bins from 20 Hz to Nyquist, natural log.
"""

from __future__ import annotations

import numpy as np

from voice_gate import SAMPLE_RATE

FRAME = 400     # 25 ms
SHIFT = 160     # 10 ms
NFFT = 512
NUM_MEL = 80
LOW_HZ = 20.0


def _mel(f: np.ndarray | float) -> np.ndarray:
    return 1127.0 * np.log(1.0 + np.asarray(f) / 700.0)


def _mel_banks() -> np.ndarray:
    """(NUM_MEL, NFFT // 2) triangular weights; Kaldi leaves out the Nyquist bin."""
    high = SAMPLE_RATE / 2
    mel_low, mel_high = _mel(LOW_HZ), _mel(high)
    delta = (mel_high - mel_low) / (NUM_MEL + 1)
    bin_mel = _mel(np.arange(NFFT // 2) * SAMPLE_RATE / NFFT)
    banks = np.zeros((NUM_MEL, NFFT // 2))
    for m in range(NUM_MEL):
        left, center, right = (mel_low + (m + k) * delta for k in range(3))
        up = (bin_mel - left) / (center - left)
        down = (right - bin_mel) / (right - center)
        banks[m] = np.clip(np.minimum(up, down), 0.0, None)
    return banks


_BANKS = _mel_banks()
_WINDOW = (0.5 - 0.5 * np.cos(2 * np.pi * np.arange(FRAME) / (FRAME - 1))) ** 0.85


def fbank(wave: np.ndarray) -> np.ndarray:
    """(frames, 80) log-mel energies for a 16 kHz float wave in [-1, 1]."""
    x = np.asarray(wave, dtype=np.float64) * 32768.0     # WeSpeaker scales to int16 range
    if x.size < FRAME:
        return np.zeros((0, NUM_MEL), dtype=np.float32)
    n = 1 + (x.size - FRAME) // SHIFT
    idx = np.arange(FRAME)[None, :] + SHIFT * np.arange(n)[:, None]
    frames = x[idx]
    frames = frames - frames.mean(axis=1, keepdims=True)
    frames = np.concatenate([frames[:, :1] * (1 - 0.97),
                             frames[:, 1:] - 0.97 * frames[:, :-1]], axis=1)
    frames = frames * _WINDOW
    power = np.abs(np.fft.rfft(frames, NFFT)) ** 2
    energies = power[:, : NFFT // 2] @ _BANKS.T
    eps = np.finfo(np.float32).eps
    return np.log(np.maximum(energies, eps)).astype(np.float32)


def cmn(feats: np.ndarray) -> np.ndarray:
    """Cepstral mean normalisation over the whole segment."""
    if feats.shape[0] == 0:
        return feats
    return (feats - feats.mean(axis=0, keepdims=True)).astype(np.float32)
