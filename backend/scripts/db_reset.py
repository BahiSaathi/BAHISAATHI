"""Reset the development schema. DESTRUCTIVE.

Deliberately not clever. It prints what it is about to destroy, refuses to do it to
production or to a remote project, and leaves migrations to `make migrate` so that
"what schema do I have" has exactly one answer.

Schema-level, not database-level. `DROP DATABASE` is impossible on a managed instance:
the database is always named `postgres` and it is the one you are connected to, so the
old database-level reset would have tried to drop itself. Dropping and recreating the
`bahi` schema achieves the same thing and works identically on a local container and a
hosted project.

Run via `make db-reset`, which also runs the migrations afterwards.
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from sqlalchemy import create_engine, text

from bahisaathi.config import get_settings
from bahisaathi.db.base import SCHEMA
from bahisaathi.db.pgtools import apply_bootstrap, conn_parts, is_local_host


def main() -> int:
    settings = get_settings()
    parts = conn_parts(settings.database_url)

    # Guard 1: never production. Mirrors Settings.assert_production_safe().
    if settings.environment == "production":
        print("refusing: BAHI_ENVIRONMENT=production", file=sys.stderr)
        return 1

    # Guard 2: never a remote host by accident. BAHI_ENVIRONMENT is a label a
    # developer sets; the host is what actually decides whose data is at risk, and a
    # dev-labelled .env pointed at a live project is one copy-paste away.
    #
    # is_local_host() is an allowlist (loopback, "localhost", BAHI_LOCAL_DB_HOSTS),
    # not a Supabase-specific blocklist: anything it does not recognise is treated
    # as remote, including a real Supabase project, but just as much any other
    # hosted database or a typo'd hostname that happens not to be any of those.
    #
    # apply_bootstrap() below checks the same thing again on its own, under its own
    # flag (BAHI_ALLOW_REMOTE_BOOTSTRAP) -- deliberately not removed in favour of this
    # one. This guard covers the DROP SCHEMA this script is about to run; that one
    # covers the role-creation apply_bootstrap() does regardless of which caller
    # invoked it. A deliberate reset against a real, non-local host therefore needs
    # both flags set, not as redundancy but because each guards a different operation.
    if not is_local_host(parts.host) and os.environ.get("BAHI_ALLOW_REMOTE_RESET") != "1":
        print(
            f"refusing: {parts.host} is not recognised as a local development host.\n"
            f"This would DROP SCHEMA {SCHEMA} CASCADE on it -- every shop, every ledger\n"
            "entry, every audit row. If that is genuinely what you want, re-run with\n"
            "BAHI_ALLOW_REMOTE_RESET=1 (apply_bootstrap() will separately also need\n"
            "BAHI_ALLOW_REMOTE_BOOTSTRAP=1). If this host genuinely is local\n"
            "infrastructure, add it to BAHI_LOCAL_DB_HOSTS instead.",
            file=sys.stderr,
        )
        return 1

    app_password = conn_parts(settings.app_database_url).password
    if not app_password:
        print(
            "refusing: BAHI_APP_DATABASE_URL has no password, so the application role\n"
            "would be created without one and could not log in.",
            file=sys.stderr,
        )
        return 1

    print(f"environment : {settings.environment}")
    print(f"server      : {parts.host}:{parts.port} as {parts.user}")
    print(f"database    : {parts.database}")
    print(f"schema      : {SCHEMA}  <- will be DROPPED CASCADE and recreated")

    engine = create_engine(settings.database_url, isolation_level="AUTOCOMMIT", future=True)
    try:
        with engine.connect() as conn:
            conn.execute(text(f'DROP SCHEMA IF EXISTS "{SCHEMA}" CASCADE'))
    finally:
        engine.dispose()
    print(f"dropped schema {SCHEMA}")

    # The bootstrap file recreates the schema, the role and the grants. The shared
    # helper is also what the test harness uses, so a developer's database and a
    # test database are set up by the same code.
    try:
        apply_bootstrap(parts, app_password)
    except RuntimeError as exc:
        print(exc, file=sys.stderr)
        return 1

    print(f"schema {SCHEMA}, role and grants bootstrapped")
    print("next: make migrate")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
