"""Quantity. Fixed-precision decimals with an explicit base unit.

Decision D-006: base units are GRAM, MILLILITRE and PIECE, stored as NUMERIC(18,3) on
the server and integer milli-base-units on the device. Conversion is x1000 and exactly
reversible, which is what lets SQLite (no decimal type) hold the same values without
drift.

Real kirana quantities are exact integers in base units: 250 g, 500 ml, 1.5 kg, 12
pieces. The three decimal places exist only so that an odd product needing a fraction
of a piece never forces a migration.
"""

from __future__ import annotations

from decimal import ROUND_HALF_UP, Decimal, localcontext
from enum import StrEnum
from typing import Final

__all__ = [
    "QTY_SCALE",
    "BaseUnit",
    "QuantityError",
    "convert_spoken_unit",
    "ensure_quantity",
    "format_quantity",
    "from_milli",
    "quantize_result",
    "to_milli",
]

QTY_SCALE: Final[int] = 3
_QTY_EXP: Final[Decimal] = Decimal(1).scaleb(-QTY_SCALE)  # 0.001
MAX_QTY: Final[Decimal] = Decimal("999999999999.999")  # NUMERIC(18,3)


class BaseUnit(StrEnum):
    GRAM = "GRAM"
    MILLILITRE = "MILLILITRE"
    PIECE = "PIECE"


class QuantityError(ValueError):
    """Raised when a value cannot be treated as a quantity."""


# Spoken units that convert to a base unit with no product-specific knowledge.
# Anything not here -- packet, bori, patti, dozen-of-what -- needs a
# product_unit_conversion row, and a spoken unit with no row is an ambiguity to ask
# about, never a guess. See ARCHITECTURE.md section 5.
_FIXED_CONVERSIONS: Final[dict[tuple[str, BaseUnit], Decimal]] = {
    ("kg", BaseUnit.GRAM): Decimal(1000),
    ("kilo", BaseUnit.GRAM): Decimal(1000),
    ("g", BaseUnit.GRAM): Decimal(1),
    ("gram", BaseUnit.GRAM): Decimal(1),
    ("litre", BaseUnit.MILLILITRE): Decimal(1000),
    ("l", BaseUnit.MILLILITRE): Decimal(1000),
    ("ml", BaseUnit.MILLILITRE): Decimal(1),
    ("piece", BaseUnit.PIECE): Decimal(1),
    ("nag", BaseUnit.PIECE): Decimal(1),
    ("adad", BaseUnit.PIECE): Decimal(1),
    ("dozen", BaseUnit.PIECE): Decimal(12),
    ("darjan", BaseUnit.PIECE): Decimal(12),
}


def ensure_quantity(value: object, *, field: str = "qty_base") -> Decimal:
    """Coerce to an exact Decimal at 3 decimal places, rejecting floats.

    Accepts int, Decimal or a decimal *string*. Rejects float outright: 0.1 is not
    0.1 and a quantity that drifts turns into a stock figure that will not reconcile.
    """
    if isinstance(value, bool):
        raise QuantityError(f"{field}: bool is not a quantity")
    if isinstance(value, float):
        raise QuantityError(f"{field}: float is never allowed, got {value!r}")
    if isinstance(value, int):
        dec = Decimal(value)
    elif isinstance(value, Decimal):
        dec = value
    elif isinstance(value, str):
        try:
            dec = Decimal(value.strip())
        except Exception as exc:
            raise QuantityError(f"{field}: cannot parse {value!r}") from exc
    else:
        raise QuantityError(
            f"{field}: expected int, Decimal or str, got {type(value).__name__}"
        )

    if not dec.is_finite():
        raise QuantityError(f"{field}: non-finite {value!r}")
    exponent = dec.as_tuple().exponent
    if isinstance(exponent, int) and -exponent > QTY_SCALE:
        raise QuantityError(
            f"{field}: more than {QTY_SCALE} decimal places in {value!r}"
        )
    if abs(dec) > MAX_QTY:
        raise QuantityError(f"{field}: {dec} exceeds NUMERIC(18,3)")
    with localcontext() as ctx:
        ctx.prec = 40
        return dec.quantize(_QTY_EXP, rounding=ROUND_HALF_UP)


def quantize_result(value: Decimal, *, field: str = "qty_base") -> Decimal:
    """Round a *computed* quantity to 3 decimal places.

    `ensure_quantity` is strict about input: a caller supplying 1.2345 kg has a bug, so
    rejecting it surfaces that bug. But a computed value legitimately carries more
    precision — multiplying two 3-decimal values gives six — and rounding it is correct
    rather than an error. Keeping the two separate means strictness lands on input,
    where it catches mistakes, instead of on arithmetic, where it only gets in the way.
    """
    if isinstance(value, float):
        raise QuantityError(f"{field}: float is never allowed, got {value!r}")
    if not isinstance(value, Decimal):
        raise QuantityError(f"{field}: expected Decimal, got {type(value).__name__}")
    if not value.is_finite():
        raise QuantityError(f"{field}: non-finite {value!r}")
    with localcontext() as ctx:
        ctx.prec = 40
        rounded = value.quantize(_QTY_EXP, rounding=ROUND_HALF_UP)
    if abs(rounded) > MAX_QTY:
        raise QuantityError(f"{field}: {rounded} exceeds NUMERIC(18,3)")
    return rounded


def to_milli(qty: object, *, field: str = "qty_base") -> int:
    """Server Decimal -> device integer milli-base-units. Exact."""
    dec = ensure_quantity(qty, field=field)
    with localcontext() as ctx:
        ctx.prec = 40
        scaled = dec.scaleb(QTY_SCALE)
    if scaled != scaled.to_integral_value():
        raise QuantityError(f"{field}: {dec} is not representable in milli-units")
    return int(scaled)


def from_milli(milli: int, *, field: str = "qty_milli") -> Decimal:
    """Device integer milli-base-units -> server Decimal. Exact inverse of to_milli."""
    if isinstance(milli, bool) or not isinstance(milli, int):
        raise QuantityError(f"{field}: expected int, got {type(milli).__name__}")
    with localcontext() as ctx:
        ctx.prec = 40
        return Decimal(milli).scaleb(-QTY_SCALE).quantize(_QTY_EXP)


def convert_spoken_unit(
    amount: object,
    spoken_unit: str,
    base_unit: BaseUnit,
    *,
    product_conversion: Decimal | None = None,
) -> Decimal:
    """Turn "dedh kilo" (1.5, "kg") into base units for a product.

    `product_conversion` is one spoken unit expressed in base units, from
    product_unit_conversion. It wins over the fixed table so a shop can define its own
    "packet" per product. With neither a fixed rule nor a row, this raises -- the caller
    must ask the shopkeeper. Guessing that a packet is 1 kg is how a khata goes wrong
    quietly.
    """
    qty = ensure_quantity(amount, field="spoken_amount")
    unit_key = spoken_unit.strip().lower()

    if product_conversion is not None:
        factor = ensure_quantity(product_conversion, field="product_conversion")
        if factor <= 0:
            raise QuantityError(f"product_conversion for {unit_key!r} must be positive")
    else:
        factor = _FIXED_CONVERSIONS.get((unit_key, base_unit))  # type: ignore[assignment]
        if factor is None:
            raise QuantityError(
                f"no conversion from {spoken_unit!r} to {base_unit}: ask the user"
            )

    with localcontext() as ctx:
        ctx.prec = 40
        product = qty * factor
    return quantize_result(product)


def format_quantity(qty: Decimal, base_unit: BaseUnit) -> str:
    """Display only. Shows kg/litre where that reads more naturally than g/ml."""
    dec = ensure_quantity(qty)
    if base_unit is BaseUnit.GRAM and abs(dec) >= 1000:
        return f"{(dec / 1000).normalize():f} kg"
    if base_unit is BaseUnit.MILLILITRE and abs(dec) >= 1000:
        return f"{(dec / 1000).normalize():f} L"
    suffix = {BaseUnit.GRAM: "g", BaseUnit.MILLILITRE: "ml", BaseUnit.PIECE: ""}[base_unit]
    return f"{dec.normalize():f} {suffix}".strip()
