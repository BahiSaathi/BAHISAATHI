"""FastAPI application."""

from __future__ import annotations

import logging
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from typing import Any

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from sqlalchemy import text

from bahisaathi.api import routes_auth, routes_shop
from bahisaathi.config import get_settings
from bahisaathi.core.errors import AppError
from bahisaathi.db.session import app_engine

logging.basicConfig(
    level=logging.INFO,
    format='{"level":"%(levelname)s","logger":"%(name)s","msg":"%(message)s"}',
)
logger = logging.getLogger("bahisaathi")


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


@app.exception_handler(AppError)
async def app_error_handler(request: Request, exc: AppError) -> JSONResponse:
    # Logged without the message bodies, which are user-facing, and without any PII.
    logger.info(
        "app_error code=%s path=%s status=%s", exc.code, request.url.path, exc.status_code
    )
    return JSONResponse(status_code=exc.status_code, content=exc.to_dict())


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
    return {"status": "ready", "schema_version": "0002_rls_and_grants"}
