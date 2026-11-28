"""Declarative base and shared column types.

Column types are declared explicitly rather than through `Annotated` aliases: the
annotated-declarative shortcut saves a few characters and costs clarity exactly where
being wrong is expensive (timezone awareness, BIGINT width).
"""

from __future__ import annotations

import datetime as dt

from sqlalchemy import DateTime, MetaData
from sqlalchemy.orm import DeclarativeBase

__all__ = ["SCHEMA", "Base", "TZDateTime", "utcnow"]

# Every BahiSaathi table lives in this schema, never in `public`.
#
# On Supabase, `public` is served over the internet by PostgREST and the `service_role`
# key carries BYPASSRLS. A schema that is not in PostgREST's exposed list is not
# reachable over HTTP at all, which matters most for the two tables that deliberately
# have no RLS -- `phone_directory` and `otp_request` -- because sign-in has to resolve a
# phone to a shop before any tenant is known. In `public` those two would be a published
# phone index. Grants are additionally revoked from anon/authenticated/service_role in
# `supabase/00_bootstrap.sql`, because BYPASSRLS does not bypass privileges.
#
# This is the only place the schema is named in Python. Changing it here moves every
# table, because `Base.metadata` carries it to each model.
SCHEMA = "bahi"

# Always timezone-aware. A naive timestamp in a ledger is a bug waiting for a server
# in a different timezone.
TZDateTime = DateTime(timezone=True)


class Base(DeclarativeBase):
    metadata = MetaData(schema=SCHEMA)


def utcnow() -> dt.datetime:
    return dt.datetime.now(dt.UTC)
