"""Engines and the tenant-scoped session.

Two engines, deliberately:

* `admin_engine` runs as the migration owner. Used by Alembic and by test setup only.
* `app_engine` runs as `bahisaathi_app`, a role that is not superuser, does not own the
  tables and does not have BYPASSRLS. Every request uses this one, so isolation does
  not depend on the application remembering to filter by tenant.

`SET LOCAL` is what makes this safe with a connection pool: the setting dies with the
transaction, so a pooled connection can never carry one shop's tenant id into the next
request. A plain `SET` would, and that is the classic way a pooled multi-tenant app
leaks data under load.

That same property is what lets this run through Supabase's pooler in transaction mode:
`set_config(..., true)` and `pg_advisory_xact_lock` are both transaction-scoped, so
neither leaks across the pooler's connection reuse. Two things do have to be said out
loud for that mode, and are, in `_CONNECT_ARGS` below.
"""

from __future__ import annotations

import urllib.parse
import uuid
from collections.abc import Iterator
from contextlib import contextmanager
from functools import lru_cache

from sqlalchemy import Engine, create_engine, text
from sqlalchemy.orm import Session, sessionmaker

from bahisaathi.config import get_settings
from bahisaathi.db.pgtools import is_local_host

__all__ = [
    "admin_engine",
    "app_engine",
    "connect_args",
    "current_tenant",
    "set_role",
    "set_tenant",
    "system_session",
    "tenant_session",
]

TENANT_GUC = "app.tenant_id"
# The caller's server-verified role, transaction-local like the tenant (F7.4, D-058).
# Owner-only writes are refused by the database unless this is 'OWNER'.
ROLE_GUC = "app.role"

# psycopg prepares a statement server-side once it has seen it a few times
# (prepare_threshold defaults to 5). Supabase's pooler in transaction mode does not
# support prepared statements, and `set_config`/`current_setting` here and the advisory
# lock in audit/service.py run on *every* request -- so the threshold is crossed almost
# immediately and the failure is not an edge case. None disables preparation entirely.
#
# sslmode=require because the connection crosses the public internet. It is set here
# rather than left to each URL so that forgetting it in one environment variable cannot
# silently downgrade to plaintext.
_CONNECT_ARGS: dict[str, object] = {"prepare_threshold": None, "sslmode": "require"}


@lru_cache
def admin_engine() -> Engine:
    """The migration owner. Alembic and test setup only.

    Migrations want session semantics (advisory locks across statements, DDL in one
    transaction), so this connects in *session* mode -- the pooler's port 5432 -- while
    the app uses transaction mode.
    """
    s = get_settings()
    return create_engine(
        s.database_url,
        pool_pre_ping=True,
        connect_args=connect_args(s.database_url),
        future=True,
    )


@lru_cache
def app_engine() -> Engine:
    """The RLS-bound application role. Every request uses this.

    The pool is deliberately small. Supavisor is already the pool; a second 30-slot
    pool in front of it is how a project exhausts its connection budget under load
    while appearing idle.
    """
    s = get_settings()
    return create_engine(
        s.app_database_url,
        pool_pre_ping=True,
        pool_size=5,
        max_overflow=5,
        connect_args=connect_args(s.app_database_url),
        future=True,
    )


def connect_args(url: str) -> dict[str, object]:
    """Connection kwargs, minus TLS when the target is local.

    A local PostgreSQL (the test container) usually has no TLS configured, and
    `sslmode=require` against it fails outright. Everything else -- including every
    Supabase host -- gets TLS. Disabling preparation is unconditional: it is harmless
    locally and mandatory through a transaction pooler.

    "Local" is decided by `db/pgtools.py:is_local_host()` -- the same check
    `scripts/db_reset.py` and `apply_bootstrap()` use to decide whether a destructive
    operation may proceed -- rather than a second, narrower string match kept here.
    Two definitions of "local" drifting apart (this one previously missed the
    `BAHI_LOCAL_DB_HOSTS` allowlist and most of the IPv4 loopback range) is exactly the
    kind of silent disagreement this project's connection tooling has broken over once
    already; see pgtools.py's own module docstring.

    Public rather than a module-private helper: `alembic/env.py` builds its own engine
    independently of `admin_engine()`/`app_engine()` (Alembic's own migration-running
    needs, not this module's), and it reuses this so migrations get the same explicit
    SSL enforcement rather than a second, silently-drifting copy of the same decision.
    """
    args = dict(_CONNECT_ARGS)
    host = urllib.parse.urlsplit(url).hostname or ""
    if is_local_host(host):
        args.pop("sslmode", None)
    return args


def _maker(engine: Engine) -> sessionmaker[Session]:
    return sessionmaker(bind=engine, expire_on_commit=False, future=True)


def set_tenant(session: Session, tenant_id: uuid.UUID) -> None:
    """Scope this transaction to one shop.

    Parameterised rather than interpolated. `set_config(..., true)` is the function
    form of `SET LOCAL`, and the `true` is what makes it transaction-local.
    """
    session.execute(
        text("SELECT set_config(:guc, :value, true)"),
        {"guc": TENANT_GUC, "value": str(tenant_id)},
    )


def set_role(session: Session, role: str) -> None:
    """Record the caller's role for this transaction (F7.4).

    Only ever the role the server verified -- read from `app_user`, never from the
    request. With none set, the database refuses every owner-only write (migration 0012).
    """
    session.execute(
        text("SELECT set_config(:guc, :value, true)"), {"guc": ROLE_GUC, "value": role}
    )


def current_tenant(session: Session) -> uuid.UUID | None:
    raw = session.execute(
        text("SELECT current_setting(:guc, true)"), {"guc": TENANT_GUC}
    ).scalar()
    return uuid.UUID(raw) if raw else None


@contextmanager
def tenant_session(tenant_id: uuid.UUID, role: str | None = None) -> Iterator[Session]:
    """A transaction scoped to one shop, as the RLS-bound application role.

    Everything a signed-in user does goes through here. `role`, when the caller's role is
    already known, is set at once; `current_caller` sets it after verifying the user.
    """
    session = _maker(app_engine())()
    try:
        set_tenant(session, tenant_id)
        if role is not None:
            set_role(session, role)
        yield session
        session.commit()
    except Exception:
        session.rollback()
        raise
    finally:
        session.close()


@contextmanager
def system_session() -> Iterator[Session]:
    """A transaction with **no tenant set**, for pre-authentication work only.

    With no `app.tenant_id`, `current_setting(..., true)` is NULL and every RLS policy
    evaluates false, so this session sees nothing in any tenant-scoped table. It can
    only reach the two deliberately exempt tables (`phone_directory`, `otp_request`).
    That is the intended behaviour, and `tests/test_isolation.py` asserts it.
    """
    session = _maker(app_engine())()
    try:
        yield session
        session.commit()
    except Exception:
        session.rollback()
        raise
    finally:
        session.close()
