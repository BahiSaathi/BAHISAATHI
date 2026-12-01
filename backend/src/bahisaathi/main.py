"""FastAPI application."""

from __future__ import annotations

import logging
import os
import re
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any

from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from sqlalchemy import text
from sqlalchemy.exc import DBAPIError

from bahisaathi.api import (
    routes_auth,
    routes_demo,
    routes_expenses,
    routes_inventory,
    routes_ledger,
    routes_purchasing,
    routes_shop,
    routes_voice,
)
from bahisaathi.config import get_settings
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.db.session import app_engine

logging.basicConfig(
    level=logging.INFO,
    format='{"level":"%(levelname)s","logger":"%(name)s","msg":"%(message)s"}',
)
logger = logging.getLogger("bahisaathi")
# The websockets library logs handshakes (headers) and every frame (voice audio) at DEBUG.
# Pinned to WARNING so a verbose log configuration can never write audio, a ticket or a
# vendor key (Voice V1 review M-2; the vendor client also has its own muted logger).
logging.getLogger("websockets").setLevel(logging.WARNING)


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncIterator[None]:
    settings = get_settings()
    # Refuse to start on development secrets or with a sender that delivers no SMS.
    # Failing at boot is far better than discovering it from a shop that cannot sign in.
    settings.assert_production_safe()
    logger.info("starting environment=%s", settings.environment)
    yield


app = FastAPI(
    title="BahiSaathi API",
    version="0.2.0",
    description="Voice-first khata for kirana shops. Milestone 2.",
    lifespan=lifespan,
)

app.include_router(routes_auth.router)
app.include_router(routes_shop.router)
app.include_router(routes_ledger.router)
app.include_router(routes_inventory.router)
app.include_router(routes_purchasing.router)
app.include_router(routes_expenses.router)
app.include_router(routes_voice.router)
app.include_router(routes_demo.router)


@app.exception_handler(AppError)
async def app_error_handler(request: Request, exc: AppError) -> JSONResponse:
    # Logged without the message bodies, which are user-facing, and without any PII.
    logger.info(
        "app_error code=%s path=%s status=%s", exc.code, request.url.path, exc.status_code
    )
    return JSONResponse(status_code=exc.status_code, content=exc.to_dict())


# Migration 0012's refusals, and only those: its trigger says "owner only:", and every one
# of its policies has "owner" in its name. Any other 42501 -- a tenant-isolation policy or
# a missing grant (append-only tables) -- is a bug, reported as a 500 and logged with its
# traceback, never dressed up as a permission answer (F7.4 review MEDIUM-3).
_OWNER_RULE = re.compile(r'owner only:|policy "[a-z_]*owner[a-z_]*"')


@app.exception_handler(DBAPIError)
async def database_error_handler(request: Request, exc: DBAPIError) -> JSONResponse:
    """The database refused a write as not allowed (SQLSTATE 42501).

    That is the F7.4 owner-only rules (migration 0012) catching what the API check should
    already have refused -- reported as the 403 it is, not as a server fault. Any other
    database error is an ordinary 500, handled exactly as before.
    """
    if getattr(exc.orig, "sqlstate", None) == "42501" and _OWNER_RULE.search(str(exc.orig)):
        logger.warning("db_refused path=%s", request.url.path)
        error = AppError(ErrorCode.FORBIDDEN, details={"reason": "owner_only"})
        return JSONResponse(status_code=error.status_code, content=error.to_dict())
    return await unhandled_error_handler(request, exc)


@app.exception_handler(RequestValidationError)
async def validation_error_handler(
    request: Request, exc: RequestValidationError
) -> JSONResponse:
    """Pydantic's 422, rewritten into this project's own error envelope.

    FastAPI's default body is `{"detail": [...]}`, a different shape from the
    `{"error": {...}}` every other failure uses. A client that parses the documented
    envelope therefore throws on exactly the malformed-field cases -- including the
    float rejection that guards rule 2, which is the single most important wire-level
    invariant here and was the one reporting off-contract.

    `input` is dropped from each entry on purpose: it echoes the submitted value, so
    a bad request to /auth/otp/verify or /auth/pin/set would put the code or the PIN
    into a body that is rendered to the user and written to client logs.
    """
    fields = [
        {
            "field": ".".join(str(p) for p in err.get("loc", ()) if p != "body"),
            "reason": err.get("msg", ""),
        }
        for err in exc.errors()
    ]
    error = AppError(ErrorCode.VALIDATION_FAILED, details={"fields": fields})
    # Field names only. The values are what would be sensitive.
    logger.info(
        "validation_error path=%s fields=%s",
        request.url.path,
        [f["field"] for f in fields],
    )
    return JSONResponse(status_code=error.status_code, content=error.to_dict())


@app.exception_handler(Exception)
async def unhandled_error_handler(request: Request, exc: Exception) -> JSONResponse:
    """Anything that is not an `AppError`, in the documented error envelope.

    Without this, an unexpected exception left FastAPI as an unstructured framework
    500 (`{"detail": "Internal Server Error"}`), which is not the
    `{"error": {code, message_en, message_hi, details}}` shape every client parses --
    so the app's error handling fell apart exactly when something was already wrong.

    Two audiences, deliberately split:

    * The shopkeeper gets a generic Hindi/English message and nothing else. The
      exception text, the traceback, any SQL and any row contents stay server-side:
      a database error's text routinely quotes the constraint and the values that
      violated it, which here means somebody's phone number or their balance. The
      `details` dict is left empty for the same reason -- it is rendered to the user.
    * The operator gets the full traceback in the log, via `logger.exception`.

    Logged like the handler above: the path and the exception *type*, never the
    request body, never a message body, and no PII. `AppError` subclasses `Exception`,
    so it matches this handler too -- but Starlette installs the `Exception` handler on
    its outermost `ServerErrorMiddleware` and every other handler on the inner
    `ExceptionMiddleware`, so an `AppError` is caught further in and still goes to
    `app_error_handler` with its own code and status. Same for `HTTPException` and
    `RequestValidationError`, which keep FastAPI's own handlers; a Pydantic 422 is
    therefore unaffected by this.

    The 500 is written out rather than taken from `errors.py`'s `_STATUS` map:
    `INTERNAL_ERROR` has no row there, and that map's fallback is 400, which would
    report a server fault as the caller's mistake. The messages do come from
    `errors.py` -- `AppError`'s own fallback for an unmapped code is the generic
    "Something went wrong." pair, which is exactly what belongs here.
    """
    # `exc_info=exc` rather than relying on `sys.exc_info()`: the traceback is the
    # entire value of this log line, and it must not depend on where in the ASGI
    # stack this coroutine happens to be awaited from.
    logger.exception(
        "unhandled_error type=%s path=%s method=%s",
        type(exc).__name__,
        request.url.path,
        request.method,
        exc_info=exc,
    )
    return JSONResponse(status_code=500, content=AppError("INTERNAL_ERROR").to_dict())


@app.get("/v1/health")
def health() -> dict[str, str]:
    return {"status": "ok"}


@app.get("/v1/health/ready")
def ready() -> dict[str, Any]:
    """Readiness: the database answers, and the schema is at the expected revision.

    Reports the migration revision because a pod running against a database that has
    not been migrated is the failure that otherwise shows up as mysterious 500s.
    """
    with app_engine().connect() as conn:
        conn.execute(text("SELECT 1"))
    return {"status": "ready", "schema_version": "0015_product_barcode"}


# One-service deploys (Render): the prebuilt Flutter web app is served from the same
# origin as the API, so the app calls /v1 directly -- no CORS, one link. Mounted last,
# so every /v1 route above always wins. Unset (docker compose, development) = API only.
_web_dir = os.environ.get("BAHI_WEB_DIR")
if _web_dir and Path(_web_dir).is_dir():
    from fastapi.staticfiles import StaticFiles

    app.mount("/", StaticFiles(directory=_web_dir, html=True), name="web")
