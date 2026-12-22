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
        for code, name, classification, balance in [
            ("asset_cash", "Bank and Cash", "asset", "debit"),
            ("liability_payable", "Payable", "liability", "credit"),
            ("income", "Income", "income", "credit"),
            ("expense", "Expenses", "expense", "debit"),
        ]:
            conn.execute(text("""
                INSERT INTO account_type (code, name, classification, normal_balance)
                VALUES (:code, :name, :classification, :balance)
                ON CONFLICT (code) DO NOTHING
            """), {"code": code, "name": name, "classification": classification, "balance": balance})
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
                rows = (await call(list_path, {"page": 1, "limit": -1})).get("data", [])
                found = next((row for row in rows if row.get("name") == name), None)
                if found:
                    return found["id"]
                return (await call(create_path, {"name": name, **fields}))["id"]

            industry_id = await ensure(PREFIX + "Apex CNC Works", "/get-industry-list", "/create-industry", {"industry_type": "manufacturing", "email": "demo-apex@example.invalid", "phone": "0000000000"})
            service_id = await ensure(PREFIX + "Vector VMC Services", "/get-industry-list", "/create-industry", {"industry_type": "service", "email": "demo-vector@example.invalid"})
            plan_id = await ensure(PREFIX + "Manufacturing Monthly", "/get-system-product-list", "/create-system-product", {"price": 4999, "billing_cycle": "monthly", "max_users": 25, "description": "Synthetic demonstration plan"})
            sub_name = PREFIX + "Apex Monthly Subscription"
            subscriptions = (await call("/get-subscription-list", {"page": 1, "limit": -1})).get("data", [])
            sub = next((row for row in subscriptions if row.get("name") == sub_name), None)
            if sub is None:
                sub_id = (await call("/create-subscription", {"name": sub_name, "industry_id": industry_id, "start_date": date.today().isoformat(), "end_date": (date.today() + timedelta(days=30)).isoformat(), "lines": [{"product_id": plan_id, "quantity": 1, "price": 4999, "tax_amount": 0}]}))["id"]
                await call("/set-subscription-active", {"res_id": sub_id})
            else:
                sub_id = sub["id"]
            reference = "DEMO-NEXORA-001"
            payments = (await call("/get-subscription-payment-list", {"subscription_id": sub_id})).get("data", [])
            if not any(row.get("transaction_reference") == reference for row in payments):
                await call("/record-subscription-payment", {"subscription_id": sub_id, "industry_id": industry_id, "amount": 4999, "currency": "INR", "transaction_reference": reference, "status": "completed", "notes": "Synthetic demo payment"})
            assert (await call("/get-industry-form/" + str(service_id)))["data"]["industry_type"] == "service"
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
