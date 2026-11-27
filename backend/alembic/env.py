from __future__ import annotations

from logging.config import fileConfig

from alembic import context
from sqlalchemy import pool

from bahisaathi.config import get_settings
from bahisaathi.db.base import SCHEMA
from bahisaathi.db.registry import Base
from bahisaathi.db.session import connect_args

config = context.config
if config.config_file_name is not None:
    fileConfig(config.config_file_name)

target_metadata = Base.metadata


def _ensure_psycopg_driver(url: str) -> str:
    """Guarantee the psycopg v3 driver, regardless of how the URL was written.

    A bare `postgresql://` scheme lets SQLAlchemy pick its own default driver, which
    is psycopg2 -- not installed in this project, which only pins psycopg (v3). That
    fails before any network attempt, with no hint that the scheme was the problem.
    Normalising it here means a correctly-pinned environment is not something this
    file has to assume; it guarantees the v3 driver outright.
    """
    if url.startswith("postgresql://"):
        return "postgresql+psycopg://" + url.removeprefix("postgresql://")
    return url


# Migrations run as the owner, never as the RLS-bound application role.
config.set_main_option("sqlalchemy.url", _ensure_psycopg_driver(get_settings().database_url))


def run_migrations_offline() -> None:
    context.configure(
        url=config.get_main_option("sqlalchemy.url"),
        target_metadata=target_metadata,
        literal_binds=True,
        dialect_opts={"paramstyle": "named"},
        compare_type=True,
        # alembic_version belongs beside the tables it describes, not in `public`,
        # which on Supabase is served over HTTP.
        version_table_schema=SCHEMA,
        # Without this, autogenerate compares our `bahi` metadata against the default
        # schema and proposes dropping every table it cannot see.
        include_schemas=True,
    )
    with context.begin_transaction():
        context.run_migrations()


def run_migrations_online() -> None:
    from sqlalchemy import create_engine

    url = config.get_main_option("sqlalchemy.url")
    # Same helper db/session.py's engines use, so migrations get the same explicit
    # SSL enforcement for a non-local host rather than a second copy of that decision
    # that can silently drift from it.
    engine = create_engine(
        url, poolclass=pool.NullPool, connect_args=connect_args(url), future=True
    )
    with engine.connect() as connection:
        context.configure(
            connection=connection,
            target_metadata=target_metadata,
            compare_type=True,
            version_table_schema=SCHEMA,
            include_schemas=True,
        )
        with context.begin_transaction():
            context.run_migrations()


if context.is_offline_mode():
    run_migrations_offline()
else:
    run_migrations_online()
