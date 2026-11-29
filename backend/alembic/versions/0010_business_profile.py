"""Business details on the server, versioned (F6).

Revision ID: 0010_business_profile
Revises: 0009_expenses
Create Date: 2026-11-29

Owner decisions of 29 November 2026 (D-052):

* **A bill shows the details as at billing.** `shop_profile` is append-only: every edit
  is a new version, never an UPDATE. Each sale records the version current when it was
  issued (`sale.profile_version`); a sale from before F6 has NULL and shows version 1.
* **Today's form plus a full address**: business name, owner name, business type, two
  phones, email, address line, city, state, PIN code, shop licence number, GSTIN
  (optional). Currency and time zone are not settings (fixed INR, Asia/Kolkata).
* **Bill numbering unchanged** (A-12 per device). **No logo** (no file storage yet).
* Owner edits; both roles read (helpers print invoices). Enforced in the API.

Version 1 of every existing shop is seeded here from `shop.name` with every other field
empty -- what the server actually knew -- and `create_shop_with_owner` writes version 1
for new shops. Additive only: one new table and one nullable column on `sale`.
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0010_business_profile"
down_revision: str | None = "0009_expenses"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"
TENANT = "NULLIF(current_setting('app.tenant_id', true), '')::uuid"


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    op.create_table(
        "shop_profile",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("version", sa.Integer(), nullable=False),
        sa.Column("business_name", sa.String(length=120), nullable=False),
        sa.Column("owner_name", sa.String(length=80), nullable=True),
        sa.Column("business_type", sa.String(length=60), nullable=True),
        sa.Column("phone1", sa.String(length=13), nullable=True),
        sa.Column("phone2", sa.String(length=13), nullable=True),
        sa.Column("email", sa.String(length=120), nullable=True),
        sa.Column("address_line", sa.String(length=200), nullable=True),
        sa.Column("city", sa.String(length=60), nullable=True),
        sa.Column("state", sa.String(length=60), nullable=True),
        sa.Column("pin_code", sa.String(length=6), nullable=True),
        sa.Column("licence_no", sa.String(length=60), nullable=True),
        sa.Column("gstin", sa.String(length=15), nullable=True),
        # NULL only for the version seeded by this migration (no one edited it).
        sa.Column("created_by_user_id", sa.UUID(), nullable=True),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.CheckConstraint("version >= 1", name="ck_shop_profile_version_positive"),
        sa.CheckConstraint(
            "btrim(business_name) <> ''", name="ck_shop_profile_name_not_blank"
        ),
        sa.CheckConstraint(
            "pin_code IS NULL OR pin_code ~ '^[1-9][0-9]{5}$'", name="ck_shop_profile_pin_code"
        ),
        sa.CheckConstraint(
            "gstin IS NULL OR gstin ~ '^[0-9]{2}[A-Z0-9]{13}$'", name="ck_shop_profile_gstin"
        ),
        sa.ForeignKeyConstraint(["tenant_id"], ["bahi.shop.id"], name="fk_shop_profile_shop"),
        sa.ForeignKeyConstraint(
            ["tenant_id", "created_by_user_id"],
            ["bahi.app_user.tenant_id", "bahi.app_user.id"],
            name="fk_shop_profile_user",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "version"),
        comment="Append-only versions of a shop's business details. SELECT, INSERT only.",
        schema=SCHEMA,
    )
    # Fail closed rather than seed through a filter: if the migrating role were subject
    # to row-level security, this makes the statements below raise instead of silently
    # seeing (and seeding) no shops (independent review, F6).
    op.execute("SET LOCAL row_security = off")
    # The same cleaning the application applies: whitespace collapsed, at most 120.
    op.execute(
        f"""
        INSERT INTO {q('shop_profile')} (tenant_id, version, business_name)
        SELECT id, 1, left(btrim(regexp_replace(name, '[[:space:]]+', ' ', 'g')), 120)
        FROM {q('shop')}
        """
    )
    op.execute(
        f"""
        DO $$
        DECLARE missing integer;
        BEGIN
            SELECT count(*) INTO missing FROM {q('shop')} s
            WHERE NOT EXISTS (SELECT 1 FROM {q('shop_profile')} p
                              WHERE p.tenant_id = s.id AND p.version = 1);
            IF missing > 0 THEN
                RAISE EXCEPTION '0010: % shop(s) did not get profile version 1', missing;
            END IF;
        END $$
        """
    )

    op.add_column(
        "sale", sa.Column("profile_version", sa.Integer(), nullable=True), schema=SCHEMA
    )
    op.create_foreign_key(
        "fk_sale_profile_version",
        "sale",
        "shop_profile",
        ["tenant_id", "profile_version"],
        ["tenant_id", "version"],
        source_schema=SCHEMA,
        referent_schema=SCHEMA,
    )

    op.execute(f"ALTER TABLE {q('shop_profile')} ENABLE ROW LEVEL SECURITY")
    op.execute(f"ALTER TABLE {q('shop_profile')} FORCE ROW LEVEL SECURITY")
    op.execute(
        f"CREATE POLICY shop_profile_tenant_select ON {q('shop_profile')} FOR SELECT "
        f"TO {APP_ROLE} USING (tenant_id = {TENANT})"
    )
    op.execute(
        f"CREATE POLICY shop_profile_tenant_insert ON {q('shop_profile')} FOR INSERT "
        f"TO {APP_ROLE} WITH CHECK (tenant_id = {TENANT})"
    )
    op.execute(f"GRANT SELECT, INSERT ON {q('shop_profile')} TO {APP_ROLE}")


def downgrade() -> None:
    # Destroys every version: a re-upgrade seeds version 1 again and every bill shows it.
    # Dev only; never run against hosted.
    op.drop_constraint("fk_sale_profile_version", "sale", schema=SCHEMA)
    op.drop_column("sale", "profile_version", schema=SCHEMA)
    for suffix in ("select", "insert"):
        op.execute(f"DROP POLICY IF EXISTS shop_profile_tenant_{suffix} ON {q('shop_profile')}")
    op.drop_table("shop_profile", schema=SCHEMA)
