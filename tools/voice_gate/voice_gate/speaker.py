"""Whose voice: WeSpeaker ResNet34 (VoxCeleb) embeddings compared by cosine similarity.

A hint only (CLAUDE.md rule 6): on the phone it may narrow what a request can do, never
widen it. Here it is measured, not used for anything.
"""

from __future__ import annotations

from pathlib import Path

import numpy as np
import onnxruntime as ort

from voice_gate.features import cmn, fbank

MIN_SAMPLES = 8_000  # 0.5 s; shorter is padded by repetition


class Speaker:
    def __init__(self, model: Path) -> None:
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 2
        self._session = ort.InferenceSession(str(model), opts,
                                             providers=["CPUExecutionProvider"])

    def embed(self, wave: np.ndarray) -> np.ndarray:
        """Unit-length 256-dim voice embedding."""
        wave = np.asarray(wave, dtype=np.float32)
        if wave.size < MIN_SAMPLES:
            wave = np.tile(wave, -(-MIN_SAMPLES // max(1, wave.size)))[:MIN_SAMPLES]
        feats = cmn(fbank(wave))[None, :, :]
        (emb,) = self._session.run(["embs"], {"feats": feats})
        v = emb[0].astype(np.float64)
        return v / max(np.linalg.norm(v), 1e-8)


def enrol(embeddings: list[np.ndarray]) -> np.ndarray:
    """One voiceprint: the normalised mean of a person's embeddings."""
    v = np.mean(np.stack(embeddings), axis=0)
    return v / max(np.linalg.norm(v), 1e-8)


def score(voiceprint: np.ndarray, embedding: np.ndarray) -> float:
    return float(voiceprint @ embedding)
