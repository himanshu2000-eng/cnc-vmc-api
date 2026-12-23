"""Database-driven granular RBAC models & Permission Management APIs."""

from __future__ import annotations

import json
from datetime import UTC, datetime
from typing import Any

from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field
from sqlalchemy import (
    Boolean,
    Column,
    DateTime,
    ForeignKey,
    Integer,
    String,
    UniqueConstraint,
    text,
)

from application import Base
from services.db_service import DatabaseHandler
from services.rbac_service import (
    ACTIVE_CNC_PERMISSION_KEYS,
    CncAuthContext,
    RESERVED_PERMISSION_KEYS,
    get_cnc_context,
    invalidate_industry_rbac_cache,
    invalidate_user_rbac_cache,
    log_permission_audit,
    require_permission,
)

router = APIRouter(prefix="/rbac", tags=["RBAC & Permissions"])


# ---------------------------------------------------------------------------
# SQLAlchemy Models
# ---------------------------------------------------------------------------


class Permission(Base):
    __tablename__ = "permissions"

    id = Column(Integer, primary_key=True)
    permission_key = Column(String(100), unique=True, nullable=False, index=True)
    module = Column(String(40), nullable=False, index=True)
    resource = Column(String(40), nullable=False)
    action = Column(String(40), nullable=False)
    description = Column(String(255), nullable=False)
    is_reserved = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    is_active = Column(Boolean, nullable=False, default=True, server_default=text("true"))
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class RolePermission(Base):
    __tablename__ = "role_permissions"
    __table_args__ = (
        UniqueConstraint("role_id", "permission_id", name="uq_role_permission"),
    )

    id = Column(Integer, primary_key=True)
    role_id = Column(Integer, ForeignKey("user_role.id", ondelete="CASCADE"), nullable=False, index=True)
    permission_id = Column(Integer, ForeignKey("permissions.id", ondelete="CASCADE"), nullable=False, index=True)
    is_allowed = Column(Boolean, nullable=False, default=True, server_default=text("true"))
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    updated_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class UserPermissionOverride(Base):
    __tablename__ = "user_permission_overrides"
    __table_args__ = (
        UniqueConstraint("user_id", "industry_id", "permission_id", name="uq_user_industry_permission"),
    )

    id = Column(Integer, primary_key=True)
    user_id = Column(Integer, ForeignKey("mobile_users.id", ondelete="CASCADE"), nullable=False, index=True)
    industry_id = Column(Integer, ForeignKey("industry.id", ondelete="CASCADE"), nullable=False, index=True)
    permission_id = Column(Integer, ForeignKey("permissions.id", ondelete="CASCADE"), nullable=False, index=True)
    is_allowed = Column(Boolean, nullable=False)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    updated_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


# ---------------------------------------------------------------------------
# Request Schemas
# ---------------------------------------------------------------------------


class UpdateRolePermissionsRequest(BaseModel):
    permissions: dict[str, bool] = Field(default_factory=dict)


class CreateCustomRoleRequest(BaseModel):
    name: str = Field(min_length=2, max_length=80)
    permissions: list[str] = Field(default_factory=list)


class UpdateUserOverridesRequest(BaseModel):
    # Value: True = explicit allow, False = explicit deny, None = clear override
    overrides: dict[str, bool | None] = Field(default_factory=dict)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


async def _fetch_role_in_industry(conn: Any, role_id: int, industry_id: int) -> Any:
    row = await conn.fetchrow(
        """
        SELECT ur.id, ur.name, ur.industry_id, ur.type_id,
               LOWER(COALESCE(ut.name, '')) AS user_type
        FROM user_role ur
        LEFT JOIN user_type ut ON ut.id = ur.type_id
        WHERE ur.id = $1
        """,
        role_id,
    )
    if not row:
        raise HTTPException(status_code=404, detail="Role not found.")
    if row["user_type"] == "admin":
        raise HTTPException(status_code=403, detail="Platform Admin roles cannot be modified here.")
    if row["industry_id"] is not None and int(row["industry_id"]) != industry_id:
        raise HTTPException(status_code=404, detail="Role not found in this industry.")
    return row


async def _count_permission_admins_after_role_change(
    conn: Any,
    industry_id: int,
    target_role_id: int,
    new_allow_manage: bool,
) -> int:
    """Count active client users in `industry_id` who would still hold `cnc.permission.manage`."""
    rows = await conn.fetch(
        """
        SELECT
            rel.mobile_user_id,
            rel.user_role_id,
            COALESCE(rp.is_allowed, FALSE) AS role_allows,
            upo.is_allowed AS override_allows
        FROM mobile_users_industry_rel rel
        JOIN mobile_users mu ON mu.id = rel.mobile_user_id
        LEFT JOIN role_permissions rp
          ON rp.role_id = rel.user_role_id
         AND rp.permission_id = (SELECT id FROM permissions WHERE permission_key = 'cnc.permission.manage')
        LEFT JOIN user_permission_overrides upo
          ON upo.user_id = rel.mobile_user_id
         AND upo.industry_id = rel.industry_id
         AND upo.permission_id = (SELECT id FROM permissions WHERE permission_key = 'cnc.permission.manage')
        WHERE rel.industry_id = $1
          AND COALESCE(mu.is_active, FALSE) IS TRUE
        """,
        industry_id,
    )
    count = 0
    for r in rows:
        if r["override_allows"] is False:
            continue
        if r["override_allows"] is True:
            count += 1
            continue
        role_allows = new_allow_manage if int(r["user_role_id"] or 0) == target_role_id else bool(r["role_allows"])
        if role_allows:
            count += 1
    return count


# ---------------------------------------------------------------------------
# Endpoints
# ---------------------------------------------------------------------------


@router.get("/my-permissions")
async def get_my_permissions(ctx: CncAuthContext = Depends(get_cnc_context)) -> dict[str, Any]:
    return {
        "status": True,
        "data": {
            "user_id": ctx.user_id,
            "user_name": ctx.user_name,
            "user_type": ctx.user_type,
            "role_id": ctx.role_id,
            "role_name": ctx.role_name,
            "industry_id": ctx.industry_id,
            "industry_name": ctx.industry_name,
            "branch_id": ctx.branch_id,
            "allowed_branch_ids": ctx.allowed_branch_ids,
            "is_admin": ctx.is_admin,
            "effective_permissions": sorted(ctx.permissions),
        },
    }


@router.get("/permissions")
async def list_permissions(
    include_reserved: bool = Query(default=True),
    module: str | None = Query(default=None),
    ctx: CncAuthContext = Depends(get_cnc_context),
) -> dict[str, Any]:
    params: list[Any] = []
    clauses = ["1=1"]
    if not include_reserved:
        clauses.append("COALESCE(is_reserved, FALSE) IS FALSE")
    if module:
        params.append(module.strip().lower())
        clauses.append(f"LOWER(module) = ${len(params)}")
    async with DatabaseHandler.acquire() as conn:
        rows = await conn.fetch(
            f"""
            SELECT id, permission_key, module, resource, action, description, is_reserved, is_active
            FROM permissions
            WHERE {' AND '.join(clauses)}
            ORDER BY module ASC, resource ASC, id ASC
            """,
            *params,
        )
    return {
        "status": True,
        "data": [
            {
                "id": int(r["id"]),
                "permission_key": str(r["permission_key"]),
                "module": str(r["module"]),
                "resource": str(r["resource"]),
                "action": str(r["action"]),
                "description": str(r["description"]),
                "is_reserved": bool(r["is_reserved"]),
                "is_active": bool(r["is_active"]),
            }
            for r in rows
        ],
    }


@router.get("/roles")
async def list_industry_roles(
    ctx: CncAuthContext = Depends(require_permission("cnc.permission.manage")),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        rows = await conn.fetch(
            """
            SELECT
                ur.id, ur.name, ur.industry_id, ur.is_template,
                (SELECT COUNT(*) FROM role_permissions rp
                 JOIN permissions p ON p.id = rp.permission_id
                 WHERE rp.role_id = ur.id AND rp.is_allowed IS TRUE
                   AND COALESCE(p.is_reserved, FALSE) IS FALSE) AS granted_count,
                (SELECT COUNT(*) FROM mobile_users_industry_rel rel
                 JOIN mobile_users mu ON mu.id = rel.mobile_user_id
                 WHERE rel.industry_id = $1 AND rel.user_role_id = ur.id
                   AND COALESCE(mu.is_active, FALSE) IS TRUE) AS user_count
            FROM user_role ur
            JOIN user_type ut ON ut.id = ur.type_id
            WHERE LOWER(ut.name) = 'client'
              AND (ur.industry_id IS NULL OR ur.industry_id = $1)
            ORDER BY
                CASE WHEN ur.industry_id IS NULL THEN 0 ELSE 1 END,
                ur.id ASC
            """,
            ctx.industry_id,
        )
    return {
        "status": True,
        "data": [
            {
                "id": int(r["id"]),
                "name": str(r["name"]),
                "industry_id": int(r["industry_id"]) if r["industry_id"] is not None else None,
                "is_system_role": r["industry_id"] is None,
                "granted_count": int(r["granted_count"] or 0),
                "user_count": int(r["user_count"] or 0),
            }
            for r in rows
        ],
    }


@router.post("/roles")
async def create_custom_role(
    body: CreateCustomRoleRequest,
    ctx: CncAuthContext = Depends(require_permission("cnc.permission.manage")),
) -> dict[str, Any]:
    name = body.name.strip()
    if name.lower() in {"super admin", "admin"}:
        raise HTTPException(status_code=400, detail="Reserved role name.")

    invalid_keys = [k for k in body.permissions if k not in ACTIVE_CNC_PERMISSION_KEYS]
    if invalid_keys:
        raise HTTPException(status_code=400, detail=f"Invalid or reserved permission keys: {invalid_keys}")

    # Prevent privilege escalation: non-admin cannot grant permissions they do not possess.
    if not ctx.is_admin:
        denied = [k for k in body.permissions if not ctx.has_permission(k)]
        if denied:
            raise HTTPException(status_code=403, detail=f"Cannot grant permissions you do not hold: {denied}")

    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            dup = await conn.fetchval(
                """
                SELECT 1 FROM user_role
                WHERE LOWER(TRIM(name)) = LOWER($1)
                  AND (industry_id = $2 OR industry_id IS NULL)
                """,
                name,
                ctx.industry_id,
            )
            if dup:
                raise HTTPException(status_code=409, detail=f"Role '{name}' already exists.")

            client_tid = await conn.fetchval(
                "SELECT id FROM user_type WHERE LOWER(TRIM(name)) = 'client' LIMIT 1"
            )
            role_id = await conn.fetchval(
                """
                INSERT INTO user_role (name, type_id, industry_id, is_template)
                VALUES ($1, $2, $3, FALSE)
                RETURNING id
                """,
                name,
                client_tid,
                ctx.industry_id,
            )
            for key in sorted(set(body.permissions)):
                perm_id = await conn.fetchval(
                    "SELECT id FROM permissions WHERE permission_key = $1",
                    key,
                )
                if perm_id is not None:
                    await conn.execute(
                        """
                        INSERT INTO role_permissions (role_id, permission_id, is_allowed, created_at, updated_at)
                        VALUES ($1, $2, TRUE, now(), now())
                        ON CONFLICT (role_id, permission_id) DO UPDATE SET is_allowed = TRUE, updated_at = now()
                        """,
                        role_id,
                        perm_id,
                    )
                    await log_permission_audit(
                        conn,
                        ctx=ctx,
                        model_name="role_permissions",
                        record_id=int(role_id),
                        record_label=name,
                        action="create",
                        permission_key=key,
                        previous_value=False,
                        new_value=True,
                        extra={"target_type": "role", "target_id": int(role_id), "target_name": name},
                    )

    await invalidate_industry_rbac_cache(ctx.industry_id)
    return {"status": True, "message": "Custom role created.", "data": {"id": int(role_id), "name": name}}


@router.get("/roles/{role_id}/permissions")
async def get_role_permissions(
    role_id: int,
    ctx: CncAuthContext = Depends(require_permission("cnc.permission.manage")),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        role_row = await _fetch_role_in_industry(conn, role_id, ctx.industry_id)
        rows = await conn.fetch(
            """
            SELECT p.id, p.permission_key, p.module, p.resource, p.action,
                   p.description, p.is_reserved, p.is_active,
                   COALESCE(rp.is_allowed, FALSE) AS is_allowed
            FROM permissions p
            LEFT JOIN role_permissions rp
              ON rp.permission_id = p.id AND rp.role_id = $1
            ORDER BY p.module ASC, p.resource ASC, p.id ASC
            """,
            role_id,
        )
    return {
        "status": True,
        "data": {
            "role": {
                "id": int(role_row["id"]),
                "name": str(role_row["name"]),
                "industry_id": int(role_row["industry_id"]) if role_row["industry_id"] is not None else None,
                "is_system_role": role_row["industry_id"] is None,
            },
            "permissions": [
                {
                    "id": int(r["id"]),
                    "permission_key": str(r["permission_key"]),
                    "module": str(r["module"]),
                    "resource": str(r["resource"]),
                    "action": str(r["action"]),
                    "description": str(r["description"]),
                    "is_reserved": bool(r["is_reserved"]),
                    "is_active": bool(r["is_active"]),
                    "is_allowed": bool(r["is_allowed"]),
                }
                for r in rows
            ],
        },
    }


@router.put("/roles/{role_id}/permissions")
async def update_role_permissions(
    role_id: int,
    body: UpdateRolePermissionsRequest,
    ctx: CncAuthContext = Depends(require_permission("cnc.permission.manage")),
) -> dict[str, Any]:
    if not body.permissions:
        return {"status": True, "message": "No changes submitted.", "data": {"updated_count": 0}}

    invalid = [k for k in body.permissions if k not in ACTIVE_CNC_PERMISSION_KEYS]
    if invalid:
        reserved = [k for k in invalid if k in RESERVED_PERMISSION_KEYS]
        detail = (
            f"Reserved future permissions cannot be toggled yet: {reserved}"
            if reserved
            else f"Unknown permission keys: {invalid}"
        )
        raise HTTPException(status_code=400, detail=detail)

    if not ctx.is_admin:
        escalated = [k for k, allow in body.permissions.items() if allow and not ctx.has_permission(k)]
        if escalated:
            raise HTTPException(
                status_code=403,
                detail=f"Cannot grant permissions you do not hold: {escalated}",
            )

    updated_count = 0
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            role_row = await _fetch_role_in_industry(conn, role_id, ctx.industry_id)
            role_name = str(role_row["name"])

            # Guard against locking out the last permission administrator in this industry.
            if (
                "cnc.permission.manage" in body.permissions
                and body.permissions["cnc.permission.manage"] is False
                and not ctx.is_admin
            ):
                remaining = await _count_permission_admins_after_role_change(
                    conn, ctx.industry_id, role_id, False
                )
                if remaining < 1:
                    raise HTTPException(
                        status_code=409,
                        detail="Cannot revoke 'cnc.permission.manage' from the last active administrator in this industry.",
                    )

            perm_rows = await conn.fetch(
                "SELECT id, permission_key FROM permissions WHERE permission_key = ANY($1::text[])",
                list(body.permissions.keys()),
            )
            perm_id_map = {str(r["permission_key"]): int(r["id"]) for r in perm_rows}

            existing_rows = await conn.fetch(
                """
                SELECT p.permission_key, rp.is_allowed
                FROM role_permissions rp
                JOIN permissions p ON p.id = rp.permission_id
                WHERE rp.role_id = $1
                """,
                role_id,
            )
            prev_map = {str(r["permission_key"]): bool(r["is_allowed"]) for r in existing_rows}

            for key, new_val in body.permissions.items():
                prev_val = prev_map.get(key, False)
                if prev_val == bool(new_val):
                    continue
                perm_id = perm_id_map[key]
                await conn.execute(
                    """
                    INSERT INTO role_permissions (role_id, permission_id, is_allowed, created_at, updated_at)
                    VALUES ($1, $2, $3, now(), now())
                    ON CONFLICT (role_id, permission_id)
                    DO UPDATE SET is_allowed = EXCLUDED.is_allowed, updated_at = now()
                    """,
                    role_id,
                    perm_id,
                    bool(new_val),
                )
                await log_permission_audit(
                    conn,
                    ctx=ctx,
                    model_name="role_permissions",
                    record_id=role_id,
                    record_label=role_name,
                    action="update",
                    permission_key=key,
                    previous_value=prev_val,
                    new_value=bool(new_val),
                    extra={"target_type": "role", "target_id": role_id, "target_name": role_name},
                )
                updated_count += 1

    await invalidate_industry_rbac_cache(ctx.industry_id)
    return {
        "status": True,
        "message": f"Updated {updated_count} permission(s) for {role_name}.",
        "data": {"updated_count": updated_count},
    }


@router.get("/users/{user_id}/overrides")
async def get_user_overrides(
    user_id: int,
    ctx: CncAuthContext = Depends(require_permission("cnc.permission.manage")),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        user_row = await conn.fetchrow(
            """
            SELECT mu.id, mu.name, mu.email, rel.user_role_id, COALESCE(ur.name, 'User') AS role_name
            FROM mobile_users_industry_rel rel
            JOIN mobile_users mu ON mu.id = rel.mobile_user_id
            LEFT JOIN user_role ur ON ur.id = rel.user_role_id
            WHERE rel.industry_id = $1 AND rel.mobile_user_id = $2
            LIMIT 1
            """,
            ctx.industry_id,
            user_id,
        )
        if not user_row:
            raise HTTPException(status_code=404, detail="User not found in this industry.")

        rows = await conn.fetch(
            """
            SELECT p.permission_key, p.module, p.resource, p.action, p.description,
                   COALESCE(rp.is_allowed, FALSE) AS role_allowed,
                   upo.is_allowed AS override_allowed
            FROM permissions p
            LEFT JOIN role_permissions rp
              ON rp.permission_id = p.id AND rp.role_id = $1
            LEFT JOIN user_permission_overrides upo
              ON upo.permission_id = p.id AND upo.user_id = $2 AND upo.industry_id = $3
            WHERE COALESCE(p.is_reserved, FALSE) IS FALSE
            ORDER BY p.module ASC, p.resource ASC, p.id ASC
            """,
            user_row["user_role_id"],
            user_id,
            ctx.industry_id,
        )
    return {
        "status": True,
        "data": {
            "user": {
                "id": int(user_row["id"]),
                "name": str(user_row["name"]),
                "email": str(user_row["email"]),
                "role_name": str(user_row["role_name"]),
            },
            "permissions": [
                {
                    "permission_key": str(r["permission_key"]),
                    "module": str(r["module"]),
                    "resource": str(r["resource"]),
                    "action": str(r["action"]),
                    "description": str(r["description"]),
                    "role_allowed": bool(r["role_allowed"]),
                    "override_allowed": r["override_allowed"],
                    "effective_allowed": (
                        bool(r["override_allowed"])
                        if r["override_allowed"] is not None
                        else bool(r["role_allowed"])
                    ),
                }
                for r in rows
            ],
        },
    }


@router.put("/users/{user_id}/overrides")
async def update_user_overrides(
    user_id: int,
    body: UpdateUserOverridesRequest,
    ctx: CncAuthContext = Depends(require_permission("cnc.permission.manage")),
) -> dict[str, Any]:
    invalid = [k for k in body.overrides if k not in ACTIVE_CNC_PERMISSION_KEYS]
    if invalid:
        raise HTTPException(status_code=400, detail=f"Invalid or reserved permission keys: {invalid}")

    if not ctx.is_admin:
        escalated = [k for k, v in body.overrides.items() if v is True and not ctx.has_permission(k)]
        if escalated:
            raise HTTPException(
                status_code=403,
                detail=f"Cannot grant permissions you do not hold: {escalated}",
            )

    updated = 0
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            target = await conn.fetchrow(
                """
                SELECT mu.id, mu.name
                FROM mobile_users_industry_rel rel
                JOIN mobile_users mu ON mu.id = rel.mobile_user_id
                WHERE rel.industry_id = $1 AND rel.mobile_user_id = $2
                LIMIT 1
                """,
                ctx.industry_id,
                user_id,
            )
            if not target:
                raise HTTPException(status_code=404, detail="User not found in this industry.")
            target_name = str(target["name"])

            perm_rows = await conn.fetch(
                "SELECT id, permission_key FROM permissions WHERE permission_key = ANY($1::text[])",
                list(body.overrides.keys()),
            )
            perm_id_map = {str(r["permission_key"]): int(r["id"]) for r in perm_rows}

            existing_rows = await conn.fetch(
                """
                SELECT p.permission_key, upo.is_allowed
                FROM user_permission_overrides upo
                JOIN permissions p ON p.id = upo.permission_id
                WHERE upo.user_id = $1 AND upo.industry_id = $2
                """,
                user_id,
                ctx.industry_id,
            )
            prev_map = {str(r["permission_key"]): bool(r["is_allowed"]) for r in existing_rows}

            for key, value in body.overrides.items():
                prev_val = prev_map.get(key)
                if prev_val == value:
                    continue
                perm_id = perm_id_map[key]
                if value is None:
                    await conn.execute(
                        """
                        DELETE FROM user_permission_overrides
                        WHERE user_id = $1 AND industry_id = $2 AND permission_id = $3
                        """,
                        user_id,
                        ctx.industry_id,
                        perm_id,
                    )
                else:
                    await conn.execute(
                        """
                        INSERT INTO user_permission_overrides (user_id, industry_id, permission_id, is_allowed, created_at, updated_at)
                        VALUES ($1, $2, $3, $4, now(), now())
                        ON CONFLICT (user_id, industry_id, permission_id)
                        DO UPDATE SET is_allowed = EXCLUDED.is_allowed, updated_at = now()
                        """,
                        user_id,
                        ctx.industry_id,
                        perm_id,
                        bool(value),
                    )
                await log_permission_audit(
                    conn,
                    ctx=ctx,
                    model_name="user_permission_overrides",
                    record_id=user_id,
                    record_label=target_name,
                    action="delete" if value is None else "update",
                    permission_key=key,
                    previous_value=prev_val,
                    new_value=value,
                    extra={"target_type": "user", "target_id": user_id, "target_name": target_name},
                )
                updated += 1

    await invalidate_user_rbac_cache(ctx.industry_id, user_id)
    return {
        "status": True,
        "message": f"Updated {updated} user override(s).",
        "data": {"updated_count": updated},
    }


@router.get("/audit-logs")
async def get_permission_audit_logs(
    limit: int = Query(default=50, ge=1, le=200),
    ctx: CncAuthContext = Depends(require_permission("cnc.permission.manage")),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        rows = await conn.fetch(
            """
            SELECT a.id, m.model_name, a.record_id, a.record_label, a.action,
                   a.panel_type, a.actor_user_id, a.actor_name, a.actor_email,
                   a.changed_fields, a.ip_address, a.created_at
            FROM audit_logs a
            JOIN models m ON m.id = a.model_id
            WHERE a.industry_id = $1
              AND m.model_name IN ('role_permissions', 'user_permission_overrides')
            ORDER BY a.created_at DESC, a.id DESC
            LIMIT $2
            """,
            ctx.industry_id,
            limit,
        )
    return {
        "status": True,
        "data": [
            {
                "id": int(r["id"]),
                "model_name": str(r["model_name"]),
                "record_id": int(r["record_id"]),
                "record_label": r["record_label"],
                "action": str(r["action"]),
                "panel_type": str(r["panel_type"]),
                "actor_user_id": int(r["actor_user_id"]) if r["actor_user_id"] is not None else None,
                "actor_name": r["actor_name"],
                "actor_email": r["actor_email"],
                "changed_fields": (
                    json.loads(r["changed_fields"])
                    if isinstance(r["changed_fields"], str)
                    else (r["changed_fields"] or {})
                ),
                "ip_address": r["ip_address"],
                "created_at": r["created_at"].isoformat() if r["created_at"] else None,
            }
            for r in rows
        ],
    }

