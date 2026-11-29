"""Weighted-average costing arithmetic (F4, D-050). Offline: no database needed.

The two properties that make the books provable are checked on every step of a
randomised history: an item's costed + uncosted quantity always equals its net movements,
and the pool's value always equals everything received into it minus everything issued.
"""

from __future__ import annotations

import random
from decimal import Decimal

from bahisaathi.inventory import costing
from bahisaathi.inventory.models import ProductCostState

D = Decimal


def _state(uncosted="0", costed="0", total=0) -> ProductCostState:
    return ProductCostState(
        costed_qty=D(costed), costed_total_paise=total, uncosted_qty=D(uncosted)
    )


def test_receive_then_issue_at_weighted_average():
    s = _state()
    r = costing.receive(s, D("10"), 90_000)
    assert (r.inventory_paise, r.catch_up_cogs_paise) == (90_000, 0)
    out = costing.issue(s, D("2"))
    assert (out.cogs_paise, out.fully_costed) == (18_000, True)
    assert (s.costed_qty, s.costed_total_paise) == (D("8"), 72_000)


def test_a_second_purchase_moves_the_average():
    s = _state()
    costing.receive(s, D("10"), 90_000)  # 10 @ 90
    costing.receive(s, D("10"), 110_000)  # 10 @ 110 -> average 100
    assert costing.issue(s, D("5")).cogs_paise == 50_000


def test_rounding_never_drifts_the_pool_draining_takes_exactly_what_is_left():
    s = _state()
    costing.receive(s, D("3"), 1_000)
    cogs = [costing.issue(s, D("1")).cogs_paise for _ in range(3)]
    assert cogs == [333, 334, 333]  # 333.33 -> 333; 667/2 = 333.5 -> 334; the rest
    assert sum(cogs) == 1_000
    assert (s.costed_qty, s.costed_total_paise) == (D("0"), 0)


def test_fractional_quantities_round_half_up_at_the_issue():
    s = _state()
    costing.receive(s, D("1.500"), 1_001)  # 667.33 per unit
    assert costing.issue(s, D("0.750")).cogs_paise == 501  # 500.5 -> 501, half up


def test_uncosted_pre_f4_stock_is_sold_first_and_posts_no_cost():
    s = _state(uncosted="5")
    costing.receive(s, D("10"), 90_000)
    first = costing.issue(s, D("4"))
    assert (first.cogs_paise, first.fully_costed) == (0, False)
    straddle = costing.issue(s, D("3"))  # 1 uncosted + 2 from the pool
    assert (straddle.cogs_paise, straddle.fully_costed) == (18_000, False)
    clean = costing.issue(s, D("1"))
    assert (clean.cogs_paise, clean.fully_costed) == (9_000, True)


def test_selling_past_everything_goes_negative_and_uncosted():
    s = _state()
    costing.receive(s, D("2"), 20_000)
    out = costing.issue(s, D("5"))
    assert (out.cogs_paise, out.fully_costed) == (20_000, False)
    assert (s.costed_qty, s.costed_total_paise, s.uncosted_qty) == (D("0"), 0, D("-3"))
    nothing = costing.issue(s, D("1"))
    assert (nothing.cogs_paise, nothing.fully_costed) == (0, False)


def test_a_purchase_first_fills_stock_already_sold_and_recognises_its_cost():
    s = _state(uncosted="-2")
    r = costing.receive(s, D("10"), 90_000)
    assert (r.catch_up_cogs_paise, r.inventory_paise) == (18_000, 72_000)
    assert (s.uncosted_qty, s.costed_qty, s.costed_total_paise) == (D("0"), D("8"), 72_000)


def test_a_purchase_entirely_into_the_hole_adds_nothing_to_the_pool():
    s = _state(uncosted="-10")
    r = costing.receive(s, D("4"), 40_000)
    assert (r.catch_up_cogs_paise, r.inventory_paise) == (40_000, 0)
    assert (s.uncosted_qty, s.costed_qty, s.costed_total_paise) == (D("-6"), D("0"), 0)


def test_the_invariants_hold_across_a_random_history():
    rng = random.Random(20261129)
    s = _state(uncosted="3")
    net = D("3")
    pool_value = 0
    for _ in range(5_000):
        op = rng.random()
        qty = D(rng.randint(1, 5_000)) / 1000
        if op < 0.45:
            value = rng.randint(0, 50_000)
            r = costing.receive(s, qty, value)
            assert r.inventory_paise + r.catch_up_cogs_paise == value
            pool_value += r.inventory_paise
            net += qty
        elif op < 0.9:
            pool_value -= costing.issue(s, qty).cogs_paise
            net -= qty
        else:
            costing.receive_uncosted(s, qty)
            net += qty
        assert s.costed_qty + s.uncosted_qty == net
        assert s.costed_total_paise == pool_value
        assert s.costed_qty >= 0 and s.costed_total_paise >= 0
        assert s.costed_qty > 0 or s.costed_total_paise == 0
