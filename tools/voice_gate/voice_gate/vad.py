"""Silero VAD (v5, ONNX): which parts of a recording are speech.

The model takes 512 new samples at 16 kHz (32 ms) plus the previous 64 as context, and
carries a recurrent state between chunks -- the same loop the phone will run.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

import numpy as np
import onnxruntime as ort

from voice_gate import SAMPLE_RATE

CHUNK = 512
CONTEXT = 64


class Vad:
    def __init__(self, model: Path) -> None:
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 1
        self._session = ort.InferenceSession(str(model), opts,
                                             providers=["CPUExecutionProvider"])

    def probs(self, wave: np.ndarray) -> np.ndarray:
        """Speech probability for each 32 ms chunk."""
        state = np.zeros((2, 1, 128), dtype=np.float32)
        context = np.zeros(CONTEXT, dtype=np.float32)
        sr = np.array(SAMPLE_RATE, dtype=np.int64)
        out = []
        wave = np.asarray(wave, dtype=np.float32)
        for i in range(0, wave.size - CHUNK + 1, CHUNK):
            chunk = wave[i:i + CHUNK]
            x = np.concatenate([context, chunk])[None, :]
            p, state = self._session.run(None, {"input": x, "state": state, "sr": sr})
            out.append(float(p[0, 0]))
            context = chunk[-CONTEXT:]
        return np.array(out, dtype=np.float32)


@dataclass(frozen=True)
class Segment:
    start: int  # samples
    end: int


def segments(probs: np.ndarray, *, on: float = 0.5, off: float = 0.35,
             min_speech_ms: int = 200, min_silence_ms: int = 300,
             pad_ms: int = 100, total: int | None = None) -> list[Segment]:
    """Speech stretches with hysteresis: starts above `on`, ends after `min_silence_ms`
    below `off`; shorter than `min_speech_ms` is dropped; `pad_ms` added each side."""
    ms_per = CHUNK * 1000 / SAMPLE_RATE
    min_sil = max(1, round(min_silence_ms / ms_per))
    pad = round(pad_ms * SAMPLE_RATE / 1000)
    total = total if total is not None else probs.size * CHUNK
    found: list[tuple[int, int]] = []
    start = None
    quiet = 0
    for i, p in enumerate(probs):
        if start is None:
            if p >= on:
                start, quiet = i, 0
        elif p < off:
            quiet += 1
            if quiet >= min_sil:
                found.append((start, i - quiet + 1))
                start = None
        else:
            quiet = 0
    if start is not None:
        found.append((start, probs.size - quiet))
    out = []
    for s, e in found:
        if (e - s) * ms_per < min_speech_ms:
            continue
        out.append(Segment(max(0, s * CHUNK - pad), min(total, e * CHUNK + pad)))
    return out
