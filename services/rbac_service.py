"""Centralized database-driven RBAC authorization & caching service.

Precedence order (strict, fail-closed):
1. Authentication & active account validation (401)
2. Explicit tenant (`industry_id`) validation (400 / 403)
3. Active subscription check for client users (403)
4. Branch / resource scope resolution (`allowed_branch_ids`)
5. Platform Super Admin (only within explicitly selected `industry_id`)
6. Explicit user override DENY (`user_permission_overrides.is_allowed = FALSE`)
7. Explicit user override ALLOW (`user_permission_overrides.is_allowed = TRUE`)
8. Role permission ALLOW (`role_permissions.is_allowed = TRUE`)
9. Default DENY (403)
"""

from __future__ import annotations

import asyncio
import json
import logging
from dataclasses import dataclass, field
from typing import Any, Callable

import redis.asyncio as aioredis
from fastapi import Depends, HTTPException, Request

from config import cache_redis_url
from services.crypto_service import decrypt_data
from services.db_service import DatabaseHandler

logger = logging.getLogger("uvicorn.error")

RBAC_CACHE_PREFIX = "rbac_eff_v1"
RBAC_CACHE_TTL_SECONDS = 300

_redis_client: aioredis.Redis | None = None
_redis_loop: asyncio.AbstractEventLoop | None = None


def _get_redis() -> aioredis.Redis:
    """Return a Redis client bound to the currently running event loop."""
    global _redis_client, _redis_loop
    loop = asyncio.get_running_loop()
    if _redis_client is None or _redis_loop is not loop:
        _redis_client = aioredis.from_url(
            cache_redis_url,
            encoding="utf-8",
            decode_responses=True,
        )
        _redis_loop = loop
    return _redis_client

# Canonical permission catalog: (permission_key, module, resource, action, description, is_reserved)
PERMISSION_REGISTRY: list[tuple[str, str, str, str, str, bool]] = [
    ("cnc.dashboard.view", "cnc", "dashboard", "view", "View live CNC/VMC shop-floor dashboard", False),
    ("cnc.machine.view", "cnc", "machine", "view", "View authorized CNC/VMC machines", False),
    ("cnc.machine.create", "cnc", "machine", "create", "Create CNC/VMC machines", False),
    ("cnc.machine.edit", "cnc", "machine", "edit", "Edit CNC/VMC machine details and active status", False),
    ("cnc.machine.delete", "cnc", "machine", "delete", "Soft-delete CNC/VMC machines", False),
    ("cnc.machine.assign", "cnc", "machine", "assign", "Assign operators to CNC/VMC machines", False),
    ("cnc.job.view", "cnc", "job", "view", "View authorized production jobs and history", False),
    ("cnc.job.create", "cnc", "job", "create", "Create production jobs with pieces and expected hours", False),
    ("cnc.job.edit", "cnc", "job", "edit", "Edit production job details", False),
    ("cnc.job.delete", "cnc", "job", "delete", "Soft-delete production jobs", False),
    ("cnc.job.assign", "cnc", "job", "assign", "Assign operators to production jobs", False),
    ("cnc.job.status.update", "cnc", "job", "status.update", "Update production job status manually", False),
    ("cnc.session.view", "cnc", "session", "view", "View work session logs", False),
    ("cnc.session.start", "cnc", "session", "start", "Start own work session on an authorized job and machine", False),
    ("cnc.session.stop_own", "cnc", "session", "stop_own", "Stop own running work session and log pieces", False),
    ("cnc.session.force_stop", "cnc", "session", "force_stop", "Force-stop another operator's running work session", False),
    ("cnc.break.view", "cnc", "break", "view", "View break and downtime records", False),
    ("cnc.break.manage", "cnc", "break", "manage", "Manage break records and downtime reasons", False),
    ("cnc.report.view", "cnc", "report", "view", "View production reports, job history and ETA summaries", False),
    ("cnc.permission.manage", "cnc", "permission", "manage", "Manage industry role permissions and user overrides", False),
    # Configurable Manufacturing & Multi-Operation Routing permissions
    ("manufacturing.job_type.view", "manufacturing", "job_type", "view", "View configurable manufacturing job types", False),
    ("manufacturing.job_type.manage", "manufacturing", "job_type", "manage", "Create, edit and toggle manufacturing job types", False),
    ("manufacturing.routing.view", "manufacturing", "routing", "view", "View routing templates and operation DAGs", False),
    ("manufacturing.routing.manage", "manufacturing", "routing", "manage", "Create, edit and version routing templates and dependencies", False),
    ("manufacturing.bom.view", "manufacturing", "bom", "view", "View bills of materials (BOM)", False),
    ("manufacturing.bom.manage", "manufacturing", "bom", "manage", "Create, edit and version bills of materials (BOM)", False),
    ("manufacturing.job.create", "manufacturing", "job", "create", "Create configurable manufacturing jobs", False),
    ("manufacturing.job.edit", "manufacturing", "job", "edit", "Edit manufacturing job details and snapshots", False),
    ("manufacturing.job.release", "manufacturing", "job", "release", "Confirm, release, hold or complete manufacturing jobs", False),
    ("manufacturing.operation.assign", "manufacturing", "operation", "assign", "Assign machines and operators to job operations", False),
    ("manufacturing.operation.execute", "manufacturing", "operation", "execute", "Start and stop assigned job operations", False),
    ("manufacturing.operation.transfer", "manufacturing", "operation", "transfer", "Transfer partial or batch quantities between operations", False),
    ("manufacturing.operation.reopen", "manufacturing", "operation", "reopen", "Reopen completed operations with audit trail", False),
    ("manufacturing.material.receive", "manufacturing", "material", "receive", "Record customer material inward receipts", False),
    ("manufacturing.material.issue", "manufacturing", "material", "issue", "Issue, consume or scrap manufacturing materials", False),
    ("manufacturing.quality.inspect", "manufacturing", "quality", "inspect", "Record quality inspection dispositions and reinspections", False),
    ("manufacturing.assembly.execute", "manufacturing", "assembly", "execute", "Consume BOM components and produce assemblies", False),
    ("manufacturing.dispatch.manage", "manufacturing", "dispatch", "manage", "Create customer return challans and dispatches", False),
    # Reserved future namespace for Quality Management (inactive & ungranted by default).
    ("quality.inspection.view", "quality", "inspection", "view", "Reserved: view quality inspections", True),
    ("quality.inspection.create", "quality", "inspection", "create", "Reserved: record quality inspections", True),
    ("quality.rework.view", "quality", "rework", "view", "Reserved: view rework items", True),
    ("quality.rework.manage", "quality", "rework", "manage", "Reserved: manage rework workflows", True),
    ("quality.scrap.view", "quality", "scrap", "view", "Reserved: view scrap records", True),
    ("quality.scrap.manage", "quality", "scrap", "manage", "Reserved: manage scrap records", True),
]

ACTIVE_CNC_PERMISSION_KEYS: frozenset[str] = frozenset(
    key for key, module, _, _, _, reserved in PERMISSION_REGISTRY if module in {"cnc", "manufacturing"} and not reserved
)

ACTIVE_MFG_PERMISSION_KEYS: frozenset[str] = frozenset(
    key for key, module, _, _, _, reserved in PERMISSION_REGISTRY if module == "manufacturing" and not reserved
)

ALL_PERMISSION_KEYS: frozenset[str] = frozenset(key for key, *_ in PERMISSION_REGISTRY)

RESERVED_PERMISSION_KEYS: frozenset[str] = frozenset(
    key for key, _, _, _, _, reserved in PERMISSION_REGISTRY if reserved
)

# Default configurable permissions seeded for each client role (keyed by lowercase role name).
DEFAULT_ROLE_PERMISSIONS: dict[str, list[str]] = {
    "owner": sorted(ACTIVE_CNC_PERMISSION_KEYS),
    "manager": sorted(ACTIVE_CNC_PERMISSION_KEYS - {"cnc.permission.manage", "manufacturing.job_type.manage"}),
    "supervisor": [
        "cnc.dashboard.view",
        "cnc.machine.view",
        "cnc.job.view",
        "cnc.job.assign",
        "cnc.job.status.update",
        "cnc.session.view",
        "cnc.session.force_stop",
        "cnc.break.view",
        "cnc.break.manage",
        "cnc.report.view",
        "manufacturing.job_type.view",
        "manufacturing.routing.view",
        "manufacturing.bom.view",
        "manufacturing.job.release",
        "manufacturing.operation.assign",
        "manufacturing.operation.transfer",
        "manufacturing.material.receive",
        "manufacturing.material.issue",
        "manufacturing.assembly.execute",
        "manufacturing.dispatch.manage",
    ],
    # Existing legacy role "User" serves as the default Operator role.
    "user": [
        "cnc.dashboard.view",
        "cnc.machine.view",
        "cnc.job.view",
        "cnc.session.view",
        "cnc.session.start",
        "cnc.session.stop_own",
        "cnc.break.view",
        "manufacturing.operation.execute",
    ],
    "quality inspector": [
        "cnc.dashboard.view",
        "cnc.machine.view",
        "cnc.job.view",
        "cnc.session.view",
        "cnc.break.view",
        "cnc.report.view",
        "manufacturing.job_type.view",
        "manufacturing.routing.view",
        "manufacturing.bom.view",
        "manufacturing.quality.inspect",
    ],
}


@dataclass
class CncAuthContext:
    user_id: int
    user_name: str
    email: str
    user_type: str
    role_id: int | None
    role_name: str
    industry_id: int
    industry_name: str
    branch_id: int | None
    allowed_branch_ids: list[int] | None  # None means all branches within industry
    is_admin: bool
    is_manager: bool
    permissions: frozenset[str] = field(default_factory=frozenset)
    client_ip: str | None = None

    def has_permission(self, permission_key: str) -> bool:
        if self.is_admin and permission_key in ACTIVE_CNC_PERMISSION_KEYS:
            return True
        return permission_key in self.permissions


def _cache_key(industry_id: int, user_id: int, role_id: int | None) -> str:
    return f"{RBAC_CACHE_PREFIX}:ind_{industry_id}:user_{user_id}:role_{role_id or 0}"


async def get_cached_permissions(industry_id: int, user_id: int, role_id: int | None) -> frozenset[str] | None:
    try:
        raw = await _get_redis().get(_cache_key(industry_id, user_id, role_id))
        if not raw:
            return None
        parsed = json.loads(raw)
        if isinstance(parsed, list):
            return frozenset(str(x) for x in parsed)
    except Exception as exc:
        logger.warning("RBAC Redis cache get failed (ind=%s, user=%s): %s", industry_id, user_id, exc)
    return None


async def set_cached_permissions(
    industry_id: int,
    user_id: int,
    role_id: int | None,
    permissions: frozenset[str],
) -> None:
    try:
        await _get_redis().set(
            _cache_key(industry_id, user_id, role_id),
            json.dumps(sorted(permissions)),
            ex=RBAC_CACHE_TTL_SECONDS,
        )
    except Exception as exc:
        logger.warning("RBAC Redis cache set failed (ind=%s, user=%s): %s", industry_id, user_id, exc)


async def _delete_pattern(pattern: str) -> int:
    client = _get_redis()
    deleted = 0
    batch: list[str] = []
    async for key in client.scan_iter(match=pattern, count=200):
        batch.append(key)
        if len(batch) >= 200:
            deleted += int(await client.delete(*batch) or 0)
            batch.clear()
    if batch:
        deleted += int(await client.delete(*batch) or 0)
    return deleted


async def invalidate_industry_rbac_cache(industry_id: int) -> int:
    try:
        return await _delete_pattern(f"{RBAC_CACHE_PREFIX}:ind_{int(industry_id)}:*")
    except Exception as exc:
        logger.warning("RBAC Redis cache invalidation failed (ind=%s): %s", industry_id, exc)
        return 0


async def invalidate_user_rbac_cache(industry_id: int, user_id: int) -> int:
    try:
        return await _delete_pattern(f"{RBAC_CACHE_PREFIX}:ind_{int(industry_id)}:user_{int(user_id)}:*")
    except Exception as exc:
        logger.warning("RBAC Redis cache user invalidation failed (ind=%s, user=%s): %s", industry_id, user_id, exc)
        return 0


async def compute_effective_permissions(
    conn: Any,
    *,
    industry_id: int,
    user_id: int,
    role_id: int | None,
    is_admin: bool,
) -> frozenset[str]:
    """Compute effective permissions from PostgreSQL following strict precedence:
    explicit user deny > explicit user allow > role allow > default deny.
    """
    if is_admin:
        # Super Admin operates within the explicitly selected industry.
        return ACTIVE_CNC_PERMISSION_KEYS

    cached = await get_cached_permissions(industry_id, user_id, role_id)
    if cached is not None:
        return cached

    effective: set[str] = set()

    if role_id is not None:
        role_rows = await conn.fetch(
            """
            SELECT p.permission_key
            FROM role_permissions rp
            JOIN permissions p ON p.id = rp.permission_id
            WHERE rp.role_id = $1
              AND rp.is_allowed IS TRUE
              AND p.is_active IS TRUE
              AND COALESCE(p.is_reserved, FALSE) IS FALSE
            """,
            role_id,
        )
        effective.update(str(r["permission_key"]) for r in role_rows)

    # Apply explicit user overrides within this industry (never escalates reserved/platform keys).
    override_rows = await conn.fetch(
        """
        SELECT p.permission_key, upo.is_allowed
        FROM user_permission_overrides upo
        JOIN permissions p ON p.id = upo.permission_id
        WHERE upo.user_id = $1
          AND upo.industry_id = $2
          AND p.is_active IS TRUE
          AND COALESCE(p.is_reserved, FALSE) IS FALSE
        """,
        user_id,
        industry_id,
    )
    for row in override_rows:
        key = str(row["permission_key"])
        if row["is_allowed"]:
            effective.add(key)
        else:
            effective.discard(key)

    frozen = frozenset(effective)
    await set_cached_permissions(industry_id, user_id, role_id, frozen)
    return frozen


async def resolve_auth_context(
    raw_token: str | None,
    *,
    client_ip: str | None = None,
) -> CncAuthContext:
    if not raw_token:
        raise HTTPException(status_code=401, detail="Authentication required.")
    try:
        token_value = decrypt_data(raw_token)
    except Exception:
        raise HTTPException(status_code=401, detail="Invalid authentication token.") from None

    async with DatabaseHandler.acquire() as conn:
        user_row = await conn.fetchrow(
            """
            SELECT
                mu.id AS user_id,
                mu.name AS user_name,
                mu.email,
                mu.industry_id,
                mu.selected_branch_id,
                LOWER(COALESCE(ut.name, '')) AS user_type,
                COALESCE(ur_rel.id, ur.id) AS role_id,
                COALESCE(ur_rel.name, ur.name, '') AS role_name
            FROM login_token lt
            JOIN mobile_users mu ON mu.id = lt.mobile_users_id
            LEFT JOIN user_type ut ON ut.id = mu.type_id
            LEFT JOIN mobile_users_industry_rel rel
              ON rel.mobile_user_id = mu.id AND rel.industry_id = mu.industry_id
            LEFT JOIN user_role ur_rel ON ur_rel.id = rel.user_role_id
            LEFT JOIN user_role ur ON ur.id = mu.user_role_id
            WHERE lt.token = $1
              AND lt.expired_at > (now() AT TIME ZONE 'UTC')
              AND COALESCE(mu.is_active, FALSE) IS TRUE
            ORDER BY lt.id DESC
            LIMIT 1
            """,
            token_value,
        )
        if not user_row:
            raise HTTPException(status_code=401, detail="Session expired or invalid.")

        is_admin = user_row["user_type"] == "admin"
        industry_id: int | None = user_row["industry_id"]
        role_id: int | None = int(user_row["role_id"]) if user_row["role_id"] is not None else None
        role_name = str(user_row["role_name"] or "").strip()
        allowed_branch_ids: list[int] | None = None

        if not is_admin and industry_id is None:
            rel_row = await conn.fetchrow(
                """
                SELECT rel.industry_id, rel.user_role_id, COALESCE(ur.name, '') AS role_name
                FROM mobile_users_industry_rel rel
                LEFT JOIN user_role ur ON ur.id = rel.user_role_id
                LEFT JOIN subscriptions s ON s.industry_id = rel.industry_id
                LEFT JOIN subscriptions_status_master st ON st.id = s.status_id
                WHERE rel.mobile_user_id = $1
                ORDER BY
                    CASE WHEN LOWER(TRIM(COALESCE(st.name, ''))) IN ('active', 'live')
                              AND s.end_date > CURRENT_DATE THEN 0 ELSE 1 END,
                    rel.id ASC
                LIMIT 1
                """,
                user_row["user_id"],
            )
            if rel_row:
                industry_id = int(rel_row["industry_id"])
                if rel_row["user_role_id"] is not None:
                    role_id = int(rel_row["user_role_id"])
                if rel_row["role_name"]:
                    role_name = str(rel_row["role_name"]).strip()
                await conn.execute(
                    "UPDATE mobile_users SET industry_id = $1 WHERE id = $2",
                    industry_id,
                    user_row["user_id"],
                )

        if industry_id is None:
            raise HTTPException(
                status_code=400,
                detail="Select an industry in the top bar before opening Shop Floor.",
            )

        if not is_admin:
            sub_ok = await conn.fetchval(
                """
                SELECT 1
                FROM subscriptions s
                JOIN subscriptions_status_master st ON st.id = s.status_id
                WHERE s.industry_id = $1
                  AND LOWER(TRIM(st.name)) IN ('active', 'live')
                  AND s.end_date > CURRENT_DATE
                LIMIT 1
                """,
                industry_id,
            )
            if not sub_ok:
                raise HTTPException(
                    status_code=403,
                    detail="An active subscription is required for this industry.",
                )

            rel_info = await conn.fetchrow(
                """
                SELECT rel.user_role_id,
                       COALESCE(rel.has_all_branch_access, TRUE) AS has_all_branch_access,
                       COALESCE(ur.name, '') AS role_name
                FROM mobile_users_industry_rel rel
                LEFT JOIN user_role ur ON ur.id = rel.user_role_id
                WHERE rel.mobile_user_id = $1 AND rel.industry_id = $2
                LIMIT 1
                """,
                user_row["user_id"],
                industry_id,
            )
            if not rel_info:
                raise HTTPException(status_code=403, detail="User is not assigned to this industry.")
            if rel_info["user_role_id"] is not None:
                role_id = int(rel_info["user_role_id"])
            if rel_info["role_name"]:
                role_name = str(rel_info["role_name"]).strip()

            if not rel_info["has_all_branch_access"]:
                branch_rows = await conn.fetch(
                    """
                    SELECT mbr.branch_id
                    FROM mobile_users_branch_rel mbr
                    JOIN industry_branch ib ON ib.id = mbr.branch_id
                    WHERE mbr.mobile_user_id = $1
                      AND mbr.industry_id = $2
                      AND COALESCE(ib.is_deleted, FALSE) IS FALSE
                    """,
                    user_row["user_id"],
                    industry_id,
                )
                allowed_branch_ids = [int(r["branch_id"]) for r in branch_rows]

        industry_name = await conn.fetchval(
            "SELECT name FROM industry WHERE id = $1",
            industry_id,
        )
        if not industry_name:
            raise HTTPException(status_code=404, detail="Selected industry was not found.")

        branch_id = user_row["selected_branch_id"]
        if branch_id is not None:
            valid_branch = await conn.fetchval(
                """
                SELECT 1 FROM industry_branch
                WHERE id = $1 AND industry_id = $2 AND COALESCE(is_deleted, FALSE) IS FALSE
                """,
                branch_id,
                industry_id,
            )
            if not valid_branch:
                branch_id = None
            elif allowed_branch_ids is not None and int(branch_id) not in allowed_branch_ids:
                branch_id = allowed_branch_ids[0] if allowed_branch_ids else None

        permissions = await compute_effective_permissions(
            conn,
            industry_id=int(industry_id),
            user_id=int(user_row["user_id"]),
            role_id=role_id,
            is_admin=is_admin,
        )

    is_manager = is_admin or (
        "cnc.machine.create" in permissions
        or "cnc.job.create" in permissions
        or "cnc.permission.manage" in permissions
        or "cnc.session.force_stop" in permissions
    )

    return CncAuthContext(
        user_id=int(user_row["user_id"]),
        user_name=str(user_row["user_name"]),
        email=str(user_row["email"]),
        user_type="admin" if is_admin else "client",
        role_id=role_id,
        role_name=role_name or ("Super Admin" if is_admin else "User"),
        industry_id=int(industry_id),
        industry_name=str(industry_name),
        branch_id=int(branch_id) if branch_id is not None else None,
        allowed_branch_ids=allowed_branch_ids,
        is_admin=is_admin,
        is_manager=is_manager,
        permissions=permissions,
        client_ip=client_ip,
    )


async def get_cnc_context(request: Request) -> CncAuthContext:
    ip = request.client.host if request.client else None
    return await resolve_auth_context(request.headers.get("auth-token"), client_ip=ip)


def require_permission(permission_key: str) -> Callable[..., Any]:
    """FastAPI dependency enforcing a specific granular RBAC permission."""

    async def _dependency(ctx: CncAuthContext = Depends(get_cnc_context)) -> CncAuthContext:
        if not ctx.has_permission(permission_key):
            raise HTTPException(
                status_code=403,
                detail=f"Permission denied: requires '{permission_key}'.",
            )
        return ctx

    return _dependency


def check_branch_access(ctx: CncAuthContext, branch_id: int | None) -> bool:
    """Return True if the context may access a resource in `branch_id`."""
    if ctx.allowed_branch_ids is None:
        return True
    if branch_id is None:
        return len(ctx.allowed_branch_ids) > 0
    return int(branch_id) in ctx.allowed_branch_ids


async def log_permission_audit(
    conn: Any,
    *,
    ctx: CncAuthContext,
    model_name: str,
    record_id: int,
    record_label: str,
    action: str,
    permission_key: str,
    previous_value: bool | None,
    new_value: bool | None,
    extra: dict[str, Any] | None = None,
) -> None:
    """Write a permission change entry into the existing immutable `audit_logs` table."""
    model_id = await conn.fetchval(
        "SELECT id FROM models WHERE model_name = $1 LIMIT 1",
        model_name,
    )
    if model_id is None:
        model_id = await conn.fetchval(
            """
            INSERT INTO models (model_name, num_columns, num_rows, table_size_kb)
            VALUES ($1, 0, 0, 0.0)
            RETURNING id
            """,
            model_name,
        )
    changed = {
        "permission_key": permission_key,
        "previous_value": previous_value,
        "new_value": new_value,
    }
    if extra:
        changed.update(extra)
    await conn.execute(
        """
        INSERT INTO audit_logs (
            model_id, record_id, record_label, action, panel_type,
            industry_id, actor_user_id, actor_name, actor_email,
            changed_fields, ip_address, created_at
        )
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10::jsonb, $11, now())
        """,
        model_id,
        int(record_id),
        record_label[:255],
        action[:20],
        "admin" if ctx.is_admin else "client",
        ctx.industry_id,
        ctx.user_id,
        ctx.user_name[:255],
        ctx.email[:255],
        json.dumps(changed),
        ctx.client_ip[:64] if ctx.client_ip else None,
    )
