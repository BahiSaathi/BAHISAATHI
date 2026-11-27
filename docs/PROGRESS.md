# BahiSaathi — Progress

Updated: 27 November 2026

## Current state

**Milestone 0 approved. Milestone 2 backend complete.** The Flutter toolchain is now
installed and working, and the app is scaffolded — the blocker recorded for Milestone 2
no longer reproduces, see "Resolved: the Flutter toolchain" below.

**Caution:** the Milestone 2 suite has *not* been re-run in the current environment. It
could not run at all until commit `1993782`, and now needs a database credential the
owner must supply. Treat "153 passed" as a historical claim, not a verified one.

| # | Milestone | Status | Gate |
|---|---|---|---|
| 0 | Architecture, data model, API contracts, permissions, risks | **Approved** | Owner approved the plan |
| 1 | Voice feasibility on owner-provided recordings | **Blocked** — needs recordings (D10) and the device spec (D9) | Report comparing accuracy, speed, cost, offline |
| 2 | App, backend, database, owner sign-in, device binding, shop isolation | **Backend done, gate met. App scaffolded, toolchain working** | One shop cannot read or change another's data |
| 3 | Khata, manual entry, offline writes and sync, audit log | **In progress** — tooling and toolchain done; ledger not started | Replayed sync creates one entry; offline entries survive restart |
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

**The suite itself has not been run.** PostgreSQL 18 on this machine uses
`scram-sha-256` and no credential is available, so running it needs a libpq
`pgpass.conf` the owner must create. The recorded `153 passed` is therefore
**unverified in this environment** and is not claimed as passing.

## Next session, start here

1. Read `CLAUDE.md`, then this file, then `docs/DECISIONS.md`.
2. **Create a libpq `pgpass.conf`** (`%APPDATA%\postgresql\pgpass.conf`, one line
   `127.0.0.1:5432:*:postgres:<password>`) or put a password in
   `BAHI_TEST_DATABASE_URL`. Without it nothing can be run: the session-scoped fixture
   builds the database before *any* test, including the pure arithmetic ones.
3. Then `cd backend && mingw32-make test`. 154 tests collect. Until that has actually
   run, no claim about the suite is verified.
4. Milestone 3 is approved and planned. Order, and the reason for it:
   - the `SUM(ledger_line.amount_paise) = 0` deferrable constraint trigger **first**,
     before any posting code exists to be written against it (D-007);
   - then the fourteen ledger tables in one migration (`0003_ledger`, down_revision
     `0002_rls_and_grants`);
   - every new table must be added to `db/registry.py`, to the new migration's RLS
     table map, **and** to the hard-coded `TENANT_TABLES` list in
     `tests/test_isolation.py`, in the same commit, or those tests fail — which is the
     intended behaviour;
   - bump the hard-coded `schema_version` in `/v1/health/ready` and in
     `tenancy/service.py:bootstrap_snapshot`.
5. Owner decisions taken on 27 November 2026, which supersede the docs where they
   conflict:
   - **Payment allocation is manual, not FIFO.** This supersedes D-016. Allocations are
     explicit rows from the client; with none supplied the whole amount sits on account.
     No implicit guess. D7 is now answered.
   - **`txn.reversed_by_txn_id` is dropped**, not granted UPDATE. It was unwritable on an
     append-only table. "Is this live?" is derived through an index on
     `(tenant_id, reverses_txn_id)`.
6. Two corrections to `docs/DATA_MODEL.md` that the migration must make, since the file
   calls itself a design sketch:
   - `sale`'s `cash_paise, digital_paise, credit_paise BIGINT NOT NULL DEFAULT 0` is
     one line of shorthand that is not valid PostgreSQL; emit three columns.
   - `sale` and `payment` are **not** in the doc's append-only list, but both are 1:1
     extensions of an append-only `txn`. Recommend adding them, so nothing can mutate
     them.
7. `bootstrap_snapshot` currently hands a fresh device the plain
   `max(ChangeLog.server_seq)`, not the safe high-water mark. That is a live instance of
   the D-017 / R10 bug: a brand-new device can start with a cursor that silently skips
   an entry. Fix it while building `/v1/sync/pull`.
8. For Milestone 1, D10 (recordings) and D9 (target device spec) are still needed, and
   the accuracy measurement protocol must be agreed **before** the test runs:
   command-level exact match, held-out speakers, realistic shop noise, with and without
   vocabulary biasing. A number produced without that protocol will not mean anything.
9. Install the Android SDK before any milestone needing a real build. Milestone 4 needs
   a device microphone, so no later than that.
