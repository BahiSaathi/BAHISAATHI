"""Declarative base and shared column types.

Column types are declared explicitly rather than through `Annotated` aliases: the
annotated-declarative shortcut saves a few characters and costs clarity exactly where
being wrong is expensive (timezone awareness, BIGINT width).
"""

from __future__ import annotations

import datetime as dt

from sqlalchemy import DateTime
from sqlalchemy.orm import DeclarativeBase

__all__ = ["Base", "TZDateTime", "utcnow"]

# Always timezone-aware. A naive timestamp in a ledger is a bug waiting for a server
# in a different timezone.
TZDateTime = DateTime(timezone=True)


class Base(DeclarativeBase):
    pass


def utcnow() -> dt.datetime:
    return dt.datetime.now(dt.UTC)
