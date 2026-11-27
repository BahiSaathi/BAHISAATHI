-- Cluster-level setup. Run once by a superuser, before the first migration.
-- Role creation is not a migration: migrations run per-database, roles are per-cluster,
-- and an app that can create its own roles can grant itself anything.
--
--   psql -v app_password="'<secret>'" -f scripts/bootstrap_db.sql
--
-- CLAUDE.md rule 8: the application role must not be superuser and must not have
-- BYPASSRLS. tests/test_isolation.py asserts both, because a role accidentally created
-- with BYPASSRLS makes every row-level policy in the system a no-op while every test
-- that only goes through the API still passes.

\set ON_ERROR_STOP on

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'bahisaathi_app') THEN
    CREATE ROLE bahisaathi_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE
      NOINHERIT NOREPLICATION NOBYPASSRLS;
  ELSE
    ALTER ROLE bahisaathi_app NOSUPERUSER NOCREATEDB NOCREATEROLE
      NOREPLICATION NOBYPASSRLS;
  END IF;
END
$$;

-- Password is passed in rather than written here, so this file carries no secret:
--   psql -v app_password=<secret> -f scripts/bootstrap_db.sql
-- `:'app_password'` is psql's literal-quoting form. Note that psql does NOT substitute
-- variables inside dollar-quoted blocks, so this cannot be done from inside a DO.
\if :{?app_password}
ALTER ROLE bahisaathi_app PASSWORD :'app_password';
\endif

GRANT CONNECT ON DATABASE bahisaathi TO bahisaathi_app;
GRANT USAGE ON SCHEMA public TO bahisaathi_app;

-- The app role must not own or alter tables: owners are exempt from their own RLS
-- policies unless FORCE is set, and relying on FORCE alone is one ALTER away from
-- silent exposure. Ownership stays with the migration role.
REVOKE CREATE ON SCHEMA public FROM bahisaathi_app;
