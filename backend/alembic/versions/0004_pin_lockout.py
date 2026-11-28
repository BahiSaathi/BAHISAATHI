"""PIN attempt-limit-and-lockout columns on app_user.

Revision ID: 0004_pin_lockout
Revises: 0003_ledger
Create Date: 2026-11-28

Finding F2 (audit, MEDIUM): PIN verification had no attempt limit or lockout at
all -- no counter, no rate limiting -- unlike OTP verification, which already
checks `attempts` against `max_attempts` before comparing the code (see
`otp_request` in the initial schema). This migration adds the same shape to
`app_user`, purely additive:

* `pin_fail_count` -- consecutive wrong PINs since the last success or the last
  lockout expiring. Mirrors `otp_request.attempts`.
* `pin_locked_until` -- set once `pin_fail_count` reaches the configured
  threshold; NULL means not locked.

Nothing existing is touched: no column is altered or dropped, no row is
rewritten (the server defaults backfill existing rows to "never failed, never
locked").
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0004_pin_lockout"
down_revision: str | None = "0003_ledger"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    op.add_column(
        "app_user",
        sa.Column(
            "pin_fail_count",
            sa.SmallInteger(),
            server_default=sa.text("0"),
            nullable=False,
        ),
        schema=SCHEMA,
    )
    op.add_column(
        "app_user",
        sa.Column("pin_locked_until", sa.DateTime(timezone=True), nullable=True),
        schema=SCHEMA,
    )
    # Same non-negativity guard the OTP counter already has
    # (ck_otp_attempts_nonneg in the initial schema).
    op.create_check_constraint(
        "ck_app_user_pin_fail_count_nonneg",
        "app_user",
        "pin_fail_count >= 0",
        schema=SCHEMA,
    )


def downgrade() -> None:
    op.drop_constraint(
        "ck_app_user_pin_fail_count_nonneg",
        "app_user",
        schema=SCHEMA,
        type_="check",
    )
    op.drop_column("app_user", "pin_locked_until", schema=SCHEMA)
    op.drop_column("app_user", "pin_fail_count", schema=SCHEMA)
