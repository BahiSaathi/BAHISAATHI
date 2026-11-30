"""F5: expenses (migration 0009, owner decision D-051).

Needs a real PostgreSQL. Proves: an expense is two balanced ledger lines and money out,
never a sale or a purchase; validation refuses bad money without writing anything;
retries (sequential and concurrent) post once; categories are per shop with ten built-ins
and owner-added names; the summary covers the whole filter whatever the page; helpers
are refused every expense route and do not see expenses in the Daybook; another shop
sees nothing; and the app role cannot rewrite an expense.
"""

from __future__ import annotations

import datetime as dt
import threading
import traceback
import uuid
from zoneinfo import ZoneInfo

import pytest
from sqlalchemy import func, select, text
from sqlalchemy.exc import ProgrammingError

from bahisaathi.audit.models import AuditLog
from bahisaathi.core.errors import AppError, ErrorCode
from bahisaathi.expenses import service as expenses
from bahisaathi.expenses.models import BUILTIN_CATEGORIES, Expense, ExpenseCategory
from bahisaathi.ledger import service as ledger_service
from bahisaathi.ledger.models import AccountKind, LedgerLine, Txn, TxnKind
from bahisaathi.purchasing import service as purchasing
from tests.factories import owner_session
from tests.test_inventory import _item
from tests.test_purchasing import _buy, _expect, _helper, _line, _postings
from tests.test_sales import (
    DAY,
    _onboard,
    _sale,
    _sale_payload,
    _shop_with_device,
    _signed_post,
    q,
)

pytestmark = [pytest.mark.db, pytest.mark.usefixtures("database")]

WHEN = dt.datetime(2026, 11, 28, 11, 0, tzinfo=dt.UTC)


def _categories(tenant_id):
    with owner_session(tenant_id) as db:
        return {c["builtin_code"] or c["name"]: c for c in expenses.list_categories(
            db, tenant_id=tenant_id
        )}


def _spend(
    tenant_id,
    owner_id,
    device_id,
    category_id,
    amount=20_000,
    *,
    method="CASH",
    key=None,
    day=DAY,
    note=None,
    reference=None,
):
    with owner_session(tenant_id) as db:
        return expenses.create_expense(
            db,
            tenant_id=tenant_id,
            actor_user_id=owner_id,
            actor_device_id=device_id,
            category_id=category_id,
            amount_paise=amount,
            method=method,
            note=note,
            reference=reference,
            occurred_at=WHEN,
            business_date=day,
            idempotency_key=key or uuid.uuid4(),
        )


def _count(tenant_id, model):
    with owner_session(tenant_id) as db:
        return db.execute(
            select(func.count()).select_from(model).where(model.tenant_id == tenant_id)
        ).scalar_one()


def _list(tenant_id, **kw):
    with owner_session(tenant_id) as db:
        return expenses.list_expenses(db, tenant_id=tenant_id, **kw)


# ------------------------------------------------------------------------ categories


def test_every_new_shop_gets_the_ten_built_in_categories(make_shop):
    tenant_id, _, _ = _shop_with_device(make_shop)
    with owner_session(tenant_id) as db:
        listed = expenses.list_categories(db, tenant_id=tenant_id)
    assert [(c["builtin_code"], c["name"]) for c in listed] == list(BUILTIN_CATEGORIES)
    assert listed[-1]["name"] == "Miscellaneous", "Miscellaneous is listed last"


def test_the_owner_adds_a_category_once_whatever_the_case_or_spacing(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)

    def add(name):
        with owner_session(tenant_id) as db:
            return expenses.create_category(
                db,
                tenant_id=tenant_id,
                actor_user_id=owner_id,
                actor_device_id=device_id,
                name=name,
            )

    chai, created = add("  Chai   Paani ")
    assert created and chai["name"] == "Chai Paani" and chai["builtin_code"] is None
    again, created_again = add("chai paani")
    assert (again["id"], created_again) == (chai["id"], False), "returned, not duplicated"
    rent, _ = add("RENT")
    assert rent["builtin_code"] == "RENT", "a built-in's name is not taken twice"
    _expect(lambda: add("   "), ErrorCode.VALIDATION_FAILED, "name")
    _expect(lambda: add("x" * 61), ErrorCode.VALIDATION_FAILED, "name")

    listed = _categories(tenant_id)
    assert len(listed) == 11 and listed["Chai Paani"]["id"] == chai["id"]
    with owner_session(tenant_id) as db:
        audited = db.execute(
            select(func.count()).where(
                AuditLog.tenant_id == tenant_id,
                AuditLog.action == "EXPENSE_CATEGORY_CREATED",
            )
        ).scalar_one()
    assert audited == 1


def test_a_name_that_grows_when_case_folded_is_refused_not_a_500(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    with owner_session(tenant_id) as db:
        _expect(
            lambda: expenses.create_category(
                db, tenant_id=tenant_id, actor_user_id=owner_id, actor_device_id=device_id,
                name="ß" * 40,  # 40 characters, 80 once case-folded ("ss")
            ),
            ErrorCode.VALIDATION_FAILED,
            "name",
        )


def test_categories_stop_at_the_shop_limit(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    with owner_session(tenant_id) as db:
        for i in range(expenses.MAX_CATEGORIES - 10):
            expenses.create_category(db, tenant_id=tenant_id, actor_user_id=owner_id,
                                     actor_device_id=device_id, name=f"Extra {i}")
    with owner_session(tenant_id) as db:
        _expect(
            lambda: expenses.create_category(db, tenant_id=tenant_id, actor_user_id=owner_id,
                                             actor_device_id=device_id, name="One too many"),
            ErrorCode.VALIDATION_FAILED,
            "name",
            "too_many_categories",
        )
    assert _count(tenant_id, ExpenseCategory) == expenses.MAX_CATEGORIES


def test_two_concurrent_adds_of_one_name_make_one_category(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    barrier = threading.Barrier(2)
    results, errors = [], []

    def add():
        try:
            with owner_session(tenant_id) as db:
                barrier.wait(timeout=5)
                results.append(
                    expenses.create_category(
                        db,
                        tenant_id=tenant_id,
                        actor_user_id=owner_id,
                        actor_device_id=device_id,
                        name="Safai",
                    )
                )
        except Exception:
            errors.append(traceback.format_exc())

    threads = [threading.Thread(target=add) for _ in range(2)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=30)
    assert not errors, "\n".join(errors)
    assert len({r[0]["id"] for r in results}) == 1
    assert sorted(r[1] for r in results) == [False, True]
    assert _count(tenant_id, ExpenseCategory) == 11


# -------------------------------------------------------------------------- expenses


def test_an_expense_is_two_balanced_lines_and_money_out(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    cats = _categories(tenant_id)

    rent = _spend(
        tenant_id, owner_id, device_id, cats["RENT"]["id"], 500_000,
        note="  November   rent ", reference="R-11",
    )
    light = _spend(tenant_id, owner_id, device_id, cats["ELECTRICITY"]["id"], 123_456,
                   method="DIGITAL")

    assert (rent["category_name"], rent["amount_paise"], rent["method"]) == ("Rent", 500_000,
                                                                               "CASH")
    assert (rent["note"], rent["reference"]) == ("November rent", "R-11")
    assert _postings(tenant_id, rent["txn_id"]) == [
        (AccountKind.EXPENSE, 500_000),
        (AccountKind.CASH, -500_000),
    ]
    assert _postings(tenant_id, light["txn_id"]) == [
        (AccountKind.EXPENSE, 123_456),
        (AccountKind.DIGITAL, -123_456),
    ]
    with owner_session(tenant_id) as db:
        txn = db.get(Txn, (tenant_id, rent["txn_id"]))
        assert txn.kind == TxnKind.EXPENSE and txn.actor_user_id == owner_id
        audited = db.execute(
            select(AuditLog.detail).where(
                AuditLog.tenant_id == tenant_id, AuditLog.action == "EXPENSE_RECORDED"
            )
        ).scalars().all()
        assert len(audited) == 2
        header = ledger_service.dashboard_summary(db, tenant_id=tenant_id, business_date=DAY)
        assert expenses.get_expense(db, tenant_id=tenant_id, txn_id=rent["txn_id"]) == rent
    assert header["total_paise"] == 0, "an expense is never a sale"
    assert header["money_out_paise"] == 623_456, "money out: cash + digital, counted once"
    assert header["money_in_paise"] == 0


def test_expenses_are_not_sales_or_purchases_and_reconcile_with_the_ledger(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    cats = _categories(tenant_id)
    item = _item(tenant_id, owner_id, device_id, opening=None)
    _buy(tenant_id, owner_id, device_id, [_line(item["id"], "2", 5_000)], cash=10_000)
    _sale(tenant_id, owner_id, device_id, cash=16_000)
    _spend(tenant_id, owner_id, device_id, cats["TRANSPORT"]["id"], 3_000)
    _spend(tenant_id, owner_id, device_id, cats["MISC"]["id"], 2_000, method="DIGITAL")

    with owner_session(tenant_id) as db:
        header = ledger_service.dashboard_summary(db, tenant_id=tenant_id, business_date=DAY)
        day = ledger_service.list_transactions(db, tenant_id=tenant_id, date_from=DAY,
                                               date_to=DAY, include_expenses=True)
        assert all(e["kind"] != "EXPENSE" for e in ledger_service.list_transactions(
            db, tenant_id=tenant_id)), "left out unless asked for (deny by default)"
        assert len(purchasing.list_purchases(db, tenant_id=tenant_id)) == 1
        expense_ledger = db.execute(
            select(func.sum(LedgerLine.amount_paise)).where(
                LedgerLine.tenant_id == tenant_id,
                LedgerLine.account_kind == AccountKind.EXPENSE,
            )
        ).scalar_one()
        unbalanced = db.execute(
            select(LedgerLine.txn_id)
            .where(LedgerLine.tenant_id == tenant_id)
            .group_by(LedgerLine.txn_id)
            .having(func.sum(LedgerLine.amount_paise) != 0)
        ).all()
    summary = _list(tenant_id)["summary"]
    assert header["total_paise"] == 16_000, "sales: the sale only"
    assert header["money_out_paise"] == 10_000 + 3_000 + 2_000
    assert summary["total_paise"] == int(expense_ledger) == 5_000
    assert (summary["cash_paise"], summary["digital_paise"]) == (3_000, 2_000)
    assert sum(e["money_out_paise"] for e in day) == header["money_out_paise"]
    assert unbalanced == []
    expense_rows = [e for e in day if e["kind"] == "EXPENSE"]
    assert sorted((e["expense_category"], e["method"], e["total_paise"]) for e in
                  expense_rows) == [("Miscellaneous", "DIGITAL", 2_000),
                                    ("Transport", "CASH", 3_000)]
    assert all(e["party_id"] is None and e["udhaar_change_paise"] == 0 for e in expense_rows)


@pytest.mark.parametrize(
    ("amount", "method", "field"),
    [
        (0, "CASH", "amount_paise"),
        (-100, "CASH", "amount_paise"),
        (True, "CASH", "amount_paise"),
        (10.0, "CASH", "amount_paise"),
        ("100", "CASH", "amount_paise"),
        (2**63, "CASH", "amount_paise"),
        (100, "UPI", "method"),
        (100, "CREDIT", "method"),
        (100, "cash", "method"),
    ],
)
def test_bad_expenses_are_refused_and_nothing_is_written(make_shop, amount, method, field):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    misc = _categories(tenant_id)["MISC"]["id"]
    _expect(
        lambda: _spend(tenant_id, owner_id, device_id, misc, amount, method=method),
        ErrorCode.VALIDATION_FAILED,
        field,
    )
    _expect(
        lambda: _spend(tenant_id, owner_id, device_id, misc, reference="r" * 61),
        ErrorCode.VALIDATION_FAILED,
        "reference",
    )
    assert _count(tenant_id, Expense) == 0
    assert _count(tenant_id, Txn) == 0


def test_an_unknown_or_foreign_category_is_not_found(make_shop):
    tenant_a, owner_a, device_a = _shop_with_device(make_shop)
    tenant_b, _, _ = _shop_with_device(make_shop)
    foreign = _categories(tenant_b)["RENT"]["id"]
    for category in (foreign, uuid.uuid4()):
        _expect(
            lambda c=category: _spend(tenant_a, owner_a, device_a, c),
            ErrorCode.NOT_FOUND,
            "category_id",
        )
    assert _count(tenant_a, Txn) == 0


def test_a_replay_posts_once_and_a_divergent_one_conflicts(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    cats = _categories(tenant_id)
    key = uuid.uuid4()
    first = _spend(tenant_id, owner_id, device_id, cats["WATER"]["id"], 9_900, key=key)
    again = _spend(tenant_id, owner_id, device_id, cats["WATER"]["id"], 9_900, key=key)
    assert again == first
    for changed in (
        {"category_id": cats["RENT"]["id"]},
        {"amount": 9_901},
        {"method": "DIGITAL"},
        {"note": "different"},
    ):
        args = {"category_id": cats["WATER"]["id"], "amount": 9_900, **changed}
        _expect(
            lambda a=args: _spend(
                tenant_id, owner_id, device_id, a.pop("category_id"), a.pop("amount"),
                key=key, **a,
            ),
            ErrorCode.IDEMPOTENCY_CONFLICT,
        )
    assert _count(tenant_id, Expense) == 1
    assert _list(tenant_id)["summary"]["total_paise"] == 9_900


def test_two_concurrent_identical_requests_post_one_expense(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    rent = _categories(tenant_id)["RENT"]["id"]
    key = uuid.uuid4()
    barrier = threading.Barrier(2)
    results, errors = [], []

    def spend():
        try:
            with owner_session(tenant_id) as db:
                barrier.wait(timeout=5)
                results.append(
                    expenses.create_expense(
                        db,
                        tenant_id=tenant_id,
                        actor_user_id=owner_id,
                        actor_device_id=device_id,
                        category_id=rent,
                        amount_paise=400_000,
                        method="CASH",
                        note=None,
                        reference=None,
                        occurred_at=WHEN,
                        business_date=DAY,
                        idempotency_key=key,
                    )
                )
        except Exception:
            errors.append(traceback.format_exc())

    threads = [threading.Thread(target=spend) for _ in range(2)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=30)
    assert not errors, "\n".join(errors)
    assert len({r["txn_id"] for r in results}) == 1
    assert _count(tenant_id, Expense) == 1
    with owner_session(tenant_id) as db:
        header = ledger_service.dashboard_summary(db, tenant_id=tenant_id, business_date=DAY)
    assert header["money_out_paise"] == 400_000


# ----------------------------------------------------------------------- list/report


def test_pages_cover_every_expense_once_and_the_summary_never_depends_on_the_page(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    cats = _categories(tenant_id)
    days = [DAY - dt.timedelta(days=d) for d in (0, 0, 1, 2, 2, 2, 5)]
    made = [
        _spend(
            tenant_id, owner_id, device_id,
            cats["RENT" if i % 2 else "SALARY"]["id"], 1_000 * (i + 1),
            method="DIGITAL" if i % 3 == 0 else "CASH", day=d,
        )
        for i, d in enumerate(days)
    ]
    total = sum(e["amount_paise"] for e in made)

    seen, cursor, pages = [], None, 0
    while True:
        page = _list(tenant_id, limit=3, cursor=cursor)
        pages += 1
        assert page["summary"]["total_paise"] == total, "summary covers the whole filter"
        assert page["summary"]["count"] == 7
        seen += page["items"]
        cursor = page["next_cursor"]
        if cursor is None:
            break
    assert pages == 3
    assert sorted(e["txn_id"] for e in seen) == sorted(e["txn_id"] for e in made)
    keys = [(e["business_date"], e["recorded_at"], e["txn_id"]) for e in seen]
    assert keys == sorted(keys, reverse=True), "newest business date first, no repeats"

    rent_only = _list(tenant_id, category_id=cats["RENT"]["id"])
    assert {e["category_name"] for e in rent_only["items"]} == {"Rent"}
    assert rent_only["summary"]["total_paise"] == sum(
        e["amount_paise"] for e in made if e["category_name"] == "Rent"
    )
    digital = _list(tenant_id, method="DIGITAL")["summary"]
    assert digital["cash_paise"] == 0 and digital["digital_paise"] == digital["total_paise"]
    today = _list(tenant_id, date_from=DAY, date_to=DAY)
    assert today["summary"]["count"] == 2 and len(today["items"]) == 2
    week = _list(tenant_id, date_from=DAY - dt.timedelta(days=2), date_to=DAY)["summary"]
    assert week["count"] == 6
    by_cat = _list(tenant_id)["summary"]["by_category"]
    assert sum(c["total_paise"] for c in by_cat) == total
    assert [c["total_paise"] for c in by_cat] == sorted(
        (c["total_paise"] for c in by_cat), reverse=True
    )

    _expect(lambda: _list(tenant_id, cursor="not-a-cursor"), ErrorCode.VALIDATION_FAILED,
            "cursor")
    _expect(lambda: _list(tenant_id, method="UPI"), ErrorCode.VALIDATION_FAILED, "method")
    _expect(lambda: _list(tenant_id, date_from=DAY, date_to=DAY - dt.timedelta(days=1)),
            ErrorCode.VALIDATION_FAILED, "from")


def test_entries_recorded_at_the_same_instant_page_by_txn_id(make_shop):
    """Two expenses in one database transaction share `recorded_at` (now() is the start of
    the transaction): the txn_id tie-break must still page through both, once each."""
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    rent = _categories(tenant_id)["RENT"]["id"]
    with owner_session(tenant_id) as db:
        made = [
            expenses.create_expense(
                db, tenant_id=tenant_id, actor_user_id=owner_id, actor_device_id=device_id,
                category_id=rent, amount_paise=100 + i, method="CASH", note=None,
                reference=None, occurred_at=WHEN, business_date=DAY,
                idempotency_key=uuid.uuid4(),
            )
            for i in range(3)
        ]
    assert len({e["recorded_at"] for e in made}) == 1, "the tie this test is about"
    seen, cursor = [], None
    while True:
        page = _list(tenant_id, limit=1, cursor=cursor)
        seen += [e["txn_id"] for e in page["items"]]
        cursor = page["next_cursor"]
        if cursor is None:
            break
    assert sorted(seen) == sorted(e["txn_id"] for e in made) and len(seen) == 3


# ------------------------------------------------------------- database enforcement


def test_the_app_role_cannot_rewrite_or_delete_expenses(make_shop):
    tenant_id, owner_id, device_id = _shop_with_device(make_shop)
    _spend(tenant_id, owner_id, device_id, _categories(tenant_id)["RENT"]["id"])
    for statement in (
        f"UPDATE {q('expense')} SET amount_paise = 1",
        f"DELETE FROM {q('expense')}",
        f"DELETE FROM {q('expense_category')}",
    ):
        with pytest.raises(ProgrammingError) as exc_info:
            with owner_session(tenant_id) as db:
                db.execute(text(statement))
        assert "permission denied" in str(exc_info.value).lower(), statement


def test_another_shops_expenses_are_invisible(make_shop):
    tenant_a, owner_a, device_a = _shop_with_device(make_shop)
    tenant_b, _, _ = _shop_with_device(make_shop)
    e = _spend(tenant_a, owner_a, device_a, _categories(tenant_a)["RENT"]["id"])
    with owner_session(tenant_b) as db:
        page = expenses.list_expenses(db, tenant_id=tenant_b)
        assert page["items"] == [] and page["summary"]["total_paise"] == 0
        with pytest.raises(AppError) as exc_info:
            expenses.get_expense(db, tenant_id=tenant_a, txn_id=e["txn_id"])
        assert exc_info.value.code == ErrorCode.NOT_FOUND
        assert db.execute(text(f"SELECT count(*) FROM {q('expense')}")).scalar_one() == 0
        names = db.execute(text(f"SELECT count(*) FROM {q('expense_category')}")).scalar_one()
        assert names == 10, "only its own ten built-ins"


# ------------------------------------------------------------------------- HTTP API

EXPENSE_BODY = {
    "amount_paise": 25_000,
    "method": "CASH",
    "note": "Bijli ka bill",
    "occurred_at": "2026-11-28T10:00:00+05:30",
    "business_date": "2026-11-28",
}


def test_api_only_the_owner_records_and_reads_expenses(client, otp_sender):
    owner, okey = _onboard(client, otp_sender)
    helper, hkey = _helper(client, otp_sender, owner, okey)
    o_auth = {"Authorization": f"Bearer {owner['access_token']}"}
    h_auth = {"Authorization": f"Bearer {helper['access_token']}"}

    cats = client.get("/v1/expense-categories", headers=o_auth)
    assert cats.status_code == 200 and len(cats.json()) == 10
    light = next(c for c in cats.json() if c["builtin_code"] == "ELECTRICITY")["id"]
    body = {**EXPENSE_BODY, "category_id": light, "idempotency_key": str(uuid.uuid4())}

    for refused in (
        _signed_post(client, helper, hkey, "/v1/expenses", body),
        _signed_post(client, helper, hkey, "/v1/expense-categories", {"name": "Chai"}),
        client.get("/v1/expenses", headers=h_auth),
        client.get("/v1/expense-categories", headers=h_auth),
    ):
        assert refused.status_code == 403, refused.text
        assert refused.json()["error"]["details"]["required_role"] == "OWNER"

    made = _signed_post(client, owner, okey, "/v1/expenses", body)
    assert made.status_code == 201, made.text
    assert (made.json()["category_name"], made.json()["amount_paise"]) == ("Electricity",
                                                                            25_000)
    replay = _signed_post(client, owner, okey, "/v1/expenses", body)
    assert replay.status_code == 201 and replay.json() == made.json()
    divergent = _signed_post(client, owner, okey, "/v1/expenses",
                             {**body, "amount_paise": 25_001})
    assert divergent.status_code == 409, divergent.text

    txn_id = made.json()["txn_id"]
    assert client.get(f"/v1/expenses/{txn_id}", headers=h_auth).status_code == 403
    assert client.get(f"/v1/expenses/{txn_id}", headers=o_auth).json() == made.json()
    page = client.get("/v1/expenses", params={"from": "2026-11-28", "to": "2026-11-28"},
                      headers=o_auth).json()
    assert [e["txn_id"] for e in page["items"]] == [txn_id]
    assert page["summary"]["total_paise"] == 25_000 and page["next_cursor"] is None

    added = _signed_post(client, owner, okey, "/v1/expense-categories", {"name": "Chai"})
    assert added.status_code == 201 and added.json()["builtin_code"] is None
    same = _signed_post(client, owner, okey, "/v1/expense-categories", {"name": "CHAI"})
    assert same.status_code == 200 and same.json()["id"] == added.json()["id"]

    params = {"from": "2026-11-28", "to": "2026-11-28"}
    owner_day = client.get("/v1/transactions", params=params, headers=o_auth).json()
    helper_day = client.get("/v1/transactions", params=params, headers=h_auth).json()
    assert [(e["kind"], e["expense_category"], e["money_out_paise"]) for e in owner_day] == [
        ("EXPENSE", "Electricity", 25_000)
    ]
    assert helper_day == [], "a helper's Daybook leaves expenses out (D-051)"


def test_api_a_helpers_daybook_limit_is_not_used_up_by_hidden_expenses(client, otp_sender):
    owner, okey = _onboard(client, otp_sender)
    helper, hkey = _helper(client, otp_sender, owner, okey)
    o_auth = {"Authorization": f"Bearer {owner['access_token']}"}
    # A helper's Daybook is their own entries of today (counter view, F7.4).
    today = dt.datetime.now(ZoneInfo("Asia/Kolkata")).date().isoformat()
    sale = _signed_post(client, helper, hkey, "/v1/sales", _sale_payload(
        business_date=today, occurred_at=f"{today}T10:00:00+05:30"))
    assert sale.status_code == 201, sale.text
    rent = client.get("/v1/expense-categories", headers=o_auth).json()[0]["id"]
    newer = _signed_post(client, owner, okey, "/v1/expenses", {
        **EXPENSE_BODY, "category_id": rent, "idempotency_key": str(uuid.uuid4()),
        "business_date": today, "occurred_at": f"{today}T11:00:00+05:30"})
    assert newer.status_code == 201, newer.text

    params = {"from": today, "to": today, "limit": 1}
    h_auth = {"Authorization": f"Bearer {helper['access_token']}"}
    helper_day = client.get("/v1/transactions", params=params, headers=h_auth).json()
    owner_day = client.get("/v1/transactions", params=params, headers=o_auth).json()
    assert [e["txn_id"] for e in helper_day] == [sale.json()["txn_id"]], (
        "the newer expense is filtered before LIMIT, so the helper still gets the sale"
    )
    assert [e["kind"] for e in owner_day] == ["EXPENSE"]


@pytest.mark.parametrize(
    "change",
    [
        {"amount_paise": 250.0},
        {"amount_paise": True},
        {"amount_paise": "250.50"},  # a decimal string
        {"amount_paise": 0},
        {"method": "UPI"},
        {"category_id": "not-a-uuid"},
        {"surprise": 1},
    ],
)
def test_api_refuses_malformed_expenses(client, otp_sender, change):
    owner, okey = _onboard(client, otp_sender)
    auth = {"Authorization": f"Bearer {owner['access_token']}"}
    rent = client.get("/v1/expense-categories", headers=auth).json()[0]["id"]
    body = {**EXPENSE_BODY, "category_id": rent, "idempotency_key": str(uuid.uuid4()),
            **change}
    r = _signed_post(client, owner, okey, "/v1/expenses", body)
    assert r.status_code == 422, r.text
    assert client.get("/v1/expenses", headers=auth).json()["items"] == []


def test_api_isolation_and_signatures(client, otp_sender):
    a, akey = _onboard(client, otp_sender)
    b, bkey = _onboard(client, otp_sender)
    a_auth = {"Authorization": f"Bearer {a['access_token']}"}
    b_auth = {"Authorization": f"Bearer {b['access_token']}"}
    a_rent = client.get("/v1/expense-categories", headers=a_auth).json()[0]["id"]
    e = _signed_post(client, a, akey, "/v1/expenses", {
        **EXPENSE_BODY, "category_id": a_rent, "idempotency_key": str(uuid.uuid4())})
    assert e.status_code == 201, e.text

    assert client.get(f"/v1/expenses/{e.json()['txn_id']}", headers=b_auth).status_code == 404
    assert client.get("/v1/expenses", headers=b_auth).json()["items"] == []
    stolen = _signed_post(client, b, bkey, "/v1/expenses", {
        **EXPENSE_BODY, "category_id": a_rent, "idempotency_key": str(uuid.uuid4())})
    assert stolen.status_code == 404, "another shop's category is not found"
    assert client.post("/v1/expenses", json={}, headers=a_auth).status_code == 401
    assert client.get("/v1/expenses").status_code == 401
