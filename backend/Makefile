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

.PHONY: help venv db-reset migrate revision test test-isolation lint run app-test

help:
	@echo 'Targets:'
	@echo '  venv            create .venv and install pinned deps (incl. dev extras)'
	@echo '  migrate         alembic upgrade head'
	@echo '  revision M="…"  autogenerate a migration'
	@echo '  db-reset        DESTRUCTIVE: drop, recreate, bootstrap role, migrate (dev only)'
	@echo '  test            full suite against a real PostgreSQL'
	@echo '  test-isolation  the Milestone 2 tenant-isolation gate on its own'
	@echo '  lint            ruff'
	@echo '  run             uvicorn on :8000, /docs for the API'
	@echo '  app-test        flutter test (the app, from ../app)'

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

test:
	$(PYTEST)

test-isolation:
	$(PYTEST) tests/test_isolation.py -v

lint:
	$(RUFF) check .

run:
	PYTHONPATH=src $(PY) -m uvicorn bahisaathi.main:app --reload --port 8000

# The app lives beside the backend, not inside it.
app-test:
	cd ../app && flutter test
