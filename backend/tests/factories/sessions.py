"""Sessions that state who is acting (F7.4).

The database refuses owner-only writes unless the transaction carries the caller's role
(`app.role`, migration 0012). A service-level test that acts as the shop owner says so
with `owner_session`; one that acts as nobody in particular keeps `tenant_session`, which
sets no role and so is refused every owner-only write -- exactly like a helper.
"""

from __future__ import annotations

import uuid
from collections.abc import Iterator
from contextlib import contextmanager

from sqlalchemy.orm import Session

from bahisaathi.db.session import tenant_session
from bahisaathi.tenancy.models import Role


@contextmanager
def owner_session(tenant_id: uuid.UUID) -> Iterator[Session]:
    with tenant_session(tenant_id, role=Role.OWNER) as session:
        yield session


@contextmanager
def helper_session(tenant_id: uuid.UUID) -> Iterator[Session]:
    with tenant_session(tenant_id, role=Role.HELPER) as session:
        yield session


def signed_owner_post(client, session, private_key, path, payload=None):
    """An owner action that needs the phone's signature (F7.4: adding a helper, removing
    a phone, a new recovery code) -- signed like every write."""
    import json

    from tests.factories.crypto import assertion_headers

    body = json.dumps(payload if payload is not None else {}, separators=(",", ":")).encode()
    return client.post(
        path,
        content=body,
        headers={
            "Authorization": f"Bearer {session['access_token']}",
            "Content-Type": "application/json",
            **assertion_headers(private_key, method="POST", path=path, body=body),
        },
    )
