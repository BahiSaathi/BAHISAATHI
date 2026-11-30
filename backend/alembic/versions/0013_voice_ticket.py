"""Voice V1: single-use voice tickets and per-shop usage limits (D-057).

Revision ID: 0013_voice_ticket
Revises: 0012_owner_only_rules
Create Date: 2026-11-30

One new table, `voice_usage` (see `voice/models.py`). The voice ticket itself is a
server-signed token and needs no table; this one exists because the per-shop daily
seconds cap must survive restarts and hold across processes, and it is also where the
ticket's single use is enforced (unique SHA-256 of its signed `jti` claim, never the
ticket string itself).

* Append-only: the app role gets SELECT and INSERT -- no UPDATE, no DELETE (the 0011
  least-privilege rule). A stream writes a START row (seconds reserved) and a SETTLE
  row (actual minus reserved).
* Tenant-scoped like every business table: `tenant_id NOT NULL`, composite foreign keys
  that include it, RLS enabled and FORCEd.
* Holds no audio, no transcript and no vendor message.
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0013_voice_ticket"
down_revision: str | None = "0012_owner_only_rules"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"
TENANT = "NULLIF(current_setting('app.tenant_id', true), '')::uuid"
TABLE = "voice_usage"


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    op.create_table(
        TABLE,
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("stream_id", sa.UUID(), nullable=False),
        sa.Column("kind", sa.String(length=8), nullable=False),
        sa.Column("user_id", sa.UUID(), nullable=False),
        sa.Column("device_id", sa.UUID(), nullable=False),
        sa.Column("jti_sha256", sa.LargeBinary(), nullable=True),
        sa.Column("audio_ms", sa.Integer(), nullable=False),
        sa.Column("outcome", sa.String(length=24), nullable=True),
        sa.Column("vendor", sa.String(length=24), nullable=True),
        sa.Column("first_partial_ms", sa.Integer(), nullable=True),
        sa.Column("final_ms", sa.Integer(), nullable=True),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.CheckConstraint("kind IN ('START','SETTLE')", name="ck_voice_usage_kind"),
        sa.CheckConstraint(
            "(kind = 'START' AND audio_ms > 0 AND jti_sha256 IS NOT NULL)"
            " OR (kind = 'SETTLE' AND audio_ms <= 0 AND jti_sha256 IS NULL"
            " AND outcome IS NOT NULL)",
            name="ck_voice_usage_shape",
        ),
        sa.ForeignKeyConstraint(["tenant_id"], ["bahi.shop.id"], name="fk_voice_usage_shop"),
        sa.ForeignKeyConstraint(
            ["tenant_id", "user_id"], ["bahi.app_user.tenant_id", "bahi.app_user.id"],
            name="fk_voice_usage_user",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "device_id"], ["bahi.device.tenant_id", "bahi.device.id"],
            name="fk_voice_usage_device",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "id"),
        comment="Voice usage. Append-only: app role has SELECT, INSERT only. No audio.",
        schema=SCHEMA,
    )
    op.create_index(
        "uq_voice_usage_ticket",
        TABLE,
        ["tenant_id", "jti_sha256"],
        unique=True,
        postgresql_where=sa.text("jti_sha256 IS NOT NULL"),
        schema=SCHEMA,
    )
    op.create_index(
        "uq_voice_usage_stream_kind",
        TABLE,
        ["tenant_id", "stream_id", "kind"],
        unique=True,
        schema=SCHEMA,
    )
    op.create_index(
        "ix_voice_usage_tenant_created", TABLE, ["tenant_id", "created_at"], schema=SCHEMA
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
