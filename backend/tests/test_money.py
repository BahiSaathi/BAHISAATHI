"""Money core. Property-based where the property is what matters."""

from __future__ import annotations

from decimal import Decimal

import pytest
from hypothesis import given
from hypothesis import strategies as st

from bahisaathi.core.money import (
    MoneyError,
    allocate_paise,
    ensure_paise,
    format_rupees,
    multiply_paise,
    parse_rupees_str,
    round_half_up_paise,
)


class TestFloatsAreRejected:
    """CLAUDE.md rule 2. These tests exist to stay failing if someone relaxes the type."""

    @pytest.mark.parametrize("value", [1.0, 0.1, 100.5, -3.7, 1e10])
    def test_ensure_paise_rejects_float(self, value: float) -> None:
        with pytest.raises(MoneyError, match="float"):
            ensure_paise(value)

    def test_ensure_paise_rejects_bool(self) -> None:
        # bool is an int subclass, so True would otherwise become 1 paisa.
        with pytest.raises(MoneyError, match="bool"):
            ensure_paise(True)

    def test_multiply_rejects_float_quantity(self) -> None:
        with pytest.raises(MoneyError, match="float"):
            multiply_paise(100, 1.5)  # type: ignore[arg-type]

    def test_round_rejects_float(self) -> None:
        with pytest.raises(MoneyError, match="float"):
            round_half_up_paise(1.5)  # type: ignore[arg-type]

    def test_parse_rejects_float(self) -> None:
        with pytest.raises(MoneyError, match="expected str"):
            parse_rupees_str(12.5)  # type: ignore[arg-type]


class TestRounding:
    @pytest.mark.parametrize(
        ("value", "expected"),
        [
            ("0.5", 1),
            ("1.5", 2),
            ("2.5", 3),  # half-up, not banker's: 2.5 -> 3, never 2
            ("-0.5", -1),
            ("-1.5", -2),
            ("0.4999", 0),
            ("0.0", 0),
        ],
    )
    def test_half_up_both_signs(self, value: str, expected: int) -> None:
        assert round_half_up_paise(Decimal(value)) == expected

    @given(st.integers(min_value=-10**12, max_value=10**12))
    def test_symmetric_about_zero(self, cents: int) -> None:
        """round(-x) == -round(x).

        Asymmetry here would leave a paisa behind on every reversal of a rounded
        amount, and a ledger that cannot reverse exactly is not append-only in any
        useful sense.
        """
        value = Decimal(cents) / 2
        assert round_half_up_paise(-value) == -round_half_up_paise(value)


class TestMultiply:
    @pytest.mark.parametrize(
        ("price", "qty", "expected"),
        [
            (4000, "1.5", 6000),  # 40.00/kg x 1.5kg = 60.00
            (4000, "0.25", 1000),  # pao kilo
            (4000, "0.125", 500),
            (333, "3", 999),
            (1, "0.5", 1),  # 0.5 paisa rounds up to 1
            (1, "0.4", 0),
            (12345, "0.333", 4111),  # 4110.885 -> 4111
        ],
    )
    def test_line_totals(self, price: int, qty: str, expected: int) -> None:
        assert multiply_paise(price, Decimal(qty)) == expected

    @given(
        st.integers(min_value=0, max_value=10**9),
        st.integers(min_value=0, max_value=10**6),
    )
    def test_whole_quantities_are_exact(self, price: int, units: int) -> None:
        assert multiply_paise(price, Decimal(units)) == price * units


class TestAllocate:
    @pytest.mark.parametrize(
        ("total", "weights", "expected"),
        [
            (100, [1, 1], [50, 50]),
            (101, [1, 1], [51, 50]),  # the odd paisa goes somewhere, never vanishes
            (100, [1, 1, 1], [34, 33, 33]),
            (10, [7, 3], [7, 3]),
            (1, [1, 1, 1], [1, 0, 0]),
            (-101, [1, 1], [-51, -50]),
            (100, [1, 0], [100, 0]),
        ],
    )
    def test_known_splits(self, total: int, weights: list[int], expected: list[int]) -> None:
        assert allocate_paise(total, weights) == expected

    @given(
        st.integers(min_value=-10**9, max_value=10**9),
        st.lists(st.integers(min_value=0, max_value=10**6), min_size=1, max_size=20),
    )
    def test_parts_always_sum_to_the_whole(self, total: int, weights: list[int]) -> None:
        """The reason this function exists.

        Rounding each share independently does not guarantee the parts add back up;
        a bill-level discount split across lines must not change the bill total.
        """
        if sum(weights) == 0:
            pytest.skip("zero weights are rejected")
        assert sum(allocate_paise(total, weights)) == total

    def test_rejects_zero_weights(self) -> None:
        with pytest.raises(MoneyError, match="sum to zero"):
            allocate_paise(100, [0, 0])

    def test_rejects_negative_weight(self) -> None:
        with pytest.raises(MoneyError, match="non-negative"):
            allocate_paise(100, [1, -1])


class TestParseAndFormat:
    @pytest.mark.parametrize(
        ("text", "expected"),
        [
            ("100", 10000),
            ("100.50", 10050),
            ("0.01", 1),
            ("1,234.56", 123456),
            ("-50.25", -5025),
            (" 10 ", 1000),
        ],
    )
    def test_parse(self, text: str, expected: int) -> None:
        assert parse_rupees_str(text) == expected

    def test_parse_rejects_three_decimal_places(self) -> None:
        # Sub-paisa input is a mistake upstream, not something to silently round.
        with pytest.raises(MoneyError, match="2 decimal places"):
            parse_rupees_str("10.555")

    @pytest.mark.parametrize(
        ("paise", "expected"), [(10000, "100.00"), (1, "0.01"), (-5025, "-50.25"), (0, "0.00")]
    )
    def test_format(self, paise: int, expected: str) -> None:
        assert format_rupees(paise) == expected

    @given(st.integers(min_value=-10**12, max_value=10**12))
    def test_format_parse_round_trip(self, paise: int) -> None:
        assert parse_rupees_str(format_rupees(paise)) == paise
