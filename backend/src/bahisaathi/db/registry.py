"""Imports every model so `Base.metadata` is complete.

Alembic autogenerate and the RLS coverage test both read `Base.metadata`. A model that
is not imported here is invisible to both — which would mean a new table silently
shipping without a migration and without row-level security. Every new model module
gets added to this list.
"""

from __future__ import annotations

from bahisaathi.audit import models as audit_models
from bahisaathi.auth import models as auth_models
from bahisaathi.db.base import Base
from bahisaathi.expenses import models as expenses_models
from bahisaathi.inventory import models as inventory_models
from bahisaathi.ledger import models as ledger_models
from bahisaathi.purchasing import models as purchasing_models
from bahisaathi.sync import models as sync_models
from bahisaathi.tenancy import models as tenancy_models
from bahisaathi.voice import models as voice_models

__all__ = ["ALL_MODEL_MODULES", "Base"]

ALL_MODEL_MODULES = (
    tenancy_models,
    auth_models,
    audit_models,
    sync_models,
    ledger_models,
    inventory_models,
    purchasing_models,
    expenses_models,
    voice_models,
)
