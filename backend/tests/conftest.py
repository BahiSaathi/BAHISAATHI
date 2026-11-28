"""Test fixtures.

Tests run against a real PostgreSQL with real migrations. There is no SQLite stand-in
and no mocked database: the behaviour under test here *is* PostgreSQL's row-level
security, so a substitute would prove nothing.

Two kinds of test live here, deliberately kept apart rather than behind one blanket
autouse fixture:

* **Offline** (test_money.py, test_quantity.py, test_pgtools.py): plain functions,
  never touch a database, run under a bare `pytest` with no flags and no environment
  set up.
* **Database integration** (test_isolation.py, test_auth.py, test_api.py): declare
  `pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]` at module level,
  so the `database` fixture (below) applies only to them -- never globally, and never
  just because pytest happened to collect the file.

A plain `pytest` run skips every `db`-marked test before any of its fixtures,
including `database`, are ever set up (see `pytest_collection_modifyitems` below):
nothing module-level in this file opens a connection either, so the offline suite is
exactly that -- offline.
"""

from __future__ import annotations

import os
import subprocess
import sys
import uuid
from collections.abc import Iterator

import pytest
from sqlalchemy import text
from sqlalchemy.orm import Session, sessionmaker

# These two URLs are the single source of truth for how to reach the test server. Host,
# port, user and password for the `psql` call in the `database` fixture are parsed back
# out of ADMIN_URL rather than written out a second time: stating the port in two places
# is how this harness once came to expect 5433 while the server actually listened on
# 5432, which made the suite unrunnable without anyone noticing.
#
# Deliberately no default: a database integration test destroys and recreates whatever
# database this points at, every run. A hardcoded fallback is exactly the kind of thing
# that is right for a long time and then, one day, is pointed at something real. Tests
# are never pointed at a hosted project regardless -- `is_local_host()` in the
# `database` fixture refuses anything it does not recognise as local, with no override.
ADMIN_URL = os.environ.get("BAHI_TEST_DATABASE_URL")
APP_URL = os.environ.get("BAHI_TEST_APP_DATABASE_URL")

os.environ["BAHI_ENVIRONMENT"] = "test"
# Only set these when a real test database was actually configured. The offline suite
# runs through this same conftest.py and must not have its environment pointed at a
# database URL that may not even be set -- and when BAHI_TEST_DATABASE_URL genuinely
# is unset, there is nothing meaningful to assign here anyway.
if ADMIN_URL:
    os.environ["BAHI_DATABASE_URL"] = ADMIN_URL
if APP_URL:
    os.environ["BAHI_APP_DATABASE_URL"] = APP_URL
os.environ["BAHI_OTP_SENDER"] = "recording"
os.environ["BAHI_JWT_SECRET"] = "test-secret-not-used-in-production"


# Phone numbers now come from tests/factories (CLAUDE.md rule 13), which keeps the
# one process-wide counter the session-long test database requires.


def pytest_addoption(parser: pytest.Parser) -> None:
    parser.addoption(
        "--run-db-tests",
        action="store_true",
        default=False,
        help=(
            "Run tests marked 'db' (test_isolation.py, test_auth.py, test_api.py) "
            "against a real PostgreSQL. Without this flag (or BAHI_RUN_DB_TESTS=1), "
            "those tests are skipped and plain `pytest` never opens a database "
            "connection at all."
        ),
    )


def _db_tests_requested(config: pytest.Config) -> bool:
    return bool(config.getoption("--run-db-tests")) or os.environ.get(
        "BAHI_RUN_DB_TESTS"
    ) == "1"


def pytest_collection_modifyitems(
    config: pytest.Config, items: list[pytest.Item]
) -> None:
    """Skip every `db`-marked test unless explicitly opted into.

    This is what makes `database` effectively opt-in despite being requested via
    `pytest.mark.usefixtures` in the three modules that need it: a skipped test's
    fixtures -- including session-scoped ones -- are never set up at all, so the
    `database` fixture's own body (and the connection it would open) is unreachable
    from a plain `pytest` invocation.
    """
    if _db_tests_requested(config):
        return
    skip_db = pytest.mark.skip(
        reason="needs a real database; pass --run-db-tests or set BAHI_RUN_DB_TESTS=1"
    )
    for item in items:
        if "db" in item.keywords:
            item.add_marker(skip_db)


def _server_url() -> str:
    assert ADMIN_URL is not None  # only called after the fixture's own guard below
    return ADMIN_URL.rsplit("/", 1)[0] + "/postgres"


@pytest.fixture(scope="session")
def database() -> Iterator[None]:
    """Create the test database, migrate it, and drop it afterwards.

    Never autouse. Applied only to the modules that declare
    `pytestmark = [pytest.mark.usefixtures("database")]` -- test_isolation.py,
    test_auth.py, test_api.py -- so requesting it at all already means a `db`-marked
    test was selected to run, which itself required `--run-db-tests` /
    `BAHI_RUN_DB_TESTS=1` (`pytest_collection_modifyitems`, above). Three more,
    independent gates below, mirroring the defence-in-depth already built for
    `scripts/db_reset.py` and `db/pgtools.py:apply_bootstrap()`:

    1. `BAHI_TEST_DATABASE_URL` (and `BAHI_TEST_APP_DATABASE_URL`) must be set
       explicitly -- no default, so opting in to the db suite with nothing else
       configured fails with a clear message instead of guessing an address.
    2. `is_local_host()` must recognise the configured host, with **no override
       flag** at all. `scripts/db_reset.py` and `apply_bootstrap()` each allow a
       deliberate, explicit override for a real remote reset; an automated test run
       has no legitimate reason to ever do that, so this gate does not offer one.
    3. `BAHI_ALLOW_TEST_DB_RESET=1` must be set before the actual
       `DROP DATABASE`/`CREATE DATABASE` sequence runs -- a separate opt-in from
       `--run-db-tests`, so asking for the db suite to run is not, by itself,
       permission to destroy whatever `BAHI_TEST_DATABASE_URL` happens to point at.
    """
    from sqlalchemy import create_engine

    from bahisaathi.db.pgtools import apply_bootstrap, conn_parts, is_local_host, libpq_env

    if not ADMIN_URL or not APP_URL:
        raise RuntimeError(
            "database integration tests need BAHI_TEST_DATABASE_URL and "
            "BAHI_TEST_APP_DATABASE_URL set explicitly -- there is no default. "
            "(This fixture only runs because a 'db'-marked test was selected via "
            "--run-db-tests or BAHI_RUN_DB_TESTS=1.)"
        )

    admin_parts = conn_parts(ADMIN_URL)
    app_parts = conn_parts(APP_URL)
    if not is_local_host(admin_parts.host) or not is_local_host(app_parts.host):
        raise RuntimeError(
            "refusing: BAHI_TEST_DATABASE_URL/BAHI_TEST_APP_DATABASE_URL point at "
            f"{admin_parts.host!r}/{app_parts.host!r}, which is not recognised as a "
            "local development host. Database integration tests only ever run "
            "against local infrastructure -- there is no override flag for this "
            "check. If this host genuinely is local, add it to BAHI_LOCAL_DB_HOSTS."
        )

    if os.environ.get("BAHI_ALLOW_TEST_DB_RESET") != "1":
        raise RuntimeError(
            "refusing: this fixture is about to DROP DATABASE and CREATE DATABASE "
            f"on {admin_parts.host}:{admin_parts.port}. Set BAHI_ALLOW_TEST_DB_RESET=1 "
            "to confirm that is really what you want."
        )

    db_name = ADMIN_URL.rsplit("/", 1)[1]
    admin = create_engine(_server_url(), isolation_level="AUTOCOMMIT", future=True)
    with admin.connect() as conn:
        conn.execute(text(f'DROP DATABASE IF EXISTS "{db_name}" WITH (FORCE)'))
        conn.execute(text(f'CREATE DATABASE "{db_name}"'))
    admin.dispose()

    env = libpq_env(admin_parts, {**os.environ, "PYTHONPATH": "src"})

    # Schema, role and grants. The same helper `scripts/db_reset.py` uses, so a
    # developer's database and a test database are built by identical code.
    apply_bootstrap(admin_parts, app_parts.password or "app")

    # `sys.executable -m alembic`, not a bare "alembic": a bare name resolves from
    # PATH, and PATH's first alembic is whichever Python installed one last -- on the
    # Windows development machine that is a different interpreter with no psycopg, so
    # every database test died at fixture setup with ModuleNotFoundError. The Makefile
    # runs pytest through .venv, but that does not put .venv/Scripts on PATH for a
    # subprocess, so the migration step escaped the venv the suite had been careful to
    # stay inside.
    result = subprocess.run(
        [sys.executable, "-m", "alembic", "upgrade", "head"],
        env=env,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise RuntimeError(f"migrations failed:\n{result.stdout}\n{result.stderr}")

    yield

    admin = create_engine(_server_url(), isolation_level="AUTOCOMMIT", future=True)
    with admin.connect() as conn:
        conn.execute(text(f'DROP DATABASE IF EXISTS "{db_name}" WITH (FORCE)'))
    admin.dispose()


@pytest.fixture
def settings():
    from bahisaathi.config import get_settings

    get_settings.cache_clear()
    return get_settings()


@pytest.fixture
def admin_session() -> Iterator[Session]:
    """Owner-role session. Setup and verification only — never the code under test."""
    from sqlalchemy import create_engine

    engine = create_engine(ADMIN_URL, future=True)
    maker = sessionmaker(bind=engine, expire_on_commit=False, future=True)
    session = maker()
    try:
        yield session
        session.commit()
    finally:
        session.close()
        engine.dispose()


@pytest.fixture(autouse=True)
def _reset_engines() -> Iterator[None]:
    """Drop cached engines so each test picks up the test URLs."""
    from bahisaathi.config import get_settings
    from bahisaathi.db import session as db_session

    get_settings.cache_clear()
    db_session.admin_engine.cache_clear()
    db_session.app_engine.cache_clear()
    yield
    db_session.app_engine.cache_clear()
    db_session.admin_engine.cache_clear()


@pytest.fixture
def make_shop(settings):
    """Provision a shop with an owner. Returns (tenant_id, owner_user_id, phone).

    Phone numbers come from a module-level counter, not a per-test one: the test
    database lives for the whole session, so a counter that restarted each test would
    collide with shops an earlier test created.
    """
    from bahisaathi.db.session import system_session
    from bahisaathi.tenancy import service as shop_service
    from tests.factories import next_phone

    def _make(name: str = "Test Kirana") -> tuple[uuid.UUID, uuid.UUID, str]:
        phone = next_phone()
        with system_session() as db:
            created = shop_service.create_shop_with_owner(
                db, settings, shop_name=name, owner_phone=phone, owner_name="Owner"
            )
        return created.tenant_id, created.owner_user_id, phone

    return _make


@pytest.fixture
def device_keypair():
    """A P-256 keypair standing in for one held in the Android Keystore."""
    from tests.factories import generate_keypair

    return generate_keypair


@pytest.fixture
def otp_sender():
    """The recording sender the HTTP tests read codes from."""
    from bahisaathi.auth.otp import RecordingOtpSender

    return RecordingOtpSender()


@pytest.fixture
def client(otp_sender):
    """TestClient with the OTP sender overridden.

    Overriding the dependency is how a test learns the code. The alternative would be
    recovering it from its PBKDF2 hash, or storing it in a recoverable form — the
    first is impractical and the second would weaken production to suit a test.
    """
    from fastapi.testclient import TestClient

    from bahisaathi.api.deps import get_otp_sender
    from bahisaathi.main import app

    app.dependency_overrides[get_otp_sender] = lambda: otp_sender
    try:
        with TestClient(app) as test_client:
            yield test_client
    finally:
        app.dependency_overrides.clear()
