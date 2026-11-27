"""Test fixtures.

Tests run against a real PostgreSQL with real migrations. There is no SQLite stand-in
and no mocked database: the behaviour under test here *is* PostgreSQL's row-level
security, so a substitute would prove nothing.
"""

from __future__ import annotations

import os
import subprocess
import uuid
from collections.abc import Iterator

import pytest
from sqlalchemy import text
from sqlalchemy.orm import Session, sessionmaker

# These two URLs are the single source of truth for how to reach the test server.
# Host, port, user and password for the `psql` call below are parsed back out of
# ADMIN_URL rather than written out a second time: stating the port in two places is
# how this harness came to expect 5433 while the server actually listened on 5432,
# which made the suite unrunnable without anyone noticing.
ADMIN_URL = os.environ.get(
    "BAHI_TEST_DATABASE_URL", "postgresql+psycopg://postgres@127.0.0.1:5432/bahisaathi_test"
)
APP_URL = os.environ.get(
    "BAHI_TEST_APP_DATABASE_URL",
    "postgresql+psycopg://bahisaathi_app:app@127.0.0.1:5432/bahisaathi_test",
)

os.environ["BAHI_ENVIRONMENT"] = "test"
os.environ["BAHI_DATABASE_URL"] = ADMIN_URL
os.environ["BAHI_APP_DATABASE_URL"] = APP_URL
os.environ["BAHI_OTP_SENDER"] = "recording"
os.environ["BAHI_JWT_SECRET"] = "test-secret-not-used-in-production"


# Phone numbers now come from tests/factories (CLAUDE.md rule 13), which keeps the
# one process-wide counter the session-long test database requires.


def _server_url() -> str:
    return ADMIN_URL.rsplit("/", 1)[0] + "/postgres"


@pytest.fixture(scope="session", autouse=True)
def database() -> Iterator[None]:
    """Create the test database, migrate it, and drop it afterwards."""
    from sqlalchemy import create_engine

    from bahisaathi.db.pgtools import conn_parts, libpq_env, psql_binary

    db_name = ADMIN_URL.rsplit("/", 1)[1]
    admin = create_engine(_server_url(), isolation_level="AUTOCOMMIT", future=True)
    with admin.connect() as conn:
        conn.execute(text(f'DROP DATABASE IF EXISTS "{db_name}" WITH (FORCE)'))
        conn.execute(text(f'CREATE DATABASE "{db_name}"'))
    admin.dispose()

    conn = conn_parts(ADMIN_URL)
    env = libpq_env(conn, {**os.environ, "PYTHONPATH": "src"})

    # Roles are cluster-level, so bootstrap_db.sql runs per test database for its
    # grants and the REVOKE CREATE; the role itself already exists.
    bootstrap = subprocess.run(
        [
            psql_binary(),
            "-h",
            conn.host,
            "-p",
            conn.port,
            "-U",
            conn.user,
            "-d",
            db_name,
            "-v",
            "app_password=app",
            "-q",
            "-v",
            "ON_ERROR_STOP=1",
            "-f",
            "scripts/bootstrap_db.sql",
        ],
        check=False,
        env=env,
        capture_output=True,
        text=True,
    )
    if bootstrap.returncode != 0:
        # check=True would raise CalledProcessError with the reason buried in a
        # captured stream nobody prints, which is how "the tests just fail" happens.
        raise RuntimeError(
            "scripts/bootstrap_db.sql failed "
            f"(psql exit {bootstrap.returncode}, host {conn.host}:{conn.port} "
            f"as {conn.user}):\n"
            f"{bootstrap.stdout}\n{bootstrap.stderr}"
        )
    result = subprocess.run(
        ["alembic", "upgrade", "head"], env=env, capture_output=True, text=True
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
