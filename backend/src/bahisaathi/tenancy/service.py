"""Shop provisioning and the bootstrap snapshot."""

from __future__ import annotations

import secrets
import uuid
from dataclasses import dataclass
from typing import Any

from sqlalchemy import func, select
from sqlalchemy.orm import Session

from bahisaathi.audit import service as audit
from bahisaathi.audit.models import AuditAction
from bahisaathi.auth.models import GoogleIdentity, PhoneDirectory
from bahisaathi.config import Settings
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.core.ids import uuid7
from bahisaathi.db.session import set_role, set_tenant
from bahisaathi.ledger import service as ledger_service
from bahisaathi.sync.models import ChangeLog
from bahisaathi.tenancy.models import AppUser, Device, Role, UserStatus

__all__ = ["CreatedShop", "add_helper", "bootstrap_snapshot", "create_shop_with_owner"]


@dataclass(frozen=True, slots=True)
class CreatedShop:
    tenant_id: uuid.UUID
    owner_user_id: uuid.UUID
    recovery_code: str


def create_shop_with_owner(
    session: Session,
    settings: Settings,
    *,
    shop_name: str,
    owner_phone: str | None,
    owner_name: str,
    google_sub: str | None = None,
    email_bidx: bytes | None = None,
    login_bidx: bytes | None = None,
) -> CreatedShop:
    """Provision a shop and its owner.

    `login_bidx` (demo login only): the keyed hash of a login ID, stored in the phone
    directory's slot -- in its own `login:` key space, so it can never equal a phone's.

    Runs with no tenant set: it creates the tenant, so it cannot be scoped to one
    beforehand. `set_tenant` is applied as soon as the shop row exists, before any
    tenant-scoped insert, so RLS covers the rest of the function.

    The recovery code is returned once and only its hash is kept — recovering a lost
    owner phone without it costs a 24-hour delay and notifies every bound device, which
    is what makes a SIM-swap takeover visible before it completes.
    """
    from bahisaathi.tenancy.models import Shop  # local: avoids a cycle at import time

    # One clean name for the shop row and its business details (F6): a blank or
    # whitespace-only name would print an empty invoice header.
    shop_name = " ".join(str(shop_name).split())
    if not shop_name or len(shop_name) > 120:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"field": "shop_name"})

    phone_bidx = None
    if login_bidx is not None:
        phone_bidx = login_bidx
        if session.execute(
            select(PhoneDirectory).where(PhoneDirectory.phone_bidx == phone_bidx)
        ).scalar_one_or_none():
            raise AppError(ErrorCode.VALIDATION_FAILED, details={"reason": "login_taken"})
    elif owner_phone is not None:
        try:
            normalised = security.normalise_phone(owner_phone)
        except ValueError as exc:
            raise AppError(
                ErrorCode.VALIDATION_FAILED, details={"field": "owner_phone"}
            ) from exc
        phone_bidx = security.blind_index(normalised, settings.blind_index_key)
        if session.execute(
            select(PhoneDirectory).where(PhoneDirectory.phone_bidx == phone_bidx)
        ).scalar_one_or_none():
            raise AppError(
                ErrorCode.VALIDATION_FAILED, details={"reason": "phone_already_registered"}
            )
    elif not google_sub or email_bidx is None:
        raise AppError(ErrorCode.GOOGLE_TOKEN_INVALID)
    elif session.execute(
        select(GoogleIdentity).where(
            (GoogleIdentity.google_sub == google_sub)
            | (GoogleIdentity.email_bidx == email_bidx)
        )
    ).scalar_one_or_none():
        raise AppError(ErrorCode.GOOGLE_ACCOUNT_ALREADY_LINKED)

    # The tenant id is declared before the shop row is written. This is not a
    # convenience: `shop`'s INSERT policy checks `id = current_setting('app.tenant_id')`,
    # so with no tenant set the very first insert is denied — creating a tenant would
    # require the tenant to already exist. Generating the id first and announcing it
    # resolves that without weakening any policy or provisioning through a privileged
    # role. The isolation suite is what surfaced this.
    tenant_id = uuid7()
    set_tenant(session, tenant_id)
    # The authenticated creator becomes owner; the database lets only an owner add a
    # user (F7.4).
    set_role(session, Role.OWNER)

    session.add(Shop(id=tenant_id, name=shop_name))
    session.flush()

    owner_id = uuid7()
    session.add(
        AppUser(
            tenant_id=tenant_id,
            id=owner_id,
            role=Role.OWNER,
            display_name=owner_name,
            phone_bidx=phone_bidx,
            status=UserStatus.ACTIVE,
        )
    )
    if phone_bidx is not None:
        session.add(
            PhoneDirectory(phone_bidx=phone_bidx, tenant_id=tenant_id, user_id=owner_id)
        )
    if google_sub is not None and email_bidx is not None:
        session.add(
            GoogleIdentity(
                id=uuid7(),
                google_sub=google_sub,
                email_bidx=email_bidx,
                tenant_id=tenant_id,
                user_id=owner_id,
            )
        )
    session.flush()

    # Every shop starts with the ten built-in expense categories (F5, D-051).
    from bahisaathi.expenses.service import seed_builtin_categories  # local: import cycle

    seed_builtin_categories(session, tenant_id=tenant_id)
    # ...and version 1 of its business details (F6, D-052): the name, nothing else yet.
    from bahisaathi.tenancy.profile import seed_profile

    seed_profile(session, tenant_id=tenant_id, business_name=shop_name, owner_id=owner_id)

    recovery_code = security.generate_recovery_code()
    # Stored hashed (F7.4): until now the docstring above promised this and nothing did it.
    shop_row = session.get(Shop, tenant_id)
    set_recovery_code(shop_row, recovery_code)
    audit.record(
        session,
        tenant_id=tenant_id,
        action="SHOP_CREATED",
        channel="SYS",
        actor_user_id=owner_id,
        target_type="shop",
        target_id=str(tenant_id),
    )
    return CreatedShop(
        tenant_id=tenant_id, owner_user_id=owner_id, recovery_code=recovery_code
    )


def create_google_shop(
    session: Session,
    settings: Settings,
    *,
    shop_name: str,
    owner_name: str,
    google_sub: str,
    email_bidx: bytes,
) -> CreatedShop:
    """Create a shop for a server-verified Google identity, with no phone allowlist."""
    return create_shop_with_owner(
        session,
        settings,
        shop_name=shop_name,
        owner_phone=None,
        owner_name=owner_name,
        google_sub=google_sub,
        email_bidx=email_bidx,
    )


def set_recovery_code(shop, code: str) -> None:
    """Keep only a salted hash of the owner's recovery code."""
    salt = secrets.token_bytes(16)
    shop.recovery_salt = salt
    shop.recovery_hash = security.hash_recovery_code(code, salt)


def add_helper(
    session: Session,
    settings: Settings,
    *,
    tenant_id: uuid.UUID,
    by_user_id: uuid.UUID,
    phone: str,
    display_name: str,
) -> uuid.UUID:
    """Owner-only. At most two helpers per shop."""
    helper_count = session.execute(
        select(func.count())
        .select_from(AppUser)
        .where(
            AppUser.tenant_id == tenant_id,
            AppUser.role == Role.HELPER,
            AppUser.status == UserStatus.ACTIVE,
        )
    ).scalar_one()
    if helper_count >= 2:
        raise AppError(
            ErrorCode.VALIDATION_FAILED, details={"reason": "helper_limit_reached"}
        )

    normalised = security.normalise_phone(phone)
    bidx = security.blind_index(normalised, settings.blind_index_key)
    if session.execute(
        select(PhoneDirectory).where(PhoneDirectory.phone_bidx == bidx)
    ).scalar_one_or_none():
        raise AppError(
            ErrorCode.VALIDATION_FAILED, details={"reason": "phone_already_registered"}
        )

    helper_id = uuid7()
    session.add(
        AppUser(
            tenant_id=tenant_id,
            id=helper_id,
            role=Role.HELPER,
            display_name=display_name,
            phone_bidx=bidx,
            status=UserStatus.ACTIVE,
        )
    )
    session.add(PhoneDirectory(phone_bidx=bidx, tenant_id=tenant_id, user_id=helper_id))
    audit.record(
        session,
        tenant_id=tenant_id,
        action="USER_ADDED",
        actor_user_id=by_user_id,
        target_type="app_user",
        target_id=str(helper_id),
        detail={"role": Role.HELPER},
    )
    session.flush()
    return helper_id


def invite_google_helper(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    by_user_id: uuid.UUID,
    email_bidx: bytes,
    display_name: str,
) -> uuid.UUID:
    """Owner-created invitation. The verified Google email links the existing user row."""
    helper_count = session.execute(
        select(func.count()).select_from(AppUser).where(
            AppUser.tenant_id == tenant_id,
            AppUser.role == Role.HELPER,
            AppUser.status == UserStatus.ACTIVE,
        )
    ).scalar_one()
    if helper_count >= 2:
        raise AppError(ErrorCode.VALIDATION_FAILED, details={"reason": "helper_limit_reached"})
    if session.execute(
        select(GoogleIdentity).where(GoogleIdentity.email_bidx == email_bidx)
    ).scalar_one_or_none():
        raise AppError(ErrorCode.GOOGLE_ACCOUNT_ALREADY_LINKED)

    helper_id = uuid7()
    session.add(
        AppUser(
            tenant_id=tenant_id,
            id=helper_id,
            role=Role.HELPER,
            display_name=display_name.strip(),
            status=UserStatus.ACTIVE,
        )
    )
    session.flush()
    session.add(
        GoogleIdentity(
            id=uuid7(),
            google_sub=None,
            email_bidx=email_bidx,
            tenant_id=tenant_id,
            user_id=helper_id,
        )
    )
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.GOOGLE_HELPER_INVITED,
        actor_user_id=by_user_id,
        target_type="app_user",
        target_id=str(helper_id),
        detail={"role": Role.HELPER},
    )
    session.flush()
    return helper_id


def bootstrap_snapshot(
    session: Session, *, tenant_id: uuid.UUID, user_id: uuid.UUID
) -> dict[str, Any]:
    """Everything a fresh device needs, plus the sync cursor to start pulling from.

    `server_seq` is the high-water mark at this instant: the device pulls changes after
    it rather than re-reading this snapshot.
    """
    from bahisaathi.tenancy.models import Shop

    shop = session.get(Shop, tenant_id)
    if shop is None:
        raise AppError(ErrorCode.NOT_FOUND)

    from bahisaathi.auth.service import pin_reset_state  # local: import cycle

    users = list(
        session.execute(
            select(AppUser).where(
                AppUser.tenant_id == tenant_id, AppUser.status == UserStatus.ACTIVE
            )
        ).scalars()
    )
    owners = [u for u in users if u.role == Role.OWNER]
    devices = session.execute(
        select(Device).where(Device.tenant_id == tenant_id, Device.revoked_at.is_(None))
    ).scalars()
    server_seq = (
        session.execute(
            select(func.coalesce(func.max(ChangeLog.server_seq), 0)).where(
                ChangeLog.tenant_id == tenant_id
            )
        ).scalar_one()
        or 0
    )

    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.BOOTSTRAP_READ,
        actor_user_id=user_id,
    )

    return {
        "shop": {
            "id": str(shop.id),
            "name": shop.name,
            "timezone": shop.timezone,
            "day_cutover_hour": shop.day_cutover_hour,
            "default_credit_limit_paise": shop.default_credit_limit_paise,
            "large_amount_threshold_paise": shop.large_amount_threshold_paise,
            "max_offline_days": shop.max_offline_days,
            "speaker_id_enabled": shop.speaker_id_enabled,
            "audio_retention_days": shop.audio_retention_days,
        },
        "users": [
            {
                "id": str(u.id),
                "role": u.role,
                "display_name": u.display_name,
                "has_pin": u.pin_hash is not None,
            }
            for u in users
        ],
        "devices": [
            {
                "id": str(d.id),
                "kind": d.kind,
                "seq_prefix": d.seq_prefix,
                "model": d.model,
                "last_sync_at": d.last_sync_at.isoformat() if d.last_sync_at else None,
            }
            for d in devices
        ],
        # Milestone 5 generates the policy from policy/permissions.yaml and this version
        # tells a device its cached copy is stale. Until then it is a fixed placeholder
        # rather than a value pretending to describe a policy that does not exist yet.
        # A pending no-code PIN reset is shown on every phone of the shop (F7.4).
        "pin_reset": next(
            (state for u in owners if (state := pin_reset_state(u)) is not None), None
        ),
        "policy_version": 0,
        "schema_version": "0013_voice_ticket",
        "server_seq": server_seq,
        "customers": [
            {
                "id": str(c["id"]),
                "name": c["name"],
                # Integer paise on the wire (CLAUDE.md rule 2), never a string.
                "balance_paise": int(c["balance_paise"]),
            }
            for c in ledger_service.list_customers(session, tenant_id=tenant_id)
        ],
        # Products and suppliers arrive in Milestone 6 -- no table exists yet.
        "products": [],
        "suppliers": [],
    }
