"""Reversals (F7.6, D-064): the owner takes back a wrong khata entry.

Revision ID: 0016_reversals
Revises: 0015_product_barcode
Create Date: 2026-12-18

The ledger stays append-only (CLAUDE.md rule 3): a wrong entry is never edited or
deleted; a new `REVERSAL` txn, linked by `reverses_txn_id`, posts the exact opposite of
each of its lines. The database itself holds the rules, so a bug in the service cannot
break them:

* `ck_txn_reversal_link` -- a `REVERSAL` always names the entry it reverses, and nothing
  else does.
* `uq_txn_reverses` (replaces the plain `ix_txn_tenant_reverses`) -- one reversal per
  entry, even when two phones press at the same moment.
* `txn_owner_kinds_insert` now also lists `REVERSAL` -- only a transaction carrying the
  verified role OWNER may insert one (the 0012 pattern).
* `txn_reversal_mirrors` -- a deferred constraint trigger: at commit, a reversal's lines
  must be exactly the original's lines with the sign flipped (same accounts, same
  customer / supplier, opposite amounts), and a reversal can never itself be reversed.
  Together with `ledger_balances` this makes "a reversal restores every balance
  exactly" a database guarantee, not a convention.
"""

from __future__ import annotations

from collections.abc import Sequence

from alembic import op

from bahisaathi.db.base import SCHEMA

revision: str = "0016_reversals"
down_revision: str | None = "0015_product_barcode"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

APP_ROLE = "bahisaathi_app"
IS_OWNER = "current_setting('app.role', true) IS NOT DISTINCT FROM 'OWNER'"


def q(name: str) -> str:
    """Schema-qualify an identifier. See 0002_rls_and_grants.py for why."""
    return f"{SCHEMA}.{name}"


def _owner_kinds_policy(kinds: str) -> None:
    op.execute(f"DROP POLICY IF EXISTS txn_owner_kinds_insert ON {q('txn')}")
    op.execute(
        f"CREATE POLICY txn_owner_kinds_insert ON {q('txn')} AS RESTRICTIVE FOR INSERT"
        f" TO {APP_ROLE} WITH CHECK (kind NOT IN ({kinds}) OR {IS_OWNER})"
    )


def upgrade() -> None:
    op.create_check_constraint(
        "ck_txn_reversal_link", "txn",
        "(kind = 'REVERSAL') = (reverses_txn_id IS NOT NULL)",
        schema=SCHEMA,
    )
    op.drop_index("ix_txn_tenant_reverses", table_name="txn", schema=SCHEMA)
    op.execute(
        f"CREATE UNIQUE INDEX uq_txn_reverses ON {q('txn')} (tenant_id, reverses_txn_id)"
        " WHERE reverses_txn_id IS NOT NULL"
    )
    _owner_kinds_policy("'EXPENSE','PAYMENT_OUT','REVERSAL'")

    # Fully qualified and with a fixed search_path, like refuse_unless_owner (0012).
    # Runs as the inserting role, under its RLS: it can only ever see its own shop.
    op.execute(
        f"""
        CREATE FUNCTION {q('assert_reversal_mirrors')}() RETURNS trigger
        LANGUAGE plpgsql SET search_path = pg_catalog AS $$
        DECLARE
            original_kind text;
            mismatched bigint;
        BEGIN
            SELECT kind INTO original_kind FROM {q('txn')}
            WHERE tenant_id = NEW.tenant_id AND id = NEW.reverses_txn_id;
            IF original_kind IS NULL OR original_kind = 'REVERSAL' THEN
                RAISE EXCEPTION 'reversal % must reverse an ordinary entry, not %',
                    NEW.id, coalesce(original_kind, 'nothing');
            END IF;

            SELECT count(*) INTO mismatched FROM (
                (SELECT account_kind, party_id, supplier_id, amount_paise
                   FROM {q('ledger_line')}
                  WHERE tenant_id = NEW.tenant_id AND txn_id = NEW.id
                 EXCEPT ALL
                 SELECT account_kind, party_id, supplier_id, -amount_paise
                   FROM {q('ledger_line')}
                  WHERE tenant_id = NEW.tenant_id AND txn_id = NEW.reverses_txn_id)
                UNION ALL
                (SELECT account_kind, party_id, supplier_id, -amount_paise
                   FROM {q('ledger_line')}
                  WHERE tenant_id = NEW.tenant_id AND txn_id = NEW.reverses_txn_id
                 EXCEPT ALL
                 SELECT account_kind, party_id, supplier_id, amount_paise
                   FROM {q('ledger_line')}
                  WHERE tenant_id = NEW.tenant_id AND txn_id = NEW.id)
            ) AS difference;
            IF mismatched <> 0 THEN
                RAISE EXCEPTION 'reversal % is not the exact opposite of txn %',
                    NEW.id, NEW.reverses_txn_id;
            END IF;
            RETURN NULL;
        END
        $$
        """
    )
    op.execute(
        f"""
        CREATE CONSTRAINT TRIGGER txn_reversal_mirrors
        AFTER INSERT ON {q('txn')}
        DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW WHEN (NEW.kind = 'REVERSAL')
        EXECUTE FUNCTION {q('assert_reversal_mirrors')}()
        """
    )


def downgrade() -> None:
    op.execute(f"DROP TRIGGER IF EXISTS txn_reversal_mirrors ON {q('txn')}")
    op.execute(f"DROP FUNCTION IF EXISTS {q('assert_reversal_mirrors')}()")
    _owner_kinds_policy("'EXPENSE','PAYMENT_OUT'")
    op.execute(f"DROP INDEX IF EXISTS {q('uq_txn_reverses')}")
    op.create_index(
        "ix_txn_tenant_reverses", "txn", ["tenant_id", "reverses_txn_id"], schema=SCHEMA,
    )
    op.drop_constraint("ck_txn_reversal_link", "txn", schema=SCHEMA)
