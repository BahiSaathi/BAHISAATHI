"""Expenses (F5).

Revision ID: 0009_expenses
Revises: 0008_suppliers_purchases
Create Date: 2026-11-29

Owner decisions of 29 November 2026 (D-051):

* **Owner only**, enforced in the API -- recording, listing and the category list.
* **Built-in categories, and the owner may add more.** Categories are rows per shop, so a
  custom one needs no migration; the ten built-ins are seeded here for every existing shop
  and by `create_shop_with_owner` for new ones.
* **Paid when recorded** -- CASH or DIGITAL, never on credit, so no payable account.
* **No reversal yet** -- F7 brings one owner-only reversal for every entry kind.

Postings: `+EXPENSE amount`, `-CASH` or `-DIGITAL amount` (docs/DATA_MODEL.md section 2).
The category lives on the 1:1 `expense` row rather than on the ledger line, so
`ledger_line` gains no column.

Additive except for two CHECK constraints widened to supersets (the 0006-0008 pattern):
`ledger_line.account_kind` (+ EXPENSE) and `txn.kind` (+ EXPENSE).
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0009_expenses"
down_revision: str | None = "0008_suppliers_purchases"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"
TENANT = "NULLIF(current_setting('app.tenant_id', true), '')::uuid"
NEW_TABLES = ("expense_category", "expense")
APPEND_ONLY = ("expense",)

# (code, name) -- must match `expenses.models.BUILTIN_CATEGORIES`. A migration carries its
# own copy so that later edits to the application constant cannot rewrite history.
BUILTINS = (
    ("RENT", "Rent"),
    ("ELECTRICITY", "Electricity"),
    ("WATER", "Water"),
    ("SALARY", "Salary"),
    ("TRANSPORT", "Transport"),
    ("DELIVERY", "Delivery"),
    ("PACKAGING", "Packaging"),
    ("MAINTENANCE", "Maintenance"),
    ("PHONE_INTERNET", "Phone / Internet"),
    ("MISC", "Miscellaneous"),
)

ACCOUNTS_0008 = (
    "'CASH','DIGITAL','AR','SALES','DISCOUNT','OWNER_EQUITY',"
    "'AP','INVENTORY','COGS','STOCK_ADJUSTMENT'"
)
KINDS_0008 = "'SALE','PAYMENT_IN','OPENING','REVERSAL','STOCK','PURCHASE','PAYMENT_OUT'"


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def upgrade() -> None:
    # --- vocabularies: widened to supersets ----------------------------------------
    op.drop_constraint("ck_ledger_line_account_kind", "ledger_line", schema=SCHEMA)
    op.create_check_constraint(
        "ck_ledger_line_account_kind",
        "ledger_line",
        f"account_kind IN ({ACCOUNTS_0008},'EXPENSE')",
        schema=SCHEMA,
    )
    op.drop_constraint("ck_txn_kind", "txn", schema=SCHEMA)
    op.create_check_constraint(
        "ck_txn_kind", "txn", f"kind IN ({KINDS_0008},'EXPENSE')", schema=SCHEMA
    )

    # --- expense_category ------------------------------------------------------------
    op.create_table(
        "expense_category",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("name", sa.String(length=60), nullable=False),
        sa.Column("name_normalised", sa.String(length=60), nullable=False),
        # RENT, ELECTRICITY, ... for a built-in; NULL for one the owner added.
        sa.Column("builtin_code", sa.String(length=24), nullable=True),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id"], ["bahi.shop.id"], name="fk_expense_category_shop"
        ),
        sa.PrimaryKeyConstraint("tenant_id", "id"),
        comment="Per-shop master data. App role has SELECT, INSERT, UPDATE; no DELETE.",
        schema=SCHEMA,
    )
    op.create_index(
        "uq_expense_category_name",
        "expense_category",
        ["tenant_id", "name_normalised"],
        unique=True,
        schema=SCHEMA,
    )
    op.create_index(
        "uq_expense_category_builtin",
        "expense_category",
        ["tenant_id", "builtin_code"],
        unique=True,
        postgresql_where=sa.text("builtin_code IS NOT NULL"),
        schema=SCHEMA,
    )

    # --- expense (1:1 with an EXPENSE txn) ---------------------------------------------
    op.create_table(
        "expense",
        sa.Column("tenant_id", sa.UUID(), nullable=False),
        sa.Column("txn_id", sa.UUID(), nullable=False),
        sa.Column("category_id", sa.UUID(), nullable=False),
        sa.Column("amount_paise", sa.BigInteger(), nullable=False),
        sa.Column("method", sa.String(length=16), nullable=False),
        sa.Column("reference", sa.String(length=60), nullable=True),
        sa.CheckConstraint("amount_paise > 0", name="ck_expense_amount_positive"),
        sa.CheckConstraint("method IN ('CASH','DIGITAL')", name="ck_expense_method"),
        sa.ForeignKeyConstraint(
            ["tenant_id", "txn_id"], ["bahi.txn.tenant_id", "bahi.txn.id"],
            name="fk_expense_txn",
        ),
        sa.ForeignKeyConstraint(
            ["tenant_id", "category_id"],
            ["bahi.expense_category.tenant_id", "bahi.expense_category.id"],
            name="fk_expense_category",
        ),
        sa.PrimaryKeyConstraint("tenant_id", "txn_id"),
        comment="Append-only. App role has SELECT, INSERT only.",
        schema=SCHEMA,
    )
    op.create_index(
        "ix_expense_category", "expense", ["tenant_id", "category_id"], schema=SCHEMA
    )

    # --- seed the built-ins for every existing shop ---------------------------------
    # gen_random_uuid() is core PostgreSQL 13+; ids of seeded rows need no time ordering.
    values = ", ".join(f"('{code}', '{name}')" for code, name in BUILTINS)
    op.execute(
        f"""
        INSERT INTO {q('expense_category')}
            (tenant_id, id, name, name_normalised, builtin_code)
        SELECT s.id, gen_random_uuid(), b.name, lower(b.name), b.code
        FROM {q('shop')} s CROSS JOIN (VALUES {values}) AS b(code, name)
        """
    )

    # Refuse to finish if any shop did not get exactly its ten built-ins (e.g. if the
    # migrating role could not see every `shop` row): without them every expense call
    # would be a 404 on its category. The whole upgrade rolls back.
    op.execute(
        f"""
        DO $$
        DECLARE short integer;
        BEGIN
            SELECT count(*) INTO short FROM {q('shop')} s
            WHERE (SELECT count(*) FROM {q('expense_category')} c
                   WHERE c.tenant_id = s.id AND c.builtin_code IS NOT NULL) <> {len(BUILTINS)};
            IF short > 0 THEN
                RAISE EXCEPTION '0009: % shop(s) did not get the built-in expense categories',
                    short;
            END IF;
        END $$
        """
    )

    # --- RLS and grants ---------------------------------------------------------------
    for table in NEW_TABLES:
        op.execute(f"ALTER TABLE {q(table)} ENABLE ROW LEVEL SECURITY")
        op.execute(f"ALTER TABLE {q(table)} FORCE ROW LEVEL SECURITY")
        op.execute(
            f"CREATE POLICY {table}_tenant_select ON {q(table)} FOR SELECT TO {APP_ROLE}"
            f" USING (tenant_id = {TENANT})"
        )
        op.execute(
            f"CREATE POLICY {table}_tenant_insert ON {q(table)} FOR INSERT TO {APP_ROLE}"
            f" WITH CHECK (tenant_id = {TENANT})"
        )
        if table in APPEND_ONLY:
            op.execute(f"GRANT SELECT, INSERT ON {q(table)} TO {APP_ROLE}")
        else:
            op.execute(
                f"CREATE POLICY {table}_tenant_update ON {q(table)} FOR UPDATE TO {APP_ROLE}"
                f" USING (tenant_id = {TENANT}) WITH CHECK (tenant_id = {TENANT})"
            )
            op.execute(f"GRANT SELECT, INSERT, UPDATE ON {q(table)} TO {APP_ROLE}")


def downgrade() -> None:
    for table in reversed(NEW_TABLES):
        for suffix in ("select", "insert", "update"):
            op.execute(f"DROP POLICY IF EXISTS {table}_tenant_{suffix} ON {q(table)}")
    op.drop_index("ix_expense_category", table_name="expense", schema=SCHEMA)
    op.drop_table("expense", schema=SCHEMA)
    op.drop_index("uq_expense_category_builtin", table_name="expense_category", schema=SCHEMA)
    op.drop_index("uq_expense_category_name", table_name="expense_category", schema=SCHEMA)
    op.drop_table("expense_category", schema=SCHEMA)
    op.drop_constraint("ck_txn_kind", "txn", schema=SCHEMA)
    op.create_check_constraint("ck_txn_kind", "txn", f"kind IN ({KINDS_0008})", schema=SCHEMA)
    op.drop_constraint("ck_ledger_line_account_kind", "ledger_line", schema=SCHEMA)
    op.create_check_constraint(
        "ck_ledger_line_account_kind",
        "ledger_line",
        f"account_kind IN ({ACCOUNTS_0008})",
        schema=SCHEMA,
    )
