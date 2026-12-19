"""Taking a customer or supplier off the list (D-072).

Revision ID: 0018_party_archive
Revises: 0017_biometric_key
Create Date: 2026-12-20

One nullable column, `archived_at`, on `customer` and `supplier`. The row and its whole
khata stay: the party is only left out of the lists, and can be brought back.

0011 took UPDATE on both tables from the app role, until a feature "re-grants it,
deliberately". This is that grant, for this one column only: names, phones and credit
limits still cannot be changed by the app role. A trigger keeps the change owner-only in
the database too, like the 0012 rules.
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0018_party_archive"
down_revision: str | None = "0017_biometric_key"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"
TABLES = ("customer", "supplier")


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    for table in TABLES:
        op.add_column(
            table, sa.Column("archived_at", sa.DateTime(timezone=True), nullable=True),
            schema=SCHEMA,
        )
        op.execute(f"GRANT UPDATE (archived_at) ON {q(table)} TO {APP_ROLE}")
        op.execute(
            f"CREATE TRIGGER {table}_archive_owner_update BEFORE UPDATE ON {q(table)}"
            " FOR EACH ROW WHEN (NEW.archived_at IS DISTINCT FROM OLD.archived_at)"
            f" EXECUTE FUNCTION {q('refuse_unless_owner')}()"
        )


def downgrade() -> None:
    for table in TABLES:
        op.execute(f"DROP TRIGGER IF EXISTS {table}_archive_owner_update ON {q(table)}")
        op.execute(f"REVOKE UPDATE (archived_at) ON {q(table)} FROM {APP_ROLE}")
        op.drop_column(table, "archived_at", schema=SCHEMA)
