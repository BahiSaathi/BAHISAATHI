"""Drop, recreate and bootstrap the development database. DESTRUCTIVE.

Deliberately not clever. It refuses to run against production, it prints the server
and database it is about to destroy before destroying it, and it leaves migrations to
`make migrate` so that "what schema do I have" has exactly one answer.

Run via `make db-reset`, which also runs the migrations afterwards.
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from sqlalchemy import create_engine, text

from bahisaathi.config import get_settings
from bahisaathi.db.pgtools import conn_parts, libpq_env, psql_binary

BOOTSTRAP_SQL = Path(__file__).resolve().parent / "bootstrap_db.sql"


def main() -> int:
    settings = get_settings()

    # The same guard as Settings.assert_production_safe(). A target that drops a
    # database must not be one mistyped environment variable away from real shop data.
    if settings.environment == "production":
        print("refusing: BAHI_ENVIRONMENT=production", file=sys.stderr)
        return 1

    parts = conn_parts(settings.database_url)
    if not parts.database:
        print(f"refusing: no database name in {settings.database_url!r}", file=sys.stderr)
        return 1

    print(f"environment : {settings.environment}")
    print(f"server      : {parts.host}:{parts.port} as {parts.user}")
    print(f"database    : {parts.database}  <- will be DROPPED and recreated")

    server_url = settings.database_url.rsplit("/", 1)[0] + "/postgres"
    engine = create_engine(server_url, isolation_level="AUTOCOMMIT", future=True)
    try:
        with engine.connect() as conn:
            # WITH (FORCE) terminates other sessions; without it a single open psql
            # or a running uvicorn makes the drop fail.
            conn.execute(text(f'DROP DATABASE IF EXISTS "{parts.database}" WITH (FORCE)'))
            conn.execute(text(f'CREATE DATABASE "{parts.database}"'))
    finally:
        engine.dispose()
    print("dropped and recreated")

    # Roles are cluster-level and may already exist; the script is idempotent and is
    # re-run per database for its grants and its REVOKE CREATE.
    result = subprocess.run(
        [
            psql_binary(),
            "-h", parts.host,
            "-p", parts.port,
            "-U", parts.user,
            "-d", parts.database,
            "-v", "ON_ERROR_STOP=1",
            "-v", "app_password=app",
            "-q",
            "-f", str(BOOTSTRAP_SQL),
        ],
        env=libpq_env(parts),
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        print(
            f"bootstrap_db.sql failed (psql exit {result.returncode}):\n"
            f"{result.stdout}\n{result.stderr}",
            file=sys.stderr,
        )
        return result.returncode
    print("role bootstrapped and grants applied")
    print("next: make migrate")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
