"""Personal wake word: the owner's own "BahiSaathi" recordings as templates, found in new
audio by subsequence DTW over normalised log-mel frames. No keyword model is trained.
"""

from __future__ import annotations

from dataclasses import dataclass

import numpy as np

from voice_gate.features import cmn, fbank


def frames(wave: np.ndarray) -> np.ndarray:
    """Mean-normalised log-mel frames, each scaled to unit length (cosine distance)."""
    f = cmn(fbank(wave)).astype(np.float64)
    norms = np.linalg.norm(f, axis=1, keepdims=True)
    return f / np.maximum(norms, 1e-8)


@dataclass(frozen=True)
class Match:
    cost: float      # average per template frame; 0 = identical
    start: int       # frame index in the query
    end: int         # inclusive


def subsequence_dtw(template: np.ndarray, query: np.ndarray) -> Match | None:
    """Best placement of `template` anywhere in `query`.

    Steps (1,1), (1,2) and (1,0) -- each depends only on the previous template row, so a
    row is one vector operation -- allow the query to run 0.5x to 2x the template's pace.
    """
    n, m = template.shape[0], query.shape[0]
    if n == 0 or m < n // 2:
        return None
    dist = 1.0 - template @ query.T                     # (n, m)
    inf = np.inf
    cost = dist[0].copy()                               # free start anywhere
    start = np.arange(m)
    for i in range(1, n):
        diag = np.concatenate([[inf], cost[:-1]])
        skip = np.concatenate([[inf, inf], cost[:-2]])
        stay = cost
        cands = np.stack([diag, skip, stay])
        pick = np.argmin(cands, axis=0)
        best = cands[pick, np.arange(m)]
        new_start = np.where(pick == 0, np.concatenate([[0], start[:-1]]),
                             np.where(pick == 1, np.concatenate([[0, 0], start[:-2]]), start))
        cost = dist[i] + best
        start = new_start
    end = int(np.argmin(cost))
    if not np.isfinite(cost[end]):
        return None
    return Match(float(cost[end] / n), int(start[end]), end)


def best_match(templates: list[np.ndarray], query: np.ndarray) -> Match | None:
    found = [m for t in templates if (m := subsequence_dtw(t, query)) is not None]
    return min(found, key=lambda m: m.cost) if found else None
