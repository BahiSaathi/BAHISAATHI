"""Weighted-average costing (F4, decision D-050). Pure arithmetic on locked state rows.

Each item's `product_cost_state` holds a weighted-average pool (`costed_qty`,
`costed_total_paise`: units bought in F4+ still on hand, and what they cost) and an
`uncosted_qty` (stock with no known cost: pre-F4 stock, counts that found more; negative
when more was sold than was ever recorded). Two invariants hold after every operation, and
tests prove both:

* `costed_qty + uncosted_qty = SUM(stock_movement.qty_base)` for the item;
* the INVENTORY ledger balance = SUM of every item's `costed_total_paise`.

Owner decision D-050: pre-F4 stock is uncosted and sold first, and no cost is invented.
So an issue takes uncosted units first, then units from the pool at weighted average;
units beyond both are sold with no known cost. There is deliberately no "last known cost"
fallback: it would post COGS for units no INVENTORY value backs, breaking the second
invariant.

Callers lock the rows with `lock_states` (sorted by product id, so two multi-item bills
can never deadlock) before calling `issue` / `receive`, and hold the lock to commit.
"""

from __future__ import annotations

import uuid
from dataclasses import dataclass
from decimal import ROUND_HALF_UP, Decimal, localcontext

from sqlalchemy import func, select
from sqlalchemy.orm import Session

from bahisaathi.db.base import utcnow
from bahisaathi.inventory.models import ProductCostState, StockMovement

__all__ = ["Issue", "Receipt", "issue", "lock_states", "receive", "receive_uncosted"]

_ZERO = Decimal(0)


def _round(value: Decimal) -> int:
    with localcontext() as ctx:
        ctx.prec = 50
        return int(value.quantize(Decimal(1), rounding=ROUND_HALF_UP))


def _share(total: int, part: Decimal, whole: Decimal) -> int:
    """`total x part / whole`, half-up, exact when `part == whole` (no drift)."""
    if part == whole:
        return total
    with localcontext() as ctx:
        ctx.prec = 50
        return _round(Decimal(total) * part / whole)


def lock_states(
    session: Session, *, tenant_id: uuid.UUID, product_ids: list[uuid.UUID]
) -> dict[uuid.UUID, ProductCostState]:
    """Lock each item's cost-state row FOR UPDATE, in a fixed (sorted) order.

    A row missing for any reason is rebuilt from the movements -- all of that stock being
    uncosted, which is the honest default -- rather than assumed to be zero.
    """
    states: dict[uuid.UUID, ProductCostState] = {}
    for product_id in sorted(set(product_ids), key=str):
        state = session.get(ProductCostState, (tenant_id, product_id), with_for_update=True)
        if state is None:
            on_hand = session.execute(
                select(func.coalesce(func.sum(StockMovement.qty_base), 0)).where(
                    StockMovement.tenant_id == tenant_id,
                    StockMovement.product_id == product_id,
                )
            ).scalar_one()
            state = ProductCostState(
                tenant_id=tenant_id,
                product_id=product_id,
                costed_qty=_ZERO,
                costed_total_paise=0,
                uncosted_qty=Decimal(on_hand),
            )
            session.add(state)
            session.flush()
        states[product_id] = state
    return states


@dataclass(frozen=True)
class Issue:
    """What taking `qty` out of stock cost."""

    cogs_paise: int
    # True only when every unit came from the weighted-average pool.
    fully_costed: bool


def issue(state: ProductCostState, qty: Decimal) -> Issue:
    """Take `qty` (> 0) out: uncosted units first, then the pool, then short (uncosted)."""
    from_uncosted = min(qty, max(state.uncosted_qty, _ZERO))
    state.uncosted_qty -= from_uncosted
    rest = qty - from_uncosted

    from_pool = min(rest, state.costed_qty)
    cogs = 0
    if from_pool > 0:
        cogs = _share(state.costed_total_paise, from_pool, state.costed_qty)
        state.costed_qty -= from_pool
        state.costed_total_paise -= cogs
        if state.costed_qty == 0:
            # Whatever rounding left in an emptied pool has no units to belong to.
            cogs += state.costed_total_paise
            state.costed_total_paise = 0

    short = rest - from_pool
    if short > 0:
        state.uncosted_qty -= short
    state.updated_at = utcnow()
    return Issue(
        cogs_paise=cogs, fully_costed=from_uncosted == 0 and short == 0 and from_pool > 0
    )


@dataclass(frozen=True)
class Receipt:
    """Where a purchase line's cost went."""

    # Joined the pool: posted to INVENTORY.
    inventory_paise: int
    # Covered units already sold before they were recorded (negative stock): those goods
    # are gone, so their real cost is recognised now as COGS.
    catch_up_cogs_paise: int


def receive(state: ProductCostState, qty: Decimal, value_paise: int) -> Receipt:
    """Add `qty` (> 0) bought for `value_paise` in total."""
    hole = max(-state.uncosted_qty, _ZERO)
    fill = min(qty, hole)
    catch_up = _share(value_paise, fill, qty) if fill > 0 else 0
    state.uncosted_qty += fill
    pooled = qty - fill
    inventory = value_paise - catch_up
    if pooled > 0:
        state.costed_qty += pooled
        state.costed_total_paise += inventory
    state.updated_at = utcnow()
    return Receipt(inventory_paise=inventory, catch_up_cogs_paise=catch_up)


def receive_uncosted(state: ProductCostState, qty: Decimal) -> None:
    """Add `qty` (> 0) of stock with no known cost (opening stock, a count that found more)."""
    state.uncosted_qty += qty
    state.updated_at = utcnow()
