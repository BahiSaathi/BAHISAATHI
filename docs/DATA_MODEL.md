# BahiSaathi — Data Model

Status: **proposed, awaiting approval**. DDL is a design sketch, not a migration.

---

## 1. Representation rules

**Money.** `BIGINT` paise. `BIGINT` holds about ₹92 quadrillion, so overflow is not a concern.
Never `NUMERIC` for money (invites float coercion through drivers), never `FLOAT`, never a decimal
string parsed with `double.parse`.

**Quantity.** Server `NUMERIC(18,3)`. Device `INTEGER` milli-base-units. Conversion is ×1000 and
exactly reversible. Base units are `GRAM`, `MILLILITRE`, `PIECE`, so real shop quantities —
250 g, 500 ml, 1.5 kg, 12 pieces — are exact. Three decimal places exist so that an odd product
needing a fractional piece never forces a migration.

**Identifiers.** UUIDv7 everywhere, generated on the device. Time-ordered, so they index well and
the client-chosen id can safely be the primary key — which is what makes offline merge-by-id and
idempotent replay the same mechanism.

**Rounding.** Half-up, at the line. `line_total = round_half_up(qty × unit_price)` in integer
arithmetic. Lines sum to the subtotal with no invoice-level rounding by default. Rounding to the
rupee, if the shop wants it, is an explicit `ROUNDING` ledger line, never a hidden adjustment — so
the ledger still balances and the bill still explains itself.

**Append-only tables.** `txn`, `ledger_line`, `sale`, `sale_line`, `payment`,
`payment_allocation`, `stock_movement`, `audit_log`, `change_log`. The application role is
granted `SELECT, INSERT` only. Corrections are reversing transactions. `sale` and `payment`
were added by decision **D-036**: each is a 1:1 extension of an append-only `txn`, so leaving
them writable was a hole in the rule.

---

## 2. Chart of accounts

Not a table of accounts. An enum plus an optional party, which avoids an unbounded account table
while still giving real double-entry.

| `account_kind` | Type | `party_id` |
|---|---|---|
| `CASH` | asset | — |
| `DIGITAL` | asset (UPI/bank) | — |
| `AR` | asset — customer udhaar | customer |
| `AP` | liability — supplier dues | supplier |
| `INVENTORY` | asset | — |
| `SALES` | income | — |
| `COGS` | expense | — |
| `EXPENSE` | expense | — (category on the line) |
| `DISCOUNT` | contra-income | — |
| `ROUNDING` | income/expense | — |
| `STOCK_ADJUSTMENT` | expense — damage, shrinkage | — |
| `OWNER_EQUITY` | equity — opening balances, drawings | — |

Sign convention: debits positive, credits negative, and **every transaction sums to zero**.

A customer's outstanding balance is `SUM(amount_paise) WHERE account_kind='AR' AND party_id=:id`.
No separate balance column to drift out of step; a materialised cache exists for speed and is
rebuildable from the lines.

### Postings

| Event | Lines |
|---|---|
| Cash sale ₹100, cost ₹70 | `+CASH 10000`, `−SALES 10000`, `+COGS 7000`, `−INVENTORY 7000` |
| Credit sale ₹100 | `+AR(cust) 10000`, `−SALES 10000`, `+COGS 7000`, `−INVENTORY 7000` |
| Payment received ₹60 cash | `+CASH 6000`, `−AR(cust) 6000` |
| Purchase ₹500 on credit | `+INVENTORY 50000`, `−AP(sup) 50000` |
| Expense ₹200 cash | `+EXPENSE 20000`, `−CASH 20000` |
| Reversal | exact negation of every line, new `txn`, `reverses_txn_id` set |

Cost lines are omitted when cost basis is unknown; the sale still balances, and the line is marked
so profit coverage can exclude it.

---

## 3. Tables

Abbreviated DDL. Every business table carries `tenant_id UUID NOT NULL` with RLS enabled and
`FORCE`d, and composite foreign keys that include `tenant_id`.

### Tenancy, users, devices

```sql
CREATE TABLE shop (
  id                        UUID PRIMARY KEY,
  name                      TEXT NOT NULL,
  timezone                  TEXT NOT NULL DEFAULT 'Asia/Kolkata',
  day_cutover_hour          SMALLINT NOT NULL DEFAULT 0,
  default_credit_limit_paise BIGINT NOT NULL DEFAULT 0,
  large_amount_threshold_paise BIGINT NOT NULL DEFAULT 500000,  -- raises to T2
  max_offline_days          SMALLINT NOT NULL DEFAULT 14,
  speaker_id_enabled        BOOLEAN NOT NULL DEFAULT FALSE,
  audio_retention_days      SMALLINT NOT NULL DEFAULT 0,        -- 0 = keep nothing
  created_at                TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE app_user (
  tenant_id     UUID NOT NULL REFERENCES shop(id),
  id            UUID NOT NULL,
  role          TEXT NOT NULL CHECK (role IN ('OWNER','HELPER')),
  display_name  TEXT NOT NULL,
  phone_enc     BYTEA,            -- envelope encrypted
  phone_bidx    BYTEA,            -- HMAC blind index for lookup
  pin_hash      TEXT,             -- Argon2id
  status        TEXT NOT NULL DEFAULT 'ACTIVE',
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (tenant_id, id)
);
-- at most one owner per shop
CREATE UNIQUE INDEX ON app_user (tenant_id) WHERE role = 'OWNER' AND status = 'ACTIVE';

CREATE TABLE device (
  tenant_id       UUID NOT NULL,
  id              UUID NOT NULL,
  user_id         UUID NOT NULL,
  public_key      BYTEA NOT NULL,     -- Keystore-held keypair
  seq_prefix      CHAR(1) NOT NULL,   -- bill-number prefix: A, B, C
  model, os_version TEXT,
  last_sync_at    TIMESTAMPTZ,
  revoked_at      TIMESTAMPTZ,
  PRIMARY KEY (tenant_id, id),
  FOREIGN KEY (tenant_id, user_id) REFERENCES app_user(tenant_id, id)
);
```

### Parties and products

```sql
CREATE TABLE customer (
  tenant_id          UUID NOT NULL,
  id                 UUID NOT NULL,
  name               TEXT NOT NULL,
  name_normalised    TEXT NOT NULL,   -- for resolution
  name_skeleton      TEXT NOT NULL,   -- phonetic consonant skeleton
  distinguisher      TEXT,            -- "kirane wala" — used in the disambiguation question
  phone_enc          BYTEA,
  phone_bidx         BYTEA,
  credit_limit_paise BIGINT NOT NULL DEFAULT 0,  -- server-authoritative
  merged_into_id     UUID,            -- duplicate resolution, never deleted
  created_by_device  UUID,
  PRIMARY KEY (tenant_id, id)
);

CREATE TABLE supplier (/* as customer, without credit_limit */);

CREATE TABLE product (
  tenant_id       UUID NOT NULL,
  id              UUID NOT NULL,
  name            TEXT NOT NULL,
  name_normalised TEXT NOT NULL,
  name_skeleton   TEXT NOT NULL,
  base_unit       TEXT NOT NULL CHECK (base_unit IN ('GRAM','MILLILITRE','PIECE')),
  sale_price_paise BIGINT,            -- per base unit; optional
  low_stock_qty   NUMERIC(18,3),
  default_supplier_id UUID,
  hsn_code        TEXT,               -- present so GST needs no migration
  tax_rate_bps    INTEGER,            -- basis points, nullable
  PRIMARY KEY (tenant_id, id)
);

-- "ek packet" means nothing without this
CREATE TABLE product_unit_conversion (
  tenant_id   UUID NOT NULL,
  product_id  UUID NOT NULL,
  spoken_unit TEXT NOT NULL,          -- 'packet','dozen','bori','patti'
  base_qty    NUMERIC(18,3) NOT NULL, -- one spoken unit = this many base units
  PRIMARY KEY (tenant_id, product_id, spoken_unit)
);
```

### The ledger

```sql
CREATE TABLE txn (
  tenant_id        UUID NOT NULL,
  id               UUID NOT NULL,              -- UUIDv7, client-generated
  kind             TEXT NOT NULL,              -- SALE, PAYMENT_IN, PURCHASE, EXPENSE,
                                               -- PAYMENT_OUT, STOCK_ADJUST, OPENING, REVERSAL
  occurred_at      TIMESTAMPTZ NOT NULL,       -- device clock, untrusted, for display
  business_date    DATE NOT NULL,              -- device-computed, never server-rewritten
  recorded_at      TIMESTAMPTZ NOT NULL DEFAULT now(),  -- authoritative ordering
  actor_user_id    UUID NOT NULL,
  actor_device_id  UUID NOT NULL,
  approved_by_user_id UUID,                    -- set when policy required approval
  source           TEXT NOT NULL,              -- VOICE, MANUAL, CSV_IMPORT
  speaker_hint_user_id UUID,                   -- advisory only
  speaker_hint_score  REAL,
  reverses_txn_id  UUID,                       -- set on REVERSAL
  -- reversed_by_txn_id REMOVED by D-035: unwritable on an append-only table.
  -- "Is this live?" is a NOT EXISTS lookup on the (tenant_id, reverses_txn_id) index.
  note             TEXT,
  risk_flags       TEXT[] NOT NULL DEFAULT '{}',
  content_hash     BYTEA NOT NULL,             -- divergent-replay detection
  PRIMARY KEY (tenant_id, id)
);
CREATE INDEX ON txn (tenant_id, business_date);
CREATE INDEX ON txn (tenant_id, recorded_at);

CREATE TABLE ledger_line (
  tenant_id     UUID NOT NULL,
  txn_id        UUID NOT NULL,
  seq           SMALLINT NOT NULL,
  account_kind  TEXT NOT NULL,
  party_id      UUID,                      -- customer for AR, supplier for AP
  amount_paise  BIGINT NOT NULL,           -- debit positive, credit negative
  expense_category TEXT,
  PRIMARY KEY (tenant_id, txn_id, seq),
  FOREIGN KEY (tenant_id, txn_id) REFERENCES txn(tenant_id, id),
  CHECK ((account_kind IN ('AR','AP')) = (party_id IS NOT NULL))
);
CREATE INDEX ON ledger_line (tenant_id, account_kind, party_id);
```

**The balance invariant**, enforced in the database rather than trusted to code:

```sql
CREATE CONSTRAINT TRIGGER ledger_balances
AFTER INSERT ON ledger_line
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION assert_txn_balances();
-- raises unless SUM(amount_paise) = 0 for NEW.txn_id
```

A `CHECK` cannot express a cross-row rule, and leaving it to the service layer means the first new
code path that bypasses the service silently writes an unbalanced transaction.

### Sales, payments, stock

```sql
CREATE TABLE sale (
  tenant_id     UUID NOT NULL,
  txn_id        UUID NOT NULL,
  customer_id   UUID,                      -- NULL for walk-in cash
  total_paise   BIGINT NOT NULL CHECK (total_paise >= 0),
  settlement    TEXT NOT NULL,             -- CASH, CREDIT, DIGITAL, SPLIT
  cash_paise       BIGINT NOT NULL DEFAULT 0,
  digital_paise    BIGINT NOT NULL DEFAULT 0,
  credit_paise     BIGINT NOT NULL DEFAULT 0,
  bill_number   TEXT,                      -- 'A-00123', device-prefixed, display only
  has_lines     BOOLEAN NOT NULL DEFAULT FALSE,
  PRIMARY KEY (tenant_id, txn_id),
  CHECK (cash_paise + digital_paise + credit_paise = total_paise),
  CHECK (credit_paise = 0 OR customer_id IS NOT NULL)
);

CREATE TABLE sale_line (
  tenant_id        UUID NOT NULL,
  txn_id           UUID NOT NULL,
  seq              SMALLINT NOT NULL,
  product_id       UUID,                   -- NULL in M4 amount-only sales
  description      TEXT NOT NULL,          -- what was said, kept verbatim
  qty_base         NUMERIC(18,3),
  spoken_unit      TEXT,
  unit_price_paise BIGINT,
  line_total_paise BIGINT NOT NULL,
  cogs_paise       BIGINT,                 -- NULL when cost unknown
  cost_basis       TEXT NOT NULL DEFAULT 'UNKNOWN',  -- WAC | LAST_KNOWN | UNKNOWN
  PRIMARY KEY (tenant_id, txn_id, seq)
);
-- deferred trigger: when any line exists, SUM(line_total_paise) + adjustments = sale.total_paise
```

Payments settle against sales explicitly, because "₹60 against which bill?" has to be answerable
for reversals and statements to be correct:

```sql
CREATE TABLE payment (
  tenant_id    UUID NOT NULL,
  txn_id       UUID NOT NULL,
  party_type   TEXT NOT NULL CHECK (party_type IN ('CUSTOMER','SUPPLIER')),
  party_id     UUID NOT NULL,
  direction    TEXT NOT NULL CHECK (direction IN ('IN','OUT')),
  amount_paise BIGINT NOT NULL CHECK (amount_paise > 0),
  method       TEXT NOT NULL,              -- CASH, UPI
  PRIMARY KEY (tenant_id, txn_id)
);

CREATE TABLE payment_allocation (     -- append-only; re-allocation reverses and re-adds
  tenant_id      UUID NOT NULL,
  id             UUID NOT NULL,
  payment_txn_id UUID NOT NULL,
  target_txn_id  UUID NOT NULL,            -- the credit sale being settled
  amount_paise   BIGINT NOT NULL,
  PRIMARY KEY (tenant_id, id)
);
```

Allocation is **manual** (decision **D-034**, which supersedes D-016). A payment is matched to
bills only by explicit `payment_allocation` rows sent by the client; the server never infers a
match. A payment that arrives with no allocations sits entirely on account. Open amount per
sale = `credit_paise − SUM(allocations)`, and `SUM(allocations) <= sale.credit_paise`
per sale is invariant 5 below.

```sql
CREATE TABLE stock_movement (
  tenant_id       UUID NOT NULL,
  id              UUID NOT NULL,
  txn_id          UUID NOT NULL,
  product_id      UUID NOT NULL,
  qty_base        NUMERIC(18,3) NOT NULL,  -- signed: + receipt, − issue
  reason          TEXT NOT NULL,           -- SALE, PURCHASE, OPENING, DAMAGE, CORRECTION
  unit_cost_paise BIGINT,                  -- per base unit, on receipts
  PRIMARY KEY (tenant_id, id)
);
CREATE INDEX ON stock_movement (tenant_id, product_id);
```

Stock on hand is `SUM(qty_base)`. A cache table exists for speed and is rebuildable. A sale may
drive it negative — allowed, and flagged on the transaction.

### Weighted average cost

```sql
CREATE TABLE product_cost_state (
  tenant_id        UUID NOT NULL,
  product_id       UUID NOT NULL,
  qty_base         NUMERIC(18,3) NOT NULL DEFAULT 0,
  total_cost_paise BIGINT NOT NULL DEFAULT 0,
  last_known_wac_micros BIGINT,   -- paise per base unit × 10^6, survives hitting zero
  PRIMARY KEY (tenant_id, product_id)
);
```

- **Receipt:** `qty += q`, `total_cost += round_half_up(q × unit_cost)`, refresh
  `last_known_wac_micros`.
- **Issue:** if `qty > 0`, `cogs = round_half_up(total_cost × q / qty)`, `cost_basis = 'WAC'`,
  then `qty -= q`, `total_cost -= cogs`. Deriving COGS from the live ratio and subtracting the
  rounded amount keeps `total_cost` tracking reality instead of accumulating rounding drift.
- **If `qty <= 0`:** fall back to `last_known_wac_micros` with `cost_basis = 'LAST_KNOWN'`; if
  there is none, `cogs_paise = NULL`, `cost_basis = 'UNKNOWN'`, and no `COGS`/`INVENTORY` lines
  are posted. The sale still balances.
- **Profit coverage** = sales value of lines with known cost ÷ total sales value. This is the
  number reported next to profit, and why profit is never quietly computed against zero cost.

This resolves the spec's open edge: a sale before any purchase, and a sale while stock is negative.

### Approvals, consent, messaging, audit, sync

```sql
CREATE TABLE pending_action (     -- deliberately NOT in the ledger; nothing posts until approved
  tenant_id     UUID NOT NULL,
  id            UUID NOT NULL,
  kind          TEXT NOT NULL,    -- OVER_LIMIT_CREDIT_SALE, MESSAGE_SEND, CORRECTION_REQUEST
  payload       JSONB NOT NULL,
  requested_by  UUID NOT NULL,
  status        TEXT NOT NULL DEFAULT 'PENDING',  -- PENDING|APPROVED|REJECTED|EXPIRED
  decided_by    UUID,
  resulting_txn_id UUID,
  expires_at    TIMESTAMPTZ NOT NULL,             -- default +24h
  PRIMARY KEY (tenant_id, id)
);

CREATE TABLE consent (
  tenant_id    UUID NOT NULL,
  id           UUID NOT NULL,
  subject_type TEXT NOT NULL,     -- CUSTOMER | APP_USER
  subject_id   UUID NOT NULL,
  purpose      TEXT NOT NULL,     -- WHATSAPP_REMINDER | VOICE_PROFILE | AUDIO_RETENTION
  text_version TEXT NOT NULL,     -- which notice they agreed to
  granted_at   TIMESTAMPTZ NOT NULL,
  withdrawn_at TIMESTAMPTZ,
  captured_by  UUID NOT NULL,
  channel      TEXT NOT NULL,     -- IN_PERSON | WHATSAPP_REPLY
  PRIMARY KEY (tenant_id, id)
);

CREATE TABLE message_log (
  tenant_id     UUID NOT NULL,
  id            UUID NOT NULL,
  party_id      UUID NOT NULL,
  purpose       TEXT NOT NULL,
  channel       TEXT NOT NULL,    -- DEVICE_SHARE (Stage 1) | WA_CLOUD (Stage 2)
  template_name TEXT,
  status        TEXT NOT NULL,    -- SHARED | QUEUED | SENT | DELIVERED | READ | FAILED
                                  -- DEVICE_SHARE never progresses past SHARED
  cost_paise    BIGINT,
  failure_reason TEXT,
  consent_id    UUID,             -- required for Stage 2 sends
  business_date DATE NOT NULL,
  PRIMARY KEY (tenant_id, id)
);
CREATE UNIQUE INDEX ON message_log (tenant_id, party_id, purpose, business_date)
  WHERE channel = 'WA_CLOUD';     -- the duplicate-send guard

CREATE TABLE audit_log (
  tenant_id   UUID NOT NULL,
  id          BIGSERIAL,
  actor_user_id, actor_device_id UUID,
  speaker_hint_user_id UUID,
  action      TEXT NOT NULL,
  channel     TEXT NOT NULL,      -- VOICE | APP
  decision    TEXT NOT NULL,      -- ALLOW | DENY | NEEDS_APPROVAL
  deny_reason TEXT,
  target_type, target_id TEXT,
  risk_flags  TEXT[],
  transcript_redacted TEXT,       -- stored only with retention opt-in
  prev_hash, row_hash BYTEA NOT NULL,   -- per-tenant chain; tampering is detectable
  occurred_at, recorded_at TIMESTAMPTZ NOT NULL,
  PRIMARY KEY (tenant_id, id)
);

CREATE TABLE change_log (         -- the pull feed
  tenant_id   UUID NOT NULL,
  server_seq  BIGSERIAL,
  entity_type TEXT NOT NULL,
  entity_id   UUID NOT NULL,
  op          TEXT NOT NULL,
  payload     JSONB NOT NULL,
  committed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (tenant_id, server_seq)
);

CREATE TABLE sync_envelope (      -- idempotency record
  tenant_id       UUID NOT NULL,
  idempotency_key UUID NOT NULL,
  device_id       UUID NOT NULL,
  content_hash    BYTEA NOT NULL,
  result          TEXT NOT NULL,
  txn_id          UUID,
  PRIMARY KEY (tenant_id, idempotency_key)
);
```

`sync_envelope` is what makes a replay a no-op and a *divergent* replay a 409: same key and same
hash returns the stored result, same key with a different hash is a conflict surfaced to the user.

---

## 4. Device schema

Mirrors the server with three differences:

1. Money stays `INTEGER` paise; quantities become `INTEGER` milli-base-units (SQLite has no
   decimal type, and this is the only exact representation available).
2. An `outbox` table: `(id, envelope_json, state, attempts, next_attempt_at, last_error)`, plus a
   `quarantine` table for envelopes the server rejected, which the owner reviews. Rejected
   entries are never deleted behind the user's back.
3. Server-authoritative entities (`app_user`, `device`, credit limits, shop settings) are stored
   as a read-only cached snapshot with the `server_seq` they came from, so the device knows how
   stale its view is.

Migrations are managed by Drift. A restore-from-corruption path exists: if the local database
fails to open, re-bootstrap from the server, and warn clearly that any unsynced entries are lost —
which is also the argument for syncing the outbox aggressively whenever a network appears.

---

## 5. Invariants a test must prove

1. `SUM(ledger_line.amount_paise) = 0` for every `txn`.
2. Where `sale_line` rows exist, they sum to `sale.total_paise`.
3. `cash_paise + digital_paise + credit_paise = total_paise`.
4. A reversal returns every affected account balance to its exact pre-transaction value.
5. `SUM(payment_allocation) <= sale.credit_paise` per sale.
6. Customer balance from `ledger_line` equals the cached balance, for every customer.
7. Product stock from `stock_movement` equals the cached stock, for every product.
8. No `UPDATE` or `DELETE` grant exists for the application role on any append-only table.
9. RLS is enabled on every table in `pg_tables` for the application schema.
10. No float ever appears in a money or quantity path — asserted by a static check over the money
    and quantity modules.
