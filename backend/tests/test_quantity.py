"""Quantity core, including the spoken units a kirana shop actually uses."""

from __future__ import annotations

from decimal import Decimal

import pytest
from hypothesis import given
from hypothesis import strategies as st

from bahisaathi.core.quantity import (
    BaseUnit,
    QuantityError,
    convert_spoken_unit,
    ensure_quantity,
    format_quantity,
    from_milli,
    to_milli,
)


class TestFloatsAreRejected:
    @pytest.mark.parametrize("value", [1.5, 0.1, 100.0])
    def test_ensure_rejects_float(self, value: float) -> None:
        with pytest.raises(QuantityError, match="float"):
            ensure_quantity(value)

    def test_rejects_bool(self) -> None:
        with pytest.raises(QuantityError, match="bool"):
            ensure_quantity(True)


class TestMilliRoundTrip:
    @pytest.mark.parametrize(
        ("qty", "milli"),
        [("1.5", 1500), ("0.001", 1), ("1000", 1_000_000), ("0", 0), ("-2.25", -2250)],
    )
    def test_known_values(self, qty: str, milli: int) -> None:
        assert to_milli(Decimal(qty)) == milli
        assert from_milli(milli) == Decimal(qty)

    @given(st.integers(min_value=-10**12, max_value=10**12))
    def test_round_trip_is_exact(self, milli: int) -> None:
        """The device stores integers, the server stores NUMERIC(18,3).

        If this conversion were lossy, stock would drift between the phone and the
        server and the Milestone 6 gate ("stock matches movements") could never hold.
        """
        assert to_milli(from_milli(milli)) == milli

    def test_rejects_more_than_three_decimals(self) -> None:
        with pytest.raises(QuantityError, match="decimal places"):
            ensure_quantity("1.2345")


class TestSpokenUnits:
    @pytest.mark.parametrize(
        ("amount", "unit", "base", "expected"),
        [
            # The spoken fractions from the spec, once the number parser has turned
            # the words into a value: aadha 1/2, pao 1/4, sava 1.25, dedh 1.5,
            # dhai 2.5, paune do 1.75.
            ("0.5", "kg", BaseUnit.GRAM, "500"),  # aadha kilo
            ("0.25", "kg", BaseUnit.GRAM, "250"),  # pao kilo
            ("1.25", "kg", BaseUnit.GRAM, "1250"),  # sava kilo
            ("1.5", "kg", BaseUnit.GRAM, "1500"),  # dedh kilo
            ("2.5", "kg", BaseUnit.GRAM, "2500"),  # dhai kilo
            ("1.75", "kg", BaseUnit.GRAM, "1750"),  # paune do kilo
            ("0.5", "litre", BaseUnit.MILLILITRE, "500"),  # aadha litre
            ("1", "dozen", BaseUnit.PIECE, "12"),
            ("0.5", "darjan", BaseUnit.PIECE, "6"),  # aadha darjan
            ("250", "g", BaseUnit.GRAM, "250"),
            ("3", "piece", BaseUnit.PIECE, "3"),
        ],
    )
    def test_fixed_conversions(
        self, amount: str, unit: str, base: BaseUnit, expected: str
    ) -> None:
        assert convert_spoken_unit(amount, unit, base) == Decimal(expected).quantize(
            Decimal("0.001")
        )

    def test_unknown_unit_raises_rather_than_guessing(self) -> None:
        """"Ek packet" means nothing without a per-product conversion.

        The spec is explicit: never guess a quantity or unit. Assuming a packet is a
        kilo is how a khata goes wrong quietly, so this must raise and the caller must
        ask.
        """
        with pytest.raises(QuantityError, match="ask the user"):
            convert_spoken_unit("1", "packet", BaseUnit.GRAM)

    def test_product_conversion_is_used_when_supplied(self) -> None:
        # This shop's atta packet is 5 kg.
        result = convert_spoken_unit(
            "2", "packet", BaseUnit.GRAM, product_conversion=Decimal("5000")
        )
        assert result == Decimal("10000.000")

    def test_product_conversion_overrides_the_fixed_table(self) -> None:
        # A shop selling eggs in trays of 30 can call that a "dozen" if it wants to.
        result = convert_spoken_unit(
            "1", "dozen", BaseUnit.PIECE, product_conversion=Decimal("30")
        )
        assert result == Decimal("30.000")

    def test_rejects_non_positive_product_conversion(self) -> None:
        with pytest.raises(QuantityError, match="positive"):
            convert_spoken_unit(
                "1", "packet", BaseUnit.GRAM, product_conversion=Decimal("0")
            )

    def test_unit_mismatch_is_refused(self) -> None:
        # Litres of a product measured in grams: a resolution error, not a conversion.
        with pytest.raises(QuantityError, match="ask the user"):
            convert_spoken_unit("1", "litre", BaseUnit.GRAM)


class TestFormat:
    @pytest.mark.parametrize(
        ("qty", "unit", "expected"),
        [
            ("1500", BaseUnit.GRAM, "1.5 kg"),
            ("250", BaseUnit.GRAM, "250 g"),
            ("500", BaseUnit.MILLILITRE, "500 ml"),
            ("2000", BaseUnit.MILLILITRE, "2 L"),
            ("12", BaseUnit.PIECE, "12"),
        ],
    )
    def test_reads_naturally(self, qty: str, unit: BaseUnit, expected: str) -> None:
        assert format_quantity(Decimal(qty), unit) == expected
