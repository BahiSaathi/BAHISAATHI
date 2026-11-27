r"""Locating PostgreSQL's command-line tools, and parsing connection URLs for them.

Used by the test harness and by `scripts/db_reset.py`. It lives here, rather than
being written out in both, because the two drifting apart is what made the suite
unrunnable once already: the connection URL said one port and the hard-coded `psql`
arguments said another, and nothing compared them.

`scripts/bootstrap_db.sql` cannot be executed through psycopg -- it uses the psql
metacommands ``\if`` and ``:'app_password'`` -- so finding the real binary is not
optional.
"""

from __future__ import annotations

import glob
import os
import shutil
import urllib.parse
from typing import NamedTuple

__all__ = ["ConnParts", "conn_parts", "psql_binary"]

_WINDOWS_PSQL_GLOB = r"C:\Program Files\PostgreSQL\*\bin\psql.exe"


class ConnParts(NamedTuple):
    """The pieces of a SQLAlchemy URL that libpq needs on the command line."""

    host: str
    port: str
    user: str
    password: str
    database: str


def conn_parts(url: str) -> ConnParts:
    """Split a SQLAlchemy URL into libpq command-line pieces.

    The URL stays the single source of truth for where the server is. Nothing
    downstream should restate a host or a port.
    """
    parsed = urllib.parse.urlsplit(url)
    return ConnParts(
        host=parsed.hostname or "127.0.0.1",
        port=str(parsed.port or 5432),
        user=parsed.username or "postgres",
        password=parsed.password or "",
        database=(parsed.path or "/").lstrip("/"),
    )


def _version_sort_key(path: str) -> tuple[int, str]:
    """Sort ``C:/Program Files/PostgreSQL/<major>/...`` by major version."""
    for part in path.replace("/", "\\").split("\\"):
        if part.isdigit():
            return (int(part), path)
    return (0, path)


def psql_binary() -> str:
    """Return a usable `psql`.

    ``BAHI_PSQL`` wins, then PATH, then the standard Windows install location. That
    last fallback exists because the PostgreSQL Windows installer does not add itself
    to PATH, and without it every Windows checkout fails for a reason that has nothing
    to do with the code under test. Newest major version first.
    """
    explicit = os.environ.get("BAHI_PSQL") or os.environ.get("BAHI_TEST_PSQL")
    if explicit:
        return explicit

    found = shutil.which("psql")
    if found:
        return found

    candidates = sorted(glob.glob(_WINDOWS_PSQL_GLOB), key=_version_sort_key, reverse=True)
    if candidates:
        return candidates[0]

    raise RuntimeError(
        "psql was not found. Put it on PATH, or set BAHI_PSQL to its full path. "
        "scripts/bootstrap_db.sql needs psql for its \\if and :'var' metacommands."
    )


def libpq_env(parts: ConnParts, base: dict[str, str] | None = None) -> dict[str, str]:
    """Environment for a psql subprocess, carrying the password if there is one.

    libpq takes no password argument, so without PGPASSWORD a password-authenticated
    server leaves psql blocking on a prompt no automated caller can answer: the run
    hangs instead of failing.
    """
    env = dict(base if base is not None else os.environ)
    if parts.password:
        env["PGPASSWORD"] = parts.password
    return env
