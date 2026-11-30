# BahiSaathi — Progress

Updated: 30 November 2026

## Google-only sign-in — implementation in progress

Owner approved D-061: app login/signup uses Google; SMS OTP is removed from the app.
Backend verifies Google ID tokens against configured client IDs and issues existing
device-bound sessions. New accounts can create a shop without a phone number; existing
owners can claim legacy shops with their recovery code; helpers are invited by Google
email. Legacy OTP and phone-based provisioning routes are test-only. Migration `0014`
adds a minimal pre-auth Google subject/email blind-index table. Production sign-in still
needs the owner's Google OAuth client IDs and Android signing fingerprints. Checks:
backend offline suite **156 passed, 501 skipped**; `ruff check src tests` **All checks
passed**; Flutter **218 tests passed**. The app analyzer reports existing style info
items (no compile errors). Hosted database migration and live OAuth are not run.

## UI polish — implemented locally

The welcome page now uses the owner's supplied BahiSaathi logo; the shared theme uses a
warmer cream canvas, green brand tint, softer card outlines, and subtle card elevation.
The voice listening screen, business details form, and sale totals have been visually
aligned with the supplied references. Web preview metadata now identifies BahiSaathi.
No business behavior or money flow was changed. Verification: Flutter **220 tests passed**;
`flutter analyze --no-pub` **No issues found**. The web preview is running locally at
`http://localhost:54324` (Wasm build; HTTP 200 verified).

## Feature tracker (29 Nov 2026)

| Feature | Status | Commit |
|---|---|---|
| F1 Sales (one SALE txn, split settlement, lines, bill numbers) | **Done, approved, on hosted** | `4edf488` backend, `5a82608` app |
| Android system back fix (D-047) | **Done** | `54dd019` |
| F2 Server-backed Daybook (D-048) | **Done, approved** | `b66cdfb` |
| F3 Items / stock on the server (D-049) | **Done, approved, on hosted (`0007`)** | `3bc334c` |
| F4 Suppliers / purchases (D-050) | **Done, approved, on hosted (`0008`)** | `5974216` |
| F5 Expenses (owner-only, D-051) | **Done, approved, independently reviewed, on hosted (`0009`)** | `3780bef` |
| F6 Business details on the server (D-052) | **Done, approved, independently reviewed, on hosted (`0010`)** | `70b4a32` |
| F7 Security hardening (D-053) — F7.1 DB privileges (`0011`), F7.2 session refresh, F7.3 RBAC (counter view, DB-level role policies, PIN screens), F7.4 owner/helper access, F7.5 lost responses, F7.6 posting integrity + reversals | **IN PROGRESS — F7.1 on hosted; F7.2/F7.3 committed; F7.4 committed `6303811` (migration `0012` not on hosted); F7.5 durable pending writes implemented locally, independent review pending; F7.6 integrity/reversals not started** | `ee006c3` (F7.1) |
| Voice V1 (D-057, D-059) | **Implemented locally on `6303811`; review fixes and regression tests added; awaiting DB-backed run and independent re-review; not committed or deployed** | — |
| F8 Remaining bill types (Sale/Purchase Return, Estimate, Sale/Purchase Order, Delivery Challan — LOCAL-only now) | NOT STARTED | — |

| Feature | Backend | Flutter | Database | Tests | Independent review |
|---|---|---|---|---|---|
| F5 | done | done | `0009` local dev, test DB **and hosted** | backend 442 + 1 skipped, Flutter 138, emulator run | **separate reviewer agent: no critical/high**; 7 medium/low fixed (D-051) |

## F7.5 pending money-write recovery — implemented locally, independently reviewed

Each of the six money-write repository methods (sale, udhaar, payment-in, purchase,
Payment Out, expense) now persists the full request, including the original idempotency
key and device/business timestamps, to encrypted device storage before sending it. A
successful response or definite 4xx refusal clears the record; a transport failure,
protocol failure or server 5xx keeps it. The same live retry replays the same request.
After process restart, the next attempted write of that type replays the stored request
first and routes its server result through the regular invoice/ledger refresh flow; the
newer form is not sent. Records are bound to tenant, user and device, and corrupt or
cross-identity records are retained and blocked. Ambiguous HTTP 408/425/429 responses
also retain the request. Per-type writes are serialized in the repository. No server
schema or hosted database was changed.

Verification: `flutter test --no-pub` **220 tests passed** (including same-key retries,
changed-form protection, restart replay, identity mismatch, malformed data and HTTP 408).
`flutter analyze --no-pub` reported **No issues found**. Independent re-review found no
remaining material blocker; no commit was made. Explicit sign-out still clears pending
records under the existing `clearAll()` policy; recovery after sign-out remains outside
this milestone.

## Latest: Voice V1 security review fixes — implemented locally, review pending

Voice V1 is transcript-only: push-to-talk audio streams through the backend to Sarvam and
the transcript appears on screen. It does not interpret commands or save business data.
Migration `0013_voice_ticket` follows `0012_owner_only_rules`. Owner-approved limits are
60 seconds per recording and 1,800 audio seconds per shop per Asia/Kolkata day (D-059).

Review fixes now present: tickets require canonical base64url and are single-use by signed
`jti`; microphone retry only requests permission; release during permission, cancellation
or refusal during recorder startup and startup failure all stop/avoid microphone capture;
stream frames and queues are bounded and reading stops after end; debug logs redact
ticket/audio/transcript/customer details; partial vendor failures count sent audio; usage
settles on the start day; only one active stream per device; vendor sockets close on
startup failure; unexpected errors are shown neutrally. Voice endpoint permissions,
`anyio` pin, `.env.example` placeholder, and honest tutorial copy are included.

Verification in this workspace: backend offline suite **156 passed, 499 skipped**; backend
Ruff **All checks passed**; Flutter full suite **213 tests passed** and `flutter analyze`
reported **No issues found**. Backend adapter tests against a local stand-in: **11 passed**.
One approved live Sarvam smoke test with a local 5.5-second synthetic clip returned a
72-character transcript (first partial 2,250 ms; final 360 ms after release; 0 failures).
This was a direct backend-adapter test, not a phone-to-database end-to-end test. The
database-backed voice probes are among the skips:
`BAHI_TEST_DATABASE_URL`, `BAHI_TEST_APP_DATABASE_URL`, and the independent
`BAHI_ALLOW_TEST_DB_RESET=1` opt-in are not configured.
Independent security re-review is still required. No commit or hosted migration was made.

## F7.4 "Owner and helper access" — committed `6303811`, not on hosted

Migration **`0012_owner_only_rules`** (local test DB; round-trip upgrade → downgrade →
upgrade verified on a scratch DB: 7 restrictive policies + 3 triggers, then 0, then 7 + 3).
After two reviews: backend **602 passed, 1 skipped**, Flutter **188/188**, mutation
checks **41/41** (server 33, app 8); earlier: review findings
fixed and the owner's decisions on them built (strict PIN, recovery-code reset, item cost
hidden) — see D-058. Before the review: backend **577 passed, 1 skipped** (+29 `tests/test_roles.py`: every owner write refused by
the database with the API checks switched off; helper selling/buying still works; no role =
refused; helper cannot change roles; counter view for customers, own entries of today,
purchases and suppliers; dashboard/devices owner only; PIN window; a route census that
fails on any unclassified route; every owner route refuses a helper). Service tests that act
as the owner now say so (`tests/factories/sessions.py`). Flutter **181/181** (+9
`test/screens/roles_test.dart`, +PIN offer after owner sign-in). Mutation checks
**22/22** (server 14, app 8). Not yet on hosted: needs separate authorisation after commit.

## F7.3 "Offline limit" — APPROVED, committed `8c098eb`

No migration. Backend **550 passed, 1 skipped** (+16 `tests/test_offline_limit.py`:
boundary at exactly 14 × 24 h, before/after, repeated and concurrent renewals, grace,
stolen token, device/user mismatch, OTP recovery on the same device, legacy NULL contact,
HTTP, a 61-day-old expired token and a retry after a lost refusal still hear
`offline_limit_exceeded`); Flutter **172/172** (+5: session-only clear keeping key and local data, no loop, no
money-write retry, same key at OTP, Login on cold start). Mutation checks 13/13 (server 9,
app 4). Independent review: 1 MEDIUM (reason pre-empted -> device key wiped), fixed;
LOW schema-name, weak sign-in test, overstated app test fixed; 2 LOW accepted (D-056). Live against dev: sign-in records contact; after 15 days offline renewal refused
with `offline_limit_exceeded`, retry refused, clock untouched.

## F7.2 "Session lifecycle" — APPROVED, committed `e8954ed`

After the independent review (no critical/high; M1–M4, L5, L6, L9 fixed — D-055): backend
**534 passed, 1 skipped**, Flutter **167/167**; 18/18 mutation checks caught across the
build and the review fixes.

Before the review:

No migration (server code only). Verified (30 Nov 2026): backend **530 passed, 1 skipped**
(+6 `tests/test_session.py` over HTTP, grace/theft/device tests in `test_auth.py`); Flutter
**160/160** (+11 `session_manager_test.dart`, +1 offline cold start); 11/11 mutation checks
caught (server: device check, nonce record, grace conditions ×3; app: shared renewal, resend
scope, cold-start sign-out, bad-signature sign-out, already-renewed shortcut, proactive
renewal). Emulator against a dev-only server issuing 2-minute tokens (verified exp−iat =
120 s): after expiry two requests made exactly one renewal and both returned 200; airplane-
mode cold start showed the offline screen, and retry resumed the same session with no new
device registered (3 → 3).

## F7.1 "Least privilege" — APPROVED, committed `ee006c3`, on hosted (`0011`)

**Hosted at `0011_least_privilege` (30 Nov 2026)**, owner-authorised: read-only pre-flight
(project ref, revision `0010`, grant matrix exactly the expected pre-0011 state, effective
privileges = listed ones, every grant made by `postgres` — the migrating role — no column
or PUBLIC grants, no role memberships, no elevated attributes); offline SQL = 15 REVOKEs +
the check block + the version bump; `pg_dump` backup
`C:\Users\KIIT0001\bahisaathi_backups\hosted_bahi_pre0011_20261130-001358.sql` (sha256
`49531129…ce0048`) restored with 0 errors and identical counts, hosted's 29 app-role
GRANT lines (from a read-only schema-only dump) applied to the copy so the rehearsal ran on
hosted's exact grants; matrix verified before and after the rehearsal; copy dropped; only
`alembic upgrade 0011_least_privilege` run. Post-check: matrix exactly the expected state,
no effective DELETE/TRUNCATE/TRIGGER/REFERENCES anywhere, no column/PUBLIC grants, no
memberships. Hosted smoke via commit `ee006c3`: F3 21/21, F4 21/21, F5 24/24, F6 16/16,
signed token renewal + reuse detection 4/4; server log 124 requests, 0 permission denied,
0 5xx, every 4xx one a test expected. Pre-existing rows unchanged (17/22/47/9/2/19).

## F6 "Business details" — APPROVED, committed `70b4a32`, on hosted

**Hosted at `0010_business_profile` (29 Nov 2026)**, owner-authorised: read-only pre-flight
(project ref, revision `0009`, 15 shops, names fit and non-blank, every txn balances, no
colliding objects; the migrating role has BYPASSRLS and reads all 15 shops with
`row_security = off`; no name needs cleaning); offline SQL reviewed (additive only);
`pg_dump` backup `C:\Users\KIIT0001\bahisaathi_backups\hosted_bahi_pre0010_20261129-234553.sql`
(sha256 `ee01dc8c…8be8bd`) restored into a scratch DB with 0 errors and identical counts;
`0010` rehearsed on that copy (15 shops → 15 version-1 rows, data unchanged, RLS forced,
SELECT/INSERT only) and the copy dropped; only `alembic upgrade 0010_business_profile` run.
Post-check all PASS. Hosted smoke **16/16** (`SMOKE TEST F6 A/B` + a helper). Outside the
F6 smoke shops every count is unchanged (shop 15, txn 20, ledger_line 43, sale 7, expense
2, categories 151, profiles 15, no new versions, no sale versions).

The build, after the independent review:

After the independent review (no critical/high; fixes in D-052): backend **474 passed,
1 skipped** (32 in `tests/test_business.py`), Flutter **148/148** (10 in
`business_test.dart`); every fix fails its test when removed. Final `0010` probed on a
throwaway DB with shops (names cleaned in the seed) and re-applied on dev; F6 smoke
dry-run on dev **16/16** (incl. a stale save → 409). Emulator: the form re-reads on open,
and a save with its base version wrote version 2 (201).

The first build, before the review:

Owner decisions (D-052): bills keep the details as at billing (versioned profile); today's
form plus a full address; numbering unchanged; no logo.

Built: migration `0010_business_profile` (append-only `shop_profile` versions, version 1
seeded per shop with a guard; `sale.profile_version` + composite FK); `tenancy/profile.py`
(strict validation incl. GSTIN check digit, no-op on identical save, per-shop lock,
`shop.name` kept in step, audit of changed field names); `GET/POST /v1/shop/profile`
(both roles read, owner saves, signed); every sale records its version and
`GET /v1/sales/{id}` returns it as `business`. App: Business Details is server-backed
(owner edits, helper read-only, state picker, errors beside Save); invoices print the
bill's own details; More card from the server.

Verified (29 Nov 2026): backend **465 passed, 1 skipped** (+23 `tests/test_business.py`),
ruff clean; mutation checks (no owner check, identical save appends, bill shows the latest
details, no GSTIN check digit, no per-shop lock) each caught. Flutter analyze clean,
**144/144** (+6 `test/screens/business_test.dart`); invoice-precedence and helper-Save
mutations caught. Dev DB `0009 → 0010 → 0009 → 0010` (5 shops → 5 profiles; 6 older sales
NULL → version 1). Emulator (owner, Demo Kirana): form loaded version 1 from the server →
owner name, type, phone saved → version 2 (201, phone stored `+919876543210`, attributed
to the owner); More card updated; pre-F6 invoice A-3 still prints version 1 (no phone).

## F5 "Expenses" — APPROVED, committed `3780bef`, on hosted

**Hosted at `0009_expenses` (29 Nov 2026)**, owner-authorised, same protocol: read-only
pre-flight (project ref, revision `0008`, existing kinds and accounts inside the widened
CHECKs, `gen_random_uuid()` available, every txn balances, no colliding objects); offline
SQL reviewed (two CHECKs re-created as supersets, two tables, seed + guard, RLS/grants —
no DROP TABLE/TRUNCATE/DELETE); `pg_dump` backup
`C:\Users\KIIT0001\bahisaathi_backups\hosted_bahi_pre0009_20261129-204246.sql` (sha256
`007b47f3…6127`) restored into a scratch DB with 0 errors and identical counts, and `0009`
rehearsed on that restored copy (13 shops × 10 categories) before hosted; only
`alembic upgrade 0009_expenses` run. Post-check: RLS forced + tenant policies on both
tables, `expense` SELECT/INSERT only, `expense_category` no DELETE, constraints and widened
CHECKs present, deferred triggers intact, every one of 13 shops has exactly the ten
built-ins. Hosted smoke **24/24** (tenants `SMOKE TEST F5 A/B` + a helper): helper 403 on
every expense route, owner cash and UPI expenses, replay/409, custom category 201/200,
whole-filter summary on a 1-row page, cursor, owner/helper Daybook, dashboard, malformed
and unsigned refused, isolation (404s), and — read-only on the smoke tenant — postings
`+EXPENSE 20000 / -CASH 20000`, two expense rows, every txn balances. Outside the F5 smoke
shops every count is unchanged (txn 18, ledger_line 39, …; no expenses, no custom
categories).

The record of the build:

Owner decisions (D-051): built-in categories plus owner-added ones; paid when recorded
(CASH/DIGITAL); reversal deferred to F7; helpers see no expenses (Daybook rows hidden now,
dashboard totals gated in F7).

Built:
- Migration `0009_expenses` (local only): `EXPENSE` account + txn kind (CHECKs widened);
  `expense_category` (S/I/U, unique name per shop, 10 built-ins seeded per shop) and
  `expense` (append-only); RLS forced; downgrade tested.
- `expenses/` module + `api/routes_expenses.py`: `GET/POST /v1/expense-categories`,
  `POST /v1/expenses` (signed, idempotent, atomic: txn + expense + `+EXPENSE/-CASH|DIGITAL`
  + audit + envelope), `GET /v1/expenses` (keyset pages + whole-filter summary),
  `GET /v1/expenses/{id}`. All owner-only. New shops get the built-ins at creation.
- Daybook: EXPENSE entries carry `expense_category` and `method`; left out for helpers.
- App: Expense form (category chips + "Naya" category, amount, Cash/UPI, date ≤ today,
  description, reference, read-back, frozen key) replaces the local mock for that tile;
  "Kharche (Expenses)" list in More (period/category/method filters, server summary, load
  more); Expense tile and Kharche hidden for helpers; Daybook card shows expense money out.

Verified (29 Nov 2026):
- Backend `pytest --run-db-tests`: **438 passed, 1 skipped** (+29 `tests/test_expenses.py`;
  the 409 earlier tests unchanged). Ruff clean.
- Mutation checks, each caught: no owner check, helper Daybook shows expenses, summary from
  the page, no idempotency check, cash posted to DIGITAL, zero amount allowed.
- Flutter `analyze` clean; `flutter test` **131/131** (+11 `test/screens/expenses_test.dart`).
  The tests found a real crash (the add-category dialog's controller disposed during its
  closing animation) — fixed; and the Daybook card's empty money-out column for a server
  expense — fixed, with a test that fails without the fix.
- Dev DB `0008 → 0009 → 0008 → 0009`. Emulator (owner, Demo Kirana): Electricity ₹1234.50
  UPI read back → saved (`+EXPENSE 123450 / -DIGITAL 123450`); custom "Chai" ₹50 cash; list
  total ₹1284.50 with method filter; Daybook Money Out ₹1784.50 = expenses + Payment Out +
  purchase paid; both survive an app restart. As a helper (added to the dev shop with
  `add_helper`): no Kharche, no Expense tile, Daybook without expense rows.

Independent review (separate reviewer agent, owner's request): no critical or high
findings; the medium/low fixes and their tests are listed in D-051. After them: backend
**442 passed, 1 skipped**, Flutter **138/138**, ruff and analyze clean; every fix fails its
test when removed.

Not done / open: no reversal (F7); dashboard totals still visible to helpers (F7); an
expense-row ↔ ledger-line trigger (F7, with reversals); integer-string money leniency kept
as technical debt by the owner's decision (D-051).

## F4 "Suppliers and purchases" — APPROVED, committed, on hosted

**Hosted at `0008_suppliers_purchases` (29 Nov 2026)**, owner-authorised, same protocol:
read-only pre-flight (project ref, revision `0007`, existing kinds inside the widened
CHECKs, zero AP lines for the new supplier CHECK, no colliding objects); `pg_dump` backup
`C:\Users\KIIT0001\bahisaathi_backups\hosted_bahi_pre0008_20261129-175953.sql` (sha256
`092cd9a2…edbb56`) restored into a scratch DB with 0 errors and matching counts; only
`alembic upgrade 0008_suppliers_purchases` run. Post-check: RLS forced + tenant policies on
all 5 new tables, append-only grants on purchase/purchase_line/supplier_payment, no DELETE on
supplier/product_cost_state, key constraints and all three deferred triggers present, seed
exact (every product: uncosted = its stock, nothing costed), non-test shops unchanged.
Hosted smoke **21/21** (tenants `SMOKE TEST F4 A/B` + a helper): purchase/replay/stock, helper
403 on Payment Out, owner Payment Out, daybook and dashboard, isolation, and — read-only on the
smoke tenant — sale COGS 8000 with cost UNKNOWN, INVENTORY 32000 = pool, every txn balances.

Verified: backend **409 passed, 1 skipped** (+28 `tests/test_purchasing.py`, +9 offline
`tests/test_costing.py` incl. a 5,000-step randomised invariant check; all 372 earlier tests
pass unchanged with costing on — the F1 regression plan). Mutation checks: no cost-row lock,
no owner check, no catch-up COGS, pool-before-uncosted — each fails tests (the lock test was
first too weak: same-device sales were serialised by the bill-number lock; it now uses two
devices and fails 3/3 without the lock). Flutter **120/120** (+7 `purchasing_test.dart`).
Dev DB `0007 → 0008 → 0007 → 0008`; the seed made F3's 8 kg uncosted. Emulator: supplier with
₹200 dues (read-back) → purchase 10 kg @ ₹90, ₹300 cash, ₹600 owed (read-back) → Payment Out
₹200 UPI → sale of 9 kg (A-3): 8 uncosted first, 1 kg from the pool → line UNKNOWN, COGS ₹90.
DB: INVENTORY ₹810 = pool ₹810, stock 9 = costed 9 + uncosted 0, dues ₹600, every txn balances.

The plan as built:

Migration `0008` (local first; hosted only with the owner's authorisation, same protocol):
- `supplier` (mutable, like `customer`, no credit limit); `ledger_line.supplier_id` + CHECK
  (AP ⇔ supplier_id); account kinds + `AP`, `INVENTORY`, `COGS`, `STOCK_ADJUSTMENT`; txn kinds
  + `PURCHASE`, `PAYMENT_OUT`; `payment` CHECKs widened to SUPPLIER/OUT with a supplier FK.
- `purchase` (1:1 with a PURCHASE txn: supplier, total, cash/digital/credit, bill no.) and
  `purchase_line` (item, qty, unit cost, line total; append-only; lines-sum trigger like
  `sale_lines_sum`).
- `product_cost_state` (tenant, product, costed_qty, costed_total_paise, uncosted_qty,
  last_known_wac_micros), seeded at migration with each item's current stock as `uncosted_qty`.
Service and API:
- `POST/GET /v1/suppliers`, `GET /v1/suppliers/{id}` (+ ledger), supplier opening dues.
- `POST /v1/purchases` (signed, idempotent, atomic: txn + purchase + lines + PURCHASE stock
  movements + cost-state receipts + ledger), `GET /v1/purchases[/{id}]`.
- `POST /v1/suppliers/{id}/payments` — Payment Out, owner-only.
- Sales and stock adjustments: lock the item's cost-state row, issue uncosted-first then from
  the weighted-average pool (half-up, cost derived from the live ratio as DATA_MODEL
  specifies), post COGS / STOCK_ADJUSTMENT lines; `sale_line.cogs_paise`/`cost_basis` set.
- Daybook (`/v1/transactions`) gains PURCHASE and PAYMENT_OUT entries (money out).
App: Suppliers tab on the server (the device-only `SupplierStore` goes), Purchase bill form
(items only, read-back), Payment Out (owner only), Daybook/Bills show purchases.
Tests (beyond the usual): weighted-average arithmetic incl. drift and stock-out, uncosted-
first issue, concurrency on cost state, conservation (INVENTORY balance = Σ costed_total),
F1 regression (sale lines/dashboard/daybook/balances unchanged), RLS/IDOR/permissions/grants.

## F3 "Items and stock" — APPROVED and committed

Migration `0007_items_stock` — **applied to hosted 29 Nov 2026** with the owner's
authorisation, after a read-only pre-flight (project ref, revision `0006_sales`, existing txn
kinds inside the widened CHECK, zero `sale_line.product_id` for the new FK, no colliding
objects) and a `pg_dump` backup
(`C:\Users\KIIT0001\bahisaathi_backups\hosted_bahi_pre0007_20261129-171450.sql`, sha256
`62553344…cb641`) restored into a scratch DB with 0 errors and matching row counts. Only
`alembic upgrade 0007_items_stock` was run. Post-check: RLS forced with tenant policies,
grants (product SELECT/INSERT/UPDATE, stock_movement SELECT/INSERT), all 11 constraints, the
partial unique index, existing deferred triggers intact, non-test shops' rows unchanged.
Hosted smoke **21/21** (tenants `SMOKE TEST F3 A/B` and a helper in A; rows remain).
`product` + append-only `stock_movement`; stock = SUM(movements). Endpoints: `POST/GET
/v1/products`, `GET/PATCH /v1/products/{id}`, `POST /v1/products/{id}/stock-adjustments`,
`GET /v1/products/{id}/movements`; sale lines may carry `product_id`. Owner decisions in
D-049: quantities now / costing in F4; each item's own unit; helpers add items, owner edits
and corrects stock (server-enforced, PERMISSIONS.md rows added); typed lines amount-only.
The device-only `ItemsStore` is gone; Items, the item form and New Sale's item picker read
the server.

Verified: backend **372 passed, 1 skipped** (+38 in `tests/test_inventory.py`; mutation
checks — no correction lock, no owner check, sales not moving stock — each fail tests);
Flutter **113/113** (+7 `test/screens/items_test.dart`, +4 item tests in New Sale/sale line;
the 2 device-store stock tests were removed with the store — that behaviour is now
server-side and covered by the backend tests); dev DB `0006 → 0007 → 0006 → 0007`
round-trip; emulator: item added with read-back (10 kg) → sold 1.5 kg by picking it →
counted 8 kg with read-back → app force-stopped → Items shows 8 kg; DB shows OPENING +10,
SALE −1.5 (in the SALE txn), CORRECTION −0.5, SUM = 8, zero ledger lines on STOCK txns.

Found and fixed during F3: `BahiPill(expand: true)` used `Center` without `heightFactor`,
so in a `bottomNavigationBar` it filled almost the whole screen — the item form and the
mock-bill form were unusable on a phone. Fixed in `ui_kit.dart`; 4 form tests fail without it.

## F2 "Server-backed Daybook" — APPROVED and committed

`GET /v1/transactions` (read-only, no migration) lists sales, udhaar, payments and opening
balances newest first; Daybook and Bills read it, so payments survive an app restart. Entry
money figures come from the same ledger lines as the dashboard, so a day's list always adds
up to its header. Opening balances are listed (labelled); helper scoping is F7's. D-048.

Verified: backend **334 passed, 1 skipped** (+7 in `tests/test_daybook.py`; mutation check
— counting non-cash lines as money in — fails 3 of them); Flutter **104/104** (+8 in
`test/screens/daybook_and_bills_test.dart`, incl. an app-restart case); emulator: payment
recorded, app force-stopped, Daybook and Bills still show it and reconcile (₹30 + ₹50 = ₹80
Money In); hosted smoke **8/8** with tenants `SMOKE TEST F2 A/B` (rows remain, append-only).

Owner review fix: Bills' "Today's sales" was summed from its 100-entry list and could silently
understate a busy day; it now shows the server's full-day figure, and both capped lists say
when they hit their cap. A test with 100 listed sales against a larger day total fails on the
old code.

Found and fixed during F2: `setState(() => _future = load())` returned a Future from the
setState callback (Flutter rejects it) in Bills and Sale Report refresh (F1 code), the Parties
refresh (UI rebuild) and the invoice retry — Bills/Parties threw on every refresh after a
write in debug builds. Regression test for Parties fails against the old code.

## F1 "Sales, done properly" — APPROVED by the owner, applied to hosted

Work now runs feature by feature (F1…F8) under the owner's engineering brief. F1 status:
**approved (29 Nov 2026) and applied to hosted.** Decisions: D-043 (owner), D-044–D-046.

**Hosted Supabase (the project named in the repo-root `.env`) is at `0006_sales`.** Applied 29 Nov
2026 with the owner's authorisation, after a read-only pre-flight (project ref, pooler host,
revision `0005`, no colliding objects, app role without BYPASSRLS, existing rows inside the
widened constraints). Backup first: a `pg_dump` of schema `bahi` at
`C:\Users\KIIT0001\bahisaathi_backups\hosted_bahi_pre0006_20261129-120048.sql`
(sha256 `6ba8f51c…1028`), restored into a scratch DB to prove it loads (0 errors, row counts
matched). Supabase's own backup status could not be checked from here (no dashboard or
management-API access). Post-migration: RLS forced on `sale_line` with the two tenant
policies, app role SELECT/INSERT only, both deferred triggers present, unique partial index
present, pre-existing tenants' rows unchanged. **Hosted smoke test 27/27** through a local
uvicorn on :8002 (`BAHI_OTP_SENDER=console`) using two tenants named `SMOKE TEST F1 A/B`;
their rows remain (append-only ledger).

Commits: F1 is recorded as two commits by owner decision — the backend/migration/docs
(pure F1), then all app changes, which carry the earlier uncommitted UI rebuild that the
F1 Flutter code is built on (the two share files and could not be split).

What F1 is: one itemised bill = ONE `SALE` txn with a split settlement (cash / digital /
credit), stored lines (`sale_line`), a discount, and server-allocated bill numbers
`<seq_prefix>-<n>`. `POST /v1/sales` (device-signed, idempotent), `GET /v1/sales`
(`from`/`to`/`customer_id`/`limit`), `GET /v1/sales/{id}`. Dashboard "Sales" is now net
sales of SALE txns only; Money In/Out are CASH/DIGITAL actually moved; opening balances post
to OWNER_EQUITY. The app's New Sale posts that one call (fractional quantities as milli-units),
and Bills / Sale Report / Daybook read sales from the server.

Verified (real output in the F1 report of 29 Nov):
- Backend full suite incl. real PostgreSQL: **327 passed, 1 skipped** (was 264 + 63 new in
  `tests/test_sales.py`). Offline suite 136 passed. `ruff` clean. Mutation checks: banker's
  rounding and a removed bill-number lock both make the new tests fail.
- `0006` upgrade → downgrade → upgrade round-trip on the local dev DB.
- Flutter: `flutter analyze` clean, **89/89** tests (was 70).
- Live E2E against uvicorn on :8001 + `bahisaathi_dev`: 27/27 HTTP checks; then on the
  emulator a real sale (1.5 kg × ₹40 + 2 × ₹30, ₹50 cash) → invoice #A-1, Home/Bills correct
  after an app restart, ledger rows inspected in the DB.

**Local dev setup used:** `bahi-pg` container on 54322; DBs `bahisaathi_test` and
`bahisaathi_dev` (at `0006`). Dev backend: run uvicorn on **:8001** with
`BAHI_ENVIRONMENT=dev BAHI_OTP_SENDER=console` and both `BAHI_*DATABASE_URL`s pointed at
`bahisaathi_dev` (the repo `.env` points at hosted — always override). App build for it:
`--dart-define=BAHI_API_BASE_URL=http://10.0.2.2:8001`.

**Android system back — FIXED (separate commit, D-047).** Back now pops inner screens,
steps back through read-back / OTP steps, returns to Home from other tabs, and exits only
from Home or Welcome; it is ignored while a money write is in flight.
`test/widgets/back_navigation_test.dart` (7 tests, injecting the engine's real `popRoute`
message; 6 of them fail against the unfixed code) and verified on the emulator with
hardware BACK events. Flutter suite 96/96.

**Open issues found during F1 (not fixed — out of F1's scope):**
- ~~Payments shown from a session-only list~~ — resolved by F2 (server-backed Daybook).
- Dashboard/sales reads are open to helpers (owner-only gating is F7); `POST /v1/shops`
  unauthenticated (M9); local Items stock is still device-only (F3).

Next features: F2 Daybook from server ledger → F3 Items/stock → F4 Suppliers/purchases →
F5 Expenses (owner-only) → F6 Business details on server → F7 PIN/owner gating → F8 the
remaining bill types.

## Earlier state (Milestone 3)

**Milestone 0 approved. Milestone 2 complete and its gate genuinely verified. Milestone 3's
ledger slice built and verified against real PostgreSQL.**

**The database blocker recorded here since Milestone 2 is resolved.** It never needed the
owner's PostgreSQL password: a single throwaway `postgres:17` container on port 54322 with
known credentials satisfies `is_local_host()`, and the full Supabase stack was unnecessary
because this project is backend-only by design (no PostgREST, no Supabase Auth). Recipe:

```bash
docker run -d --name bahi-pg -e POSTGRES_PASSWORD=postgres -p 54322:5432 postgres:17
# then the env vars in CLAUDE.md's "Offline vs. database tests" section, pointed at 54322
```

**The 90 database-marked tests had never executed in any environment, ever.** They have now
run. Result: **238 passed, 1 skipped** (the one skip is a Hypothesis precondition, not a
database skip). Two things that had been silently fake turned up in the process:

- `tests/test_isolation.py` wrote `:schema::regnamespace`. SQLAlchemy's `text()` scanner
  will not bind `:name` when `::` follows it, so the literal string reached PostgreSQL and
  both RLS-coverage tests died on a syntax error *before any assertion ran* — the pin on
  CLAUDE.md rule 8 had never verified anything. Fixed with `CAST(:schema AS regnamespace)`.
  All 15 isolation tests now pass, covering the five new ledger tables as well.
- `tests/conftest.py` shelled out to a bare `alembic` resolved from PATH, which on this
  machine is a different interpreter without `psycopg`, so every database test errored at
  fixture setup. Now `sys.executable -m alembic`.

**And one genuine product bug that only a real database could have surfaced:** no
`ledger_service` write path could post a transaction at all. `ledger/models.py` declares no
`relationship()`, so SQLAlchemy's unit of work had no dependency edge between `Txn` and
`LedgerLine` and ordered the inserts by mapper sort key — alphabetically, lines before the
txn — violating the immediate composite FK. Only the *balance* trigger is deferred; the FK
is not. Fixed with an `_add_txn()` helper that flushes the txn before its lines. Every
"udhaar recorded" claim before this point was compile-time only.

**Android:** SDK installed (API 36, build-tools 36.1.0, `C:\Android`), licenses accepted,
and `flutter build apk --debug` succeeds. **Still not run on a device or emulator**, so no
claim is made about the app working in a user's hands.

| # | Milestone | Status | Gate |
|---|---|---|---|
| 0 | Architecture, data model, API contracts, permissions, risks | **Approved** | Owner approved the plan |
| 1 | Voice feasibility on owner-provided recordings | **Blocked** — needs recordings (D10) and the device spec (D9) | Report comparing accuracy, speed, cost, offline |
| 2 | App, backend, database, owner sign-in, device binding, shop isolation | **Complete. Gate verified against real PostgreSQL** — 15/15 isolation tests pass, including the two that had never actually executed | One shop cannot read or change another's data |
| 3 | Khata, manual entry, offline writes and sync, audit log | **In progress** — narrowed ledger slice (customers, udhaar, payments, dashboard) built and **verified against real PostgreSQL**: 238 passed, 1 skipped, including the deferred balance trigger, concurrent-idempotency, and cross-tenant RLS on the new tables. App side built and passing `flutter analyze` + 42 `flutter test`, **never yet run against the live server or on a device**. Sync push/pull not started | Replayed sync creates one entry; offline entries survive restart |
| 4 | Voice for credit sale, payment received, balance check | Not started | ≥90% of test commands fully correct; nothing saved without confirmation |
| 5 | Owner controls, helpers, roles, voice profiles, remaining khata voice | Not started | Every forbidden role and voice action refused in tests |
| 6 | Billing and inventory | Not started | Totals correct to the paisa; stock matches movements |
| 7 | Reminders, dealers, WhatsApp Stage 1 then Stage 2 | Not started | No send without consent and approval; failures shown as failures |
| 8 | Dashboard and profit | Not started | Figures reconcile with the ledger |
| 9 | Security review, restore drill, load test, deployment guide, demo, pilot | Not started | Results reported, open risks listed |

---

## Milestone 2 report — backend

### What works

Nine tables with migrations, row-level security forced on all eight tenant-scoped ones,
and an application database role that is not superuser and cannot bypass RLS.

- **Sign-in:** phone plus OTP, codes stored only as a PBKDF2 hash with a per-request
  salt, five attempts per request, five requests per hour per phone. The request
  endpoint returns an identical response for registered and unregistered numbers, so it
  cannot be used to enumerate which numbers belong to shops.
- **Device binding:** an ECDSA P-256 keypair per device (Android Keystore holds the
  private half). Mutating requests require a signature over this exact request —
  method, path, body hash, timestamp, single-use nonce — so a stolen bearer token
  cannot write. Reinstalling the app on the same phone reuses the device row and its
  bill-number prefix; a revoked device cannot re-register.
- **Tokens:** 15-minute access tokens, refresh tokens rotated on every use. Reusing a
  rotated token revokes the whole token family.
- **PIN:** Argon2id, and verifying it opens a 5-minute re-auth window for owner-only
  actions.
- **Shared counter device:** `PERSONAL` and `SHARED` device kinds per decision D1. A
  `SHARED` device's session starts with no re-auth stamp, so a helper must enter a PIN
  before anything above a lookup, and switching profiles on it requires the target
  user's own PIN.
- **Audit log:** append-only with a per-tenant hash chain, written under a per-tenant
  advisory lock. The application role has `SELECT, INSERT` only, so there is no
  UPDATE/DELETE path at all. `verify_chain` recomputes it.
- **Money and quantity core:** integer paise, `NUMERIC(18,3)` quantities, exact
  conversion to the device's integer milli-units, and the spoken kirana units
  (`aadha`, `pao`, `sava`, `dedh`, `dhai`, `paune`, kg/litre/dozen/packet). Floats are
  rejected at every boundary.
- **Bootstrap, helper management** (max two, enforced), **device listing and
  revocation**.

### Tests run — actual results

```
$ make test
153 passed, 1 skipped in 7.90s

test_money.py       46 passed, 1 skipped
test_quantity.py    32 passed
test_isolation.py   14 passed          <- the Milestone 2 gate
test_auth.py        43 passed
test_api.py         18 passed

$ make lint
All checks passed!
```

Against a real PostgreSQL 16 with the real migrations. No SQLite stand-in, no mocked
database. The one skip is a Hypothesis case excluded by its own precondition
(zero-weight allocation, which is tested separately as a rejection).

**The gate is met.** The 14 isolation tests attack as the application database role with
raw SQL and no tenant filter — what a buggy query or an injection would do — and cover:
unfiltered SELECT returning only one shop's rows; targeted cross-tenant SELECT, UPDATE
and DELETE affecting nothing; cross-tenant INSERT refused by `WITH CHECK`; a session
with no tenant seeing nothing; the tenant setting not surviving its transaction onto a
pooled connection; append-only tables rejecting UPDATE and DELETE on privilege grounds;
the app role unable to read `alembic_version` or create tables; composite foreign keys
blocking a cross-tenant reference; and an enumeration of `pg_tables` asserting RLS is on
everywhere except the two documented pre-auth tables.

### Three real bugs the tests found

Worth recording, because none was visible from reading the code.

1. **The OTP attempt counter never persisted.** The session wrapper rolls back on
   exception, so incrementing `attempts` and then raising discarded the increment. A
   six-digit code was effectively unlimited-retry. Fixed by `_persist_then_fail`
   (decision D-027).
2. **Detected token reuse revoked nothing.** Same cause: the family revocation was
   rolled back by the error it accompanied. Theft was detected and then ignored.
3. **RLS policies raised instead of denying on reused connections.** After `SET LOCAL`
   reverts, a custom GUC becomes the empty string rather than NULL, so `''::uuid`
   raised rather than evaluating false. Fail-closed, but as a 500 under connection
   reuse. Fixed with `NULLIF` (decision D-026).

The first two are the reason the tests assert on persisted state and not just on the
raised exception.

### What does not work, and is not pretended to

- **No SMS is sent.** `BAHI_OTP_SENDER=console` writes the code to the server log and
  reports `delivered_to_phone: false`; the app refuses to start with it in production.
  Any other sender name returns `SMS_NOT_CONFIGURED` as a 503 listing what is missing,
  including DLT registration. Nothing claims a delivery that did not happen.
- **`POST /v1/shops` is unauthenticated.** It creates the first account. Milestone 9
  puts it behind an invite code or an operator action.
- **Device revocation is owner-gated but not PIN-gated.** The re-auth mechanism works;
  the screens that set the stamp arrive in Milestone 5.
- **`policy_version` in the bootstrap response is a fixed `0`.** The generated policy
  engine is Milestone 5 work; a made-up version number describing a policy that does
  not exist would be worse than a placeholder.
- **No ledger, customers, products, or sync endpoints.** Milestone 3 onwards.

### Resolved: the Flutter toolchain (27 November 2026)

**The blocker recorded here for Milestone 2 no longer reproduces.** Every host it named
was retested from the development machine and all are reachable:

| Endpoint | Result |
|---|---|
| `storage.googleapis.com` release manifest | HTTP 200, 273 KB |
| Flutter 3.50.1 Windows SDK archive | HTTP 200, 1,869,410,092 bytes |
| `dl.google.com` Android cmdline-tools | HTTP 200 |
| `pub.dev` API | HTTP 200 |
| Google Maven (Gradle dependencies) | HTTP 200 |

Flutter 3.50.1 / Dart 3.14.0 is installed at `C:\flutter`, deliberately outside
OneDrive -- OneDrive sync on an SDK tree causes file-lock failures and makes builds
non-deterministic. `C:\flutter\bin` and PostgreSQL 18's `bin` were added to the user
PATH. Analytics are disabled.

`flutter doctor -v`:

```
[OK] Flutter (Channel stable, 3.50.1, on Microsoft Windows [Version 10.0.26300.10075])
[OK] Windows Version (Windows 11 or higher, 26H2, 2009)
[X]  Android toolchain - develop for Android devices
     X Unable to locate Android SDK.
[OK] Chrome - develop for the web
[OK] Visual Studio - develop Windows apps (Build Tools 2022 17.14.27)
[OK] Connected device (3 available)
[OK] Network resources
! Doctor found issues in 1 category.
```

The app was created at `app/` (`flutter create --org com.bahisaathi --platforms android`)
and its generated test runs:

```
$ cd app && flutter test
00:00 +0: loading .../app/test/widget_test.dart
00:00 +0: Counter increments smoke test
00:00 +1: All tests passed!
```

**Still outstanding: the Android SDK is not installed**, so no APK can be built or run on
a device or emulator. This does *not* block Milestone 3. `flutter test` runs on the Dart
VM without the Android SDK, so the gate's "offline entries survive restart" half is a
Dart test against a real on-disk SQLite file -- which is also the honest test for
durability, since it does not depend on emulator hardware acceleration.

Install the Android SDK before any milestone that needs a build on real hardware
(Milestone 4's voice work needs a device microphone, so no later than that).

**One risk to note:** the repository lives under OneDrive. Flutter build output and the
Dart tool cache are gitignored but OneDrive sync is a separate mechanism, and syncing
thousands of small build files is slow and can lock them mid-build. Consider excluding
`app/build` and `app/.dart_tool` from OneDrive sync, or moving the repository out of
OneDrive entirely.

---

### Tooling repaired before Milestone 3 (27 November 2026)

Three documented things did not exist, and the test suite could not run at all. Fixed in
commit `1993782`:

- **The suite could not connect.** `tests/conftest.py` stated the server port twice --
  once in the SQLAlchemy URL and again in hard-coded `psql` arguments -- and the two had
  drifted to 5433 while PostgreSQL listens on 5432. The URL is now the single source of
  truth. `psql` is located via `BAHI_PSQL`, then PATH, then the standard Windows install
  path, since the Windows installer does not add it to PATH. Shared logic lives in
  `db/pgtools.py` so the harness and `scripts/db_reset.py` cannot drift again.
- **There was no `Makefile`**, though `CLAUDE.md` documented six targets. Written for GNU
  Make 3.82 (`mingw32-make` on Windows). `db-reset` refuses to run under
  `BAHI_ENVIRONMENT=production`.
- **There was no `tests/factories`**, though rule 13 mandates it. Keypair generation had
  been written out three times and request signing twice.
- **There was no virtualenv**, and the global interpreter was missing `psycopg`,
  `hypothesis` and `ruff` while every other package was off its pin. `backend/.venv` now
  runs Python 3.12 with all fourteen pins matching `pyproject.toml` exactly.
- **The repository was not under version control.** It is now, with `.gitattributes`
  pinning LF so Windows checkouts do not rewrite every file.

`make lint` passes across the backend and all 154 tests collect (18 + 43 + 14 + 47 + 32),
matching the recorded 153 passed + 1 skipped.

**Superseded on 28 November 2026.** This section recorded that the suite had never run,
because PostgreSQL 18 on this machine uses `scram-sha-256` with no available credential.
That turned out not to be the blocker it appeared: a throwaway `postgres:17` container on
port 54322 sidesteps it entirely, and the suite now runs at **238 passed, 1 skipped**. The
local PostgreSQL 18 install remains unused and untouched. See "Current state" above.

## Milestone 3 report — ledger (slice), 28 November 2026

**A deliberately narrowed six-table slice** of the full Milestone 3 design, built in
that order per D-007: the deferred balance trigger first, then the tables, then the
service and routes that post through it. See decision **D-040** for exactly what was
cut and why; nothing here removes the full design in `docs/DATA_MODEL.md`, it sequences
it.

### What was built

- **Migration `0003_ledger`** (`backend/alembic/versions/0003_ledger.py`,
  down_revision `0002_rls_and_grants`): `customer`, `txn`, `ledger_line`, `sale`,
  `payment`. RLS `ENABLE`+`FORCE`d on all five, same policy pattern as `0002`.
  `customer` is the only one of the five with `UPDATE`/`DELETE` grants and policies —
  `txn`, `ledger_line`, `sale`, `payment` get `SELECT, INSERT` only, same as
  `audit_log`. The deferred constraint trigger `assert_txn_balances()` /
  `ledger_balances` is created in this same migration, before any service code posts
  through it.
- **`bahisaathi/ledger/models.py`** and **`bahisaathi/ledger/service.py`**:
  `create_customer`, `list_customers`, `get_customer`, `customer_ledger`,
  `record_udhaar`, `record_payment`, `dashboard_summary`. Idempotency reuses the
  `sync_envelope` table from Milestone 2 exactly as designed — same key and content
  hash is a no-op, a divergent one is a 409.
- **`bahisaathi/api/routes_ledger.py`**: `POST/GET /v1/customers`,
  `GET /v1/customers/{id}`, `GET /v1/customers/{id}/ledger`,
  `POST /v1/customers/{id}/udhaar`, `POST /v1/customers/{id}/payments`,
  `GET /v1/dashboard/summary`. All behind `current_caller` — none of this is
  owner-only.
- `db/registry.py`, `tests/test_isolation.py`'s `TENANT_TABLES`, and both
  `schema_version` placeholders (`main.py`, `tenancy/service.py`) updated in the same
  change, per the standing rule that all three must move together.
- `tests/test_ledger.py`: the deferred-trigger proof (both the rejection and that the
  deferral genuinely permits an intermediate unbalanced state), udhaar/payment
  balance correctness, idempotent replay and divergent-replay conflict, and an
  RLS cross-tenant attack against `customer`/`txn` in the same style as
  `test_isolation.py`.

### What does not work, and is not pretended to

- **The new `db`-marked tests have not been run.** This machine's local PostgreSQL
  (port 5432) is reachable over TCP but rejects the connection with
  `fe_sendauth: no password supplied` — no `pgpass.conf` exists and no password is
  configured, the same credential gap item 2 below has asked for since Milestone 2.
  `ruff check .` and the offline suite (`make test`) both pass, and the app imports
  cleanly with every new route registered (`python -c "import bahisaathi.main"`), but
  the balance trigger, the RLS policies and the idempotency paths have only been
  reviewed, not executed against real PostgreSQL. Treat them as implemented, not
  verified, until someone with the credential runs `make test-integration`.
- `create_customer`'s opening balance posts its balancing leg to `SALES`, not
  `OWNER_EQUITY` — see D-040's consequence note.
- `record_udhaar`/`record_payment` only write a `sync_envelope` row (and so only
  dedupe a replay) when `actor_device_id` is not `None`. Every route in this slice
  always supplies `caller.device_id`, which `current_caller` guarantees is a real
  UUID, so this never bites through the API as it exists today — but a future caller
  with no device context (CSV import, say) would not get idempotency for free and
  would need its own answer.
- No sync push/pull endpoints yet, and no `payment_allocation` — a payment always
  reduces the customer's running balance rather than settling a specific bill.

### App side, built against the same written contract (not yet run against the real server)

Built in parallel with the backend work above, from the contract (not from reading the
routes, which did not exist yet when this started) — field names now match
`routes_ledger.py` exactly, confirmed by re-reading this same report.

- **`app/lib/core/api_client.dart`**: `CustomerSummary`, `CustomerDetail`,
  `LedgerEntry`, `CreateCustomerResult`, `RecordTxnResult`, `DashboardSummary`, and the
  `createCustomer` / `listCustomers` / `getCustomer` / `customerLedger` /
  `recordUdhaar` / `recordPayment` / `dashboardSummary` methods. `bootstrap()` is
  unchanged in shape, now documented as returning real customers.
- **`app/lib/core/ledger_repository.dart`**: the `AuthRepository`-shaped facade, plus a
  private v4 UUID generator (`dart:math`'s `Random.secure()`, no package added) that
  mints a fresh idempotency key on every `recordUdhaar`/`recordPayment` call.
- **`app/lib/core/money.dart`**: `parseRupeesToPaise`/`formatPaiseAsRupees`, a
  byte-for-byte mirror of `core/money.py`'s `parse_rupees_str`/`format_rupees` — more
  than two decimal places is rejected, never rounded, matching the server.
- **`app/lib/core/business_date.dart`**: `business_date` computed on-device as
  UTC+05:30 (India has one fixed, DST-free offset, so no timezone package is needed).
- **Screens**: `dashboard_screen.dart`, `customer_list_screen.dart`,
  `add_customer_screen.dart`, `customer_ledger_screen.dart`,
  `record_udhaar_screen.dart`, `record_payment_screen.dart`, wired into `app.dart`'s
  existing plain switch-based navigator. `signed_in_screen.dart` (the old placeholder)
  is deleted; `DashboardScreen` is what sign-in now leads to.
- `record_udhaar_screen.dart`/`record_payment_screen.dart` have no Save button at all
  until a valid amount has been previewed (CLAUDE.md rule 5) — not just a disabled one
  — and disable it immediately on tap with a spinner until the request resolves.
- `flutter analyze`: clean. `flutter test`: 34 passed (money parsing, device identity,
  the three sign-in/shop-setup flows, add-customer validation and signed-paise
  correctness, record-udhaar read-back-before-save and idempotency-key presence).

**Not done, flagged rather than hidden:**
- **Never run against the real backend.** No Android SDK on this machine, so no device
  or emulator; every test above mocks the HTTP layer with `package:http/testing.dart`.
  The two sides have not been proven to agree beyond "the shapes were read from the
  same written contract and the field names visibly match in this report."
- `AddCustomerScreen` saves on a single tap after validation, with no read-back preview
  screen — unlike the udhaar/payment screens. This was the task brief's explicit
  instruction for this screen ("Save button", no preview step described), matching the
  reference product screenshot's single-step add-customer form. Recorded here per
  CLAUDE.md working rule 8 because it is a judgement call about a money-adjacent write
  (the opening balance) that another reading of rule 5 could have gone the other way
  on — revisit if the owner wants a preview step added here too.
- Sync, offline queueing and the voice path are all still untouched by this work, same
  as the backend side.

## Next session, start here

1. Read `CLAUDE.md`, then this file, then `docs/DECISIONS.md`.
2. **Start the database container** — this replaces the `pgpass.conf` request that stood
   here unanswered since Milestone 2, which turned out never to be necessary:
   `docker run -d --name bahi-pg -e POSTGRES_PASSWORD=postgres -p 54322:5432 postgres:17`.
   The local PostgreSQL 18 on 5432 is still unusable (scram-sha-256, no credential) and
   is simply left alone. Its `psql.exe` client is on PATH and is all the bootstrap needs.
3. Then `cd backend && mingw32-make test-integration` with the env vars from CLAUDE.md
   pointed at port 54322. Last run: **238 passed, 1 skipped**.
4. Owner decisions taken on 27 November 2026, which supersede the docs where they
   conflict:
   - **Payment allocation is manual, not FIFO.** This supersedes D-016. Allocations are
     explicit rows from the client; with none supplied the whole amount sits on account.
     No implicit guess. D7 is now answered.
   - **`txn.reversed_by_txn_id` is dropped**, not granted UPDATE. It was unwritable on an
     append-only table. "Is this live?" is derived through an index on
     `(tenant_id, reverses_txn_id)`.
5. ~~Two corrections to `docs/DATA_MODEL.md` that the migration must make~~ — **done**
   in `0003_ledger`: `sale` emits three real `cash_paise`/`digital_paise`/`credit_paise`
   `BIGINT` columns rather than the doc's invalid one-line shorthand, and `sale` and
   `payment` are both append-only (`SELECT, INSERT` grant only), same as `txn` and
   `ledger_line`.
6. `bootstrap_snapshot` currently hands a fresh device the plain
   `max(ChangeLog.server_seq)`, not the safe high-water mark. That is a live instance of
   the D-017 / R10 bug: a brand-new device can start with a cursor that silently skips
   an entry. Fix it while building `/v1/sync/pull`. Still open — untouched by the
   ledger-slice work above, which only changed `bootstrap_snapshot`'s `customers` list
   and `schema_version`.
7. For Milestone 1, D10 (recordings) and D9 (target device spec) are still needed, and
   the accuracy measurement protocol must be agreed **before** the test runs:
   command-level exact match, held-out speakers, realistic shop noise, with and without
   vocabulary biasing. A number produced without that protocol will not mean anything.
8. Install the Android SDK before any milestone needing a real build. Milestone 4 needs
   a device microphone, so no later than that.
