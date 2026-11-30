"""Google OpenID Connect ID-token verification.

The client token is accepted only after signature, issuer, audience, expiry, subject,
and verified-email checks. The email is used to accept an owner-created helper invite;
the stable Google `sub` is the account identifier.
"""

from __future__ import annotations

from dataclasses import dataclass
from functools import lru_cache

import jwt
from jwt import PyJWKClient

from bahisaathi.config import Settings
from bahisaathi.core.errors import AppError, ErrorCode

_JWKS_URL = "https://www.googleapis.com/oauth2/v3/certs"


@dataclass(frozen=True, slots=True)
class GoogleClaims:
    sub: str
    email: str
    display_name: str | None

    @property
    def normalised_email(self) -> str:
        return self.email.strip().casefold()


@lru_cache(maxsize=1)
def _jwks_client() -> PyJWKClient:
    return PyJWKClient(_JWKS_URL, cache_jwk_set=True, lifespan=300, timeout=5)


def verify_id_token(token: str, settings: Settings) -> GoogleClaims:
    if not settings.google_client_id_set:
        raise AppError(ErrorCode.GOOGLE_AUTH_NOT_CONFIGURED)
    if not token or len(token) > 16_384:
        raise AppError(ErrorCode.GOOGLE_TOKEN_INVALID)
    try:
        signing_key = _jwks_client().get_signing_key_from_jwt(token).key
        claims = jwt.decode(
            token,
            signing_key,
            algorithms=["RS256"],
            audience=list(settings.google_client_id_set),
            issuer=["https://accounts.google.com", "accounts.google.com"],
            options={"require": ["sub", "email", "email_verified", "exp", "iat"]},
        )
    except (jwt.InvalidTokenError, jwt.PyJWKClientError, ValueError, TypeError) as exc:
        raise AppError(ErrorCode.GOOGLE_TOKEN_INVALID) from exc
    except Exception as exc:
        # Network/JWKS failures are intentionally neutral to the client and never log
        # the bearer-like ID token. They do not fall back to trusting client claims.
        raise AppError(ErrorCode.GOOGLE_AUTH_NOT_CONFIGURED) from exc

    sub = claims.get("sub")
    email = claims.get("email")
    if (
        not isinstance(sub, str)
        or not sub
        or len(sub) > 255
        or not isinstance(email, str)
        or len(email) > 320
        or claims.get("email_verified") is not True
    ):
        raise AppError(ErrorCode.GOOGLE_TOKEN_INVALID)
    name = claims.get("name")
    return GoogleClaims(
        sub=sub, email=email, display_name=name if isinstance(name, str) else None
    )
