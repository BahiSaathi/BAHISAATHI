"""Business details (F6, migration 0010, decision D-052).

The only code that writes `shop_profile`. A profile is versioned, never edited: saving a
change appends version N+1, so a bill can always show the details it was issued with
(`sale.profile_version`). The owner-only rule is enforced in `api/routes_shop.py`.

Validation is strict where a wrong value would be printed on a customer's bill: a GSTIN
must pass its check digit, a PIN code is six digits not starting with 0, a state is one
of India's 36 states and union territories, phones are Indian mobile numbers. No tax is
calculated from any of it (simple bills, the spec's default).
"""

from __future__ import annotations

import re
import uuid
from typing import Any

from sqlalchemy import func, select, text, update
from sqlalchemy.orm import Session

from bahisaathi.audit import service as audit
from bahisaathi.audit.models import AuditAction
from bahisaathi.core import security
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.tenancy.models import Shop, ShopProfile

__all__ = [
    "INDIAN_STATES",
    "PROFILE_FIELDS",
    "current_profile",
    "current_version",
    "gstin_is_valid",
    "profile_dict",
    "profile_version",
    "save_profile",
    "seed_profile",
]

INDIAN_STATES = (
    "Andhra Pradesh", "Arunachal Pradesh", "Assam", "Bihar", "Chhattisgarh", "Goa",
    "Gujarat", "Haryana", "Himachal Pradesh", "Jharkhand", "Karnataka", "Kerala",
    "Madhya Pradesh", "Maharashtra", "Manipur", "Meghalaya", "Mizoram", "Nagaland",
    "Odisha", "Punjab", "Rajasthan", "Sikkim", "Tamil Nadu", "Telangana", "Tripura",
    "Uttar Pradesh", "Uttarakhand", "West Bengal",
    "Andaman and Nicobar Islands", "Chandigarh",
    "Dadra and Nagar Haveli and Daman and Diu", "Delhi", "Jammu and Kashmir", "Ladakh",
    "Lakshadweep", "Puducherry",
)
_STATE_BY_KEY = {s.casefold(): s for s in INDIAN_STATES}

# field -> max length; business_name is the only required one.
PROFILE_FIELDS = {
    "business_name": 120,
    "owner_name": 80,
    "business_type": 60,
    "phone1": 20,
    "phone2": 20,
    "email": 120,
    "address_line": 200,
    "city": 60,
    "state": 60,
    "pin_code": 6,
    "licence_no": 60,
    "gstin": 15,
}

_GSTIN_SHAPE = re.compile(r"^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][1-9A-Z]Z[0-9A-Z]$")
_GSTIN_CHARS = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
_EMAIL = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")
_PIN = re.compile(r"^[1-9][0-9]{5}$")
_PROFILE_LOCK_NAMESPACE = 0x5052_4F46  # "PROF", like the other lock tags
_COMPARED = tuple(PROFILE_FIELDS)


def _bad(field: str, reason: str | None = None) -> AppError:
    details = {"field": field}
    if reason:
        details["reason"] = reason
    return AppError(ErrorCode.VALIDATION_FAILED, details=details)


def gstin_is_valid(gstin: str) -> bool:
    """Shape, state code and the GSTN check digit (base-36, alternating weights 1 and 2)."""
    if not _GSTIN_SHAPE.match(gstin):
        return False
    state = int(gstin[:2])
    if not (1 <= state <= 38 or state in (97, 99)):
        return False
    total = 0
    for i, ch in enumerate(gstin[:14]):
        product = _GSTIN_CHARS.index(ch) * (2 if i % 2 else 1)
        total += product // 36 + product % 36
    return _GSTIN_CHARS[(36 - total % 36) % 36] == gstin[14]


def _normalise(fields: dict[str, Any]) -> dict[str, str | None]:
    """Every value cleaned and checked; empty means absent (None)."""
    out: dict[str, str | None] = {}
    for name in PROFILE_FIELDS:
        raw = fields.get(name)
        value = " ".join(str(raw).split()) if raw is not None else ""
        # NUL and other control characters cannot be stored or printed (review, F6).
        if any(ord(ch) < 32 or ord(ch) == 127 for ch in value):
            raise _bad(name)
        out[name] = value or None
    if not out["business_name"]:
        raise _bad("business_name")
    for phone in ("phone1", "phone2"):
        if out[phone]:
            # ASCII digits only: `str.isdigit` would let Devanagari digits through to
            # a printed bill (review, F6).
            if not out[phone].replace(" ", "").replace("+", "").replace("-", "").isascii():
                raise _bad(phone)
            try:
                out[phone] = security.normalise_phone(out[phone])
            except ValueError as exc:
                raise _bad(phone) from exc
    if out["email"]:
        if not out["email"].isascii():
            raise _bad("email")
        out["email"] = out["email"].lower()
        if not _EMAIL.match(out["email"]):
            raise _bad("email")
    if out["pin_code"] and not _PIN.match(out["pin_code"]):
        raise _bad("pin_code")
    if out["state"]:
        state = _STATE_BY_KEY.get(out["state"].casefold())
        if state is None:
            raise _bad("state")
        out["state"] = state
    if out["gstin"]:
        out["gstin"] = out["gstin"].upper().replace(" ", "")
        if not gstin_is_valid(out["gstin"]):
            raise _bad("gstin")
    # Lengths are checked on the FINAL values: normalising can lengthen a value, and a
    # too-long value must be a 422, never a database error (review, F6).
    for name, max_len in PROFILE_FIELDS.items():
        if out[name] is not None and len(out[name]) > max_len:
            raise _bad(name)
    return out


def profile_dict(p: ShopProfile) -> dict[str, Any]:
    return {
        "version": p.version,
        **{name: getattr(p, name) for name in PROFILE_FIELDS},
        "updated_at": p.created_at,
    }


def current_version(session: Session, *, tenant_id: uuid.UUID) -> int | None:
    return session.execute(
        select(func.max(ShopProfile.version)).where(ShopProfile.tenant_id == tenant_id)
    ).scalar_one()


def profile_version(session: Session, *, tenant_id: uuid.UUID, version: int) -> ShopProfile:
    p = session.get(ShopProfile, (tenant_id, version))
    if p is None:
        raise AppError(ErrorCode.NOT_FOUND, details={"field": "profile_version"})
    return p


def current_profile(session: Session, *, tenant_id: uuid.UUID) -> ShopProfile:
    version = current_version(session, tenant_id=tenant_id)
    if version is None:
        # Every shop has version 1 (migration 0010 seed, `create_shop_with_owner`).
        raise AppError(ErrorCode.NOT_FOUND, details={"field": "profile"})
    return profile_version(session, tenant_id=tenant_id, version=version)


def seed_profile(
    session: Session, *, tenant_id: uuid.UUID, business_name: str, owner_id: uuid.UUID
) -> None:
    """Version 1 for a new shop: its name, nothing else yet."""
    session.add(
        ShopProfile(
            tenant_id=tenant_id,
            version=1,
            business_name=business_name,  # already cleaned and bounded by the caller
            created_by_user_id=owner_id,
        )
    )
    session.flush()


def save_profile(
    session: Session,
    *,
    tenant_id: uuid.UUID,
    actor_user_id: uuid.UUID,
    actor_device_id: uuid.UUID | None,
    fields: dict[str, Any],
    base_version: int,
) -> tuple[dict[str, Any], bool]:
    """Append a new version if anything changed; otherwise return the current one.

    `base_version` is the version the form was filled from. If someone has saved since
    (another phone of the owner's), this refuses with STALE_VERSION (409) rather than
    silently writing the old values back over the newer ones (review, F6).

    Saving identical details is a no-op (`changed` False), so a retry or a second tap
    never creates a version nobody asked for. A per-shop advisory lock serialises two
    concurrent saves, so they cannot both claim version N+1, and makes the base-version
    check and the append one step.
    """
    clean = _normalise(fields)
    session.execute(
        text("SELECT pg_advisory_xact_lock(:ns, hashtext(:t))"),
        {"ns": _PROFILE_LOCK_NAMESPACE, "t": str(tenant_id)},
    )
    current = current_profile(session, tenant_id=tenant_id)
    shop = session.get(Shop, tenant_id)
    changed = [name for name in _COMPARED if getattr(current, name) != clean[name]]
    if not changed:
        if shop.name != clean["business_name"]:
            # Only the shop row had drifted (e.g. a pre-F6 name longer than 120): bring
            # it into line without writing a version nobody asked for.
            session.execute(
                update(Shop).where(Shop.id == tenant_id).values(name=clean["business_name"])
            )
        return profile_dict(current), False
    if base_version != current.version:
        raise AppError(
            ErrorCode.STALE_VERSION,
            details={"field": "base_version", "current_version": current.version},
        )

    new = ShopProfile(
        tenant_id=tenant_id,
        version=current.version + 1,
        created_by_user_id=actor_user_id,
        **clean,
    )
    session.add(new)
    session.flush()
    if shop.name != clean["business_name"]:
        # `shop.name` is what sign-in and bootstrap read; compared with the shop row
        # itself, not the last version, so the two can never drift apart (review, F6).
        session.execute(
            update(Shop).where(Shop.id == tenant_id).values(name=clean["business_name"])
        )
    audit.record(
        session,
        tenant_id=tenant_id,
        action=AuditAction.SHOP_PROFILE_UPDATED,
        actor_user_id=actor_user_id,
        actor_device_id=actor_device_id,
        target_type="shop_profile",
        target_id=str(new.version),
        # Field names only: the values are on the version row itself.
        detail={"version": new.version, "changed": changed},
    )
    session.refresh(new)
    return profile_dict(new), True
