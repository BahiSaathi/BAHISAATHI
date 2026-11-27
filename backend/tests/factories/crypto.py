"""Device keypairs and request assertions for tests.

These stand in for a key held in the Android Keystore. The private half never leaves
the test process, and no fixture writes one to disk.

Gathered here because the same three operations were written out in three places
(`tests/conftest.py`, `tests/test_api.py`, `tests/test_auth.py`). Signing a request
wrongly is the kind of thing that makes a test pass for the wrong reason, so there is
one implementation of it.
"""

from __future__ import annotations

import base64
import hashlib
import time
import uuid
from typing import Any

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import Prehashed

from bahisaathi.core import security

__all__ = ["assertion_headers", "generate_keypair", "sign_assertion"]


def generate_keypair() -> tuple[Any, bytes]:
    """A P-256 keypair, returned as (private key, public key DER).

    P-256 rather than Ed25519 because Android Keystore supports it from API 23 while
    Ed25519 needs API 33 -- see the device-binding notes in docs/ARCHITECTURE.md.
    """
    private = ec.generate_private_key(ec.SECP256R1())
    der = private.public_key().public_bytes(
        encoding=serialization.Encoding.DER,
        format=serialization.PublicFormat.SubjectPublicKeyInfo,
    )
    return private, der


def sign_assertion(
    private_key: Any,
    *,
    method: str,
    path: str,
    body: bytes,
    timestamp: int,
    nonce: str,
) -> bytes:
    """Sign the canonical assertion payload for one request.

    The server pre-hashes the payload and then verifies an ECDSA-SHA256 signature over
    that digest, so the signing side must do the same. `path` carries no query string
    and `body` must be the exact bytes sent, or verification fails.
    """
    payload = security.assertion_payload(
        method=method, path=path, body=body, timestamp=timestamp, nonce=nonce
    )
    digest = hashlib.sha256(payload).digest()
    return private_key.sign(digest, ec.ECDSA(Prehashed(hashes.SHA256())))


def assertion_headers(
    private_key: Any,
    *,
    method: str,
    path: str,
    body: bytes,
    timestamp: int | None = None,
    nonce: str | None = None,
) -> dict[str, str]:
    """The three headers a mutating request needs.

    `timestamp` and `nonce` are overridable so a test can replay a nonce or present a
    stale timestamp on purpose.
    """
    stamp = int(time.time()) if timestamp is None else timestamp
    once = uuid.uuid4().hex if nonce is None else nonce
    signature = sign_assertion(
        private_key, method=method, path=path, body=body, timestamp=stamp, nonce=once
    )
    return {
        "X-Device-Assertion": base64.b64encode(signature).decode(),
        "X-Device-Timestamp": str(stamp),
        "X-Device-Nonce": once,
    }
