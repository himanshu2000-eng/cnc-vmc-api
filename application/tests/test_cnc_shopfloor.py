"""End-to-end tests for CNC/VMC shop-floor client panel, RBAC, and live WebSocket events."""

from __future__ import annotations

from datetime import date, timedelta

from fastapi.testclient import TestClient
from sqlalchemy import create_engine, text

import config
from application.api import app
from services.hash_service import get_crypt_context
from utils.db_utils import make_safe_url


def _setup_two_industries_with_users() -> dict[str, int]:
    engine = create_engine(make_safe_url(config.test_db_url))
    pw = get_crypt_context()
    with engine.begin() as conn:
        client_tid = conn.execute(text("SELECT id FROM user_type WHERE LOWER(name)='client' LIMIT 1")).scalar_one()
        status_active = conn.execute(
            text("SELECT id FROM subscriptions_status_master WHERE LOWER(name)='active' ORDER BY id LIMIT 1")
        ).scalar_one()
        roles = {
            r["name"].lower(): int(r["id"])
            for r in conn.execute(
                text("SELECT id, name FROM user_role WHERE industry_id IS NULL AND LOWER(name) IN ('owner','manager','user')")
            ).mappings()
        }
        assert {"owner", "manager", "user"} <= set(roles)

        ind_a = conn.execute(
            text("INSERT INTO industry (name, industry_type) VALUES ('Test CNC A', 'manufacturing') RETURNING id")
        ).scalar_one()
        ind_b = conn.execute(
            text("INSERT INTO industry (name, industry_type) VALUES ('Test CNC B', 'manufacturing') RETURNING id")
        ).scalar_one()

        for ind_id in (ind_a, ind_b):
            conn.execute(
                text("""
                    INSERT INTO subscriptions (name, industry_id, start_date, end_date, status_id)
                    VALUES (:name, :iid, :sd, :ed, :st)
                """),
                {
                    "name": f"Sub {ind_id}",
                    "iid": ind_id,
                    "sd": date.today() - timedelta(days=1),
                    "ed": date.today() + timedelta(days=30),
                    "st": status_active,
                },
            )

        def mk_user(name: str, email: str, password: str, role_key: str, iid: int) -> int:
            uid = conn.execute(
                text("""
                    INSERT INTO mobile_users (name, email, password, type_id, user_role_id, industry_id, is_active, two_factor_authentication)
                    VALUES (:n, :e, :p, :t, :r, :i, TRUE, FALSE)
                    RETURNING id
                """),
                {"n": name, "e": email, "p": pw.hash(password), "t": client_tid, "r": roles[role_key], "i": iid},
            ).scalar_one()
            conn.execute(
                text("""
                    INSERT INTO mobile_users_industry_rel (industry_id, mobile_user_id, user_role_id, has_all_branch_access)
                    VALUES (:i, :u, :r, TRUE)
                """),
                {"i": iid, "u": uid, "r": roles[role_key]},
            )
            return int(uid)

        owner_a = mk_user("Owner A", "owner-a@test.local", "Pass@1234", "owner", ind_a)
        mgr_a = mk_user("Manager A", "mgr-a@test.local", "Pass@1234", "manager", ind_a)
        op1_a = mk_user("Operator 1", "op1-a@test.local", "Pass@1234", "user", ind_a)
        op2_a = mk_user("Operator 2", "op2-a@test.local", "Pass@1234", "user", ind_a)
        owner_b = mk_user("Owner B", "owner-b@test.local", "Pass@1234", "owner", ind_b)

    return {
        "ind_a": int(ind_a),
        "ind_b": int(ind_b),
        "owner_a": owner_a,
        "mgr_a": mgr_a,
        "op1_a": op1_a,
        "op2_a": op2_a,
        "owner_b": owner_b,
    }


def _login(client: TestClient, email: str, password: str = "Pass@1234") -> dict:
    res = client.post("/browser-auth/login", json={"email": email, "password": password})
    assert res.status_code == 200, res.text
    return res.json()


def test_cnc_shopfloor_end_to_end() -> None:
    ids = _setup_two_industries_with_users()
    with TestClient(app) as client:
        # 1. Login as Owner, Manager, Operator 1, Operator 2, and Tenant B Owner
        owner_auth = _login(client, "owner-a@test.local")
        assert owner_auth["user_type"] == "client"
        assert owner_auth["role_name"] == "Owner"
        assert owner_auth["industry_id"] == ids["ind_a"]

        mgr_headers = {"auth-token": _login(client, "mgr-a@test.local")["login_token"]}
        op1_headers = {"auth-token": _login(client, "op1-a@test.local")["login_token"]}
        op2_headers = {"auth-token": _login(client, "op2-a@test.local")["login_token"]}
        tenant_b_headers = {"auth-token": _login(client, "owner-b@test.local")["login_token"]}

        # 2. Manager creates CNC & VMC machines and assigns operators
        m1_res = client.post("/cnc/machines", headers=mgr_headers, json={
            "code": "CNC-01", "name": "Turning Center 1", "machine_type": "CNC",
            "assigned_user_ids": [ids["op1_a"], ids["op2_a"]],
        })
        assert m1_res.status_code == 200, m1_res.text
        m1_id = m1_res.json()["data"]["id"]

        m2_res = client.post("/cnc/machines", headers=mgr_headers, json={
            "code": "VMC-01", "name": "Vertical Mill 1", "machine_type": "VMC",
            "assigned_user_ids": [ids["op2_a"]],
        })
        assert m2_res.status_code == 200, m2_res.text
        m2_id = m2_res.json()["data"]["id"]

        # Duplicate machine code rejected
        assert client.post("/cnc/machines", headers=mgr_headers, json={
            "code": "cnc-01", "name": "Dup", "machine_type": "CNC",
        }).status_code == 409

        # Operator cannot create machines
        assert client.post("/cnc/machines", headers=op1_headers, json={
            "code": "CNC-99", "name": "Unauthorized", "machine_type": "CNC",
        }).status_code == 403

        # Operator 1 only sees assigned machine CNC-01
        op1_machines = client.get("/cnc/machines", headers=op1_headers).json()["data"]
        assert [m["id"] for m in op1_machines] == [m1_id]

        # 3. Manager creates a job with target pieces & expected hours
        job_res = client.post("/cnc/jobs", headers=mgr_headers, json={
            "title": "Test Flange",
            "part_number": "FLG-01",
            "default_machine_id": m1_id,
            "target_pieces": 20,
            "expected_hours": 4.5,
            "priority": "high",
            "assigned_user_ids": [ids["op1_a"]],
        })
        assert job_res.status_code == 200, job_res.text
        job_id = job_res.json()["data"]["id"]

        # Operator 2 does NOT see unassigned job and cannot start it
        assert client.get("/cnc/jobs", headers=op2_headers).json()["data"] == []
        assert client.post("/cnc/sessions/start", headers=op2_headers, json={
            "job_id": job_id, "machine_id": m1_id, "source": "mobile",
        }).status_code == 403

        # Operator 1 cannot start on unassigned machine VMC-01
        assert client.post("/cnc/sessions/start", headers=op1_headers, json={
            "job_id": job_id, "machine_id": m2_id, "source": "mobile",
        }).status_code == 403

        # Tenant isolation: Owner B cannot see Tenant A's job/machine
        assert client.get("/cnc/machines", headers=tenant_b_headers).json()["data"] == []
        assert client.get(f"/cnc/jobs/{job_id}", headers=tenant_b_headers).status_code == 404

        # 4. WebSocket receives live session_started & session_stopped events
        with client.websocket_connect("/cnc/ws") as ws:
            ws.send_json({"type": "auth", "token": mgr_headers["auth-token"]})
            connected = ws.receive_json()
            assert connected["type"] == "connected"
            assert connected["industry_id"] == ids["ind_a"]

            # Operator 1 starts work on CNC-01
            start_res = client.post("/cnc/sessions/start", headers=op1_headers, json={
                "job_id": job_id, "machine_id": m1_id, "source": "mobile",
            })
            assert start_res.status_code == 200, start_res.text
            sess = start_res.json()["data"]
            assert sess["status"] == "running"

            event = ws.receive_json()
            assert event["type"] == "session_started"
            assert event["data"]["user_id"] == ids["op1_a"]
            assert event["data"]["machine_id"] == m1_id

            # Duplicate running session blocked
            assert client.post("/cnc/sessions/start", headers=op1_headers, json={
                "job_id": job_id, "machine_id": m1_id, "source": "mobile",
            }).status_code == 409

            # Dashboard shows 1 running machine & 1 active operator
            dash = client.get("/cnc/dashboard", headers=mgr_headers).json()["data"]
            assert dash["kpis"]["running_machines"] == 1
            assert dash["kpis"]["active_operators"] == 1
            assert dash["active_sessions"][0]["job_id"] == job_id

            # Operator 2 cannot stop Operator 1's session
            assert client.post("/cnc/sessions/stop", headers=op2_headers, json={
                "session_id": sess["id"], "pieces_completed": 5,
            }).status_code == 403

            # Stop without reason rejected when not completing the job
            assert client.post("/cnc/sessions/stop", headers=op1_headers, json={
                "session_id": sess["id"], "pieces_completed": 8,
            }).status_code == 400

            # Operator 1 stops session with 8 pieces completed & Tea Break -> job paused + active break created
            stop_res = client.post("/cnc/sessions/stop", headers=op1_headers, json={
                "session_id": sess["id"], "pieces_completed": 8, "stop_reason": "Tea Break",
            })
            assert stop_res.status_code == 200, stop_res.text
            stopped = stop_res.json()["data"]
            assert stopped["status"] == "stopped"
            assert stopped["duration_seconds"] >= 1
            assert stopped["pieces_completed"] == 8
            assert stopped["break"]["reason"] == "Tea Break"
            assert stopped["break"]["status"] == "active"

            stop_event = ws.receive_json()
            assert stop_event["type"] == "session_stopped"

        detail = client.get(f"/cnc/jobs/{job_id}", headers=mgr_headers).json()["data"]
        assert detail["completed_pieces"] == 8
        assert detail["status"] == "paused"
        assert detail["break_count"] == 1
        assert detail["active_break_count"] == 1
        assert detail["estimated_end_time"] is not None
        assert "Operator 1" in detail["operators_worked"]
        assert detail["breaks"][0]["reason"] == "Tea Break"

        dash_paused = client.get("/cnc/dashboard", headers=mgr_headers).json()["data"]
        assert dash_paused["kpis"]["active_breaks"] == 1
        assert dash_paused["kpis"]["total_breaks"] == 1
        assert len(dash_paused["active_breaks"]) == 1
        assert len(dash_paused["job_history"]) >= 1

        # 5. Resuming closes the active break; completing remaining pieces marks job completed with no new break
        s2 = client.post("/cnc/sessions/start", headers=op1_headers, json={
            "job_id": job_id, "machine_id": m1_id, "source": "mobile",
        }).json()["data"]
        breaks_after_resume = client.get(f"/cnc/breaks?job_id={job_id}", headers=mgr_headers).json()["data"]
        assert len(breaks_after_resume) == 1
        assert breaks_after_resume[0]["status"] == "ended"
        assert breaks_after_resume[0]["duration_seconds"] >= 1

        s2_stop = client.post("/cnc/sessions/stop", headers=op1_headers, json={
            "session_id": s2["id"], "pieces_completed": 12, "mark_job_completed": True,
        })
        assert s2_stop.status_code == 200
        detail2 = client.get(f"/cnc/jobs/{job_id}", headers=mgr_headers).json()["data"]
        assert detail2["completed_pieces"] == 20
        assert detail2["status"] == "completed"
        assert detail2["break_count"] == 1
        assert detail2["active_break_count"] == 0

