-- BahiSaathi — one-time bootstrap. Run this BEFORE 01_schema.sql.
--
-- Safe to re-run: every statement is idempotent. Re-running does NOT rotate the
-- password of a role that already exists -- that needs a separate ALTER ROLE.
--
-- WHAT TO EDIT: exactly one thing, the `new_password` line inside section 1 below.
-- Use the same value in backend/.env as BAHI_APP_DATABASE_URL's password. Running
-- this file with that line unedited raises an exception before anything is created,
-- including the schema in section 2.
-- Do not commit the edited file.
--
-- WHY A SEPARATE SCHEMA, not `public`:
--   Supabase serves `public` over the internet through PostgREST, and the
--   `service_role` key carries BYPASSRLS. Two of our tables -- phone_directory and
--   otp_request -- deliberately have NO row-level security, because sign-in has to
--   resolve a phone number to a shop before any tenant is known. In `public` those
--   two would be a published phone index. A schema that is not in PostgREST's
--   exposed list is not reachable over HTTP at all.
--
-- WHY REVOKE AS WELL AS a private schema:
--   BYPASSRLS bypasses policies, not privileges. Removing the privilege is what
--   actually stops a leaked service_role key from reading every shop's ledger.
--   Defence in depth: the schema is unexposed AND the API roles hold nothing on it.

-- ---------------------------------------------------------------------------
-- 1. The application role, guarded. This runs FIRST, before the schema or
--    anything else -- with the password placeholder unedited, this must be the
--    only thing that happens: an exception, and no database object created at all.
--
--    NOSUPERUSER / NOCREATEDB / NOCREATEROLE / NOBYPASSRLS / NOREPLICATION are the
--    defaults for a new role and are therefore NOT stated on CREATE: on a managed
--    instance you are not a superuser, and only a superuser may set those attributes
--    explicitly, even redundantly. Omitting them on creation yields exactly the same
--    role and is permitted.
--
--    Two guards run before anything is created or touched, in this order:
--
--    a) Refuse to run with the password placeholder still in place. Nothing here
--       stops this file being pasted into the Supabase SQL editor unedited -- the
--       Python path (db/pgtools.py:apply_bootstrap) substitutes the real password
--       before psql ever sees this text, but that substitution is not available on
--       the manual path, and a role with the literal, publicly-documented placeholder
--       password is a real credential, not a placeholder, the moment anyone actually
--       runs it unedited. `format(..., %L, ...)` below also quotes the password
--       safely, so a stray `'` in whatever is typed here cannot break the statement.
--
--       The comparison is deliberately NOT a second literal copy of the placeholder
--       text: `apply_bootstrap()` does a global, non-SQL-aware `str.replace()` of
--       that exact substring over this whole file before psql ever sees it. A second
--       copy here would be replaced too, making this compare the substituted
--       password against itself -- always true, so the guard would wrongly fire on
--       every correctly-substituted run and this file could never be bootstrapped
--       by Python at all. Splitting it with `||` means the literal substring Python
--       replaces appears exactly once in this whole file, on the line below, and
--       nowhere else -- so this comparison is untouched by that replace and still
--       correctly means "is the line below still unedited".
--
--    b) If `bahisaathi_app` already exists, assert it is still unprivileged rather
--       than silently trusting that it is. A role created by this file never has
--       SUPERUSER or BYPASSRLS, but nothing stops one being created by hand (the
--       Supabase dashboard, say) and this script re-run against it later -- the old
--       `IF NOT EXISTS` guard would then skip past that silently. This is a read-only
--       check, not an ALTER: fixing a misconfigured role by force would need the same
--       superuser privilege Supabase's connecting role does not have, and would also
--       paper over a privilege escalation that deserves a human looking at it, not an
--       automatic, silent correction.
--
--    tests/test_isolation.py independently re-asserts the same thing against a live
--    connection, rather than trusting this file alone.
-- ---------------------------------------------------------------------------
DO $bootstrap$
DECLARE
  new_password text := 'CHANGE_ME_APP_PASSWORD';  -- <- edit this line, nowhere else
BEGIN
  IF new_password = 'CHANGE_ME' || '_APP_PASSWORD' THEN
    RAISE EXCEPTION
      'Edit backend/supabase/00_bootstrap.sql: the new_password line in section 1 '
      'still has its placeholder value. Replace it with a real password first.';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'bahisaathi_app') THEN
    EXECUTE format('CREATE ROLE bahisaathi_app LOGIN NOINHERIT PASSWORD %L', new_password);
  ELSIF EXISTS (
    SELECT 1 FROM pg_roles
    WHERE rolname = 'bahisaathi_app' AND (rolsuper OR rolbypassrls)
  ) THEN
    RAISE EXCEPTION
      'bahisaathi_app already exists with SUPERUSER or BYPASSRLS set. Stop and '
      'investigate -- this script will not silently continue past that.';
  END IF;
END
$bootstrap$;

-- ---------------------------------------------------------------------------
-- 2. The schema.
--    It must exist before Alembic runs: Alembic creates its version table in this
--    schema before applying the first migration. Comes after section 1 so that an
--    unedited password placeholder raises before even the schema is created.
-- ---------------------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS bahi;

-- ---------------------------------------------------------------------------
-- 3. What the application role may do.
--
--    USAGE only. It may not create objects: ownership stays with the migration role,
--    so FORCE ROW LEVEL SECURITY is enforceable and the app cannot create a table
--    that escapes RLS. Per-table grants are issued by the migrations, not here, so
--    append-only tables can be granted SELECT, INSERT and nothing more.
-- ---------------------------------------------------------------------------
GRANT USAGE ON SCHEMA bahi TO bahisaathi_app;
REVOKE CREATE ON SCHEMA bahi FROM bahisaathi_app;
REVOKE CREATE ON SCHEMA bahi FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 4. Lock the Supabase API roles out of this schema.
--
--    Guarded by a pg_roles check so the same file also runs against a plain
--    PostgreSQL, where these three roles do not exist.
--
--    The ALTER DEFAULT PRIVILEGES lines matter more than the REVOKEs: they apply to
--    tables that do not exist yet, which is every table a future migration adds.
--    Without them, a later migration could quietly create a reachable table.
-- ---------------------------------------------------------------------------
DO $lockout$
DECLARE
  api_role text;
BEGIN
  FOREACH api_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role']
  LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = api_role) THEN
      EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA bahi FROM %I', api_role);
      EXECUTE format('REVOKE ALL ON ALL SEQUENCES IN SCHEMA bahi FROM %I', api_role);
      EXECUTE format('REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bahi FROM %I', api_role);
      EXECUTE format('REVOKE ALL ON SCHEMA bahi FROM %I', api_role);

      EXECUTE format(
        'ALTER DEFAULT PRIVILEGES IN SCHEMA bahi REVOKE ALL ON TABLES FROM %I',
        api_role);
      EXECUTE format(
        'ALTER DEFAULT PRIVILEGES IN SCHEMA bahi REVOKE ALL ON SEQUENCES FROM %I',
        api_role);
      EXECUTE format(
        'ALTER DEFAULT PRIVILEGES IN SCHEMA bahi REVOKE ALL ON FUNCTIONS FROM %I',
        api_role);
    END IF;
  END LOOP;
END
$lockout$;
