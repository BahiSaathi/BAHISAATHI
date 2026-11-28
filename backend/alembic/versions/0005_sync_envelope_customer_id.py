"""Add sync_envelope.customer_id, so create_customer can replay without a txn.

Revision ID: 0005_sync_envelope_customer_id
Revises: 0004_pin_lockout
Create Date: 2026-11-29

Reviewer finding (HIGH): `create_customer` skipped idempotency entirely when
`opening_balance_paise == 0`, because the only replay-recovery mechanism in
place -- reading the customer back off the opening-balance txn's AR ledger
line -- has nothing to read when no txn was posted. A retry after a lost
response created a second customer with the same name every time, even
though the client faithfully resent the same `idempotency_key`.

This column lets a replay recover "the customer created the first time"
directly off the envelope, with no txn required. `create_customer` now
populates it on every call (opening balance or not) and uses it as the one
recovery mechanism for both, in place of the old AR-line lookup.

Purely additive: nullable (`record_udhaar`/`record_payment` envelopes never
set it -- they post against a customer that already exists), no column
altered or dropped, no row rewritten.
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0005_sync_envelope_customer_id"
down_revision: str | None = "0004_pin_lockout"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    op.add_column(
        "sync_envelope",
        sa.Column("customer_id", sa.UUID(), nullable=True),
        schema=SCHEMA,
    )


def downgrade() -> None:
    op.drop_column("sync_envelope", "customer_id", schema=SCHEMA)
