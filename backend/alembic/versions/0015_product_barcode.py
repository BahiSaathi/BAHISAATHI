"""Item barcode: an optional printed code (EAN/UPC/QR text) on `product`.

Revision ID: 0015_product_barcode
Revises: 0014_google_identity
Create Date: 2026-11-30

One nullable column and a partial unique index: two active items of one shop cannot
share a barcode, so a scan finds exactly one item. Archived items release their code.
`product` already has the app role's SELECT/INSERT/UPDATE grant and RLS; nothing changes
there.
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0015_product_barcode"
down_revision: str | None = "0014_google_identity"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.add_column("product", sa.Column("barcode", sa.String(length=64), nullable=True),
                  schema=SCHEMA)
    op.create_check_constraint(
        "ck_product_barcode", "product",
        "barcode IS NULL OR (length(barcode) BETWEEN 1 AND 64 AND barcode = btrim(barcode))",
        schema=SCHEMA,
    )
    op.create_index(
        "uq_product_active_barcode", "product", ["tenant_id", "barcode"], unique=True,
        schema=SCHEMA,
        postgresql_where=sa.text("archived_at IS NULL AND barcode IS NOT NULL"),
    )


def downgrade() -> None:
    op.drop_index("uq_product_active_barcode", table_name="product", schema=SCHEMA)
    op.drop_constraint("ck_product_barcode", "product", schema=SCHEMA)
    op.drop_column("product", "barcode", schema=SCHEMA)
