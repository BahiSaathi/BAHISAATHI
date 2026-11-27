"""Money. Integer paise only.

CLAUDE.md rule 2: no floating point anywhere in a money path. Every function here
rejects `float` at the boundary rather than silently coercing it, because a float that
gets this far is a bug somewhere upstream and the cheapest place to find it is here.
"""

from __future__ import annotations

from decimal import ROUND_HALF_UP, Decimal, localcontext
from typing import Final

__all__ = [
    "MoneyError",
    "Paise",
    "allocate_paise",
    "ensure_paise",
    "format_rupees",
    "multiply_paise",
    "parse_rupees_str",
    "round_half_up_paise",
]

Paise = int

# BIGINT upper bound. ~92 quadrillion rupees, so this is a sanity rail for corrupt
# input rather than a real business limit.
MAX_PAISE: Final[int] = 9_223_372_036_854_775_807
MIN_PAISE: Final[int] = -9_223_372_036_854_775_808


class MoneyError(ValueError):
    """Raised when a value cannot be treated as money."""


def ensure_paise(value: object, *, field: str = "amount") -> Paise:
    """Accept an int, reject everything that could lose precision.

    `bool` is an int subclass in Python, so it is excluded explicitly: `True` silently
    becoming 1 paisa is the kind of thing that only shows up in a customer's ledger.
    """
    if isinstance(value, bool):
        raise MoneyError(f"{field}: bool is not money")
    if isinstance(value, float):
        raise MoneyError(f"{field}: float is never allowed for money, got {value!r}")
    if isinstance(value, Decimal):
        if value != value.to_integral_value():
            raise MoneyError(f"{field}: fractional paise not allowed, got {value}")
        value = int(value)
    if not isinstance(value, int):
        raise MoneyError(f"{field}: expected int paise, got {type(value).__name__}")
    if not MIN_PAISE <= value <= MAX_PAISE:
        raise MoneyError(f"{field}: {value} outside BIGINT range")
    return value


def round_half_up_paise(value: Decimal) -> Paise:
    """Round an exact Decimal to whole paise, half away from zero.

    Half-up on the magnitude, so -0.5 goes to -1 and 0.5 goes to 1. Symmetry matters
    because a reversal must undo its original exactly; a mode that treats the two signs
    differently leaves a paisa behind on every reversal of a rounded amount.
    """
    if isinstance(value, float):
        raise MoneyError("round_half_up_paise: float input is never allowed")
    if not isinstance(value, Decimal):
        raise MoneyError(
            f"round_half_up_paise: expected Decimal, got {type(value).__name__}"
        )
    if not value.is_finite():
        raise MoneyError(f"round_half_up_paise: non-finite value {value}")
    with localcontext() as ctx:
        ctx.prec = 40
        return int(value.quantize(Decimal(1), rounding=ROUND_HALF_UP))


def multiply_paise(unit_price_paise: Paise, quantity: Decimal) -> Paise:
    """unit price x quantity -> paise, rounded half-up at the line.

    This is the only sanctioned way to turn a price and a quantity into a line total.
    """
    price = ensure_paise(unit_price_paise, field="unit_price_paise")
    if isinstance(quantity, float):
        raise MoneyError("multiply_paise: float quantity is never allowed")
    if not isinstance(quantity, Decimal):
        raise MoneyError(
            f"multiply_paise: expected Decimal quantity, got {type(quantity).__name__}"
        )
    with localcontext() as ctx:
        ctx.prec = 40
        return round_half_up_paise(Decimal(price) * quantity)


def allocate_paise(total: Paise, weights: list[int]) -> list[Paise]:
    """Split `total` across `weights` so the parts sum to exactly `total`.

    Largest-remainder: floor every share, then hand the leftover paise out one at a
    time to the largest remainders. Used for splitting a bill-level discount or a
    rounding adjustment across lines. The point is that the parts always add back up to
    the whole, which naive per-line rounding does not guarantee.
    """
    total = ensure_paise(total, field="total")
    if not weights:
        raise MoneyError("allocate_paise: no weights")
    for w in weights:
        if isinstance(w, bool) or not isinstance(w, int) or w < 0:
            raise MoneyError(f"allocate_paise: weights must be non-negative ints, got {w!r}")
    weight_sum = sum(weights)
    if weight_sum == 0:
        raise MoneyError("allocate_paise: weights sum to zero")

    shares: list[int] = []
    remainders: list[tuple[int, int]] = []  # (remainder, index)
    for i, w in enumerate(weights):
        numerator = total * w
        share, rem = divmod(abs(numerator), weight_sum)
        share = share if numerator >= 0 else -share
        shares.append(share)
        remainders.append((rem, i))

    leftover = total - sum(shares)
    step = 1 if leftover >= 0 else -1
    remainders.sort(key=lambda t: (-t[0], t[1]))
    pos = 0
    while leftover != 0:
        shares[remainders[pos % len(remainders)][1]] += step
        leftover -= step
        pos += 1
    return shares


def format_rupees(paise: Paise) -> str:
    """Display only. Never feed this back into a calculation."""
    paise = ensure_paise(paise)
    sign = "-" if paise < 0 else ""
    whole, frac = divmod(abs(paise), 100)
    return f"{sign}{whole}.{frac:02d}"


def parse_rupees_str(text: str) -> Paise:
    """Parse a rupee string such as "1234.50" into paise, exactly.

    Deliberately string-in: parsing user or JSON input via float would defeat the
    whole representation.
    """
    if not isinstance(text, str):
        raise MoneyError(f"parse_rupees_str: expected str, got {type(text).__name__}")
    cleaned = text.strip().replace(",", "")
    if not cleaned:
        raise MoneyError("parse_rupees_str: empty")
    try:
        dec = Decimal(cleaned)
    except Exception as exc:
        raise MoneyError(f"parse_rupees_str: cannot parse {text!r}") from exc
    if not dec.is_finite():
        raise MoneyError(f"parse_rupees_str: non-finite {text!r}")
    if -dec.as_tuple().exponent > 2:  # type: ignore[operator]
        raise MoneyError(f"parse_rupees_str: more than 2 decimal places in {text!r}")
    with localcontext() as ctx:
        ctx.prec = 40
        return round_half_up_paise(dec * 100)
