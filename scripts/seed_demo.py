"""Seed clearly synthetic platform demo records through the admin API."""
import asyncio
import os
import secrets
import sys
from datetime import date, timedelta
from pathlib import Path

import httpx
from sqlalchemy import create_engine, text

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from application.api import app
from config import db_url
from services.crypto_service import encrypt_data
from services.db_service import DatabaseHandler
from utils.db_utils import make_safe_url

PREFIX = "DEMO · "


async def main() -> None:
    if os.getenv("ALLOW_DEMO_SEED") != "1":
        raise SystemExit("Set ALLOW_DEMO_SEED=1 to insert synthetic demo records.")
    engine = create_engine(make_safe_url(db_url))
    token = secrets.token_urlsafe(32)
    with engine.begin() as conn:
        admin_id = conn.execute(text("""
            SELECT mu.id FROM mobile_users mu JOIN user_type ut ON ut.id=mu.type_id
            JOIN user_role ur ON ur.id=mu.user_role_id
            WHERE LOWER(ut.name)='admin' AND ur.admin_manage_master_data
              AND ur.admin_manage_subscription ORDER BY mu.id LIMIT 1
        """)).scalar_one()
        conn.execute(text("INSERT INTO login_token (token, expired_at, mobile_users_id) VALUES (:token, now() + interval '1 hour', :id)"), {"token": token, "id": admin_id})
    with engine.begin() as conn:
        country_id = conn.execute(text("SELECT id FROM country_master WHERE name = :name"), {"name": PREFIX + "Testland"}).scalar()
        if country_id is None:
            country_id = conn.execute(text("INSERT INTO country_master (name) VALUES (:name) RETURNING id"), {"name": PREFIX + "Testland"}).scalar_one()
        state_id = conn.execute(text("SELECT id FROM state_master WHERE name = :name AND country_id = :country"), {"name": PREFIX + "Demo State", "country": country_id}).scalar()
        if state_id is None:
            state_id = conn.execute(text("INSERT INTO state_master (name, country_id) VALUES (:name, :country) RETURNING id"), {"name": PREFIX + "Demo State", "country": country_id}).scalar_one()
        city_id = conn.execute(text("SELECT id FROM city_master WHERE name = :name AND state_id = :state"), {"name": PREFIX + "Demo City", "state": state_id}).scalar()
        if city_id is None:
            city_id = conn.execute(text("INSERT INTO city_master (name, state_id) VALUES (:name, :state) RETURNING id"), {"name": PREFIX + "Demo City", "state": state_id}).scalar_one()
        for code, name, kind in [
            ("DEMO-101", PREFIX + "Bank", "asset_cash"),
            ("DEMO-210", PREFIX + "Accounts Payable", "liability_payable"),
            ("DEMO-410", PREFIX + "Service Revenue", "income"),
            ("DEMO-610", PREFIX + "Operating Expenses", "expense"),
        ]:
            conn.execute(text("""
                INSERT INTO account_account (code, name, account_type_id, is_active, is_template)
                SELECT :code, :name, id, TRUE, FALSE FROM account_type WHERE code=:kind
                AND NOT EXISTS (SELECT 1 FROM account_account WHERE code=:code)
            """), {"code": code, "name": name, "kind": kind})
    headers = {"auth-token": encrypt_data(token)}
    await DatabaseHandler.init_pool()
    try:
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://test.local", headers=headers) as client:
            async def call(path: str, payload: dict | None = None) -> dict:
                response = await (client.post(path, json=payload) if payload is not None else client.get(path))
                result = response.json()
                assert response.status_code == 200 and isinstance(result, dict) and result.get("status") and result.get("code", 0) == 0 and result.get("message") != "Access Denied.", (path, result)
                return result

            async def ensure(name: str, list_path: str, create_path: str, fields: dict) -> int:
                rows = (await call(list_path, {"page": 1, "limit": 80, "column": "name", "search_word": name})).get("data", [])
                found = next((row for row in rows if row.get("name") == name), None)
                if found:
                    return found["id"]
                created = await call(create_path, {"name": name, **fields})
                return created["id"] if "id" in created else created["data"]["id"]

            async def partner(kind: str, label: str) -> int:
                email = f"demo-{kind}@example.invalid"
                with engine.connect() as conn:
                    found = conn.execute(text("""
                        SELECT id FROM mobile_users WHERE email=:email AND name=:name
                    """), {"email": email, "name": PREFIX + label}).scalar_one_or_none()
                if found is not None:
                    return found
                result = await call(f"/create-{kind}", {
                    "name": PREFIX + label, "email": email, "state_id": state_id, "city_id": city_id,
                })
                return result["data"]["id"]

            # Seed the required choices used by the invoice and payment forms.
            with engine.connect() as conn:
                accounts = dict(conn.execute(text("""
                    SELECT code, id FROM account_account
                    WHERE code IN ('DEMO-101', '220000', '221000') AND industry_id IS NULL
                      AND NOT COALESCE(is_template, FALSE)
                """)).all())
                tax_types = dict(conn.execute(text("SELECT name, id FROM account_tax_type")).all())
            payment_types = (await call("/get-payment-type-master-dropdown"))["data"]
            bank_type = next(row["id"] for row in payment_types if row["name"] == "Bank Transfer")
            method_id = await ensure(
                PREFIX + "Bank Transfer", "/get-admin-payment-type-list", "/create-admin-payment-type",
                {"type_id": bank_type, "account_id": accounts["DEMO-101"]},
            )
            term_id = await ensure(
                PREFIX + "Due on receipt", "/get-admin-payment-term-list", "/create-admin-payment-term",
                {"days": 0},
            )
            for kind, account_code in (("Sales", "220000"), ("Purchase", "221000")):
                await ensure(
                    PREFIX + kind + " 5%", "/get-tax-list", "/create-tax",
                    {"percentage": 5, "type_id": tax_types[kind], "account_id": accounts[account_code]},
                )
            await ensure(
                PREFIX + "Morning", "/get-fuel-shift-type-list-template", "/create-fuel-shift-type-template",
                {"start_time": "06:00:00", "end_time": "14:00:00"},
            )
            owner_id = await partner("customer", "Apex Owner")
            vendor_id = await partner("vendor", "Vector Supplies")
            location = {"country_id": country_id, "state_id": state_id, "city_id": city_id}
            industry_id = await ensure(
                PREFIX + "Apex CNC Works", "/get-industry-list", "/create-industry",
                {**location, "industry_type": "manufacturing", "user_id": owner_id},
            )
            service_id = await ensure(
                PREFIX + "Vector VMC Services", "/get-industry-list", "/create-industry",
                {**location, "industry_type": "service"},
            )
            with engine.begin() as conn:
                for tenant_id in (industry_id, service_id):
                    conn.execute(text("""
                        UPDATE industry SET country_id=:country_id, state_id=:state_id, city_id=:city_id
                        WHERE id=:tenant AND state_id IS NULL AND city_id IS NULL
                    """), {**location, "tenant": tenant_id})
                    conn.execute(text("""
                        INSERT INTO industry_branch (industry_id, name, code, state_id, city_id,
                            is_default, active, is_deleted, create_date, write_date)
                        SELECT id, 'Main Branch', 'MAIN', state_id, city_id, TRUE, TRUE, FALSE, now(), now()
                        FROM industry WHERE id=:tenant AND NOT EXISTS (
                            SELECT 1 FROM industry_branch WHERE industry_id=:tenant
                        )
                    """), {"tenant": tenant_id})
            plan_id = await ensure(
                PREFIX + "Manufacturing Monthly", "/get-system-product-list", "/create-system-product",
                {"price": 4999, "billing_cycle": "monthly", "max_users": 25},
            )
            sub_name = PREFIX + "Apex Monthly Subscription"
            with engine.connect() as conn:
                sub_id = conn.execute(text("""
                    SELECT id FROM subscriptions WHERE name=:name AND industry_id=:tenant
                """), {"name": sub_name, "tenant": industry_id}).scalar_one_or_none()
            if sub_id is None:
                result = await call("/create-subscription", {
                    "industry_id": industry_id, "mobile_user_id": owner_id,
                    "start_date": date.today().isoformat(),
                    "end_date": (date.today() + timedelta(days=30)).isoformat(),
                    "lines": [{"product_id": plan_id, "quantity": 1, "price": 4999}],
                })
                sub_id = result["data"]["id"]
                # The reference procedure assigns an automatic number, even for synthetic records.
                with engine.begin() as conn:
                    conn.execute(text("UPDATE subscriptions SET name=:name WHERE id=:id"),
                                 {"name": sub_name, "id": sub_id})
                await call("/set-subscription-active", {"id": sub_id})
            with engine.begin() as conn:
                conn.execute(text("""
                    UPDATE subscriptions SET mobile_user_id=:owner WHERE id=:id AND mobile_user_id IS NULL
                """), {"id": sub_id, "owner": owner_id})
                conn.execute(text("""
                    INSERT INTO mobile_users_industry_rel (mobile_user_id, industry_id, user_role_id)
                    SELECT mobile_user_id, industry_id, (SELECT id FROM user_role
                        WHERE lower(name)='owner' AND industry_id IS NULL ORDER BY id LIMIT 1)
                    FROM subscriptions WHERE id=:id AND mobile_user_id=:owner AND NOT EXISTS (
                        SELECT 1 FROM mobile_users_industry_rel WHERE industry_id=:tenant AND mobile_user_id=:owner
                    )
                """), {"id": sub_id, "tenant": industry_id, "owner": owner_id})

            for kind, partner_id in [("Invoice", owner_id), ("Bill", vendor_id)]:
                listing = await call("/get-account-move-list", {"type": kind, "mobile_user_id": partner_id})
                if not listing["total_records"]:
                    move = await call("/create-account-move", {
                        "type": kind, "mobile_user_id": partner_id, "move_date": date.today().isoformat(),
                        "payment_term_id": term_id,
                        "lines": [{"product_id": plan_id, "quantity": 1, "price": 4999}],
                    })
                    await call("/get-account-move-form/" + str(move["data"]["id"]))
            with engine.begin() as conn:
                # Only complete the unassigned fields in drafts from the earlier demo seed.
                conn.execute(text("""
                    UPDATE account_move m SET payment_term_id = :term,
                        due_date = COALESCE(m.due_date, m.move_date)
                    WHERE m.mobile_user_id IN (:owner, :vendor) AND m.payment_term_id IS NULL
                      AND m.state_id IN (SELECT id FROM account_move_state WHERE LOWER(name) = 'draft')
                      AND EXISTS (SELECT 1 FROM account_move_line l WHERE l.move_id = m.id
                                  AND l.product_id = :plan AND l.price = 4999)
                """), {"term": term_id, "owner": owner_id, "vendor": vendor_id, "plan": plan_id})
                conn.execute(text("""
                    UPDATE subscription_payment SET payment_type_id=:method
                    WHERE subscription_id=:sub AND transaction_reference='DEMO-NEXORA-001'
                      AND payment_type_id IS NULL
                """), {"method": method_id, "sub": sub_id})
            await call(f"/get-initial-data-template/{industry_id}")
            reference = "DEMO-NEXORA-001"
            payments = (await call("/get-subscription-payment-list", {"subscription_id": sub_id})).get("data", [])
            if not any(row.get("transaction_reference") == reference for row in payments):
                await call("/record-subscription-payment", {"subscription_id": sub_id, "industry_id": industry_id, "payment_type_id": method_id, "amount": 4999, "currency": "INR", "transaction_reference": reference, "status": "completed", "notes": "Synthetic demo payment"})
            assert (await call("/get-industry-form/" + str(service_id)))["data"]["id"] == service_id
            assert (await call("/get-subscription-form/" + str(sub_id)))["data"]["industry_id"] == industry_id
            stats = (await call("/admin-dashboard-stats"))["data"]
            assert stats["industries"]["total"] >= 2 and stats["subscriptions"]["total"] >= 1
            for path, payload in [("/get-account-account-list", {"page": 1, "limit": 20}), ("/get-account-journal-entry-list", {"page": 1, "limit": 20}), ("/get-admin-profit-and-loss", {})]:
                result = await call(path, payload)
                print(f"Finance smoke passed: {path}, records {result.get('total_records', 'report')}.")
            print(f"Demo flow passed. Industries {industry_id}, {service_id}; plan {plan_id}; subscription {sub_id}; dashboard totals {stats['industries']['total']} industries and {stats['subscriptions']['total']} subscriptions.")
    finally:
        await DatabaseHandler.close_pool()
        with engine.begin() as conn:
            conn.execute(text("DELETE FROM login_token WHERE token=:token"), {"token": token})
        engine.dispose()


if __name__ == "__main__":
    asyncio.run(main())
