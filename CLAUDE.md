# CLAUDE.md — BahiSaathi

Read this first. Then `docs/PROGRESS.md` for where we are, and `docs/DECISIONS.md` for why.

## What this is

A voice-first business assistant for Indian kirana shops: khata, billing, customer credit,
inventory, dealer messaging. Hindi / Hinglish / English. Android first, offline-capable.

## Non-negotiable rules

These are invariants. If a change would break one, stop and ask.

1. **The model never touches money or the database.** An LLM or classifier may only *propose*
   a typed command from the allow-list in `docs/PERMISSIONS.md`. It never writes to the DB,
   never emits SQL, never computes an amount. Validated application code does all of that.
2. **Money is integer paise** (`BIGINT`). Quantities are `NUMERIC(18,3)` on the server and
   integer milli-base-units on the device. **No floating point anywhere** in money or quantity
   paths — not in Dart, not in Python, not in SQL, not in JSON parsing.
3. **The ledger is append-only.** No `UPDATE`, no `DELETE` on `txn`, `ledger_line`,
   `stock_movement`, `audit_log`. A correction is a new reversing transaction linked by
   `reverses_txn_id`. The app DB role has no UPDATE/DELETE grant on these tables.
4. **Every transaction balances.** `SUM(ledger_line.amount_paise) = 0` per `txn`, enforced by a
   deferrable constraint trigger, not by convention.
5. **Nothing is saved without read-back.** Every write command is shown on screen and spoken
   before it is committed. No silent writes, ever.
6. **Speaker identification is not authentication.** It is an advisory hint recorded in the audit
   log. It may *narrow* permissions, never widen them. Identity comes from the authenticated
   session on a bound device, plus PIN or biometric where the policy demands it.
7. **Default deny.** Every action is absent from the policy until explicitly listed. A new action
   with no policy row is refused, and a test asserts the enum and the policy agree.
8. **Tenant isolation is enforced in the database.** `tenant_id NOT NULL` on every business
   table, Postgres RLS `FORCE`d, composite foreign keys including `tenant_id`. The app role is
   not superuser and does not have `BYPASSRLS`.
9. **Permission logic has one source of truth.** `policy/permissions.yaml` generates both the
   Python and the Dart enforcement code. A parity test runs the same fixtures through both and
   requires identical decisions.
10. **Never simulate success.** No dummy buttons, no fake integrations, no hard-coded business
    results. Test doubles live only inside automated tests. If a credential, recording or account
    is missing, say so and stop that part of the work.
11. **No vendor API key ships in the app.** Speech, messaging and model calls are proxied through
    the backend. The app receives short-lived, scoped tokens only.
12. **No raw audio is retained** by default. Retention requires opt-in, a stated period and
    working deletion.
13. **No real customer data in development.** Use the generators in `tests/factories`.
14. **A milestone is not done until its tests have been run and pass**, with actual output quoted
    in the milestone report.

## Hard-won details that are easy to get wrong

- `occurred_at` is device time and untrusted. `recorded_at` is server time and authoritative for
  ordering. `business_date` is computed on the device in `Asia/Kolkata` and never rewritten by
  the server.
- A sync retry with the same id but different content is a **409 conflict**, not a silent no-op.
  Compare `content_hash`.
- Ledger envelopes are never rejected for business reasons — they are facts the shopkeeper
  recorded. They are rejected only for authorization or schema failure, and then they go to a
  visible quarantine list, never silently dropped.
- Negative stock is allowed and flagged. Unknown cost basis makes profit *unavailable* for those
  lines and reduces the reported coverage percentage. It never defaults to zero cost.
- Blocked voice intents (revenue, profit, void, credit-limit, user management) are *recognised and
  then refused with an explanation*. Do not let them fall through to "didn't understand".

## Commands

`backend/Makefile` is written for GNU Make 3.82. On the Windows development machine
Make is installed as `mingw32-make`, so use that name there and `make` elsewhere.

Every target runs through `backend/.venv`, not whatever `python` is first on PATH. The
pins in `pyproject.toml` are the versions the money paths were tested against; create
the environment with `make venv` (Python 3.12 — `psycopg[binary]==3.2.3` has no wheels
for 3.14).

```bash
cd backend
make venv            # create .venv and install the pinned deps (first time only)
make db-reset        # DESTRUCTIVE: drop, recreate, bootstrap role, migrate (dev only)
make migrate         # alembic upgrade head
make revision M="…"  # autogenerate a migration
make test            # full suite (154 tests collected)
make test-isolation  # the Milestone 2 gate on its own
make lint            # ruff
make run             # uvicorn on :8000, /docs for the API
make app-test        # flutter test, from ../app

# Planned, not yet real — add here in the same commit that creates them:
# make policy-gen      (Milestone 5: regenerate Python + Dart policy from
#                       policy/permissions.yaml)
# make policy-parity   (Milestone 5: assert server and device enforcement agree)
```

Tests need a running PostgreSQL 14+ and create their own database. They use real
migrations, not `create_all`. `BAHI_TEST_DATABASE_URL` is the single source of truth for
where that server is — host, port and user for the `psql` call are parsed back out of
it, because stating the port twice is what made the suite unrunnable once already.
`scripts/bootstrap_db.sql` must run through real `psql` (it uses `\if` and `:'var'`),
which `db/pgtools.py` locates via `BAHI_PSQL`, then PATH, then the standard Windows
install path. A server using password authentication needs a libpq `pgpass.conf`, or a
password in the URL.

**The Flutter toolchain is installed and working.** Flutter 3.50.1 / Dart 3.14.0 at
`C:\flutter`, deliberately outside OneDrive. `storage.googleapis.com`, `dl.google.com`,
`pub.dev` and Google's Maven mirror are all reachable now, so the blocker recorded for
Milestone 2 no longer applies. Analytics are disabled (`flutter --disable-analytics`).

`flutter test` needs no Android SDK, which is why the Milestone 3 durability gate is a
Dart test rather than an on-device one. **The Android SDK is not installed**, so no APK
can be built yet — see `docs/PROGRESS.md`.

## How to work here

- Plan each milestone, then wait for approval before writing code.
- Inspect existing code before asking questions. Do not rewrite working modules.
- Decisions about money, permissions, personal data, paid services or anything hard to reverse
  go to the owner of this project, not to your own judgement. Everything else: choose, then
  record it in `docs/DECISIONS.md` with the reason.
- Keep `docs/PROGRESS.md` current so the next session can continue without re-reading everything.
- End each milestone with a short report: what works, tests run with real results, what does not
  work, what you need.
