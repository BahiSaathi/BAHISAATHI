"""Test fixtures.

Tests run against a real PostgreSQL with real migrations. There is no SQLite stand-in
and no mocked database: the behaviour under test here *is* PostgreSQL's row-level
security, so a substitute would prove nothing.
"""

from __future__ import annotations

import itertools
import os
import subprocess
import uuid
from collections.abc import Iterator

import pytest
from sqlalchemy import text
from sqlalchemy.orm import Session, sessionmaker

ADMIN_URL = os.environ.get(
    "BAHI_TEST_DATABASE_URL", "postgresql+psycopg://postgres@127.0.0.1:5433/bahisaathi_test"
)
APP_URL = os.environ.get(
    "BAHI_TEST_APP_DATABASE_URL",
    "postgresql+psycopg://bahisaathi_app:app@127.0.0.1:5433/bahisaathi_test",
)

os.environ["BAHI_ENVIRONMENT"] = "test"
os.environ["BAHI_DATABASE_URL"] = ADMIN_URL
os.environ["BAHI_APP_DATABASE_URL"] = APP_URL
os.environ["BAHI_OTP_SENDER"] = "recording"
os.environ["BAHI_JWT_SECRET"] = "test-secret-not-used-in-production"


# Shared across every test in the session, so two tests cannot mint the same phone
# number in a database that outlives them both. Starts at 1 so the number always
# begins with 9 and stays a valid Indian mobile.
_PHONE_COUNTER = itertools.count(100_000_001)


def _server_url() -> str:
    return ADMIN_URL.rsplit("/", 1)[0] + "/postgres"


@pytest.fixture(scope="session", autouse=True)
def database() -> Iterator[None]:
    """Create the test database, migrate it, and drop it afterwards."""
    from sqlalchemy import create_engine

    db_name = ADMIN_URL.rsplit("/", 1)[1]
    admin = create_engine(_server_url(), isolation_level="AUTOCOMMIT", future=True)
    with admin.connect() as conn:
        conn.execute(text(f'DROP DATABASE IF EXISTS "{db_name}" WITH (FORCE)'))
        conn.execute(text(f'CREATE DATABASE "{db_name}"'))
    admin.dispose()

    env = {**os.environ, "PYTHONPATH": "src"}
    # Roles are cluster-level, so bootstrap_db.sql runs per test database for its
    # grants and the REVOKE CREATE; the role itself already exists.
    subprocess.run(
        [
            "psql",
            "-h",
            "127.0.0.1",
            "-p",
            "5433",
            "-U",
            "postgres",
            "-d",
            db_name,
            "-v",
            "app_password=app",
            "-q",
            "-f",
            "scripts/bootstrap_db.sql",
        ],
        check=True,
        env=env,
        capture_output=True,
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

    def _make(name: str = "Test Kirana") -> tuple[uuid.UUID, uuid.UUID, str]:
        phone = f"9{next(_PHONE_COUNTER):09d}"
        with system_session() as db:
            created = shop_service.create_shop_with_owner(
                db, settings, shop_name=name, owner_phone=phone, owner_name="Owner"
            )
        return created.tenant_id, created.owner_user_id, phone

    return _make


@pytest.fixture
def device_keypair():
    """A P-256 keypair standing in for one held in the Android Keystore."""
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric import ec

    def _make():
        private = ec.generate_private_key(ec.SECP256R1())
        der = private.public_key().public_bytes(
            encoding=serialization.Encoding.DER,
            format=serialization.PublicFormat.SubjectPublicKeyInfo,
        )
        return private, der

    return _make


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
