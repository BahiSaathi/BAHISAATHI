# BahiSaathi — Progress

Updated: 27 November 2026

## Current state

**Milestone 0 approved. Milestone 2 backend complete, with tests run and passing.**
**The Flutter app has not been built — see "Blocked" below.**

| # | Milestone | Status | Gate |
|---|---|---|---|
| 0 | Architecture, data model, API contracts, permissions, risks | **Approved** | Owner approved the plan |
| 1 | Voice feasibility on owner-provided recordings | **Blocked** — needs recordings (D10) and the device spec (D9) | Report comparing accuracy, speed, cost, offline |
| 2 | App, backend, database, owner sign-in, device binding, shop isolation | **Backend done, gate met. App not started** | One shop cannot read or change another's data |
| 3 | Khata, manual entry, offline writes and sync, audit log | Not started | Replayed sync creates one entry; offline entries survive restart |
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

### Blocked: the Flutter app

Milestone 2 names the app as well as the backend, and the app has not been built.

The Flutter SDK cannot be installed in this environment: `storage.googleapis.com`, which
hosts the SDK and the bundled Dart toolchain, is refused by the network allowlist
(`403 ... no rule or network setting allows this host`), and no Flutter or Dart binary is
present. Writing app code here would mean shipping something I could not compile, run
or test — and a milestone is not done until its tests have been run and pass.

So Milestone 2 is reported as **backend complete, app outstanding**, rather than done.
To unblock, either:

1. run the app side in an environment with the Flutter SDK and the Android toolchain;
2. have the allowlist extended to `storage.googleapis.com` and `dl.google.com`; or
3. accept the backend as the Milestone 2 deliverable and fold the app into Milestone 3,
   where the khata screens are built anyway.

Option 3 is the most efficient if the toolchain cannot be made available here, because
the app would otherwise be written twice: once as a sign-in shell now and again around
the khata screens next.

---

## Next session, start here

1. Read `CLAUDE.md`, then this file, then `docs/DECISIONS.md` (D-023 to D-033 are new).
2. Start PostgreSQL, then `cd backend && make db-reset && make test`. Expect
   153 passed. If that does not hold, fix it before writing anything new.
3. Decide the Flutter question above. It is the one thing blocking Milestone 2 closure.
4. For Milestone 1, D10 (recordings) and D9 (target device spec) are still needed, and
   the accuracy measurement protocol must be agreed **before** the test runs:
   command-level exact match, held-out speakers, realistic shop noise, with and without
   vocabulary biasing. A number produced without that protocol will not mean anything.
5. For Milestone 3, the ledger tables go in one migration (`txn`, `ledger_line`,
   `sale`, `sale_line`, `payment`, `payment_allocation`, `stock_movement`,
   `product_cost_state`, `customer`, `supplier`, `product`,
   `product_unit_conversion`, `pending_action`, `consent`). Add every one to
   `TENANT_TABLES` in the RLS migration and to `db/registry.py` in the same commit, or
   `test_isolation.py` will fail — which is the intended behaviour.
6. The deferrable constraint trigger for `SUM(ledger_line) = 0` is Milestone 3's first
   piece of work, before any posting code exists to be written against it.
