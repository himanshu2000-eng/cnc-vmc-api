import json
from datetime import UTC, date, datetime, timedelta

import pyotp
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, text

import config
from application.api import app
from services.crypto_service import encrypt_data
from utils.db_utils import make_safe_url


def test_admin_panel_end_to_end(tmp_path, monkeypatch):
    from services import attachment_service
    monkeypatch.setattr(attachment_service, "filestore_path", str(tmp_path))
    with TestClient(app) as client:
        # 1. Health check
        r = client.get("/")
        assert r.status_code == 200
        assert r.json()["service"] == "Nexora ERP Admin API"

        # 2. Unauthenticated request is rejected
        r_unauth = client.post("/get-industry-list", json={})
        assert r_unauth.status_code in (200, 401)
        if r_unauth.status_code == 200:
            body = r_unauth.json()
            assert isinstance(body, list) and body[1] == 401

        # The default admin can sign in before opting into two-factor authentication.
        direct = client.post("/browser-auth/login", json={
            "email": "admin@industryerp.local", "password": "Admin@123",
        })
        assert direct.status_code == 200 and direct.json().get("login_token")

        session_headers = {"auth-token": direct.json()["login_token"]}
        assert client.get("/health").json()["status"] == "ok"
        assert client.post("/execute-query", json={}).status_code == 404
        assert client.post("/delete-cache", json={}).status_code == 404
        assert client.get("/run-invoice-reminder-cron").status_code == 404
        assert client.get("/get-access-rights", headers=session_headers).status_code == 200
        assert client.post("/browser-auth/logout", headers=session_headers).json()["status"]
        assert client.get("/get-access-rights", headers=session_headers).status_code == 401

        # 3. Super Admin login
        r_login = client.post(
            "/login-user",
            json={
                "email": encrypt_data("admin@industryerp.local"),
                "password": encrypt_data("Admin@123"),
                "type": "admin",
                "turnstile_token": "test-token",
            },
        )
        assert r_login.status_code == 200, r_login.text
        login_data = r_login.json()
        assert login_data.get("status") is True, login_data
        admin_id = login_data["id"]

        # 3b. Admin 2FA Setup & Verify to obtain login_token
        r_setup = client.post(
            "/admin-setup-2fa",
            json={"request": encrypt_data(json.dumps({"user_id": admin_id}))},
        )
        assert r_setup.status_code == 200, r_setup.text
        setup_data = r_setup.json()
        assert setup_data.get("status") is True, setup_data
        secret_key = setup_data["secret_key"]
        otp_token = setup_data["token"]

        engine = create_engine(make_safe_url(config.test_db_url))
        with engine.connect() as conn:
            email_otp = conn.execute(
                text("SELECT otp FROM otp_verification WHERE token = :t ORDER BY id DESC LIMIT 1"),
                {"t": otp_token},
            ).scalar()

        verify_payload = {
            "user_id": admin_id,
            "token": otp_token,
            "activate": True,
            "otp": email_otp,
            "auth_otp": pyotp.TOTP(secret_key).now(),
            "time": datetime.now(UTC).isoformat(),
        }
        r_verify = client.post(
            "/admin-verify-2fa",
            json={"request": encrypt_data(json.dumps(verify_payload))},
        )
        assert r_verify.status_code == 200, r_verify.text
        verify_data = r_verify.json()
        assert verify_data.get("status") is True, verify_data
        token = verify_data["login_token"]
        headers = {"auth-token": token}

        # 4. Access rights & profile
        r_rights = client.get("/get-access-rights", headers=headers)
        assert r_rights.status_code == 200
        assert r_rights.json().get("status") is True

        challenged = client.post("/browser-auth/login", json={
            "email": "admin@industryerp.local", "password": "Admin@123",
        }).json()
        assert "challenge" in challenged and "login_token" not in challenged
        verified = client.post("/browser-auth/verify", json={
            "challenge": challenged["challenge"], "auth_otp": pyotp.TOTP(secret_key).now(),
        })
        assert verified.status_code == 200 and verified.json().get("login_token")
        headers = {"auth-token": verified.json()["login_token"]}

        # 5. Geo masters (Country -> State -> City)
        r_country = client.post(
            "/create-industry-country-master",
            headers=headers,
            json={"name": "India", "code": "IN"},
        )
        assert r_country.status_code == 200
        r_countries = client.post("/get-industry-country-master-list", headers=headers, json={})
        assert r_countries.status_code == 200
        country_id = r_countries.json()["data"][0]["id"]

        r_state = client.post(
            "/create-industry-state-master",
            headers=headers,
            json={"name": "Gujarat", "country_id": country_id},
        )
        assert r_state.status_code == 200
        r_states = client.post("/get-industry-state-master-list", headers=headers, json={})
        state_id = r_states.json()["data"][0]["id"]

        r_city = client.post(
            "/create-industry-city-master",
            headers=headers,
            json={"name": "Ahmedabad", "state_id": state_id},
        )
        assert r_city.status_code == 200
        r_cities = client.post("/get-industry-city-master-list", headers=headers, json={})
        city_id = r_cities.json()["data"][0]["id"]

        for path, expected in [("country", country_id), ("state", state_id), ("city", city_id)]:
            route = f"/get-{path}-dropdown" + (f"/{state_id}" if path == "city" else "")
            dropdown = client.get(route, headers=headers).json()
            assert dropdown["status"] and any(row["id"] == expected for row in dropdown["data"]), dropdown

        # 6. Admin User Role & User Management + Permission Check
        r_role = client.post(
            "/create-user-role",
            headers=headers,
            json={
                "name": "Limited Viewer",
                "admin_manage_users": False,
                "admin_manage_roles": False,
                "admin_manage_master_data": False,
                "admin_manage_subscription": False,
                "admin_manage_settings": False,
            },
        )
        assert r_role.status_code == 200
        r_roles = client.post("/get-user-role-list", headers=headers, json={})
        assert r_roles.status_code == 200
        limited_role_id = next(
            row["id"] for row in r_roles.json()["data"] if row["name"] == "Limited Viewer"
        )

        # Create a second admin user with limited role and set password to test permission denial
        r_user = client.post(
            "/create-user",
            headers=headers,
            json={
                "name": "Viewer Admin",
                "email": "viewer@industryerp.local",
                "user_role_id": limited_role_id,
            },
        )
        assert r_user.status_code == 200
        assert r_user.json().get("status") is True

        # 7. Create Industry Owner / Dealer
        r_dealer = client.post(
            "/create-customer",
            headers=headers,
            json={
                "name": "Demo Customer",
                "email": "demo-customer@example.invalid",
                "mobile_number": "9876543210",
                "is_dealer": True,
            },
        )
        assert r_dealer.status_code == 200
        assert r_dealer.json().get("status") is True
        dealer_id = r_dealer.json()["id"]

        # 8. Industry CRUD (Manufacturing, Service, Hybrid)
        r_ind1 = client.post(
            "/create-industry",
            headers=headers,
            json={
                "name": "Apex Precision CNC Ltd",
                "industry_type": "manufacturing",
                "email": "demo-owner@example.invalid",
                "state_id": state_id,
                "city_id": city_id,
                "country_id": country_id,
                "user_id": dealer_id,
                "document": {
                    "filename": "demo.png", "content_type": "image/png",
                    "base64_data": "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
                },
            },
        )
        assert r_ind1.status_code == 200
        assert r_ind1.json().get("status") is True, r_ind1.json()
        industry_id = r_ind1.json()["id"]

        r_ind_list = client.post("/get-industry-list", headers=headers, json={"page": 1, "limit": 20})
        assert r_ind_list.status_code == 200
        assert r_ind_list.json()["total_records"] >= 1

        r_ind_form = client.get(f"/get-industry-form/{industry_id}", headers=headers)
        assert r_ind_form.status_code == 200
        assert r_ind_form.json()["data"]["industry_type"] == "manufacturing"

        image_path = r_ind_form.json()["data"]["image_url"]
        assert image_path.startswith("/api/attachments/")
        proxy_path = image_path.removeprefix("/api")
        assert client.get(proxy_path).status_code == 401
        image = client.get(proxy_path, headers=headers)
        assert image.status_code == 200 and image.content.startswith(b"\x89PNG")

        r_ind_upd = client.post(
            "/update-industry",
            headers=headers,
            json={"res_id": industry_id, "industry_type": "hybrid"},
        )
        assert r_ind_upd.status_code == 200
        assert r_ind_upd.json().get("status") is True

        updated = client.get(f"/get-industry-form/{industry_id}", headers=headers).json()["data"]
        assert updated["industry_type"] == "hybrid"
        assert updated["email"] == "demo-owner@example.invalid"

        # 9. Subscription Plan CRUD
        r_plan = client.post(
            "/create-system-product",
            headers=headers,
            json={
                "name": "Enterprise ERP Monthly",
                "price": 4999.0,
                "billing_cycle": "monthly",
                "max_users": 50,
            },
        )
        assert r_plan.status_code == 200
        assert r_plan.json().get("status") is True, r_plan.json()
        plan_id = r_plan.json()["id"]

        # 10. Subscription Lifecycle (Create -> Active -> Live -> Renew -> Expired -> Cancelled)
        today = date.today()
        r_sub = client.post(
            "/create-subscription",
            headers=headers,
            json={
                "industry_id": industry_id,
                "mobile_user_id": dealer_id,
                "start_date": today.isoformat(),
                "end_date": (today + timedelta(days=30)).isoformat(),
                "auto_renew": True,
                "lines": [{"product_id": plan_id, "quantity": 1, "price": 4999.0, "tax_amount": 899.82}],
            },
        )
        assert r_sub.status_code == 200
        assert r_sub.json().get("status") is True, r_sub.json()
        sub_id = r_sub.json()["id"]

        assert r_sub.json()["data"]["id"] == sub_id
        for ep, field in [("/set-subscription-active", "id"), ("/set-subscription-live", "res_id")]:
            rs = client.post(ep, headers=headers, json={field: sub_id})
            assert rs.status_code == 200
            assert rs.json().get("status") is True, rs.json()

        r_renew = client.post(
            "/renew-subscription",
            headers=headers,
            json={"res_id": sub_id, "new_end_date": (today + timedelta(days=60)).isoformat()},
        )
        assert r_renew.status_code == 200
        assert r_renew.json().get("status") is True

        renewed = client.get(f"/get-subscription-form/{sub_id}", headers=headers).json()["data"]
        assert renewed["end_date"] == (today + timedelta(days=60)).isoformat()

        # 11. Subscription Payment & Payment Type
        r_pt_masters = client.get("/get-payment-type-master-dropdown", headers=headers)
        assert r_pt_masters.status_code == 200
        pt_master_id = r_pt_masters.json()["data"][0]["id"]

        r_pt = client.post(
            "/create-admin-payment-type",
            headers=headers,
            json={"name": "Corporate NEFT", "type_id": pt_master_id},
        )
        assert r_pt.status_code == 200
        pt_id = r_pt.json()["id"]

        r_pay = client.post(
            "/record-subscription-payment",
            headers=headers,
            json={
                "subscription_id": sub_id,
                "industry_id": industry_id,
                "payment_type_id": pt_id,
                "amount": 5898.82,
                "transaction_reference": "NEFT-2026-0001",
                "status": "completed",
            },
        )
        assert r_pay.status_code == 200
        assert r_pay.json().get("status") is True

        r_pay_list = client.post(
            "/get-subscription-payment-list",
            headers=headers,
            json={"subscription_id": sub_id},
        )
        assert r_pay_list.status_code == 200
        assert r_pay_list.json()["total_records"] >= 1

        # 12. Admin Dashboard Stats
        r_stats = client.get("/admin-dashboard-stats", headers=headers)
        assert r_stats.status_code == 200
        stats = r_stats.json()["data"]
        assert stats["industries"]["total"] >= 1
        assert stats["subscriptions"]["total"] >= 1
        assert stats["payments"]["total_revenue"] >= 5898.82

        products = client.post("/get-service-product-dropdown-list", headers=headers, json={"type": "invoice"}).json()
        assert products["status"] and any(p["id"] == plan_id for p in products["data"]), products
        templates = client.post("/get-industry-product-list-template", headers=headers, json={"page": 1}).json()
        assert templates["status"] and isinstance(templates["data"], list), templates

        # Admin invoice and bill pages share the same move handlers.
        vendor = client.post("/create-vendor", headers=headers, json={
            "name": "DEMO Vendor", "email": "vendor@example.invalid",
        }).json()
        assert vendor.get("status") and vendor.get("data"), vendor
        for kind, partner_id in [("Invoice", dealer_id), ("Bill", vendor["data"]["id"])]:
            created = client.post("/create-account-move", headers=headers, json={
                "type": kind,
                "mobile_user_id": partner_id,
                "move_date": today.isoformat(),
                "lines": [{"product_id": plan_id, "quantity": 2, "price": 125}],
            }).json()
            assert created.get("status") and created.get("data"), created
            move_id = created["data"]["id"]
            listing = client.post("/get-account-move-list", headers=headers, json={"type": kind}).json()
            assert listing.get("status") and any(row["id"] == move_id for row in listing["data"]), listing
            form = client.get(f"/get-account-move-form/{move_id}", headers=headers).json()
            assert form.get("status") and form["data"]["amount_total"] == 250, form
            posted = client.post("/confirm-account-move", headers=headers, json={"id": move_id}).json()
            assert posted.get("status"), posted
            with engine.connect() as conn:
                amounts = conn.execute(text(
                    "SELECT sum(debit), sum(credit) FROM account_move_line WHERE move_id = :move"
                ), {"move": move_id}).one()
                assert tuple(amounts) == (250, 250)

            pdf = client.post("/print-admin-account-move-pdf", headers=headers, json={"move_id": move_id})
            assert pdf.status_code == 200 and pdf.content.startswith(b"%PDF-"), pdf.content[:240]
            csv_file = client.post("/export-admin-account-move-lines", headers=headers, json={
                "ids": [move_id], "document_type": kind.lower(),
            })
            assert csv_file.headers["content-type"].startswith("text/csv"), csv_file.content[:240]
            assert "Enterprise ERP Monthly" in csv_file.text

            payment = client.post("/create-posted-account-payment", headers=headers, json={
                "payment_date": today.isoformat(), "mobile_user_id": partner_id,
                "amount": 250, "is_out": kind == "Bill", "payment_type_id": pt_id,
                "invoices": [{"move_id": move_id, "amount": 250}],
            }).json()
            assert payment.get("status"), payment
            paid = client.get(f"/get-account-move-form/{move_id}", headers=headers).json()
            assert paid["data"]["payment_state"] == "paid", paid["data"]["payment_state"]
            receipt = client.post("/print-admin-payment-pdf", headers=headers, json={
                "payment_id": payment["data"]["id"],
            })
            assert receipt.content.startswith(b"%PDF-"), receipt.content[:240]

        template = client.post("/create-fuel-shift-type-template", headers=headers, json={
            "name": "DEMO morning", "start_time": "06:00:00", "end_time": "14:00:00",
        }).json()
        assert template["status"], template
        shift_id = template["id"]
        shifts = client.post("/get-fuel-shift-type-list-template", headers=headers, json={
            "page": 1, "column": "name", "search_word": "morning",
        }).json()
        assert shifts["total_records"] == 1 and shifts["data"][0]["id"] == shift_id
        updated = client.post("/update-fuel-shift-type-template", headers=headers, json={
            "id": shift_id, "end_time": "15:00:00",
        }).json()
        assert updated["status"], updated
        shift = client.get(f"/get-fuel-shift-type-form-template/{shift_id}", headers=headers).json()["data"]
        assert shift["end_time"] == "15:00:00"
        initial = client.get(f"/get-initial-data-template/{industry_id}", headers=headers).json()
        assert initial.get("status") and initial["data"]["shift_types"] == [shift], initial
        saved = client.post("/save-initial-template-data", headers=headers, json={
            "industry_id": industry_id, "shift_types": [shift],
        }).json()
        assert saved["status"], saved
        deleted = client.get(f"/delete-fuel-shift-type-template/{shift_id}", headers=headers).json()
        assert deleted["status"], deleted
        with engine.connect() as conn:
            assert conn.execute(text(
                "SELECT name FROM fuel_shift_type WHERE industry_id = :id AND NOT is_template"
            ), {"id": industry_id}).scalar_one() == "DEMO morning"

        # 13. Settings & Email Templates
        r_set = client.get("/get-general-settings", headers=headers)
        assert r_set.status_code == 200 and r_set.json()["status"]
        mail = client.get("/get-mail-server-settings", headers=headers).json()
        assert mail["status"] and "password" not in mail["data"]["record"]

        r_tpl = client.post(
            "/save-admin-email-template",
            headers=headers,
            json={
                "type": "invoice",
                "name": "Subscription Activation",
                "subject": "Your Nexora ERP Subscription is Active",
                "body_html": "<p>Welcome to Nexora ERP!</p>",
            },
        )
        assert r_tpl.status_code == 200
        assert r_tpl.json().get("status") is True

        r_tpl_get = client.post(
            "/get-admin-email-template",
            headers=headers,
            json={"type": "invoice", "template_scope": "admin"},
        )
        assert r_tpl_get.status_code == 200
        assert r_tpl_get.json()["data"]["subject"] == "Your Nexora ERP Subscription is Active"

        # 14. Permission Enforcement (Limited Viewer cannot manage industries/subscriptions)
        with engine.begin() as conn:
            from services.hash_service import get_crypt_context
            conn.execute(
                text("UPDATE mobile_users SET password = :pw WHERE email = 'viewer@industryerp.local'"),
                {"pw": get_crypt_context().hash("Viewer@123")},
            )

        r_v_login = client.post(
            "/login-user",
            json={
                "email": encrypt_data("viewer@industryerp.local"),
                "password": encrypt_data("Viewer@123"),
                "type": "admin",
                "turnstile_token": "test-token",
            },
        )
        assert r_v_login.status_code == 200
        v_id = r_v_login.json()["id"]
        r_v_setup = client.post(
            "/admin-setup-2fa",
            json={"request": encrypt_data(json.dumps({"user_id": v_id}))},
        )
        v_secret = r_v_setup.json()["secret_key"]
        v_otp_tok = r_v_setup.json()["token"]
        with engine.connect() as conn:
            v_email_otp = conn.execute(
                text("SELECT otp FROM otp_verification WHERE token = :t ORDER BY id DESC LIMIT 1"),
                {"t": v_otp_tok},
            ).scalar()
        r_v_verify = client.post(
            "/admin-verify-2fa",
            json={
                "request": encrypt_data(
                    json.dumps({
                        "user_id": v_id,
                        "token": v_otp_tok,
                        "activate": True,
                        "otp": v_email_otp,
                        "auth_otp": pyotp.TOTP(v_secret).now(),
                        "time": datetime.now(UTC).isoformat(),
                    })
                )
            },
        )
        v_headers = {"auth-token": r_v_verify.json()["login_token"]}

        denied_shift = client.post("/get-fuel-shift-type-list-template", headers=v_headers, json={})
        assert denied_shift.status_code == 403

        r_denied_ind = client.post(
            "/create-industry",
            headers=v_headers,
            json={"name": "Unauthorized Corp", "industry_type": "service", "state_id": state_id},
        )
        assert r_denied_ind.status_code == 200
        assert r_denied_ind.json()["message"] == "Access Denied."

        r_denied_sub = client.post(
            "/create-subscription",
            headers=v_headers,
            json={
                "industry_id": industry_id,
                "start_date": today.isoformat(),
                "end_date": (today + timedelta(days=30)).isoformat(),
            },
        )
        assert r_denied_sub.status_code == 200
        assert r_denied_sub.json()["message"] == "Access Denied."

        # 15. Tenant Isolation (User-Industry relation & industry switching)
        r_ind2 = client.post(
            "/create-industry",
            headers=headers,
            json={
                "name": "Beta Services LLP",
                "industry_type": "service",
                "state_id": state_id,
                "city_id": city_id,
                "country_id": country_id,
            },
        )
        assert r_ind2.status_code == 200
        industry2_id = r_ind2.json()["id"]

        # Dealer was only assigned to industry_id, not industry2_id
        r_rel = client.post(
            "/get-mobile-users-industry-rel-list",
            headers=headers,
            json={"mobile_user_id": dealer_id},
        )
        assert r_rel.status_code == 200
        assigned_ids = [row["industry_id"] for row in r_rel.json().get("data", [])]
        assert industry_id in assigned_ids
        assert industry2_id not in assigned_ids
