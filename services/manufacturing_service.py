"""Pure domain service for Configurable Manufacturing Jobs & Multi-Operation Routing.

Provides deterministic, unit-testable validation and calculation logic:
- Default configurable Job Type definitions (DB-seeded, never hardcoded limits)
- Explicit job lifecycle state machine
- Directed Acyclic Graph (DAG) cycle detection & topological sort
- Operation readiness evaluation (sequential, parallel, assembly merge, partial/batch)
- Quantity conservation & anti-double-count rework rules
- BOM explosion & assembly max-producible calculation
- Customer-owned material balance calculation
"""

from __future__ import annotations

import math
from collections import defaultdict, deque
from typing import Any

# Default configurable Job Types seeded idempotently per industry or globally (industry_id=NULL).
DEFAULT_JOB_TYPES: list[dict[str, Any]] = [
    {
        "code": "customer_job_work",
        "name": "Customer Job Work",
        "description": "Machining customer-owned material returned via delivery challan with service billing.",
        "material_ownership_policy": "customer_owned",
        "requires_customer_inward": True,
        "requires_bom": False,
        "requires_routing": True,
        "requires_quality_inspection": True,
        "assembly_enabled": False,
        "partial_transfer_enabled": True,
        "finished_goods_enabled": False,
        "delivery_mode": "customer_return_challan",
        "billing_mode": "service_charge",
    },
    {
        "code": "full_manufacturing",
        "name": "Full Manufacturing",
        "description": "End-to-end production from company-owned raw materials through machining, assembly, inspection and finished goods.",
        "material_ownership_policy": "company_owned",
        "requires_customer_inward": False,
        "requires_bom": True,
        "requires_routing": True,
        "requires_quality_inspection": True,
        "assembly_enabled": True,
        "partial_transfer_enabled": True,
        "finished_goods_enabled": True,
        "delivery_mode": "finished_goods_dispatch",
        "billing_mode": "product_sale",
    },
    {
        "code": "mixed_manufacturing",
        "name": "Mixed Manufacturing",
        "description": "Hybrid jobs combining customer-owned core items with company-owned consumables or components.",
        "material_ownership_policy": "mixed",
        "requires_customer_inward": True,
        "requires_bom": True,
        "requires_routing": True,
        "requires_quality_inspection": True,
        "assembly_enabled": True,
        "partial_transfer_enabled": True,
        "finished_goods_enabled": False,
        "delivery_mode": "hybrid_delivery",
        "billing_mode": "mixed_billing",
    },
    {
        "code": "repair_rework",
        "name": "Repair / Rework",
        "description": "Customer or internal component repair, re-machining and reinspection without creating new finished goods.",
        "material_ownership_policy": "customer_owned",
        "requires_customer_inward": True,
        "requires_bom": False,
        "requires_routing": True,
        "requires_quality_inspection": True,
        "assembly_enabled": False,
        "partial_transfer_enabled": True,
        "finished_goods_enabled": False,
        "delivery_mode": "customer_return_challan",
        "billing_mode": "service_charge",
    },
]

# Valid job lifecycle transitions (explicit, fail-closed)
ALLOWED_LIFECYCLE_TRANSITIONS: dict[str, set[str]] = {
    "draft": {"confirmed", "cancelled"},
    "confirmed": {"released", "on_hold", "cancelled"},
    "released": {"in_progress", "on_hold", "cancelled"},
    "in_progress": {"on_hold", "completed", "cancelled"},
    "on_hold": {"released", "in_progress", "cancelled"},
    "completed": set(),
    "cancelled": set(),
}

# Mapping from lifecycle_status to legacy cnc_job.status for backward compatibility
LIFECYCLE_TO_LEGACY_STATUS: dict[str, str] = {
    "draft": "pending",
    "confirmed": "pending",
    "released": "pending",
    "in_progress": "in_progress",
    "on_hold": "paused",
    "completed": "completed",
    "cancelled": "cancelled",
}


def validate_lifecycle_transition(current: str, target: str) -> bool:
    cur = (current or "released").lower().strip()
    tgt = (target or "").lower().strip()
    if cur == tgt:
        return True
    return tgt in ALLOWED_LIFECYCLE_TRANSITIONS.get(cur, set())


def validate_dag(
    node_codes: list[str],
    edges: list[tuple[str, str]],
) -> tuple[bool, list[str], str | None]:
    """Validate that operations and (predecessor -> successor) edges form a valid DAG.

    Returns ``(is_valid, topological_order, error_message)``.
    """
    unique_codes = list(dict.fromkeys(node_codes))
    node_set = set(unique_codes)
    if len(unique_codes) != len(node_codes):
        return False, [], "Duplicate operation codes are not allowed in a routing."

    in_degree: dict[str, int] = {code: 0 for code in unique_codes}
    adjacency: dict[str, list[str]] = defaultdict(list)
    seen_edges: set[tuple[str, str]] = set()

    for pred, succ in edges:
        if pred not in node_set:
            return False, [], f"Unknown predecessor operation code: '{pred}'."
        if succ not in node_set:
            return False, [], f"Unknown successor operation code: '{succ}'."
        if pred == succ:
            return False, [], f"Self-dependency cycle detected on operation '{pred}'."
        if (pred, succ) in seen_edges:
            continue
        seen_edges.add((pred, succ))
        adjacency[pred].append(succ)
        in_degree[succ] += 1

    queue: deque[str] = deque(sorted(code for code, deg in in_degree.items() if deg == 0))
    order: list[str] = []

    while queue:
        current = queue.popleft()
        order.append(current)
        for nxt in sorted(adjacency.get(current, [])):
            in_degree[nxt] -= 1
            if in_degree[nxt] == 0:
                queue.append(nxt)

    if len(order) != len(unique_codes):
        cycle_nodes = sorted(set(unique_codes) - set(order))
        return False, [], f"Dependency cycle detected involving operations: {', '.join(cycle_nodes)}."

    return True, order, None


def compute_operation_readiness(
    operation: dict[str, Any],
    predecessors: list[dict[str, Any]],
) -> dict[str, Any]:
    """Compute whether a job operation is ready to execute and how much input is available.

    Supports:
    - No predecessors (root / parallel route start): ready up to ``planned_qty``.
    - Partial transfer mode: ready as soon as each predecessor has transferred > 0 qty
      (or completed), bounded by the minimum ``available_ratio`` across predecessors.
    - Batch transfer mode: ready only after every predecessor is ``completed`` or has
      transferred at least its full ``planned_qty``.
    - Assembly / merge operations (multiple predecessors): uses ``required_ratio`` per edge
      so e.g. 2 CNC parts + 1 VMC part => max producible assemblies = min(8//2, 6//1) = 4.
    """
    status = str(operation.get("status") or "pending").lower()
    if status == "completed":
        return {"is_ready": False, "computed_status": "completed", "available_qty": float(operation.get("available_qty") or 0)}
    if status == "on_hold":
        return {"is_ready": False, "computed_status": "on_hold", "available_qty": float(operation.get("available_qty") or 0)}
    if status == "running":
        return {"is_ready": True, "computed_status": "running", "available_qty": float(operation.get("available_qty") or 0)}

    if not predecessors:
        planned = float(operation.get("planned_qty") or 0)
        consumed = float(operation.get("processed_qty") or 0)
        avail = max(0.0, planned - consumed)
        return {
            "is_ready": avail > 0 or status == "ready",
            "computed_status": "ready" if avail > 0 else "completed",
            "available_qty": avail,
            "blocking_reason": None,
        }

    is_batch = str(operation.get("transfer_mode") or "partial").lower() == "batch"
    blocking: list[str] = []
    max_units_candidates: list[float] = []

    for pred in predecessors:
        pred_code = str(pred.get("operation_code") or pred.get("id"))
        pred_status = str(pred.get("status") or "pending").lower()
        transferred_qty = float(pred.get("transferred_to_target_qty", pred.get("transferred_qty", 0)) or 0)
        pred_planned = float(pred.get("planned_qty") or 0)
        ratio = float(pred.get("required_ratio") or 1.0)
        if ratio <= 0:
            ratio = 1.0

        if is_batch:
            if pred_status != "completed" and transferred_qty < pred_planned:
                blocking.append(f"{pred_code} (batch pending: {transferred_qty:g}/{pred_planned:g})")
                max_units_candidates.append(0.0)
                continue
        else:
            if transferred_qty <= 0:
                blocking.append(f"{pred_code} (no transferred qty yet)")
                max_units_candidates.append(0.0)
                continue

        available_for_this_op = math.floor((transferred_qty / ratio) * 10000) / 10000
        max_units_candidates.append(available_for_this_op)

    if blocking:
        return {
            "is_ready": False,
            "computed_status": "blocked",
            "available_qty": 0.0,
            "blocking_reason": "; ".join(blocking),
        }

    total_fed = min(max_units_candidates) if max_units_candidates else 0.0
    already_processed = float(operation.get("accepted_qty") or 0) + float(operation.get("scrap_qty") or 0)
    remaining_avail = max(0.0, total_fed - already_processed)
    return {
        "is_ready": remaining_avail > 0,
        "computed_status": "ready" if remaining_avail > 0 else "pending",
        "available_qty": remaining_avail,
        "blocking_reason": None if remaining_avail > 0 else "All currently transferred material already processed.",
    }


def validate_quantity_disposition(
    processed_qty: float,
    accepted_qty: float,
    rejected_qty: float,
    rework_qty: float,
    scrap_qty: float,
) -> tuple[bool, str | None]:
    """Ensure disposition quantities are non-negative and do not exceed processed qty."""
    vals = [processed_qty, accepted_qty, rejected_qty, rework_qty, scrap_qty]
    if any(v < 0 for v in vals):
        return False, "Quantities cannot be negative."
    total_disp = accepted_qty + rejected_qty + rework_qty + scrap_qty
    if total_disp > processed_qty + 1e-6:
        return (
            False,
            f"Disposition sum ({total_disp:g}) exceeds processed quantity ({processed_qty:g}).",
        )
    return True, None


def compute_max_producible_assemblies(
    bom_lines: list[dict[str, Any]],
    available_by_component: dict[str, float],
) -> tuple[int, list[dict[str, Any]]]:
    """Given BOM lines and available quantities keyed by product_id/component_code,
    compute the maximum integer number of complete assemblies producible.
    """
    if not bom_lines:
        return 0, []

    details: list[dict[str, Any]] = []
    max_possible: int | None = None

    for line in bom_lines:
        key = str(line.get("component_key") or line.get("component_product_id") or line.get("component_name"))
        qty_per = float(line.get("qty_per_unit") or 0)
        if qty_per <= 0:
            continue
        avail = float(available_by_component.get(key, 0.0))
        possible = int(math.floor((avail + 1e-9) / qty_per))
        if max_possible is None or possible < max_possible:
            max_possible = possible
        details.append({
            "component_key": key,
            "component_name": line.get("component_name") or key,
            "qty_per_unit": qty_per,
            "available_qty": avail,
            "max_assemblies": possible,
        })

    return max(0, max_possible or 0), details


def compute_customer_material_balance(movements: list[dict[str, Any]]) -> dict[str, float]:
    """Compute customer-owned material balance from immutable movement rows.

    Customer-owned material is never added to company-owned stock valuation.
    """
    received = 0.0
    returned = 0.0
    scrap_loss = 0.0
    processed = 0.0
    accepted = 0.0
    rejected = 0.0
    rework = 0.0

    for mv in movements:
        if str(mv.get("ownership") or "") != "customer_owned":
            continue
        mtype = str(mv.get("movement_type") or "").lower()
        qty = float(mv.get("quantity") or 0)
        if mtype == "customer_inward":
            received += qty
        elif mtype == "customer_return":
            returned += qty
        elif mtype in {"scrap", "loss"}:
            scrap_loss += qty
        elif mtype == "process":
            processed += qty
        elif mtype == "inspect_accept":
            accepted += qty
        elif mtype == "inspect_reject":
            rejected += qty
        elif mtype == "inspect_rework":
            rework += qty

    available = max(0.0, received - returned - scrap_loss)
    return {
        "received_qty": round(received, 4),
        "processed_qty": round(processed, 4),
        "accepted_qty": round(accepted, 4),
        "rejected_qty": round(rejected, 4),
        "rework_qty": round(rework, 4),
        "scrap_loss_qty": round(scrap_loss, 4),
        "returned_qty": round(returned, 4),
        "returnable_qty": round(available, 4),
        "pending_balance_qty": round(available, 4),
    }
