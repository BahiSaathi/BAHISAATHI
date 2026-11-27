"""Shop provisioning, bootstrap and user management."""

from __future__ import annotations

from typing import Any

from fastapi import APIRouter, Depends
from sqlalchemy.orm import Session

from bahisaathi.api import schemas as s
from bahisaathi.api.deps import (
    Caller,
    current_caller,
    get_settings_dep,
    require_owner,
    system_db,
)
from bahisaathi.config import Settings
from bahisaathi.tenancy import service as shop_service

router = APIRouter(prefix="/v1", tags=["shop"])


@router.post("/shops", response_model=s.CreateShopOut, status_code=201)
def create_shop(
    payload: s.CreateShopIn,
    db: Session = Depends(system_db),
    settings: Settings = Depends(get_settings_dep),
) -> s.CreateShopOut:
    """Provision a shop and its owner.

    Unauthenticated by necessity — it creates the first account. In Milestone 9 this
    sits behind onboarding controls (invite code or operator action); open
    self-provisioning is a pilot convenience and is listed as such in PROGRESS.md
    rather than left to be discovered.
    """
    created = shop_service.create_shop_with_owner(
        db,
        settings,
        shop_name=payload.shop_name,
        owner_phone=payload.owner_phone,
        owner_name=payload.owner_name,
    )
    return s.CreateShopOut(
        tenant_id=created.tenant_id,
        owner_user_id=created.owner_user_id,
        recovery_code=created.recovery_code,
    )


@router.get("/bootstrap")
def bootstrap(caller: Caller = Depends(current_caller)) -> dict[str, Any]:
    return shop_service.bootstrap_snapshot(
        caller.session, tenant_id=caller.tenant_id, user_id=caller.user_id
    )


@router.post("/users", response_model=s.AddHelperOut, status_code=201)
def add_helper(
    payload: s.AddHelperIn,
    caller: Caller = Depends(require_owner),
    settings: Settings = Depends(get_settings_dep),
) -> s.AddHelperOut:
    user_id = shop_service.add_helper(
        caller.session,
        settings,
        tenant_id=caller.tenant_id,
        by_user_id=caller.user_id,
        phone=payload.phone,
        display_name=payload.display_name,
    )
    return s.AddHelperOut(user_id=user_id)
