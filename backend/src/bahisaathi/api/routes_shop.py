"""Shop provisioning, bootstrap and user management."""

from __future__ import annotations

from typing import Any

from fastapi import APIRouter, Depends, Response
from sqlalchemy.orm import Session

from bahisaathi.api import schemas as s
from bahisaathi.api.deps import (
    Caller,
    current_caller,
    get_settings_dep,
    require_owner_reauth_signed,
    system_db,
    verify_request_assertion,
)
from bahisaathi.config import Settings
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.tenancy import profile as shop_profile
from bahisaathi.tenancy import service as shop_service
from bahisaathi.tenancy.models import Role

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
    snapshot = shop_service.bootstrap_snapshot(
        caller.session, tenant_id=caller.tenant_id, user_id=caller.user_id
    )
    if not caller.is_owner:
        # Device management is the owner's (D-053), as on `GET /v1/auth/devices`. Users
        # stay: a shared counter phone needs them to switch profile.
        snapshot["devices"] = []
        # The all-customer dues list is the owner's, exactly as on `GET /v1/customers`
        # (counter view; F7.4 review HIGH-1).
        for customer in snapshot["customers"]:
            customer["balance_paise"] = None
    return snapshot


def _profile_out(p: dict[str, Any]) -> s.BusinessProfileOut:
    return s.BusinessProfileOut(**{**p, "updated_at": p["updated_at"].isoformat()})


@router.get("/shop/profile", response_model=s.BusinessProfileOut)
def get_profile(caller: Caller = Depends(current_caller)) -> s.BusinessProfileOut:
    """The current business details. Both roles: a helper prints invoices (D-052)."""
    return _profile_out(
        shop_profile.profile_dict(
            shop_profile.current_profile(caller.session, tenant_id=caller.tenant_id)
        )
    )


@router.post("/shop/profile", response_model=s.BusinessProfileOut, status_code=201)
def save_profile(
    payload: s.BusinessProfileIn,
    response: Response,
    caller: Caller = Depends(verify_request_assertion),
) -> s.BusinessProfileOut:
    """Owner only (D-052). Appends a new version (201), or returns the current one
    unchanged (200) when nothing differs. The shop is the caller's, never the body's."""
    if not caller.is_owner:
        raise AppError(ErrorCode.FORBIDDEN, details={"required_role": Role.OWNER})
    profile, changed = shop_profile.save_profile(
        caller.session,
        tenant_id=caller.tenant_id,
        actor_user_id=caller.user_id,
        actor_device_id=caller.device_id,
        fields=payload.model_dump(exclude={"base_version"}),
        base_version=payload.base_version,
    )
    if not changed:
        response.status_code = 200
    return _profile_out(profile)


@router.post("/users", response_model=s.AddHelperOut, status_code=201)
def add_helper(
    payload: s.AddHelperIn,
    # Owner only, PIN re-entered within the re-check window, device-signed (F7.4, D-058).
    caller: Caller = Depends(require_owner_reauth_signed),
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
