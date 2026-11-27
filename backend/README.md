# BahiSaathi backend

Milestone 2. FastAPI + PostgreSQL, modular monolith. See `../CLAUDE.md` for the
non-negotiable rules and `../docs/ARCHITECTURE.md` for the design.

## Running it

Needs PostgreSQL 14+ and Python 3.12+.

```bash
python -m venv .venv && source .venv/bin/activate
pip install -e ".[dev]"

cp .env.example .env     # then fill in the CHANGE_ME values

make db-reset            # creates the database, the app role, and migrates
make test                # 153 tests
make run                 # http://127.0.0.1:8000/docs
```

`make db-reset` is destructive and development-only.

## Layout

```
src/bahisaathi/
  core/        money, quantity, uuid7, security, errors   — pure, no I/O
  db/          declarative base, engines, tenant session
  tenancy/     shop, users, devices, provisioning, bootstrap
  auth/        OTP, sign-in, device binding, refresh rotation, PIN
  audit/       append-only hash-chained audit log
  sync/        change_log and sync_envelope (tables only until Milestone 3)
  api/         dependencies, schemas, routers
alembic/       migrations
scripts/       bootstrap_db.sql — role and grants, run once per database
tests/         money, quantity, isolation, auth, api
```

Module rule: a module imports `core` and its own package. Cross-module calls go through
that module's public service functions, never into another module's tables.

## The two engines

`admin_engine` is the migration owner and is used by Alembic and test setup only.
`app_engine` is `bahisaathi_app` — not superuser, no `BYPASSRLS`, does not own the
tables. Every request uses the second one, so isolation does not depend on the
application remembering to filter by tenant.

Each request runs `SET LOCAL app.tenant_id` inside its transaction. `LOCAL` matters:
the setting dies with the transaction, so a pooled connection cannot carry one shop's
tenant into the next request.

## Testing

Tests run against a real PostgreSQL with the real migrations. No SQLite stand-in and no
mocked database — the behaviour under test is PostgreSQL's row-level security, so a
substitute would prove nothing.

`make test-isolation` runs the Milestone 2 gate on its own. Those tests attack
isolation as the application database role with raw SQL and no tenant filter, which is
what a buggy query or an injection would do. Testing only through the API would prove
that today's handlers filter correctly, not that the system is safe.

## What is not finished

- **SMS delivery.** `BAHI_OTP_SENDER=console` logs the code and sends nothing; it is
  refused in production. A real provider needs credentials and DLT registration, which
  is an open decision (D2 in `../docs/RISKS.md`). Any other sender name returns
  `SMS_NOT_CONFIGURED` as a 503 rather than appearing to succeed.
- **`POST /v1/shops` is unauthenticated.** It creates the first account, so it cannot
  require one. Milestone 9 puts it behind an invite code or an operator action.
- **Device revocation is owner-gated but not yet PIN-gated.** The re-auth stamp works;
  the screens that set it arrive in Milestone 5.
- **No ledger, customers, products or sync endpoints.** Milestone 3 onwards.
