"""Comprehensive tests for database-driven granular RBAC, overrides, branch scope, auditing, and WS auth."""

from __future__ import annotations

from datetime import date, timedelta

from fastapi.testclient import TestClient
from sqlalchemy import create_engine, text

import config
from application.api import app
from services.hash_service import get_crypt_context
from utils.db_utils import make_safe_url


def _seed_rbac_fixture() -> dict[str, int]:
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
                text(
                    "SELECT id, name FROM user_role WHERE industry_id IS NULL "
                    "AND LOWER(name) IN ('owner','manager','supervisor','user','quality inspector')"
                )
            ).mappings()
        }
        assert {"owner", "manager", "supervisor", "user", "quality inspector"} <= set(roles)

        ind_a = int(conn.execute(
            text("INSERT INTO industry (name, industry_type) VALUES ('RBAC CNC A', 'manufacturing') RETURNING id")
        ).scalar_one())
        ind_b = int(conn.execute(
            text("INSERT INTO industry (name, industry_type) VALUES ('RBAC CNC B', 'manufacturing') RETURNING id")
        ).scalar_one())

        for ind_id in (ind_a, ind_b):
            conn.execute(
                text("""
                    INSERT INTO subscriptions (name, industry_id, start_date, end_date, status_id)
                    VALUES (:name, :iid, :sd, :ed, :st)
                """),
                {
                    "name": f"RBAC Sub {ind_id}",
                    "iid": ind_id,
                    "sd": date.today() - timedelta(days=1),
                    "ed": date.today() + timedelta(days=30),
                    "st": status_active,
                },
            )

        branch_1 = int(conn.execute(
            text("INSERT INTO industry_branch (industry_id, name, code, is_default, active, is_deleted) VALUES (:i, 'Plant 1', 'P1', TRUE, TRUE, FALSE) RETURNING id"),
            {"i": ind_a},
        ).scalar_one())
        branch_2 = int(conn.execute(
            text("INSERT INTO industry_branch (industry_id, name, code, is_default, active, is_deleted) VALUES (:i, 'Plant 2', 'P2', FALSE, TRUE, FALSE) RETURNING id"),
            {"i": ind_a},
        ).scalar_one())

        def mk_user(name: str, email: str, role_key: str, iid: int, all_branches: bool = True, branch_id: int | None = None) -> int:
            uid = int(conn.execute(
                text("""
                    INSERT INTO mobile_users (name, email, password, type_id, user_role_id, industry_id, selected_branch_id, is_active, two_factor_authentication)
                    VALUES (:n, :e, :p, :t, :r, :i, :b, TRUE, FALSE)
                    RETURNING id
                """),
                {"n": name, "e": email, "p": pw.hash("Pass@1234"), "t": client_tid, "r": roles[role_key], "i": iid, "b": branch_id},
            ).scalar_one())
            conn.execute(
                text("""
                    INSERT INTO mobile_users_industry_rel (industry_id, mobile_user_id, user_role_id, has_all_branch_access)
                    VALUES (:i, :u, :r, :ab)
                """),
                {"i": iid, "u": uid, "r": roles[role_key], "ab": all_branches},
            )
            if not all_branches and branch_id is not None:
                conn.execute(
                    text("INSERT INTO mobile_users_branch_rel (mobile_user_id, industry_id, branch_id) VALUES (:u, :i, :b)"),
                    {"u": uid, "i": iid, "b": branch_id},
                )
            return uid

        return {
            "ind_a": ind_a,
            "ind_b": ind_b,
            "branch_1": branch_1,
            "branch_2": branch_2,
            "owner_role_id": roles["owner"],
            "manager_role_id": roles["manager"],
            "supervisor_role_id": roles["supervisor"],
            "operator_role_id": roles["user"],
            "qi_role_id": roles["quality inspector"],
            "owner_a": mk_user("Owner A", "rbac-owner-a@test.local", "owner", ind_a, True, branch_1),
            "manager_a": mk_user("Manager A", "rbac-mgr-a@test.local", "manager", ind_a, True, branch_1),
            "supervisor_a": mk_user("Supervisor A", "rbac-sup-a@test.local", "supervisor", ind_a, True, branch_1),
            "operator_a": mk_user("Operator A", "rbac-op-a@test.local", "user", ind_a, True, branch_1),
            "qi_a": mk_user("Inspector A", "rbac-qi-a@test.local", "quality inspector", ind_a, True, branch_1),
            "branch1_mgr": mk_user("Branch1 Mgr", "rbac-b1-mgr@test.local", "manager", ind_a, False, branch_1),
            "owner_b": mk_user("Owner B", "rbac-owner-b@test.local", "owner", ind_b, True),
        }


def _login(client: TestClient, email: str) -> dict[str, str]:
    r = client.post("/browser-auth/login", json={"email": email, "password": "Pass@1234"})
    assert r.status_code == 200, r.text
    return {"auth-token": r.json()["login_token"]}


def test_rbac_matrix_enforcement_overrides_branch_and_audit() -> None:
    ids = _seed_rbac_fixture()
    with TestClient(app) as client:
        owner_h = _login(client, "rbac-owner-a@test.local")
        mgr_h = _login(client, "rbac-mgr-a@test.local")
        sup_h = _login(client, "rbac-sup-a@test.local")
        op_h = _login(client, "rbac-op-a@test.local")
        qi_h = _login(client, "rbac-qi-a@test.local")
        b1_mgr_h = _login(client, "rbac-b1-mgr@test.local")
        owner_b_h = _login(client, "rbac-owner-b@test.local")

        # 1. Permission registry contains active CNC & reserved Quality keys
        perms = client.get("/rbac/permissions", headers=owner_h).json()["data"]
        perm_keys = {p["permission_key"] for p in perms}
        assert "cnc.permission.manage" in perm_keys
        assert "quality.inspection.view" in perm_keys

        # Reserved future permissions cannot be toggled yet
        assert client.put(
            f"/rbac/roles/{ids['qi_role_id']}/permissions",
            headers=owner_h,
            json={"permissions": {"quality.inspection.view": True}},
        ).status_code == 400

        # 2. Only Owner holds cnc.permission.manage by default
        assert client.get("/rbac/roles", headers=owner_h).status_code == 200
        assert client.get("/rbac/roles", headers=mgr_h).status_code == 403
        assert client.get("/rbac/roles", headers=sup_h).status_code == 403
        assert client.get("/rbac/roles", headers=op_h).status_code == 403
        assert client.get("/rbac/roles", headers=qi_h).status_code == 403

        # 3. Last permission admin guard prevents Owner from revoking manage permission from last admin role
        lockout = client.put(
            f"/rbac/roles/{ids['owner_role_id']}/permissions",
            headers=owner_h,
            json={"permissions": {"cnc.permission.manage": False}},
        )
        assert lockout.status_code == 409, lockout.text

        # 4. Manager creates machines in Branch 1 and Branch 2
        m_b1 = client.post("/cnc/machines", headers=mgr_h, json={
            "code": "RBAC-B1", "name": "Plant1 CNC", "machine_type": "CNC",
            "branch_id": ids["branch_1"], "assigned_user_ids": [ids["operator_a"]],
        })
        assert m_b1.status_code == 200, m_b1.text
        m_b1_id = m_b1.json()["data"]["id"]

        m_b2 = client.post("/cnc/machines", headers=mgr_h, json={
            "code": "RBAC-B2", "name": "Plant2 VMC", "machine_type": "VMC",
            "branch_id": ids["branch_2"],
        })
        assert m_b2.status_code == 200, m_b2.text
        m_b2_id = m_b2.json()["data"]["id"]

        # Branch-restricted Manager sees Branch 1 only and gets 404 on Branch 2 mutation
        b1_machines = client.get("/cnc/machines", headers=b1_mgr_h).json()["data"]
        assert [m["id"] for m in b1_machines] == [m_b1_id]
        assert client.put(
            f"/cnc/machines/{m_b2_id}", headers=b1_mgr_h, json={"name": "Cross Branch Edit"}
        ).status_code == 404

        # 5. Supervisor can assign jobs & update status, cannot create machines
        assert client.post("/cnc/machines", headers=sup_h, json={
            "code": "SUP-NO", "name": "Blocked", "machine_type": "CNC",
        }).status_code == 403

        job = client.post("/cnc/jobs", headers=mgr_h, json={
            "title": "RBAC Job", "branch_id": ids["branch_1"],
            "default_machine_id": m_b1_id, "target_pieces": 10, "expected_hours": 2.0,
        })
        assert job.status_code == 200, job.text
        job_id = job.json()["data"]["id"]

        assert client.put(
            f"/cnc/jobs/{job_id}/users", headers=sup_h, json={"user_ids": [ids["operator_a"]]}
        ).status_code == 200
        assert client.put(
            f"/cnc/jobs/{job_id}", headers=sup_h, json={"status": "paused"}
        ).status_code == 200
        assert client.put(
            f"/cnc/jobs/{job_id}", headers=sup_h, json={"title": "Blocked Rename"}
        ).status_code == 403

        # 6. Quality Inspector is read-only
        assert client.get("/cnc/dashboard", headers=qi_h).status_code == 200
        assert client.get("/cnc/jobs", headers=qi_h).status_code == 200
        assert client.post("/cnc/sessions/start", headers=qi_h, json={
            "job_id": job_id, "machine_id": m_b1_id, "source": "mobile",
        }).status_code == 403

        # 7. Explicit user override DENY overrides Manager role ALLOW immediately (tests cache invalidation too!)
        ov_deny = client.put(
            f"/rbac/users/{ids['manager_a']}/overrides",
            headers=owner_h,
            json={"overrides": {"cnc.machine.create": False}},
        )
        assert ov_deny.status_code == 200, ov_deny.text
        assert client.post("/cnc/machines", headers=mgr_h, json={
            "code": "DENIED-1", "name": "Denied", "machine_type": "CNC",
        }).status_code == 403

        # Clearing the override restores access
        assert client.put(
            f"/rbac/users/{ids['manager_a']}/overrides",
            headers=owner_h,
            json={"overrides": {"cnc.machine.create": None}},
        ).status_code == 200
        assert client.post("/cnc/machines", headers=mgr_h, json={
            "code": "RESTORED-1", "name": "Restored", "machine_type": "CNC",
        }).status_code == 200

        # 8. Custom role creation & cross-tenant isolation
        custom = client.post(
            "/rbac/roles",
            headers=owner_h,
            json={"name": "Lead Viewer", "permissions": ["cnc.dashboard.view", "cnc.job.view"]},
        )
        assert custom.status_code == 200, custom.text
        custom_role_id = custom.json()["data"]["id"]
        assert client.get(f"/rbac/roles/{custom_role_id}/permissions", headers=owner_b_h).status_code == 404

        # 9. WebSocket closes with 4403 if dashboard & session view are both revoked
        assert client.put(
            f"/rbac/users/{ids['operator_a']}/overrides",
            headers=owner_h,
            json={"overrides": {"cnc.dashboard.view": False, "cnc.session.view": False}},
        ).status_code == 200
        with client.websocket_connect("/cnc/ws") as ws:
            ws.send_json({"type": "auth", "token": op_h["auth-token"]})
            try:
                ws.receive_text()
                raise AssertionError("Expected WebSocket close 4403")
            except Exception as exc:
                assert getattr(exc, "code", None) == 4403

        # Restore operator permissions
        client.put(
            f"/rbac/users/{ids['operator_a']}/overrides",
            headers=owner_h,
            json={"overrides": {"cnc.dashboard.view": None, "cnc.session.view": None}},
        )

        # 10. Audit log contains permission changes & Tenant B cannot read Tenant A's audit trail
        audit_a = client.get("/rbac/audit-logs", headers=owner_h).json()["data"]
        assert len(audit_a) >= 4
        assert any(a["changed_fields"].get("permission_key") == "cnc.machine.create" for a in audit_a)
        audit_b = client.get("/rbac/audit-logs", headers=owner_b_h).json()["data"]
        assert audit_b == []

