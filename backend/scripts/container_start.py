"""Container entrypoint (docker compose): wait for Postgres, bootstrap, migrate, serve.

Safe to run on every start: `00_bootstrap.sql` is idempotent and `alembic upgrade head`
does nothing when already at head. It touches only the database in BAHI_DATABASE_URL,
which in docker compose is the `db` service (listed in BAHI_LOCAL_DB_HOSTS).
"""

from __future__ import annotations

import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))

from sqlalchemy import create_engine, text  # noqa: E402

from bahisaathi.config import get_settings  # noqa: E402
from bahisaathi.db.pgtools import apply_bootstrap, conn_parts  # noqa: E402


def wait_for_db(url: str, seconds: int = 60) -> None:
    engine = create_engine(url, future=True)
    deadline = time.monotonic() + seconds
    while True:
        try:
            with engine.connect() as conn:
                conn.execute(text("SELECT 1"))
            engine.dispose()
            return
        except Exception as exc:  # noqa: BLE001 - any failure means "not yet"
            if time.monotonic() > deadline:
                raise SystemExit(f"database not reachable: {type(exc).__name__}") from exc
            time.sleep(2)


def main() -> None:
    settings = get_settings()
    # BAHI_DB_SETUP=0 (a hosted database such as Supabase, migrated by its owner on
    # purpose): only serve. A deploy must never bootstrap or migrate a shared database
    # on its own.
    if os.environ.get("BAHI_DB_SETUP", "1") != "0":
        print("waiting for the database ...", flush=True)
        wait_for_db(settings.database_url)
        app_password = conn_parts(settings.app_database_url).password
        if not app_password:
            raise SystemExit("BAHI_APP_DATABASE_URL needs a password")
        apply_bootstrap(conn_parts(settings.database_url), app_password)
        print("bootstrap applied; migrating ...", flush=True)
        subprocess.run([sys.executable, "-m", "alembic", "upgrade", "head"], cwd=ROOT,
                       check=True)
    port = os.environ.get("PORT", "8000")
    os.execvp(sys.executable, [
        sys.executable, "-m", "uvicorn", "bahisaathi.main:app",
        "--host", "0.0.0.0", "--port", port, "--ws-max-size", "65536", "--proxy-headers",
    ])


if __name__ == "__main__":
    main()
