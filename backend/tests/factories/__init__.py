"""Test data generators.

CLAUDE.md rule 13: no real customer data in development. Everything a test needs is
generated here, so there is never a reason to paste in a real name or number.

Milestone 3 will add ledger factories (customers, products, balanced transactions)
beside these.
"""

from __future__ import annotations

from tests.factories.crypto import assertion_headers, generate_keypair, sign_assertion
from tests.factories.identity import next_phone, reset_phone_counter
from tests.factories.sessions import helper_session, owner_session, signed_owner_post

__all__ = [
    "assertion_headers",
    "generate_keypair",
    "helper_session",
    "next_phone",
    "owner_session",
    "reset_phone_counter",
    "sign_assertion",
    "signed_owner_post",
]
