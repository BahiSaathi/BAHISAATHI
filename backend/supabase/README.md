# Supabase SQL

Two files, run in order. Both are safe to re-run.

| File | What it is | Hand-edit? |
|---|---|---|
| `00_bootstrap.sql` | schema, application role, grants, API-role lockout | **Yes — one line**: the role password |
| `01_schema.sql` | every table, index, sequence, RLS policy and grant | **No — generated** |

## Order matters

`00_bootstrap.sql` must run first, for two reasons that both produce confusing errors
if you skip it:

1. `01_schema.sql` creates `bahi.alembic_version` as its first statement, so the `bahi`
   schema has to exist.
2. All 28 `CREATE POLICY … TO bahisaathi_app` statements name the application role. A
   policy that names a role which does not exist fails with
   `role "bahisaathi_app" does not exist` — it does not skip or warn.

## Running it

**In the Supabase SQL editor:** open `00_bootstrap.sql`, replace
`CHANGE_ME_APP_PASSWORD` with the password you want the application role to have, run
it, then run `01_schema.sql` unchanged. Put the same password in `backend/.env` as the
password inside `BAHI_APP_DATABASE_URL`.

**Locally:** `make db-reset` does both, substituting the password from
`BAHI_APP_DATABASE_URL` so it is never written to disk.

## `01_schema.sql` is generated — do not edit it

It is emitted from the Alembic migrations by `make supabase-sql`
(`alembic upgrade head --sql`, which opens no database connection). The migrations are
the single source of truth; this file is a build artifact.

Editing it by hand recreates exactly the bug this arrangement exists to prevent: the
schema would then be defined in two places with nothing checking that they agree. The
test harness applies the *migrations*, so a hand-edit here would be a change that no
test ever runs.

To change the schema: write a migration, then `make supabase-sql`, then commit both.

## Why a `bahi` schema instead of `public`

Supabase serves `public` over the internet through PostgREST, and the `service_role`
key holds `BYPASSRLS`. A schema that is not in PostgREST's exposed list is not
reachable over HTTP at all.

This matters most for `phone_directory` and `otp_request`, which deliberately have **no
row-level security**: sign-in has to resolve a phone number to a shop before any tenant
is known. That is sound when the only way in is a database role with explicit grants.
In `public` on Supabase it would be a published phone index.

`00_bootstrap.sql` additionally revokes everything from `anon`, `authenticated` and
`service_role`, including `ALTER DEFAULT PRIVILEGES` so that tables added by future
migrations are also unreachable. `BYPASSRLS` bypasses policies, not privileges.

## Connecting

This machine has no IPv6, and Supabase direct connections
(`db.<ref>.supabase.co:5432`) are IPv6-only without the paid IPv4 add-on. Use the
**shared pooler**, which is IPv4 on every plan:

```
host: aws-<n>-<region>.pooler.supabase.com
user: bahisaathi_app.<project-ref>     <- the pooler needs the project ref on the username
port: 5432   session mode      -> migrations (DDL, advisory locks across statements)
port: 6543   transaction mode  -> the running app
```

Transaction mode does not support prepared statements, so `db/session.py` sets
`prepare_threshold=None`. Without it the app fails almost immediately rather than
rarely: the tenancy `set_config` call and the audit advisory lock run on every request.
