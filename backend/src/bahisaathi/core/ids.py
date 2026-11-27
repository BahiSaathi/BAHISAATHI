"""UUIDv7 — time-ordered identifiers.

Decision D-009: the client generates these and they become the primary key, which makes
"merge by id" and "idempotent replay" the same mechanism. Time ordering keeps the
B-tree from fragmenting the way random UUIDv4 keys do.

Layout per RFC 9562:
  48 bits  unix_ts_ms
   4 bits  version (7)
  12 bits  rand_a
   2 bits  variant (0b10)
  62 bits  rand_b
"""

from __future__ import annotations

import os
import time
import uuid

__all__ = ["is_uuid7", "uuid7", "uuid7_timestamp_ms"]


def uuid7(*, ms: int | None = None) -> uuid.UUID:
    """Generate a UUIDv7. `ms` is for tests only."""
    timestamp_ms = int(time.time() * 1000) if ms is None else ms
    if not 0 <= timestamp_ms < (1 << 48):
        raise ValueError(f"timestamp {timestamp_ms} out of range for UUIDv7")

    rand = int.from_bytes(os.urandom(10), "big")  # 80 bits, we use 74
    rand_a = (rand >> 62) & 0x0FFF
    rand_b = rand & ((1 << 62) - 1)

    value = (
        (timestamp_ms & ((1 << 48) - 1)) << 80
        | 0x7 << 76
        | rand_a << 64
        | 0b10 << 62
        | rand_b
    )
    return uuid.UUID(int=value)


def uuid7_timestamp_ms(value: uuid.UUID) -> int:
    """Recover the embedded millisecond timestamp."""
    if value.version != 7:
        raise ValueError(f"not a UUIDv7: version {value.version}")
    return value.int >> 80


def is_uuid7(value: uuid.UUID) -> bool:
    return value.version == 7 and (value.int >> 62) & 0b11 == 0b10
