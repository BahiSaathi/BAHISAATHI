"""Pure, offline tests for db/pgtools.py's security-relevant helpers.

Deliberately not under test_isolation.py: everything here is a plain function with
no database connection at all, and runs in the same process pytest already is -- it
never goes near the `database` autouse fixture other test modules depend on. These
tests exist specifically because this module hardened two things that are easy to
regress silently: which hosts are safe to touch without an explicit flag, and that a
real credential never survives into a raised error message.
"""

from __future__ import annotations

import socket
import urllib.parse

import pytest
from sqlalchemy.engine import make_url

from bahisaathi.db.pgtools import (
    ConnParts,
    _looks_remote,
    _redact_password,
    _resolves_to_loopback_only,
    conn_parts,
    is_local_host,
)


def _fake_addrinfo(*addresses: str) -> list[tuple]:
    """Build a `socket.getaddrinfo()`-shaped result from plain address strings.

    Real `getaddrinfo` results carry more fields (family, socktype, proto,
    canonname) than anything in pgtools.py reads -- it only ever looks at
    `sockaddr[0]` -- but the sockaddr shape itself is kept faithful (4-tuple for
    IPv6, 2-tuple for IPv4) so a test reads as "this is what DNS returned", not as
    a shortcut that happens to work.
    """
    results = []
    for addr in addresses:
        is_v6 = ":" in addr
        family = socket.AF_INET6 if is_v6 else socket.AF_INET
        sockaddr = (addr, 0, 0, 0) if is_v6 else (addr, 0)
        results.append((family, socket.SOCK_STREAM, 6, "", sockaddr))
    return results


class TestIsLocalHost:
    """An allowlist, not a Supabase-specific blocklist -- see the function's own
    docstring for why that distinction is the whole point of this hardening pass."""

    @pytest.mark.parametrize("host", ["localhost", "LOCALHOST", "LocalHost"])
    def test_localhost_is_local_when_it_resolves_to_loopback_only(
        self, monkeypatch: pytest.MonkeyPatch, host: str
    ) -> None:
        """The normal, expected case: "localhost" resolves to loopback addresses."""
        monkeypatch.setattr(
            socket, "getaddrinfo", lambda *a, **k: _fake_addrinfo("127.0.0.1", "::1")
        )
        assert is_local_host(host) is True

    @pytest.mark.parametrize(
        "host",
        [
            "127.0.0.1",
            "127.0.0.2",
            "127.1.2.3",
            "127.255.255.255",
        ],
    )
    def test_ipv4_loopback_range_is_local(self, host: str) -> None:
        """Not just the one literal `127.0.0.1` -- the whole 127.0.0.0/8 block."""
        assert is_local_host(host) is True

    def test_ipv6_loopback_is_local(self) -> None:
        assert is_local_host("::1") is True

    @pytest.mark.parametrize(
        "host",
        [
            "0.0.0.0",
            "192.168.1.50",
            "10.0.0.5",
        ],
    )
    def test_other_ip_addresses_are_not_local(self, host: str) -> None:
        """A real, valid IP address that simply is not loopback."""
        assert is_local_host(host) is False

    @pytest.mark.parametrize(
        "host",
        [
            "aws-0-ap-south-1.pooler.supabase.com",
            "db.abcdefgh.supabase.co",
            "project.supabase.com",
        ],
    )
    def test_known_supabase_hosts_are_not_local(self, host: str) -> None:
        assert is_local_host(host) is False

    def test_an_unrelated_cloud_provider_is_not_local_either(self) -> None:
        """The actual gap this hardening pass closes.

        The previous version of this check only recognised Supabase's own hostname
        substrings, which meant any OTHER hosted database -- a different provider
        entirely -- silently skipped the remote-host guard rather than being
        refused by it. This is the one case that previously passed through
        unguarded and must not any more.
        """
        assert is_local_host("my-database.rds.amazonaws.com") is False

    def test_an_unrecognised_hostname_is_not_local(self) -> None:
        """Default-deny: unknown is remote, not unknown is local."""
        assert is_local_host("something-nobody-configured") is False

    def test_explicit_allowlist_env_var(self, monkeypatch: pytest.MonkeyPatch) -> None:
        monkeypatch.delenv("BAHI_LOCAL_DB_HOSTS", raising=False)
        assert is_local_host("my-docker-compose-db") is False

        monkeypatch.setenv("BAHI_LOCAL_DB_HOSTS", "my-docker-compose-db, another-one")
        assert is_local_host("my-docker-compose-db") is True
        assert is_local_host("MY-DOCKER-COMPOSE-DB") is True, "case-insensitive"
        assert is_local_host("another-one") is True, "a second comma-separated entry"
        assert is_local_host("still-not-listed") is False, "does not widen to everything"

    def test_looks_remote_is_the_exact_negation(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """`_looks_remote` must never drift from `is_local_host` -- it exists only
        so call sites read as "is this remote", not as a second definition."""
        monkeypatch.setattr(
            socket, "getaddrinfo", lambda *a, **k: _fake_addrinfo("127.0.0.1")
        )
        for host in ("localhost", "127.0.0.1", "::1", "some.remote.host", "10.0.0.1"):
            assert _looks_remote(host) == (not is_local_host(host)), host


class TestLocalhostResolution:
    """`is_local_host("localhost")` resolves the name rather than trusting the
    literal string -- these cover every shape `socket.getaddrinfo` can hand back,
    each mocked so none of this depends on the test machine's real DNS or hosts
    file, exactly as the task asks.
    """

    def test_resolves_to_only_loopback_addresses(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """The normal case, both address families at once."""
        monkeypatch.setattr(
            socket, "getaddrinfo", lambda *a, **k: _fake_addrinfo("127.0.0.1", "::1")
        )
        assert _resolves_to_loopback_only("localhost") is True
        assert is_local_host("localhost") is True

    def test_resolves_to_a_non_loopback_address(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A misconfigured hosts file or DNS override -- the exact scenario this
        hardening pass exists for. A single bad address is enough to refuse."""
        monkeypatch.setattr(
            socket, "getaddrinfo", lambda *a, **k: _fake_addrinfo("203.0.113.5")
        )
        assert _resolves_to_loopback_only("localhost") is False
        assert is_local_host("localhost") is False

    def test_resolves_to_a_mixture_of_loopback_and_non_loopback(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Every address must be loopback -- one bad answer among several good
        ones still means "not local", not "mostly local"."""
        monkeypatch.setattr(
            socket,
            "getaddrinfo",
            lambda *a, **k: _fake_addrinfo("127.0.0.1", "203.0.113.5", "::1"),
        )
        assert _resolves_to_loopback_only("localhost") is False
        assert is_local_host("localhost") is False

    def test_resolution_returning_no_addresses(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """An empty result is not "no evidence against it" -- it is treated the
        same as a failure: not local."""
        monkeypatch.setattr(socket, "getaddrinfo", lambda *a, **k: [])
        assert _resolves_to_loopback_only("localhost") is False
        assert is_local_host("localhost") is False

    def test_resolution_raising_an_exception(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """A resolution failure (no DNS, name not found, ...) must not propagate
        out of a safety check -- it must come back as "not local", not as a
        crash, and definitely not as a silent "local"."""

        def _raise(*_args: object, **_kwargs: object) -> None:
            raise socket.gaierror("simulated resolution failure")

        monkeypatch.setattr(socket, "getaddrinfo", _raise)
        assert _resolves_to_loopback_only("localhost") is False
        assert is_local_host("localhost") is False

    def test_resolution_raising_an_unexpected_exception_type(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Not narrowed to `socket.gaierror`: whatever goes wrong, the answer is
        "not local", never an exception escaping the safety check itself."""

        def _raise(*_args: object, **_kwargs: object) -> None:
            raise OSError("simulated unexpected failure")

        monkeypatch.setattr(socket, "getaddrinfo", _raise)
        assert _resolves_to_loopback_only("localhost") is False
        assert is_local_host("localhost") is False


class TestRedactPassword:
    """CLAUDE.md's own money/credential discipline, applied to log output: a real
    password must never survive into a raised error message, under any input."""

    def test_password_containing_a_single_quote(self) -> None:
        password = "it's-a-test-password"
        output = f"CONTEXT: SQL statement \"...PASSWORD '{password}'...\""
        redacted = _redact_password(output, password)
        assert password not in redacted
        assert "[REDACTED]" in redacted

    def test_password_containing_a_backslash(self) -> None:
        password = "back\\slash\\password"
        output = f"CONTEXT: SQL statement \"...PASSWORD '{password}'...\""
        redacted = _redact_password(output, password)
        assert password not in redacted
        assert "[REDACTED]" in redacted

    def test_password_appearing_in_sql_escaped_form(self) -> None:
        """The form that actually reaches the server: a literal `'` doubled.

        This is what the dynamic `CREATE ROLE ... PASSWORD %L` statement in
        00_bootstrap.sql actually contains when a password has a quote in it -- not
        the raw, as-typed form. Only testing the raw form would miss this entirely.
        """
        password = "it's-a-test-password"
        escaped = password.replace("'", "''")
        output = f"CONTEXT: SQL statement \"...PASSWORD '{escaped}'...\""
        redacted = _redact_password(output, password)
        assert escaped not in redacted
        assert password not in redacted

    def test_password_appearing_multiple_times(self) -> None:
        password = "repeated-secret-value"
        output = (
            f"first mention: {password}\n"
            f"second mention: {password}\n"
            f"third mention: {password}"
        )
        redacted = _redact_password(output, password)
        assert password not in redacted
        assert redacted.count("[REDACTED]") == 3

    def test_empty_password_leaves_output_unchanged(self) -> None:
        """Also the guard against `str.replace("", ...)`, which would otherwise
        insert the replacement between every character of the output."""
        output = "some ordinary error with nothing sensitive in it"
        assert _redact_password(output, "") == output

    def test_empty_output_stays_empty(self) -> None:
        assert _redact_password("", "some-password") == ""

    def test_other_diagnostic_information_survives_redaction(self) -> None:
        """Redaction must remove only the one sensitive value, not the error's
        actual content -- a message with the password stripped and nothing else
        left is not an improvement over one that still has the password in it."""
        password = "the-real-password"
        output = (
            "ERROR:  duplicate key value violates unique constraint\n"
            "DETAIL:  Key (rolname)=(bahisaathi_app) already exists.\n"
            f"LINE 42:  CREATE ROLE bahisaathi_app LOGIN PASSWORD '{password}'\n"
            "CONTEXT:  SQL statement during EXECUTE"
        )
        redacted = _redact_password(output, password)
        assert password not in redacted
        assert "duplicate key value violates unique constraint" in redacted
        assert "Key (rolname)=(bahisaathi_app) already exists." in redacted
        assert "LINE 42:" in redacted
        assert "CONTEXT:  SQL statement during EXECUTE" in redacted


class TestConnPartsSpecialCharacterPasswords:
    """`conn_parts()` against passwords containing URL-reserved characters.

    All credentials here are synthetic -- chosen only for shape, never real. This is
    the gap that a real hosted Supabase password (containing an unescaped `@`) found:
    `sqlalchemy.engine.make_url()` (what `create_engine()` uses for every actual
    connection) and `urllib.parse.urlsplit()` (what `conn_parts()` uses for the `psql`
    path) disagree on an *unescaped* reserved character, and agree only once the
    password is correctly percent-encoded -- which is also the case these tests exist
    to pin down, since the only valid way to put such a password in a URL is encoded.
    """

    def test_percent_encoded_password_matches_sqlalchemy(self) -> None:
        """The documented, correct way to carry a password with special characters.

        `conn_parts()` and SQLAlchemy's own parser must agree on the decoded value --
        otherwise the `psql` path and the application's own connections would
        authenticate with two different strings for what is supposed to be the same
        password.
        """
        raw_password = "Synthetic@Pass:Word/123?45#6"
        encoded = urllib.parse.quote(raw_password, safe="")
        url = (
            f"postgresql+psycopg://roleuser:{encoded}@"
            "aws-0-ap-south-1.pooler.supabase.com:5432/postgres"
        )

        parts = conn_parts(url)
        sa_url = make_url(url)

        assert parts.password == raw_password == sa_url.password
        assert parts.user == "roleuser" == sa_url.username
        assert parts.host == "aws-0-ap-south-1.pooler.supabase.com" == sa_url.host
        assert parts.port == "5432" == str(sa_url.port)
        assert parts.database == "postgres" == sa_url.database

    def test_unescaped_at_sign_is_the_bug_this_fix_closes(self) -> None:
        """Documents the actual failure mode found during the hosted-Supabase review.

        An *unescaped* `@` is genuinely ambiguous -- `conn_parts()` and SQLAlchemy are
        allowed to disagree on it, and did: SQLAlchemy stops the password at the first
        `@` and folds the rest into the hostname. This test exists so that gap stays
        documented and visible, not so either side is asserted "correct" for
        malformed input -- the real fix is encoding the password, not changing what
        either parser does with input that was never valid to begin with.
        """
        raw_password = "Synthetic@Pass123"  # deliberately NOT percent-encoded
        url = (
            f"postgresql+psycopg://roleuser:{raw_password}@"
            "aws-0-ap-south-1.pooler.supabase.com:5432/postgres"
        )

        parts = conn_parts(url)
        sa_url = make_url(url)

        assert parts.password == raw_password, "urllib tolerates the unescaped '@'"
        assert sa_url.password != raw_password, "SQLAlchemy truncates at the first '@'"
        assert "@" in (sa_url.host or ""), "and folds the remainder into the hostname"

    def test_unquote_is_a_no_op_on_a_password_with_no_percent_encoding(self) -> None:
        """Backward compatibility: a password with nothing to decode is unaffected.

        Every existing, already-correct URL (no reserved characters in the password at
        all) must parse exactly as before `unquote()` was added.
        """
        url = "postgresql+psycopg://roleuser:plainpassword123@127.0.0.1:5432/bahisaathi"
        parts = conn_parts(url)
        assert parts.password == "plainpassword123"
        assert parts.user == "roleuser"
        assert parts.host == "127.0.0.1"
        assert parts.port == "5432"
        assert parts.database == "bahisaathi"

    def test_percent_encoded_username_is_also_decoded(self) -> None:
        """The pooler's own username format (`role.<project-ref>`) survives this --
        a literal `.` needs no encoding -- but a role name with a reserved character
        would, and must decode the same way the password does."""
        url = "postgresql+psycopg://role%40name:pw@aws-0-ap-south-1.pooler.supabase.com:6543/postgres"
        parts = conn_parts(url)
        assert parts.user == "role@name"

    def test_psycopg_v3_driver_is_preserved_through_parsing(self) -> None:
        """`conn_parts()` only extracts host/port/user/password/database -- it must
        not need or assume anything about the driver, and the scheme itself must
        still round-trip through SQLAlchemy as the psycopg v3 dialect, not psycopg2."""
        url = "postgresql+psycopg://roleuser:pw@aws-0-ap-south-1.pooler.supabase.com:6543/postgres"
        assert make_url(url).drivername == "postgresql+psycopg"
        # conn_parts() itself is driver-agnostic -- it still extracts correctly.
        parts = conn_parts(url)
        assert parts.host == "aws-0-ap-south-1.pooler.supabase.com"
        assert parts.port == "6543"

    def test_returns_the_connparts_namedtuple_shape(self) -> None:
        """Pins the public contract other modules (db_reset.py, conftest.py) rely on."""
        parts = conn_parts("postgresql+psycopg://u:p@h:5432/d")
        assert isinstance(parts, ConnParts)
        assert parts._fields == ("host", "port", "user", "password", "database")
