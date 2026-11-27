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
"""

from __future__ import annotations

import uuid
from collections.abc import Iterator
from contextlib import contextmanager
from functools import lru_cache

from sqlalchemy import Engine, create_engine, text
from sqlalchemy.orm import Session, sessionmaker

from bahisaathi.config import get_settings

__all__ = [
    "admin_engine",
    "app_engine",
    "current_tenant",
    "set_tenant",
    "system_session",
    "tenant_session",
]

TENANT_GUC = "app.tenant_id"


@lru_cache
def admin_engine() -> Engine:
    s = get_settings()
    return create_engine(s.database_url, pool_pre_ping=True, future=True)


@lru_cache
def app_engine() -> Engine:
    s = get_settings()
    return create_engine(
        s.app_database_url, pool_pre_ping=True, pool_size=10, max_overflow=20, future=True
    )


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


def current_tenant(session: Session) -> uuid.UUID | None:
    raw = session.execute(
        text("SELECT current_setting(:guc, true)"), {"guc": TENANT_GUC}
    ).scalar()
    return uuid.UUID(raw) if raw else None


@contextmanager
def tenant_session(tenant_id: uuid.UUID) -> Iterator[Session]:
    """A transaction scoped to one shop, as the RLS-bound application role.

    Everything a signed-in user does goes through here.
    """
    session = _maker(app_engine())()
    try:
        set_tenant(session, tenant_id)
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
