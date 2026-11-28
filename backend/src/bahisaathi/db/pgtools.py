r"""Locating PostgreSQL's command-line tools, and parsing connection URLs for them.

Used by the test harness and by `scripts/db_reset.py`. It lives here, rather than
being written out in both, because the two drifting apart is what made the suite
unrunnable once already: the connection URL said one port and the hard-coded `psql`
arguments said another, and nothing compared them.

`supabase/00_bootstrap.sql` is applied through `psql`. It is deliberately plain SQL
with no psql metacommands, so the same file can be pasted into the Supabase SQL
editor -- but it contains dollar-quoted DO blocks, and running a multi-statement
script with those through psycopg would mean hand-rolling a statement splitter
that understands `$tag$` quoting. A hand-rolled SQL splitter is a liability in the
one file that grants privileges, so psql does the parsing.
"""

from __future__ import annotations

import glob
import ipaddress
import os
import pathlib
import shutil
import socket
import subprocess
import urllib.parse
from typing import NamedTuple

__all__ = [
    "ConnParts",
    "apply_bootstrap",
    "conn_parts",
    "is_local_host",
    "libpq_env",
    "psql_binary",
]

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

    A password containing a character that is reserved in a URL (`@`, `:`, `/`, `?`,
    `#`, ...) must be percent-encoded wherever the URL is written down -- otherwise
    the string is genuinely ambiguous and different parsers resolve that ambiguity
    differently. `sqlalchemy.engine.make_url()` (what `create_engine()` uses) stops a
    password at the *first* unescaped `@` and folds the remainder into the hostname,
    silently connecting with the wrong password to the wrong host. A correctly
    percent-encoded password fixes that, but `urllib.parse.urlsplit().username` and
    `.password` -- unlike SQLAlchemy's parser -- return the still-encoded substring
    rather than decoding it, so without the explicit `unquote()` calls below, a
    percent-encoded password would reach `psql` (via `libpq_env()`'s `PGPASSWORD`)
    literally, encoding and all, which is just a different wrong password. Both
    parsers must agree on the *decoded* value for the two connection paths in this
    project (SQLAlchemy and `psql`) to ever agree on what they are connecting with.
    """
    parsed = urllib.parse.urlsplit(url)
    return ConnParts(
        host=parsed.hostname or "127.0.0.1",
        port=str(parsed.port or 5432),
        user=urllib.parse.unquote(parsed.username) if parsed.username else "postgres",
        password=urllib.parse.unquote(parsed.password) if parsed.password else "",
        database=urllib.parse.unquote((parsed.path or "/").lstrip("/")),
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
        "supabase/00_bootstrap.sql is applied through psql."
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


# --- bootstrap ---------------------------------------------------------------

PASSWORD_PLACEHOLDER = "CHANGE_ME_APP_PASSWORD"
BOOTSTRAP_SQL = (
    pathlib.Path(__file__).resolve().parents[3] / "supabase" / "00_bootstrap.sql"
)

# Shared by every caller that needs to decide "is this host safe to touch without
# an explicit flag" -- db_reset.py's own guard and apply_bootstrap()'s both call
# is_local_host() rather than keeping separate copies, so there is exactly one
# definition of "local" to get right, even though each caller still enforces its
# own, independent gate (removing the double gate would just relocate the single
# point of failure, which is the opposite of what "defence in depth" means).
#
# BAHI_LOCAL_DB_HOSTS: comma-separated hostnames to also treat as local, beyond
# loopback -- e.g. a docker-compose service name such as `db` or `supabase_db` that
# resolves to a container on the same machine but is not itself a loopback address
# or literally "localhost". Document any value you set here in your own README or
# .env.example, since it is the one thing this function cannot verify on your
# behalf: it has no way to know whether a hostname you have explicitly approved
# really does point somewhere local.
_LOCAL_HOSTS_ENV_VAR = "BAHI_LOCAL_DB_HOSTS"


def _resolves_to_loopback_only(hostname: str) -> bool:
    """Resolve `hostname` and confirm every address it maps to is loopback.

    Used specifically for the literal string "localhost": trusting that word
    without checking where it actually resolves would miss a misconfigured hosts
    file or a DNS override that points it somewhere else entirely -- unusual, but
    exactly the kind of unusual thing a safety check exists for. Any resolution
    failure, an empty result, or even one non-loopback address among several
    answers is treated as NOT local, same as every other branch of
    `is_local_host`: the default stays deny.

    `socket.getaddrinfo` rather than `socket.gethostbyname_ex`: the latter only
    resolves IPv4 (A records), and "localhost" resolving to `::1` via an AAAA
    record or a hosts-file entry is a completely normal, common configuration this
    still has to recognise as loopback.

    Exceptions are caught broadly and deliberately, not narrowed to
    `socket.gaierror`: whatever goes wrong during resolution, the answer this
    function gives has to be "not local", never an exception escaping from inside
    a safety check.
    """
    try:
        results = socket.getaddrinfo(hostname, None)
    except Exception:
        return False

    if not results:
        return False

    for _family, _type, _proto, _canonname, sockaddr in results:
        address = sockaddr[0]
        try:
            if not ipaddress.ip_address(address).is_loopback:
                return False
        except ValueError:
            return False

    return True


def is_local_host(host: str) -> bool:
    """Whether `host` is local development infrastructure.

    Deliberately an allowlist, not a blocklist: a previous version of this check
    only recognised Supabase's own hostname substrings, which meant any OTHER
    hosted database -- a different cloud provider entirely, or simply a typo'd
    hostname -- silently skipped the remote-host guard rather than being refused by
    it. Recognising "known local" and treating everything else as remote by default
    is the same default-deny posture CLAUDE.md rule 7 asks of permissions, applied
    here to where a destructive or credential-bearing operation is allowed to run.

    Loopback is checked by address, via `ipaddress`, rather than by string-matching
    "127.0.0.1" literally -- that one literal is not the entire loopback range
    (127.0.0.0/8), and IPv6 loopback has no equivalent to catch at all without it.
    `conn_parts()` already strips the `[...]` brackets a URL puts around an IPv6
    host (via `urllib.parse`), so `host` here is always bracket-free.

    "localhost" is resolved, not trusted as a literal: `_resolves_to_loopback_only`
    answers the real question ("does this actually point at loopback"), so a
    misconfigured hosts file or a DNS override redirecting "localhost" elsewhere
    cannot talk this function into treating a remote address as local.
    """
    if host.lower() == "localhost":
        return _resolves_to_loopback_only(host)

    try:
        if ipaddress.ip_address(host).is_loopback:
            return True
    except ValueError:
        pass  # not a literal IP address at all; fall through to the allowlist

    allowed = os.environ.get(_LOCAL_HOSTS_ENV_VAR, "")
    explicitly_approved = {h.strip().lower() for h in allowed.split(",") if h.strip()}
    return host.lower() in explicitly_approved


def _looks_remote(host: str) -> bool:
    """The negation of `is_local_host`, named for what each call site is asking.

    Kept as a separate, trivial wrapper rather than inlining `not is_local_host(...)`
    at every call site: "is this remote" is the question a guard actually wants
    answered, and a reader should not have to mentally negate "is this local" at
    every one of them to see that.
    """
    return not is_local_host(host)


def _redact_password(output: str, app_password: str) -> str:
    """Strip a real password out of captured psql output before it is ever raised.

    The password reaches the server inside a dynamically executed statement
    (`EXECUTE format('CREATE ROLE ... PASSWORD %L', ...)` in 00_bootstrap.sql). If
    that statement ever fails, PostgreSQL's own error reporting can include a
    `CONTEXT: SQL statement "..."` line showing the exact text it tried to run --
    which would be the real password, in plain text, inside psql's stderr. This is
    standard PL/pgSQL `EXECUTE` behaviour, not a bug in this project, and it means
    `result.stdout`/`result.stderr` are not safe to raise verbatim.

    Both the password as given and its SQL-escaped form (a literal `'` doubled, the
    form that actually appears inside the dynamic statement) are redacted, since
    either could be the one that surfaces. Nothing else in the output is touched, so
    the actual error -- which statement failed, why, the line number -- is still
    readable; only the one value that must never appear in a log is replaced.
    """
    if not output or not app_password:
        return output
    redacted = output.replace(app_password.replace("'", "''"), "[REDACTED]")
    redacted = redacted.replace(app_password, "[REDACTED]")
    return redacted


def apply_bootstrap(parts: ConnParts, app_password: str) -> None:
    """Run supabase/00_bootstrap.sql against `parts`, substituting the password.

    One implementation, used by both `scripts/db_reset.py` and the test harness. They
    had no reason to differ, and a bootstrap that differed between "how tests set up"
    and "how a developer sets up" would make test results mean less than they appear to.

    Refuses to run against anything `is_local_host()` does not recognise as local,
    unless ``BAHI_ALLOW_REMOTE_BOOTSTRAP=1`` is set explicitly. Loopback addresses,
    `localhost`, and anything listed in ``BAHI_LOCAL_DB_HOSTS`` are never affected by
    this check and need no flag at all; every other hostname does, including a real
    Supabase project, but just as much a different cloud provider entirely or a
    typo'd hostname that happens not to be any of those things.

    The substituted SQL is piped on stdin rather than written to a temporary file or
    passed as an argument: process arguments are world-readable on most systems, and a
    temp file outlives the failure that interrupted it.
    """
    if _looks_remote(parts.host) and os.environ.get("BAHI_ALLOW_REMOTE_BOOTSTRAP") != "1":
        raise RuntimeError(
            f"refusing: {parts.host} is not recognised as a local development "
            "host. Bootstrapping it from here would create or touch the "
            "bahisaathi_app role there, wherever it actually is. If that is "
            "genuinely what you want, re-run with BAHI_ALLOW_REMOTE_BOOTSTRAP=1 "
            f"set explicitly. If {parts.host} genuinely is local infrastructure, "
            f"add it to BAHI_LOCAL_DB_HOSTS instead of reaching for that flag."
        )

    sql = BOOTSTRAP_SQL.read_text(encoding="utf-8")
    if PASSWORD_PLACEHOLDER not in sql:
        raise RuntimeError(
            f"{BOOTSTRAP_SQL} no longer contains {PASSWORD_PLACEHOLDER}; "
            "the role would be created with a password nobody knows."
        )
    sql = sql.replace(PASSWORD_PLACEHOLDER, app_password.replace("'", "''"))

    result = subprocess.run(
        [
            psql_binary(),
            "-h", parts.host,
            "-p", parts.port,
            "-U", parts.user,
            "-d", parts.database,
            "-v", "ON_ERROR_STOP=1",
            "-q",
            "-f", "-",
        ],
        input=sql,
        env=libpq_env(parts),
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(
            f"00_bootstrap.sql failed (psql exit {result.returncode}, "
            f"{parts.host}:{parts.port} as {parts.user}):\n"
            f"{_redact_password(result.stdout, app_password)}\n"
            f"{_redact_password(result.stderr, app_password)}"
        )
