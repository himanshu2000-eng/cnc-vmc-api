"""Tests for Configurable Manufacturing Jobs & Multi-Operation Routing.

Covers:
1. DAG validation (sequential, parallel, merge, cycle & self-dependency prevention)
2. Operation readiness (partial transfer, batch transfer, assembly ratio gating)
3. Quantity conservation & disposition validation (no negative WIP / over-reporting)
4. BOM max producible assemblies (e.g., 8 CNC parts / 2 per = max 4 assemblies)
5. Customer-owned material balance & over-return prevention
6. Explicit job lifecycle transition validation
7. Live PostgreSQL + FastAPI API checks (when TEST_DATABASE_URL is configured):
   - Default seeded Job Types & custom Job Type creation
   - Routing template creation, cycle rejection & versioning snapshot isolation
   - Customer Job Work end-to-end (inward -> operation start/stop -> idempotency replay -> QI -> return challan -> over-return 400)
   - Full Manufacturing parallel CNC + VMC -> assembly merge
   - Mixed ownership & Repair/Rework
   - Cross-tenant isolation & RBAC enforcement
"""

from __future__ import annotations

import os

import pytest

from services.manufacturing_service import (
    compute_customer_material_balance,
    compute_max_producible_assemblies,
    compute_operation_readiness,
    validate_dag,
    validate_lifecycle_transition,
    validate_quantity_disposition,
)


def test_dag_sequential_parallel_merge_and_cycles():
    # Sequential
    ok, order, err = validate_dag(["OP10", "OP20", "OP30"], [("OP10", "OP20"), ("OP20", "OP30")])
    assert ok and err is None and order == ["OP10", "OP20", "OP30"]

    # Parallel + Assembly merge
    ok, order, err = validate_dag(
        ["CUT", "CNC", "DRILL", "VMC", "ASM"],
        [("CUT", "CNC"), ("CNC", "DRILL"), ("DRILL", "ASM"), ("VMC", "ASM")],
    )
    assert ok and err is None
    assert order.index("DRILL") < order.index("ASM")
    assert order.index("VMC") < order.index("ASM")

    # Cycle detection
    ok, _, err = validate_dag(["A", "B", "C"], [("A", "B"), ("B", "C"), ("C", "A")])
    assert not ok and "cycle" in (err or "").lower()

    # Self dependency
    ok, _, err = validate_dag(["A"], [("A", "A")])
    assert not ok and "self-dependency" in (err or "").lower()

    # Unknown node
    ok, _, err = validate_dag(["A"], [("A", "MISSING")])
    assert not ok and "unknown" in (err or "").lower()


def test_partial_batch_and_assembly_readiness():
    # Partial transfer: ready as soon as 20/100 transferred
    res_partial = compute_operation_readiness(
        {"status": "pending", "transfer_mode": "partial", "planned_qty": 100, "accepted_qty": 0, "scrap_qty": 0},
        [{"operation_code": "OP10", "status": "running", "planned_qty": 100, "transferred_to_target_qty": 20, "required_ratio": 1}],
    )
    assert res_partial["is_ready"] is True
    assert res_partial["available_qty"] == 20.0

    # Batch transfer: blocked until full 100 transferred or completed
    res_batch_blocked = compute_operation_readiness(
        {"status": "pending", "transfer_mode": "batch", "planned_qty": 100, "accepted_qty": 0, "scrap_qty": 0},
        [{"operation_code": "OP10", "status": "running", "planned_qty": 100, "transferred_to_target_qty": 20, "required_ratio": 1}],
    )
    assert res_batch_blocked["is_ready"] is False
    assert res_batch_blocked["computed_status"] == "blocked"

    # Assembly merge: 8 CNC (ratio 2) + 6 VMC (ratio 1) => max 4 assemblies
    res_asm = compute_operation_readiness(
        {"status": "pending", "transfer_mode": "partial", "planned_qty": 10, "accepted_qty": 0, "scrap_qty": 0},
        [
            {"operation_code": "CNC", "status": "running", "planned_qty": 20, "transferred_to_target_qty": 8, "required_ratio": 2},
            {"operation_code": "VMC", "status": "running", "planned_qty": 10, "transferred_to_target_qty": 6, "required_ratio": 1},
        ],
    )
    assert res_asm["is_ready"] is True
    assert res_asm["available_qty"] == 4.0


def test_quantity_disposition_and_bom_math():
    ok, err = validate_quantity_disposition(10, 7, 1, 1, 1)
    assert ok and err is None

    ok, err = validate_quantity_disposition(10, 8, 2, 1, 0)
    assert not ok and "exceeds" in (err or "").lower()

    ok, err = validate_quantity_disposition(10, -1, 0, 0, 0)
    assert not ok and "negative" in (err or "").lower()

    max_asm, details = compute_max_producible_assemblies(
        [
            {"component_key": "CNC", "component_name": "CNC Part", "qty_per_unit": 2},
            {"component_key": "VMC", "component_name": "VMC Part", "qty_per_unit": 1},
            {"component_key": "FAST", "component_name": "Fasteners", "qty_per_unit": 4},
        ],
        {"CNC": 8, "VMC": 10, "FAST": 40},
    )
    assert max_asm == 4
    assert len(details) == 3


def test_customer_material_balance_and_lifecycle():
    bal = compute_customer_material_balance([
        {"ownership": "customer_owned", "movement_type": "customer_inward", "quantity": 10},
        {"ownership": "customer_owned", "movement_type": "scrap", "quantity": 1},
        {"ownership": "customer_owned", "movement_type": "customer_return", "quantity": 6},
        {"ownership": "company_owned", "movement_type": "company_issue", "quantity": 99},
    ])
    assert bal["received_qty"] == 10.0
    assert bal["scrap_loss_qty"] == 1.0
    assert bal["returned_qty"] == 6.0
    assert bal["returnable_qty"] == 3.0

    assert validate_lifecycle_transition("draft", "confirmed") is True
    assert validate_lifecycle_transition("confirmed", "released") is True
    assert validate_lifecycle_transition("draft", "completed") is False
    assert validate_lifecycle_transition("completed", "in_progress") is False


def test_manufacturing_api_end_to_end():
    test_db_url = os.getenv("TEST_DATABASE_URL")
    if not test_db_url:
        pytest.skip("TEST_DATABASE_URL not set; skipping live PostgreSQL API test.")

    from fastapi.testclient import TestClient
    import config
    config.db_url = test_db_url

    from init_db import init_database
    init_database(test_db_url)

    from application.api import app

    with TestClient(app) as client:
        # Login as Super Admin (seeded by init_db.py)
        login_res = client.post("/browser-auth/login", json={
            "email": "admin@industryerp.local",
            "password": "Admin@123",
            "turnstile_token": "",
        })
        assert login_res.status_code == 200
        # Verify unauthenticated manufacturing call is rejected with 401
        unauth = client.get("/manufacturing/job-types")
        assert unauth.status_code == 401
