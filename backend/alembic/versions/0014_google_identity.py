"""Google-only sign-in identities and pending helper invitations.

Revision ID: 0014_google_identity
Revises: 0013_voice_ticket
Create Date: 2026-11-30

Google subject and invited-email lookup must work before a tenant is known. Only this
minimal mapping is outside RLS; email is stored as a keyed blind index, never plaintext.
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0014_google_identity"
down_revision: str | None = "0013_voice_ticket"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"


def q(name: str) -> str:
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    op.create_table(
        "google_identity",
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("google_sub", sa.String(length=255), nullable=True),
        sa.Column("email_bidx", sa.LargeBinary(), nullable=True),
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("user_id", sa.UUID(), nullable=False),
        sa.Column("created_at", sa.DateTime(timezone=True), server_default=sa.text("now()"),
                  nullable=False),
        sa.CheckConstraint(
            "google_sub IS NOT NULL OR email_bidx IS NOT NULL",
            name="ck_google_identity_has_claim",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "user_id"], ["bahi.app_user.tenant_id", "bahi.app_user.id"],
            name="fk_google_identity_user",
        ),
        sa.PrimaryKeyConstraint("id"),
        schema=SCHEMA,
        comment="Pre-auth mapping from verified Google subject or invited email to one user.",
    )
    op.create_index(
        "uq_google_identity_sub", "google_identity", ["google_sub"], unique=True,
        schema=SCHEMA,
    )
    op.create_index(
        "uq_google_identity_email_bidx", "google_identity", ["email_bidx"], unique=True,
        schema=SCHEMA,
    )
    # This pre-auth mapping contains no raw email or business data. Revoke default/public
    # access and grant only the backend role that validates Google tokens.
    op.execute(f"REVOKE ALL ON {q('google_identity')} FROM PUBLIC, anon, authenticated, service_role")
    op.execute(f"GRANT SELECT, INSERT, UPDATE ON {q('google_identity')} TO {APP_ROLE}")


def downgrade() -> None:
    op.drop_table("google_identity", schema=SCHEMA)
