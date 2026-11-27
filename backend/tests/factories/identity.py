"""Generated identities. No real customer or shopkeeper data, ever (CLAUDE.md rule 13).

Phone numbers come from one process-wide counter rather than a per-test one. The test
database lives for the whole session, so a counter that restarted per test would
collide with a shop an earlier test had already created.
"""

from __future__ import annotations

import itertools

__all__ = ["next_phone", "reset_phone_counter"]

# Starts high enough that the number always begins with 9 and stays a plausible
# Indian mobile, which the sign-in validation requires.
_PHONE_COUNTER = itertools.count(100_000_001)


def next_phone() -> str:
    """A unique, obviously-fake Indian mobile number."""
    return f"9{next(_PHONE_COUNTER):09d}"


def reset_phone_counter(start: int = 100_000_001) -> None:
    """Only for testing the factory itself."""
    global _PHONE_COUNTER
    _PHONE_COUNTER = itertools.count(start)
