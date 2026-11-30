# BahiSaathi backend tasks.
#
# GNU Make 3.82 compatible: no 'make 4' features, because the Make available on the
# development Windows machine is mingw32-make 3.82. Invoke it as `mingw32-make test`
# there, `make test` on Linux/macOS/WSL.
#
# Every target runs through the project virtualenv rather than whatever `python` is
# first on PATH. The global interpreter on a developer machine drifts from the pins
# in pyproject.toml, and a money path tested against different library versions than
# it ships with has not really been tested.

SHELL := /bin/sh

# Windows venvs put executables in Scripts/, POSIX in bin/.
ifeq ($(wildcard .venv/Scripts/python.exe),)
PY := .venv/bin/python
else
PY := .venv/Scripts/python.exe
endif

# Run tools as modules so the venv's own copy is used, never a stray shim on PATH.
PYTEST := $(PY) -m pytest
RUFF   := $(PY) -m ruff
ALEMBIC := $(PY) -m alembic

.PHONY: help venv db-reset migrate revision test test-integration test-isolation lint run app-test supabase-start supabase-stop supabase-sql

help:
	@echo 'Targets:'
	@echo '  venv             create .venv and install pinned deps (incl. dev extras)'
	@echo '  migrate          alembic upgrade head'
	@echo '  revision M="…"   autogenerate a migration'
	@echo '  db-reset         DESTRUCTIVE: drop, recreate, bootstrap role, migrate (dev only)'
	@echo '  test             offline suite only -- no database, no flags needed'
	@echo '  test-integration DESTRUCTIVE: full suite incl. a real PostgreSQL -- see below'
	@echo '  test-isolation   the Milestone 2 tenant-isolation gate on its own (DESTRUCTIVE)'
	@echo '  lint             ruff'
	@echo '  run              uvicorn on :8000, /docs for the API'
	@echo '  app-test         flutter test (the app, from ../app)'
	@echo '  supabase-start   start local Supabase (needs Docker running)'
	@echo '  supabase-stop    stop local Supabase'
	@echo '  supabase-sql     regenerate supabase/01_schema.sql from the migrations'
	@echo ''
	@echo 'test-integration and test-isolation need, set in your own shell first:'
	@echo '  BAHI_TEST_DATABASE_URL, BAHI_TEST_APP_DATABASE_URL  (no default -- must point'
	@echo '                                                       at a local database)'
	@echo '  BAHI_ALLOW_TEST_DB_RESET=1  (confirms you want it dropped and recreated)'

venv:
	python -m venv .venv || py -3.12 -m venv .venv
	$(PY) -m pip install --upgrade pip
	$(PY) -m pip install -e ".[dev]"

migrate:
	PYTHONPATH=src $(ALEMBIC) upgrade head

# Usage: make revision M="add ledger tables"
revision:
	@test -n "$(M)" || { echo 'error: M is required, e.g. make revision M="add ledger tables"'; exit 1; }
	PYTHONPATH=src $(ALEMBIC) revision --autogenerate -m "$(M)"

# DESTRUCTIVE. Refuses to run in production, mirroring
# Settings.assert_production_safe(): a 'drop the database' target is exactly the
# thing that must not be one mistyped environment variable away from the real data.
db-reset:
	@test "$(BAHI_ENVIRONMENT)" != "production" || { echo 'refusing: BAHI_ENVIRONMENT=production'; exit 1; }
	$(PY) scripts/db_reset.py
	$(MAKE) migrate

# Offline only: test_money.py, test_quantity.py, test_pgtools.py. No flags, no
# environment variables, no database -- tests/conftest.py skips everything marked
# 'db' unless --run-db-tests is also given.
test:
	$(PYTEST)

# DESTRUCTIVE against whatever BAHI_TEST_DATABASE_URL points at. Needs
# BAHI_TEST_DATABASE_URL, BAHI_TEST_APP_DATABASE_URL and BAHI_ALLOW_TEST_DB_RESET=1 set
# in the environment first -- see `make help`. tests/conftest.py refuses to run
# against anything it does not recognise as local, with no override.
test-integration:
	$(PYTEST) --run-db-tests

test-isolation:
	$(PYTEST) tests/test_isolation.py -v --run-db-tests

lint:
	$(RUFF) check .

# --ws-max-size: a voice audio frame is at most 16,000 bytes (500 ms of PCM16), so a
# WebSocket message far bigger than that is refused by uvicorn before the app sees it.
run:
	PYTHONPATH=src $(PY) -m uvicorn bahisaathi.main:app --reload --port 8000 --ws-max-size 65536

# The app lives beside the backend, not inside it.
app-test:
	cd ../app && flutter test

# --- Supabase ---------------------------------------------------------------

# Local Supabase for tests. Needs Docker running. Serves Postgres on 54322 with a
# known password, which is why the suite does not need a credential from anybody.
supabase-start:
	cd .. && npx --yes supabase start

supabase-stop:
	cd .. && npx --yes supabase stop

# supabase/01_schema.sql is GENERATED. The migrations are the source of truth; this
# target exists so the file cannot be hand-edited into disagreeing with them.
#
# The URL is a placeholder: --sql is offline mode and opens no connection, but
# alembic/env.py constructs Settings, so the variable has to be set to something.
supabase-sql:
	BAHI_DATABASE_URL=postgresql+psycopg://offline@localhost/offline PYTHONPATH=src $(ALEMBIC) upgrade head --sql > supabase/01_schema.sql
	@echo 'regenerated supabase/01_schema.sql -- review the diff before committing'
