"""Fingerprint in place of the PIN check (D-065): the phone key's public half.

Revision ID: 0017_biometric_key
Revises: 0016_reversals
Create Date: 2026-12-18

One new table, `biometric_key` (see `tenancy/models.py`). The phone generates a P-256
key in its hardware Keystore that signs only after a fingerprint; this table holds the
public half per (device, user). Nothing about the finger ever leaves the phone.

* Append-only: the app role gets SELECT and INSERT -- no UPDATE, no DELETE (the 0011
  least-privilege rule). Turning fingerprint off adds a DISABLED row; the newest row for
  a (device, user) decides.
* Tenant-scoped like every business table: `tenant_id NOT NULL`, composite foreign keys
  that include it, RLS enabled and FORCEd.
* The challenge a phone signs is a server-signed token and needs no table; its single
  use is recorded in the existing `assertion_nonce`.
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0017_biometric_key"
down_revision: str | None = "0016_reversals"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"
TENANT = "NULLIF(current_setting('app.tenant_id', true), '')::uuid"
TABLE = "biometric_key"


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    op.create_table(
        TABLE,
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("user_id", sa.UUID(), nullable=False),
        sa.Column("device_id", sa.UUID(), nullable=False),
        sa.Column("state", sa.String(length=16), nullable=False),
        sa.Column("public_key_der", sa.LargeBinary(), nullable=True),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.CheckConstraint("state IN ('ENROLLED','DISABLED')", name="ck_biometric_key_state"),
        sa.CheckConstraint(
            "(state = 'ENROLLED') = (public_key_der IS NOT NULL)",
            name="ck_biometric_key_shape",
        ),
        sa.ForeignKeyConstraint(["tenant_id"], ["bahi.shop.id"], name="fk_biometric_key_shop"),
        sa.ForeignKeyConstraint(
            ["tenant_id", "user_id"], ["bahi.app_user.tenant_id", "bahi.app_user.id"],
            name="fk_biometric_key_user",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "device_id"], ["bahi.device.tenant_id", "bahi.device.id"],
            name="fk_biometric_key_device",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "id"),
        comment="Fingerprint public keys. Append-only: app role has SELECT, INSERT only.",
        schema=SCHEMA,
    )
    op.create_index(
        "ix_biometric_key_device_user", TABLE, ["tenant_id", "device_id", "user_id"],
        schema=SCHEMA,
    )

    op.execute(f"ALTER TABLE {q(TABLE)} ENABLE ROW LEVEL SECURITY")
    op.execute(f"ALTER TABLE {q(TABLE)} FORCE ROW LEVEL SECURITY")
    op.execute(
        f"CREATE POLICY {TABLE}_tenant_select ON {q(TABLE)} FOR SELECT TO {APP_ROLE}"
        f" USING (tenant_id = {TENANT})"
    )
    op.execute(
        f"CREATE POLICY {TABLE}_tenant_insert ON {q(TABLE)} FOR INSERT TO {APP_ROLE}"
        f" WITH CHECK (tenant_id = {TENANT})"
    )
    op.execute(f"GRANT SELECT, INSERT ON {q(TABLE)} TO {APP_ROLE}")


def downgrade() -> None:
    op.drop_table(TABLE, schema=SCHEMA)
