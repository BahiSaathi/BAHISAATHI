"""Request and response models.

Money crosses the wire as an integer field named `*_paise`. Quantities cross as a
decimal *string*. Neither is ever a JSON float: JSON numbers decode to IEEE doubles in
most clients, which is exactly the float CLAUDE.md rule 2 bans.

That ban is *enforced* on `Strict`, not merely documented here -- see
`_money_is_never_a_json_float` below.
"""

from __future__ import annotations

import base64
import datetime as dt
import uuid
from typing import Any

from pydantic import BaseModel, ConfigDict, Field, ValidationInfo, field_validator

from bahisaathi.core.money import ensure_paise


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid")

    @field_validator("*", mode="before")
    @classmethod
    def _money_is_never_a_json_float(cls, value: Any, info: ValidationInfo) -> Any:
        """Reject a JSON float (or bool) in any `*_paise` field, before coercion.

        `mode="before"` is the whole point. Pydantic's lax `int` coercion turns a JSON
        float with a zero fractional part into an `int` *before* an ordinary (after)
        validator ever sees it, so `{"amount_paise": 500.0}` reached
        `core.money.ensure_paise` as a plain `500` and was accepted silently -- while
        `500.5` was rejected with Pydantic's own `int_from_float`. A money boundary
        that accepts half the floats it is given is not a boundary. Decision D-019 is
        explicit: money and quantities in JSON are integers or decimal strings, never
        JSON numbers with a decimal point, because a JSON number is an IEEE double in
        most clients and `500.0` is simply the one that happened to survive the round
        trip intact this time. `bool` is excluded for the same reason
        `ensure_paise` excludes it: `true` is also coerced to `1` by lax `int`, and a
        request that quietly became one paisa only ever surfaces in a customer's
        ledger.

        Declared on `Strict` with the `"*"` wildcard and keyed on the `_paise` field
        suffix, rather than listed per model, so it covers every money field in this
        file -- request and response alike -- and keeps covering the next one somebody
        adds without them having to remember this exists. Non-money fields are passed
        through untouched; the per-field `ensure_paise` validators below still run
        afterwards and remain the check on range and type.
        """
        name = info.field_name or ""
        if name.endswith("_paise") and isinstance(value, bool | float):
            raise ValueError(
                f"{name} must be an integer number of paise, "
                f"not {type(value).__name__} {value!r}"
            )
        return value


class OtpRequestIn(Strict):
    phone: str = Field(min_length=10, max_length=20)


class OtpRequestOut(Strict):
    request_id: uuid.UUID
    expires_in_s: int
    # True only when an SMS actually reached a phone. The console development sender
    # returns False, so the app can say "check the server log" rather than implying a
    # message is on its way.
    delivered_to_phone: bool
    sender: str


class OtpVerifyIn(Strict):
    request_id: uuid.UUID
    code: str = Field(min_length=4, max_length=8)
    phone: str = Field(min_length=10, max_length=20)
    # SubjectPublicKeyInfo DER, base64, NIST P-256, generated in the Android Keystore.
    device_public_key_b64: str
    device_kind: str = "PERSONAL"
    model: str | None = None
    os_version: str | None = None
    app_version: str | None = None

    @field_validator("device_public_key_b64")
    @classmethod
    def _decodable(cls, v: str) -> str:
        try:
            base64.b64decode(v, validate=True)
        except Exception as exc:
            raise ValueError("device_public_key_b64 is not valid base64") from exc
        return v

    @field_validator("device_kind")
    @classmethod
    def _known_kind(cls, v: str) -> str:
        if v not in {"PERSONAL", "SHARED"}:
            raise ValueError("device_kind must be PERSONAL or SHARED")
        return v

    @property
    def device_public_key_der(self) -> bytes:
        return base64.b64decode(self.device_public_key_b64)


class GoogleIdentityIn(Strict):
    id_token: str = Field(min_length=20, max_length=16384)


class GoogleDeviceIn(GoogleIdentityIn):
    device_public_key_b64: str
    device_kind: str = "PERSONAL"
    model: str | None = None
    os_version: str | None = None
    app_version: str | None = None

    @field_validator("device_public_key_b64")
    @classmethod
    def _google_key_decodable(cls, value: str) -> str:
        try:
            base64.b64decode(value, validate=True)
        except Exception as exc:
            raise ValueError("device_public_key_b64 is not valid base64") from exc
        return value

    @field_validator("device_kind")
    @classmethod
    def _google_device_kind(cls, value: str) -> str:
        if value not in {"PERSONAL", "SHARED"}:
            raise ValueError("device_kind must be PERSONAL or SHARED")
        return value

    @property
    def device_public_key_der(self) -> bytes:
        return base64.b64decode(self.device_public_key_b64)

    @property
    def device_info(self) -> dict[str, str | None]:
        return {
            "model": self.model,
            "os_version": self.os_version,
            "app_version": self.app_version,
        }


class GoogleShopCreateIn(GoogleDeviceIn):
    shop_name: str = Field(min_length=1, max_length=120)
    owner_name: str = Field(min_length=1, max_length=120)


class GoogleOwnerClaimIn(GoogleDeviceIn):
    phone: str = Field(min_length=10, max_length=20)
    recovery_code: str = Field(min_length=16, max_length=40)


class GoogleHelperInviteIn(Strict):
    email: str = Field(min_length=3, max_length=320)
    display_name: str = Field(min_length=1, max_length=120)


class SignInOut(Strict):
    access_token: str
    refresh_token: str
    expires_in_s: int
    tenant_id: uuid.UUID
    user_id: uuid.UUID
    device_id: uuid.UUID
    role: str
    seq_prefix: str
    needs_pin_setup: bool


class GoogleShopCreateOut(Strict):
    session: SignInOut
    recovery_code: str


class GoogleOwnerClaimOut(Strict):
    session: SignInOut
    recovery_code: str


class GoogleSignInOut(Strict):
    status: str
    session: SignInOut | None = None


class RefreshIn(Strict):
    refresh_token: str


class RefreshOut(Strict):
    access_token: str
    refresh_token: str
    expires_in_s: int


class PinSetIn(Strict):
    pin: str = Field(min_length=4, max_length=8)
    # Required when a PIN already exists: replacing it needs the current one (F7.4).
    current_pin: str | None = Field(default=None, min_length=4, max_length=8)


class PinResetIn(Strict):
    """F7.4: a forgotten owner PIN, reset with the shop's recovery code."""

    recovery_code: str = Field(min_length=16, max_length=40)
    new_pin: str = Field(min_length=4, max_length=8)


class PinResetStateOut(Strict):
    """A pending no-code PIN reset (F7.4): effective 24 hours after it was asked for."""

    user_id: uuid.UUID
    requested_at: str
    effective_at: str
    ready: bool


class RecoveryCodeOut(Strict):
    """Shown once: only its hash is kept."""

    recovery_code: str


class PinVerifyIn(Strict):
    pin: str = Field(min_length=4, max_length=8)


class PinVerifyOut(Strict):
    ok: bool
    access_token: str | None = None
    expires_in_s: int | None = None


class BiometricStatusOut(Strict):
    """D-065: may this phone use fingerprint for this person, and is it on."""

    allowed: bool
    enabled: bool
    key_id: uuid.UUID | None = None


class BiometricEnrollIn(Strict):
    # SubjectPublicKeyInfo DER, base64, of the phone's fingerprint-bound P-256 key.
    public_key_b64: str = Field(min_length=40, max_length=400)


class BiometricEnrollOut(Strict):
    key_id: uuid.UUID


class BiometricChallengeOut(Strict):
    challenge: str
    expires_in_s: int


class BiometricVerifyIn(Strict):
    challenge: str = Field(min_length=20, max_length=2000)
    signature_b64: str = Field(min_length=20, max_length=400)


class CreateShopIn(Strict):
    # 120: the longest business name a profile (and an invoice) holds (F6, D-052).
    shop_name: str = Field(min_length=1, max_length=120)
    owner_phone: str = Field(min_length=10, max_length=20)
    owner_name: str = Field(min_length=1, max_length=120)


class CreateShopOut(Strict):
    tenant_id: uuid.UUID
    owner_user_id: uuid.UUID
    # Shown once, never retrievable. Only its hash is kept.
    recovery_code: str


class AddHelperIn(Strict):
    phone: str = Field(min_length=10, max_length=20)
    display_name: str = Field(min_length=1, max_length=120)


class AddHelperOut(Strict):
    user_id: uuid.UUID


class DeviceOut(Strict):
    id: uuid.UUID
    kind: str
    seq_prefix: str
    model: str | None
    last_sync_at: str | None
    revoked_at: str | None
    # Wrong PINs typed into "switch profile" on this phone (F7.4): the owner sees them.
    switch_fail_count: int = 0
    switch_locked_until: str | None = None


# ------------------------------------------------------------------ ledger


class CreateCustomerIn(Strict):
    name: str = Field(min_length=1, max_length=120)
    phone: str | None = Field(default=None, min_length=10, max_length=20)
    credit_limit_paise: int = 0
    opening_balance_paise: int = 0
    # Always required, matching RecordUdhaarIn/RecordPaymentIn exactly rather than
    # inventing a third convention. Used whether or not opening_balance_paise is 0:
    # ledger/service.create_customer checks it unconditionally, recovering the
    # customer a replay already created off sync_envelope.customer_id rather than off
    # a txn that a zero-balance create never posts.
    idempotency_key: uuid.UUID

    @field_validator("credit_limit_paise")
    @classmethod
    def _credit_limit_is_paise(cls, v: int) -> int:
        return ensure_paise(v, field="credit_limit_paise")

    @field_validator("opening_balance_paise")
    @classmethod
    def _opening_balance_is_paise(cls, v: int) -> int:
        return ensure_paise(v, field="opening_balance_paise")


class CustomerOut(Strict):
    id: uuid.UUID
    name: str
    credit_limit_paise: int
    # Null in a helper's customer list (counter view, D-053); always set for one customer.
    balance_paise: int | None
    created_at: str
    # Taken off the list by the owner (D-072); only listed when asked for.
    archived: bool = False


class ArchivePartiesIn(Strict):
    """D-072: take customers (or suppliers) off the list, or bring them back."""

    ids: list[uuid.UUID] = Field(min_length=1, max_length=100)
    archived: bool


class ArchivePartiesOut(Strict):
    ids: list[uuid.UUID]
    archived: bool


class CustomerLedgerEntryOut(Strict):
    txn_id: uuid.UUID
    kind: str
    amount_paise: int
    note: str | None
    occurred_at: str
    recorded_at: str
    running_balance_paise: int
    # F7.6 (D-064): set on a REVERSAL -- the entry it takes back.
    reverses_txn_id: uuid.UUID | None = None
    # Set on an entry the owner took back: by which reversal, when, by whom, and why.
    reversed_by_txn_id: uuid.UUID | None = None
    reversed_at: str | None = None
    reversed_by_name: str | None = None
    reversal_reason: str | None = None
    # The owner may still take this entry back (plain udhaar, payment, opening balance).
    reversible: bool = False
    # What is still unsettled of this entry, signed like `amount_paise` (payments settle
    # the oldest udhaar first). `settled`: nothing is left, so the app hides it (D-073).
    open_paise: int = 0
    settled: bool = False


class ReverseEntriesIn(Strict):
    """F7.6: take back one or more of this customer's khata entries, all or nothing."""

    txn_ids: list[uuid.UUID] = Field(min_length=1, max_length=50)
    reason: str | None = Field(default=None, max_length=200)
    occurred_at: dt.datetime
    business_date: dt.date
    idempotency_key: uuid.UUID


class ReversalOut(Strict):
    txn_id: uuid.UUID
    reversal_txn_id: uuid.UUID


class ReverseEntriesOut(Strict):
    reversals: list[ReversalOut]
    new_balance_paise: int


class RecordUdhaarIn(Strict):
    amount_paise: int
    note: str | None = Field(default=None, max_length=500)
    occurred_at: dt.datetime
    business_date: dt.date
    idempotency_key: uuid.UUID

    @field_validator("amount_paise")
    @classmethod
    def _amount_is_paise(cls, v: int) -> int:
        amount = ensure_paise(v, field="amount_paise")
        if amount <= 0:
            raise ValueError("amount_paise must be positive")
        return amount


class RecordUdhaarOut(Strict):
    txn_id: uuid.UUID
    new_balance_paise: int


class RecordPaymentIn(Strict):
    amount_paise: int
    method: str
    note: str | None = Field(default=None, max_length=500)
    occurred_at: dt.datetime
    business_date: dt.date
    idempotency_key: uuid.UUID

    @field_validator("amount_paise")
    @classmethod
    def _amount_is_paise(cls, v: int) -> int:
        amount = ensure_paise(v, field="amount_paise")
        if amount <= 0:
            raise ValueError("amount_paise must be positive")
        return amount

    @field_validator("method")
    @classmethod
    def _known_method(cls, v: str) -> str:
        if v not in {"CASH", "DIGITAL"}:
            raise ValueError("method must be CASH or DIGITAL")
        return v


class RecordPaymentOut(Strict):
    txn_id: uuid.UUID
    new_balance_paise: int


class DashboardSummaryOut(Strict):
    business_date: dt.date
    # Net sales of SALE transactions that day (D-043) -- not "total value moved".
    total_paise: int
    money_in_paise: int
    money_out_paise: int


class BriefingDueOut(Strict):
    customer_id: uuid.UUID
    name: str
    balance_paise: int


class BriefingOut(Strict):
    """Charan C: the day's hisaab, as figures and as one sentence to show and speak.
    Every figure is computed by `ledger.service.daily_briefing`, never by a model."""

    business_date: dt.date
    text: str
    total_paise: int
    money_in_paise: int
    money_out_paise: int
    top_dues: list[BriefingDueOut]


class DueAgeingOut(Strict):
    """C2 (D-067): one customer's unpaid udhaar and how old it is (FIFO)."""

    customer_id: uuid.UUID
    name: str
    balance_paise: int
    oldest_date: dt.date
    days: int
    d0_30_paise: int
    d31_60_paise: int
    d61_plus_paise: int


class ReminderOut(Strict):
    """C2 (D-067): a reminder draft the owner reads and sends from their own phone.
    `text` is null when the customer owes nothing."""

    customer_id: uuid.UUID
    name: str
    balance_paise: int
    oldest_date: dt.date | None
    days: int | None
    text: str | None


# ------------------------------------------------------------------------- sales


class SaleLineIn(Strict):
    description: str = Field(min_length=1, max_length=200)
    # A decimal *string*, e.g. "1.500" -- never a JSON number (docs/API.md): JSON
    # numbers become IEEE doubles in most clients, which is the float we ban.
    qty_base: str = Field(min_length=1, max_length=24)
    unit: str | None = Field(default=None, max_length=16)
    unit_price_paise: int
    # Set when the line is an item from Items: the sale then takes it out of stock (F3).
    # Absent for a typed, amount-only line (owner decision D-049).
    product_id: uuid.UUID | None = None

    @field_validator("unit_price_paise")
    @classmethod
    def _price_is_paise(cls, v: int) -> int:
        amount = ensure_paise(v, field="unit_price_paise")
        if amount < 0:
            raise ValueError("unit_price_paise must not be negative")
        return amount


class CreateSaleIn(Strict):
    customer_id: uuid.UUID | None = None
    lines: list[SaleLineIn] = Field(min_length=1, max_length=100)
    discount_paise: int = 0
    cash_paise: int = 0
    digital_paise: int = 0
    note: str | None = Field(default=None, max_length=500)
    occurred_at: dt.datetime
    business_date: dt.date
    idempotency_key: uuid.UUID

    @field_validator("discount_paise", "cash_paise", "digital_paise")
    @classmethod
    def _amount_is_paise(cls, v: int, info: ValidationInfo) -> int:
        amount = ensure_paise(v, field=info.field_name or "amount")
        if amount < 0:
            raise ValueError(f"{info.field_name} must not be negative")
        return amount


class SaleLineOut(Strict):
    seq: int
    product_id: uuid.UUID | None
    description: str
    qty_base: str
    unit: str | None
    unit_price_paise: int
    line_total_paise: int


class SaleSummaryOut(Strict):
    txn_id: uuid.UUID
    bill_number: str | None
    customer_id: uuid.UUID | None
    customer_name: str | None
    total_paise: int
    discount_paise: int
    cash_paise: int
    digital_paise: int
    credit_paise: int
    settlement: str
    has_lines: bool
    note: str | None
    occurred_at: str
    business_date: dt.date
    recorded_at: str


class TransactionOut(Strict):
    """One Daybook entry (F2). Money figures come from the entry's own ledger lines."""

    txn_id: uuid.UUID
    # SALE (itemised bill or udhaar), PAYMENT_IN, OPENING, REVERSAL.
    kind: str
    business_date: dt.date
    occurred_at: str
    recorded_at: str
    party_id: uuid.UUID | None
    party_name: str | None
    bill_number: str | None
    has_lines: bool
    settlement: str | None
    method: str | None
    total_paise: int
    money_in_paise: int
    money_out_paise: int
    # Signed: + added to customers' khata, - taken off it.
    udhaar_change_paise: int
    # F4: 'CUSTOMER' or 'SUPPLIER' for party_id; what the entry changed in supplier dues
    # (+ the shop owes more, - it owes less); the supplier's own bill number.
    party_kind: str | None = None
    supplier_due_change_paise: int = 0
    supplier_bill_no: str | None = None
    # F5: an EXPENSE entry's category name.
    expense_category: str | None = None
    note: str | None


class BusinessProfileIn(Strict):
    """F6 business details. Every field but the name is optional; empty means not set."""

    business_name: str = Field(min_length=1, max_length=120)
    # The version this form was filled from; a stale one is refused with 409 (review, F6).
    base_version: int = Field(ge=1)
    owner_name: str | None = Field(default=None, max_length=80)
    business_type: str | None = Field(default=None, max_length=60)
    phone1: str | None = Field(default=None, max_length=20)
    phone2: str | None = Field(default=None, max_length=20)
    email: str | None = Field(default=None, max_length=120)
    address_line: str | None = Field(default=None, max_length=200)
    city: str | None = Field(default=None, max_length=60)
    state: str | None = Field(default=None, max_length=60)
    pin_code: str | None = Field(default=None, max_length=6)
    licence_no: str | None = Field(default=None, max_length=60)
    # Room for spaces ("27 AAPFU 0939F1ZV"), which the service removes before checking.
    gstin: str | None = Field(default=None, max_length=20)


class BusinessProfileOut(Strict):
    # Versions are append-only; a bill names the version it was issued under (D-052).
    version: int
    business_name: str
    owner_name: str | None
    business_type: str | None
    phone1: str | None
    phone2: str | None
    email: str | None
    address_line: str | None
    city: str | None
    state: str | None
    pin_code: str | None
    licence_no: str | None
    gstin: str | None
    updated_at: str


class SaleOut(SaleSummaryOut):
    lines: list[SaleLineOut]
    # The customer's udhaar after this sale; null for a walk-in cash sale.
    customer_balance_paise: int | None
    # The business details as at billing (F6, D-052): what the invoice prints.
    business: BusinessProfileOut


# ------------------------------------------------------------------ items and stock (F3)


class CreateProductIn(Strict):
    name: str = Field(min_length=1, max_length=120)
    unit: str = Field(default="", max_length=16)
    sale_price_paise: int
    # Reference only until F4's costing; absent/null means unknown, never zero.
    purchase_price_paise: int | None = None
    # Decimal strings in the item's own unit, never JSON numbers.
    low_stock_qty: str | None = Field(default=None, max_length=24)
    opening_stock_qty: str | None = Field(default=None, max_length=24)
    occurred_at: dt.datetime
    business_date: dt.date
    idempotency_key: uuid.UUID
    barcode: str | None = Field(default=None, max_length=64)


class ReadItemsPdfIn(Strict):
    """D-075: a PDF price/item list (base64, at most 5 MB) to read into rows."""

    pdf_b64: str = Field(min_length=100, max_length=7_000_000)


class ImportItemIn(Strict):
    name: str = Field(min_length=1, max_length=120)
    unit: str = Field(default="", max_length=16)
    sale_price_paise: int
    purchase_price_paise: int | None = None
    opening_stock_qty: str | None = Field(default=None, max_length=24)


class ImportItemsIn(Strict):
    items: list[ImportItemIn] = Field(min_length=1, max_length=200)
    occurred_at: dt.datetime
    business_date: dt.date
    idempotency_key: uuid.UUID


class ImportItemsOut(Strict):
    count: int
    product_ids: list[uuid.UUID]


class UpdateProductIn(Strict):
    """Only the fields present are changed; an explicit null clears an optional one."""

    name: str | None = Field(default=None, min_length=1, max_length=120)
    unit: str | None = Field(default=None, max_length=16)
    sale_price_paise: int | None = None
    purchase_price_paise: int | None = None
    low_stock_qty: str | None = Field(default=None, max_length=24)
    archived: bool | None = None
    barcode: str | None = Field(default=None, max_length=64)


class ProductOut(Strict):
    id: uuid.UUID
    name: str
    unit: str
    sale_price_paise: int
    purchase_price_paise: int | None
    low_stock_qty: str | None
    barcode: str | None = None
    # Stock on hand in the item's unit, as a decimal string: SUM of its movements.
    stock_qty: str
    is_negative: bool
    is_low: bool
    archived: bool
    created_at: str
    updated_at: str


class StockAdjustmentIn(Strict):
    # DAMAGE: `qty` lost (positive). CORRECTION: `counted_qty`, what was physically counted.
    reason: str
    qty: str | None = Field(default=None, max_length=24)
    counted_qty: str | None = Field(default=None, max_length=24)
    note: str | None = Field(default=None, max_length=500)
    occurred_at: dt.datetime
    business_date: dt.date
    idempotency_key: uuid.UUID


class StockMovementOut(Strict):
    id: uuid.UUID
    txn_id: uuid.UUID
    reason: str
    # Signed, in the item's unit: + received, - issued.
    qty_base: str
    unit_cost_paise: int | None
    note: str | None
    business_date: dt.date
    occurred_at: str
    recorded_at: str


class StockAdjustmentOut(Strict):
    movement: StockMovementOut
    product: ProductOut


# ------------------------------------------------------- suppliers and purchases (F4)


class CreateSupplierIn(Strict):
    name: str = Field(min_length=1, max_length=120)
    phone: str | None = Field(default=None, min_length=10, max_length=20)
    # Dues from before the app: positive = the shop owes the supplier.
    opening_balance_paise: int = 0
    idempotency_key: uuid.UUID


class SupplierOut(Strict):
    id: uuid.UUID
    name: str
    # What the shop owes this supplier (positive); negative = an advance paid. Null for a
    # helper: supplier dues are the owner's (counter view, D-053).
    balance_paise: int | None
    created_at: str
    archived: bool = False


class PurchaseLineIn(Strict):
    # Items only (D-050): every line is stock received.
    product_id: uuid.UUID
    # A decimal string in the item's own unit, never a JSON number.
    qty_base: str = Field(min_length=1, max_length=24)
    unit_cost_paise: int


class CreatePurchaseIn(Strict):
    supplier_id: uuid.UUID | None = None
    supplier_bill_no: str | None = Field(default=None, max_length=40)
    lines: list[PurchaseLineIn] = Field(min_length=1, max_length=100)
    # Paid now; the rest is owed to the supplier (needs a supplier).
    cash_paise: int = 0
    digital_paise: int = 0
    note: str | None = Field(default=None, max_length=500)
    occurred_at: dt.datetime
    business_date: dt.date
    idempotency_key: uuid.UUID


class PurchaseLineOut(Strict):
    seq: int
    product_id: uuid.UUID
    product_name: str
    unit: str
    qty_base: str
    unit_cost_paise: int
    line_total_paise: int


class PurchaseSummaryOut(Strict):
    txn_id: uuid.UUID
    supplier_id: uuid.UUID | None
    supplier_name: str | None
    supplier_bill_no: str | None
    total_paise: int
    cash_paise: int
    digital_paise: int
    credit_paise: int
    note: str | None
    occurred_at: str
    business_date: dt.date
    recorded_at: str


class PurchaseOut(PurchaseSummaryOut):
    lines: list[PurchaseLineOut]
    supplier_balance_paise: int | None


class PaymentOutIn(Strict):
    amount_paise: int
    method: str
    note: str | None = Field(default=None, max_length=500)
    occurred_at: dt.datetime
    business_date: dt.date
    idempotency_key: uuid.UUID


class PaymentOutOut(Strict):
    txn_id: uuid.UUID
    new_balance_paise: int


# ---------------------------------------------------------------------- expenses (F5)


class ExpenseCategoryOut(Strict):
    id: uuid.UUID
    name: str
    # RENT, ELECTRICITY, ... for a built-in; null for one the owner added.
    builtin_code: str | None


class CreateExpenseCategoryIn(Strict):
    name: str = Field(min_length=1, max_length=60)


class CreateExpenseIn(Strict):
    category_id: uuid.UUID
    amount_paise: int
    # CASH or DIGITAL: an expense is paid when it is recorded (D-051).
    method: str
    note: str | None = Field(default=None, max_length=500)
    reference: str | None = Field(default=None, max_length=60)
    occurred_at: dt.datetime
    business_date: dt.date
    idempotency_key: uuid.UUID


class ExpenseOut(Strict):
    txn_id: uuid.UUID
    category_id: uuid.UUID
    category_name: str
    amount_paise: int
    method: str
    reference: str | None
    note: str | None
    occurred_at: str
    business_date: dt.date
    recorded_at: str


class ExpenseCategoryTotalOut(Strict):
    category_id: uuid.UUID
    name: str
    total_paise: int
    count: int


class ExpenseSummaryOut(Strict):
    """Aggregated over the whole filter -- never over just the returned page."""

    total_paise: int
    count: int
    cash_paise: int
    digital_paise: int
    by_category: list[ExpenseCategoryTotalOut]


class ExpensePageOut(Strict):
    items: list[ExpenseOut]
    # Pass back as `cursor` for the next page; null when there is none.
    next_cursor: str | None
    summary: ExpenseSummaryOut


# ------------------------------------------------------------------ voice (V1, D-057)


class VoiceTicketIn(Strict):
    # Hindi and Hinglish are spoken as hi-IN; English as en-IN. Others wait for the owner.
    language_code: str = Field(default="hi-IN", pattern=r"^(hi-IN|en-IN)$")


class VoiceInterpretIn(Strict):
    """Voice V2: one final transcript to understand. Nothing is written."""

    transcript: str = Field(min_length=1, max_length=1000)
    # The session's memory (kept by the app): recent turns and any open question.
    history: list[dict[str, Any]] = Field(default_factory=list, max_length=20)
    pending: dict[str, Any] | None = None


class VoiceSpeakIn(Strict):
    """Voice V2: a reply to say aloud."""

    text: str = Field(min_length=1, max_length=2000)
    language: str = Field(default="hi-IN", pattern="^(hi-IN|en-IN)$")


class VoiceFillIn(Strict):
    """Voice V2: fill one form (CUSTOMER, ITEM or SALE) from what was said."""

    transcript: str = Field(min_length=1, max_length=1000)
    form: str = Field(pattern="^(CUSTOMER|ITEM|SALE)$")


class BillScanIn(Strict):
    """A bill photo (JPEG/PNG, base64) to read into New Sale lines."""

    image_b64: str = Field(min_length=100, max_length=8_000_000)
    mime: str = Field(pattern="^image/(jpeg|png|webp)$")


class VoiceTicketOut(Strict):
    ticket: str
    expires_in_s: int
    # Audio the stream will accept: the utterance cap, or less if today's shop cap is
    # nearly used up.
    max_utterance_ms: int
    sample_rate_hz: int
    encoding: str  # always "pcm_s16le": 16-bit little-endian mono
    stream_path: str


class VoiceVocabularyOut(Strict):
    """Names only. No balance, limit, price or phone -- the same for owner and helper."""

    version: str
    customers: list[str]
    products: list[str]
    # What is actually sent to the STT vendor (its documented limit is 50 terms).
    keyterms: list[str]
