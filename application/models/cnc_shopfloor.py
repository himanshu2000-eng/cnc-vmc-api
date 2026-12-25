"""CNC & VMC shop-floor models, REST endpoints, and live WebSocket updates.

Multi-tenant strictly scoped by ``industry_id``. Baseline role behavior:
- Platform Admin (with an industry selected) & Client Owner / Manager:
  manage machines, machine-user assignments, jobs, job-user assignments,
  view the live dashboard and force-stop running sessions.
- Client User (operator):
  view assigned machines and assigned jobs, start and stop their own work
  sessions, and log completed pieces.
Granular per-permission flags will be finalized separately with the owner.
"""

from __future__ import annotations

import asyncio
import json
import logging
from collections import defaultdict
from dataclasses import dataclass
from datetime import UTC, date, datetime, timedelta
from typing import Any, Literal

from fastapi import (
    APIRouter,
    Depends,
    HTTPException,
    Query,
    Request,
    WebSocket,
    WebSocketDisconnect,
)
from pydantic import BaseModel, Field
from sqlalchemy import (
    Boolean,
    Column,
    Date,
    DateTime,
    Float,
    ForeignKey,
    Index,
    Integer,
    String,
    Text,
    UniqueConstraint,
    text,
)

from application import Base
from services.db_service import DatabaseHandler
from services.rbac_service import (
    CncAuthContext,
    check_branch_access,
    get_cnc_context,
    require_permission,
    resolve_auth_context,
)

logger = logging.getLogger("uvicorn.error")

router = APIRouter(prefix="/cnc", tags=["CNC / VMC Shop Floor"])

MachineType = Literal["CNC", "VMC"]
JobPriority = Literal["low", "medium", "high", "urgent"]
JobStatus = Literal["pending", "in_progress", "paused", "completed", "cancelled"]
SessionSource = Literal["mobile", "web"]

BREAK_REASONS: list[str] = [
    "Tea Break",
    "Lunch Break",
    "Shift End",
    "Tool Change",
    "Machine Maintenance",
    "Power Cut",
    "Material Wait",
    "Job Completed",
    "Other",
]


# ---------------------------------------------------------------------------
# SQLAlchemy Models
# ---------------------------------------------------------------------------


class CncMachine(Base):
    __tablename__ = "cnc_machine"
    __table_args__ = (
        UniqueConstraint("industry_id", "code", name="uq_cnc_machine_industry_code"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True, index=True)
    name = Column(String(120), nullable=False)
    code = Column(String(40), nullable=False)
    machine_type = Column(String(16), nullable=False, default="CNC")
    manufacturer = Column(String(100), nullable=True)
    model_number = Column(String(100), nullable=True)
    notes = Column(Text, nullable=True)
    is_active = Column(Boolean, nullable=False, default=True, server_default=text("true"))
    is_deleted = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    created_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    updated_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class CncMachineUserRel(Base):
    __tablename__ = "cnc_machine_user_rel"
    __table_args__ = (
        UniqueConstraint("machine_id", "user_id", name="uq_cnc_machine_user"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    machine_id = Column(Integer, ForeignKey("cnc_machine.id", ondelete="CASCADE"), nullable=False, index=True)
    user_id = Column(Integer, ForeignKey("mobile_users.id", ondelete="CASCADE"), nullable=False, index=True)
    assigned_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class CncJob(Base):
    __tablename__ = "cnc_job"
    __table_args__ = (
        UniqueConstraint("industry_id", "job_code", name="uq_cnc_job_industry_code"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True, index=True)
    job_code = Column(String(40), nullable=False)
    title = Column(String(160), nullable=False)
    part_number = Column(String(80), nullable=True)
    description = Column(Text, nullable=True)
    default_machine_id = Column(Integer, ForeignKey("cnc_machine.id"), nullable=True)
    target_pieces = Column(Integer, nullable=False)
    completed_pieces = Column(Integer, nullable=False, default=0, server_default=text("0"))
    expected_hours = Column(Float, nullable=False)
    priority = Column(String(16), nullable=False, default="medium")
    status = Column(String(24), nullable=False, default="pending")
    due_date = Column(Date, nullable=True)
    created_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    is_deleted = Column(Boolean, nullable=False, default=False, server_default=text("false"))
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    updated_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    # Additive configurable manufacturing extensions (all nullable/defaulted for legacy compatibility)
    job_type_id = Column(Integer, nullable=True, index=True)
    job_type_code = Column(String(48), nullable=True)
    job_type_snapshot = Column(Text, nullable=True)
    customer_id = Column(Integer, ForeignKey("res_partner.id"), nullable=True, index=True)
    product_id = Column(Integer, ForeignKey("product_product.id"), nullable=True, index=True)
    bom_id = Column(Integer, nullable=True)
    bom_snapshot = Column(Text, nullable=True)
    routing_template_id = Column(Integer, nullable=True)
    routing_version = Column(Integer, nullable=True)
    drawing_number = Column(String(120), nullable=True)
    drawing_revision = Column(String(40), nullable=True)
    material_ownership = Column(String(32), nullable=True, default="company_owned", server_default=text("'company_owned'"))
    lifecycle_status = Column(String(24), nullable=True, default="released", server_default=text("'released'"))
    planned_start = Column(DateTime(timezone=True), nullable=True)
    planned_end = Column(DateTime(timezone=True), nullable=True)
    actual_start = Column(DateTime(timezone=True), nullable=True)
    actual_end = Column(DateTime(timezone=True), nullable=True)
    is_routed = Column(Boolean, nullable=False, default=False, server_default=text("false"))


class CncJobUserRel(Base):
    __tablename__ = "cnc_job_user_rel"
    __table_args__ = (
        UniqueConstraint("job_id", "user_id", name="uq_cnc_job_user"),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    job_id = Column(Integer, ForeignKey("cnc_job.id", ondelete="CASCADE"), nullable=False, index=True)
    user_id = Column(Integer, ForeignKey("mobile_users.id", ondelete="CASCADE"), nullable=False, index=True)
    assigned_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class CncWorkSession(Base):
    __tablename__ = "cnc_work_session"
    __table_args__ = (
        Index(
            "uq_cnc_running_session_per_user",
            "user_id",
            unique=True,
            postgresql_where=text("status = 'running'"),
        ),
    )

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True)
    job_id = Column(Integer, ForeignKey("cnc_job.id"), nullable=False, index=True)
    machine_id = Column(Integer, ForeignKey("cnc_machine.id"), nullable=False, index=True)
    user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=False, index=True)
    status = Column(String(16), nullable=False, default="running")
    started_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC))
    ended_at = Column(DateTime(timezone=True), nullable=True)
    duration_seconds = Column(Integer, nullable=True)
    pieces_completed = Column(Integer, nullable=False, default=0, server_default=text("0"))
    stop_reason = Column(String(120), nullable=True)
    notes = Column(Text, nullable=True)
    source = Column(String(16), nullable=False, default="mobile")
    # Additive operation-aware session fields (nullable for legacy jobs)
    operation_id = Column(Integer, nullable=True, index=True)
    accepted_pieces = Column(Integer, nullable=False, default=0, server_default=text("0"))
    rejected_pieces = Column(Integer, nullable=False, default=0, server_default=text("0"))
    rework_pieces = Column(Integer, nullable=False, default=0, server_default=text("0"))
    scrap_pieces = Column(Integer, nullable=False, default=0, server_default=text("0"))
    idempotency_key = Column(String(120), nullable=True, index=True)
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    updated_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


class CncJobBreak(Base):
    __tablename__ = "cnc_job_break"

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False, index=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True)
    job_id = Column(Integer, ForeignKey("cnc_job.id"), nullable=False, index=True)
    machine_id = Column(Integer, ForeignKey("cnc_machine.id"), nullable=False, index=True)
    user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=False, index=True)
    stopped_session_id = Column(Integer, ForeignKey("cnc_work_session.id"), nullable=True)
    resumed_session_id = Column(Integer, ForeignKey("cnc_work_session.id"), nullable=True)
    reason = Column(String(80), nullable=False)
    notes = Column(Text, nullable=True)
    started_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    ended_at = Column(DateTime(timezone=True), nullable=True)
    duration_seconds = Column(Integer, nullable=True)
    status = Column(String(16), nullable=False, default="active", server_default=text("'active'"))
    created_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))
    updated_at = Column(DateTime(timezone=True), nullable=False, default=lambda: datetime.now(UTC), server_default=text("now()"))


# ---------------------------------------------------------------------------
# Request Schemas
# ---------------------------------------------------------------------------


class CreateMachineRequest(BaseModel):
    name: str = Field(min_length=2, max_length=120)
    code: str = Field(min_length=2, max_length=40)
    machine_type: MachineType = "CNC"
    branch_id: int | None = None
    manufacturer: str | None = Field(default=None, max_length=100)
    model_number: str | None = Field(default=None, max_length=100)
    notes: str | None = Field(default=None, max_length=1000)
    is_active: bool = True
    assigned_user_ids: list[int] = Field(default_factory=list)


class UpdateMachineRequest(BaseModel):
    name: str | None = Field(default=None, min_length=2, max_length=120)
    code: str | None = Field(default=None, min_length=2, max_length=40)
    machine_type: MachineType | None = None
    branch_id: int | None = None
    manufacturer: str | None = Field(default=None, max_length=100)
    model_number: str | None = Field(default=None, max_length=100)
    notes: str | None = Field(default=None, max_length=1000)
    is_active: bool | None = None
    assigned_user_ids: list[int] | None = None


class AssignUsersRequest(BaseModel):
    user_ids: list[int] = Field(default_factory=list)


class CreateJobRequest(BaseModel):
    title: str = Field(min_length=2, max_length=160)
    job_code: str | None = Field(default=None, max_length=40)
    part_number: str | None = Field(default=None, max_length=80)
    description: str | None = Field(default=None, max_length=2000)
    branch_id: int | None = None
    default_machine_id: int | None = None
    target_pieces: int = Field(gt=0, le=10_000_000)
    expected_hours: float = Field(gt=0, le=100_000)
    priority: JobPriority = "medium"
    due_date: date | None = None
    assigned_user_ids: list[int] = Field(default_factory=list)


class UpdateJobRequest(BaseModel):
    title: str | None = Field(default=None, min_length=2, max_length=160)
    job_code: str | None = Field(default=None, min_length=2, max_length=40)
    part_number: str | None = Field(default=None, max_length=80)
    description: str | None = Field(default=None, max_length=2000)
    branch_id: int | None = None
    default_machine_id: int | None = None
    target_pieces: int | None = Field(default=None, gt=0, le=10_000_000)
    completed_pieces: int | None = Field(default=None, ge=0, le=10_000_000)
    expected_hours: float | None = Field(default=None, gt=0, le=100_000)
    priority: JobPriority | None = None
    status: JobStatus | None = None
    due_date: date | None = None
    assigned_user_ids: list[int] | None = None


class StartSessionRequest(BaseModel):
    job_id: int = Field(gt=0)
    machine_id: int = Field(gt=0)
    notes: str | None = Field(default=None, max_length=500)
    source: SessionSource = "mobile"


class StopSessionRequest(BaseModel):
    session_id: int | None = Field(default=None, gt=0)
    pieces_completed: int = Field(default=0, ge=0, le=10_000_000)
    mark_job_completed: bool = False
    stop_reason: str | None = Field(default=None, max_length=120)
    notes: str | None = Field(default=None, max_length=500)


# ---------------------------------------------------------------------------
# WebSocket Connection Manager (scoped by industry_id)
# ---------------------------------------------------------------------------


class ShopFloorConnectionManager:
    def __init__(self) -> None:
        self._rooms: dict[int, set[WebSocket]] = defaultdict(set)
        self._lock = asyncio.Lock()

    async def connect(self, industry_id: int, ws: WebSocket) -> None:
        async with self._lock:
            self._rooms[industry_id].add(ws)

    async def disconnect(self, industry_id: int, ws: WebSocket) -> None:
        async with self._lock:
            room = self._rooms.get(industry_id)
            if room:
                room.discard(ws)
                if not room:
                    self._rooms.pop(industry_id, None)

    async def broadcast(self, industry_id: int, event_type: str, payload: dict[str, Any]) -> None:
        async with self._lock:
            sockets = list(self._rooms.get(industry_id, ()))
        if not sockets:
            return
        message = json.dumps({
            "type": event_type,
            "industry_id": industry_id,
            "timestamp": datetime.now(UTC).isoformat(),
            "data": payload,
        }, default=str)
        dead: list[WebSocket] = []
        for ws in sockets:
            try:
                await ws.send_text(message)
            except Exception:
                dead.append(ws)
        if dead:
            async with self._lock:
                room = self._rooms.get(industry_id)
                if room:
                    for ws in dead:
                        room.discard(ws)
                    if not room:
                        self._rooms.pop(industry_id, None)


ws_manager = ShopFloorConnectionManager()


# ---------------------------------------------------------------------------
# Authentication & Authorization Helpers
# ---------------------------------------------------------------------------


def _has_broad_floor_view(ctx: CncAuthContext) -> bool:
    """True when the user can see all machines/jobs/sessions in their authorized scope."""
    return (
        ctx.is_admin
        or ctx.has_permission("cnc.report.view")
        or ctx.has_permission("cnc.machine.create")
        or ctx.has_permission("cnc.machine.edit")
        or ctx.has_permission("cnc.machine.assign")
        or ctx.has_permission("cnc.job.create")
        or ctx.has_permission("cnc.job.edit")
        or ctx.has_permission("cnc.job.assign")
        or ctx.has_permission("cnc.session.force_stop")
    )


def _branch_sql_clause(ctx: CncAuthContext, alias: str, params: list[Any]) -> str | None:
    if ctx.allowed_branch_ids is None:
        return None
    if not ctx.allowed_branch_ids:
        return "1=0"
    params.append(ctx.allowed_branch_ids)
    return f"{alias}.branch_id = ANY(${len(params)}::int[])"


def _iso(dt: datetime | date | None) -> str | None:
    if dt is None:
        return None
    if isinstance(dt, datetime):
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=UTC)
        return dt.astimezone(UTC).isoformat()
    return dt.isoformat()


async def _validate_industry_users(conn: Any, industry_id: int, user_ids: list[int]) -> list[int]:
    unique_ids = list(dict.fromkeys(int(uid) for uid in user_ids if int(uid) > 0))
    if not unique_ids:
        return []
    rows = await conn.fetch(
        """
        SELECT DISTINCT rel.mobile_user_id
        FROM mobile_users_industry_rel rel
        JOIN mobile_users mu ON mu.id = rel.mobile_user_id
        WHERE rel.industry_id = $1
          AND rel.mobile_user_id = ANY($2::int[])
          AND COALESCE(mu.is_active, FALSE) IS TRUE
        """,
        industry_id,
        unique_ids,
    )
    found = {int(r["mobile_user_id"]) for r in rows}
    missing = [uid for uid in unique_ids if uid not in found]
    if missing:
        raise HTTPException(
            status_code=400,
            detail=f"Users not active in this industry: {missing}",
        )
    return unique_ids


async def _fetch_machine_users_map(conn: Any, industry_id: int, machine_ids: list[int]) -> dict[int, list[dict[str, Any]]]:
    if not machine_ids:
        return {}
    rows = await conn.fetch(
        """
        SELECT rel.machine_id, mu.id AS user_id, mu.name, mu.email,
               COALESCE(ur_rel.name, ur.name, 'User') AS role_name
        FROM cnc_machine_user_rel rel
        JOIN mobile_users mu ON mu.id = rel.user_id
        LEFT JOIN mobile_users_industry_rel uir
          ON uir.mobile_user_id = mu.id AND uir.industry_id = rel.industry_id
        LEFT JOIN user_role ur_rel ON ur_rel.id = uir.user_role_id
        LEFT JOIN user_role ur ON ur.id = mu.user_role_id
        WHERE rel.industry_id = $1 AND rel.machine_id = ANY($2::int[])
        ORDER BY mu.name ASC
        """,
        industry_id,
        machine_ids,
    )
    grouped: dict[int, list[dict[str, Any]]] = defaultdict(list)
    for r in rows:
        grouped[int(r["machine_id"])].append({
            "id": int(r["user_id"]),
            "name": str(r["name"]),
            "email": str(r["email"]),
            "role_name": str(r["role_name"]),
        })
    return grouped


async def _fetch_job_users_map(conn: Any, industry_id: int, job_ids: list[int]) -> dict[int, list[dict[str, Any]]]:
    if not job_ids:
        return {}
    rows = await conn.fetch(
        """
        SELECT rel.job_id, mu.id AS user_id, mu.name, mu.email,
               COALESCE(ur_rel.name, ur.name, 'User') AS role_name
        FROM cnc_job_user_rel rel
        JOIN mobile_users mu ON mu.id = rel.user_id
        LEFT JOIN mobile_users_industry_rel uir
          ON uir.mobile_user_id = mu.id AND uir.industry_id = rel.industry_id
        LEFT JOIN user_role ur_rel ON ur_rel.id = uir.user_role_id
        LEFT JOIN user_role ur ON ur.id = mu.user_role_id
        WHERE rel.industry_id = $1 AND rel.job_id = ANY($2::int[])
        ORDER BY mu.name ASC
        """,
        industry_id,
        job_ids,
    )
    grouped: dict[int, list[dict[str, Any]]] = defaultdict(list)
    for r in rows:
        grouped[int(r["job_id"])].append({
            "id": int(r["user_id"]),
            "name": str(r["name"]),
            "email": str(r["email"]),
            "role_name": str(r["role_name"]),
        })
    return grouped


def _serialize_session(r: Any) -> dict[str, Any]:
    now = datetime.now(UTC)
    started = r["started_at"]
    if started and started.tzinfo is None:
        started = started.replace(tzinfo=UTC)
    ended = r["ended_at"]
    if ended and ended.tzinfo is None:
        ended = ended.replace(tzinfo=UTC)
    elapsed_seconds = (
        int(r["duration_seconds"])
        if r["duration_seconds"] is not None
        else max(0, int((now - started).total_seconds())) if started else 0
    )
    return {
        "id": int(r["id"]),
        "industry_id": int(r["industry_id"]),
        "branch_id": int(r["branch_id"]) if r["branch_id"] is not None else None,
        "job_id": int(r["job_id"]),
        "job_code": str(r["job_code"]),
        "job_title": str(r["job_title"]),
        "part_number": r["part_number"],
        "target_pieces": int(r["target_pieces"]),
        "job_completed_pieces": int(r["job_completed_pieces"]),
        "expected_hours": float(r["expected_hours"]),
        "machine_id": int(r["machine_id"]),
        "machine_code": str(r["machine_code"]),
        "machine_name": str(r["machine_name"]),
        "machine_type": str(r["machine_type"]),
        "user_id": int(r["user_id"]),
        "user_name": str(r["user_name"]),
        "user_email": str(r["user_email"]),
        "status": str(r["status"]),
        "started_at": _iso(started),
        "ended_at": _iso(ended),
        "duration_seconds": int(r["duration_seconds"]) if r["duration_seconds"] is not None else None,
        "elapsed_seconds": elapsed_seconds,
        "pieces_completed": int(r["pieces_completed"] or 0),
        "stop_reason": r["stop_reason"],
        "notes": r["notes"],
        "source": str(r["source"] or "mobile"),
    }


SESSION_SELECT_SQL = """
    SELECT
        s.id, s.industry_id, s.branch_id,
        s.job_id, j.job_code, j.title AS job_title, j.part_number,
        j.target_pieces, j.completed_pieces AS job_completed_pieces, j.expected_hours,
        s.machine_id, m.code AS machine_code, m.name AS machine_name, m.machine_type,
        s.user_id, mu.name AS user_name, mu.email AS user_email,
        s.status, s.started_at, s.ended_at, s.duration_seconds,
        s.pieces_completed, s.stop_reason, s.notes, s.source
    FROM cnc_work_session s
    JOIN cnc_job j ON j.id = s.job_id
    JOIN cnc_machine m ON m.id = s.machine_id
    JOIN mobile_users mu ON mu.id = s.user_id
"""

BREAK_SELECT_SQL = """
    SELECT
        b.id, b.industry_id, b.branch_id,
        b.job_id, j.job_code, j.title AS job_title,
        b.machine_id, m.code AS machine_code, m.name AS machine_name, m.machine_type,
        b.user_id, mu.name AS user_name, mu.email AS user_email,
        b.stopped_session_id, b.resumed_session_id,
        b.reason, b.notes, b.status, b.started_at, b.ended_at, b.duration_seconds
    FROM cnc_job_break b
    JOIN cnc_job j ON j.id = b.job_id
    JOIN cnc_machine m ON m.id = b.machine_id
    JOIN mobile_users mu ON mu.id = b.user_id
"""


def _serialize_break(r: Any) -> dict[str, Any]:
    now = datetime.now(UTC)
    started = r["started_at"]
    if started and started.tzinfo is None:
        started = started.replace(tzinfo=UTC)
    ended = r["ended_at"]
    if ended and ended.tzinfo is None:
        ended = ended.replace(tzinfo=UTC)
    elapsed_seconds = (
        int(r["duration_seconds"])
        if r["duration_seconds"] is not None
        else max(0, int((now - started).total_seconds())) if started else 0
    )
    return {
        "id": int(r["id"]),
        "industry_id": int(r["industry_id"]),
        "branch_id": int(r["branch_id"]) if r["branch_id"] is not None else None,
        "job_id": int(r["job_id"]),
        "job_code": str(r["job_code"]),
        "job_title": str(r["job_title"]),
        "machine_id": int(r["machine_id"]),
        "machine_code": str(r["machine_code"]),
        "machine_name": str(r["machine_name"]),
        "machine_type": str(r["machine_type"]),
        "user_id": int(r["user_id"]),
        "user_name": str(r["user_name"]),
        "user_email": str(r["user_email"]),
        "stopped_session_id": int(r["stopped_session_id"]) if r["stopped_session_id"] is not None else None,
        "resumed_session_id": int(r["resumed_session_id"]) if r["resumed_session_id"] is not None else None,
        "reason": str(r["reason"]),
        "notes": r["notes"],
        "status": str(r["status"]),
        "started_at": _iso(started),
        "ended_at": _iso(ended),
        "duration_seconds": int(r["duration_seconds"]) if r["duration_seconds"] is not None else None,
        "elapsed_seconds": elapsed_seconds,
    }


def _compute_job_eta(
    status: str,
    expected_hours: float,
    actual_work_seconds: int,
    completed_at: datetime | None = None,
) -> str | None:
    """Compute wall-clock ETA. While paused on break, remaining work stays frozen
    so ETA automatically shifts forward as real time passes."""
    if status == "completed":
        return _iso(completed_at)
    if status not in {"in_progress", "paused"}:
        return None
    remaining = max(0.0, (expected_hours * 3600.0) - float(actual_work_seconds))
    return _iso(datetime.now(UTC) + timedelta(seconds=remaining))


# ---------------------------------------------------------------------------
# Endpoints
# ---------------------------------------------------------------------------


@router.get("/break-reasons")
async def get_break_reasons() -> dict[str, Any]:
    return {"status": True, "data": BREAK_REASONS}


@router.get("/me")
async def get_me(ctx: CncAuthContext = Depends(get_cnc_context)) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        active_row = await conn.fetchrow(
            f"{SESSION_SELECT_SQL} WHERE s.industry_id = $1 AND s.user_id = $2 AND s.status = 'running' LIMIT 1",
            ctx.industry_id,
            ctx.user_id,
        )
        assigned_count = await conn.fetchval(
            """
            SELECT COUNT(*) FROM cnc_machine_user_rel rel
            JOIN cnc_machine m ON m.id = rel.machine_id
            WHERE rel.industry_id = $1 AND rel.user_id = $2
              AND m.is_deleted IS FALSE AND m.is_active IS TRUE
            """,
            ctx.industry_id,
            ctx.user_id,
        )
        pending_jobs_count = await conn.fetchval(
            """
            SELECT COUNT(*) FROM cnc_job_user_rel rel
            JOIN cnc_job j ON j.id = rel.job_id
            WHERE rel.industry_id = $1 AND rel.user_id = $2
              AND j.is_deleted IS FALSE AND j.status IN ('pending', 'in_progress', 'paused')
            """,
            ctx.industry_id,
            ctx.user_id,
        )
    return {
        "status": True,
        "data": {
            "user_id": ctx.user_id,
            "user_name": ctx.user_name,
            "email": ctx.email,
            "user_type": ctx.user_type,
            "role_id": ctx.role_id,
            "role_name": ctx.role_name,
            "industry_id": ctx.industry_id,
            "industry_name": ctx.industry_name,
            "branch_id": ctx.branch_id,
            "allowed_branch_ids": ctx.allowed_branch_ids,
            "is_admin": ctx.is_admin,
            "is_manager": ctx.is_manager,
            "effective_permissions": sorted(ctx.permissions),
            "assigned_machine_count": int(assigned_count or 0),
            "pending_job_count": int(pending_jobs_count or 0),
            "active_session": _serialize_session(active_row) if active_row else None,
            "break_reasons": BREAK_REASONS,
        },
    }


@router.get("/operators")
async def list_operators(ctx: CncAuthContext = Depends(get_cnc_context)) -> dict[str, Any]:
    if not (
        ctx.has_permission("cnc.machine.assign")
        or ctx.has_permission("cnc.job.assign")
        or ctx.has_permission("cnc.permission.manage")
        or ctx.has_permission("cnc.report.view")
    ):
        raise HTTPException(
            status_code=403,
            detail="Permission denied: requires assignment or reporting permission.",
        )
    async with DatabaseHandler.acquire() as conn:
        rows = await conn.fetch(
            """
            SELECT
                mu.id, mu.name, mu.email, mu.mobile_number, mu.is_active,
                COALESCE(ur.name, 'User') AS role_name,
                (SELECT COUNT(*) FROM cnc_machine_user_rel mr
                 JOIN cnc_machine m ON m.id = mr.machine_id
                 WHERE mr.industry_id = rel.industry_id AND mr.user_id = mu.id AND m.is_deleted IS FALSE) AS assigned_machines,
                (SELECT COUNT(*) FROM cnc_job_user_rel jr
                 JOIN cnc_job j ON j.id = jr.job_id
                 WHERE jr.industry_id = rel.industry_id AND jr.user_id = mu.id
                   AND j.is_deleted IS FALSE AND j.status IN ('pending', 'in_progress', 'paused')) AS active_jobs,
                (SELECT COUNT(*) FROM cnc_work_session s
                 WHERE s.industry_id = rel.industry_id AND s.user_id = mu.id AND s.status = 'running') AS is_working
            FROM mobile_users_industry_rel rel
            JOIN mobile_users mu ON mu.id = rel.mobile_user_id
            LEFT JOIN user_role ur ON ur.id = rel.user_role_id
            WHERE rel.industry_id = $1 AND COALESCE(mu.is_active, FALSE) IS TRUE
            ORDER BY
                CASE LOWER(COALESCE(ur.name, 'user'))
                    WHEN 'owner' THEN 1
                    WHEN 'manager' THEN 2
                    ELSE 3
                END,
                mu.name ASC
            """,
            ctx.industry_id,
        )
    return {
        "status": True,
        "data": [
            {
                "id": int(r["id"]),
                "name": str(r["name"]),
                "email": str(r["email"]),
                "mobile_number": r["mobile_number"],
                "role_name": str(r["role_name"]),
                "assigned_machines": int(r["assigned_machines"] or 0),
                "active_jobs": int(r["active_jobs"] or 0),
                "is_working": bool(r["is_working"]),
            }
            for r in rows
        ],
    }


@router.get("/dashboard")
async def get_dashboard(
    machine_type: str | None = Query(default=None),
    ctx: CncAuthContext = Depends(require_permission("cnc.dashboard.view")),
) -> dict[str, Any]:
    normalized_type = machine_type.upper().strip() if machine_type else None
    if normalized_type and normalized_type not in {"CNC", "VMC"}:
        raise HTTPException(status_code=400, detail="machine_type must be CNC or VMC.")

    broad_view = _has_broad_floor_view(ctx)

    async with DatabaseHandler.acquire() as conn:
        machine_params: list[Any] = [ctx.industry_id]
        machine_filter = "WHERE m.industry_id = $1 AND m.is_deleted IS FALSE"
        branch_clause_m = _branch_sql_clause(ctx, "m", machine_params)
        if branch_clause_m:
            machine_filter += f" AND {branch_clause_m}"
        if normalized_type:
            machine_params.append(normalized_type)
            machine_filter += f" AND m.machine_type = ${len(machine_params)}"
        if not broad_view:
            machine_params.append(ctx.user_id)
            machine_filter += f" AND EXISTS (SELECT 1 FROM cnc_machine_user_rel ur WHERE ur.machine_id = m.id AND ur.user_id = ${len(machine_params)})"

        machine_rows = await conn.fetch(
            f"""
            SELECT m.*, b.name AS branch_name
            FROM cnc_machine m
            LEFT JOIN industry_branch b ON b.id = m.branch_id
            {machine_filter}
            ORDER BY m.machine_type ASC, m.code ASC
            """,
            *machine_params,
        )
        machine_ids = [int(r["id"]) for r in machine_rows]
        machine_users = await _fetch_machine_users_map(conn, ctx.industry_id, machine_ids)

        active_rows = await conn.fetch(
            f"{SESSION_SELECT_SQL} WHERE s.industry_id = $1 AND s.status = 'running' ORDER BY s.started_at ASC",
            ctx.industry_id,
        )
        active_sessions = [_serialize_session(r) for r in active_rows]
        if ctx.allowed_branch_ids is not None:
            active_sessions = [s for s in active_sessions if check_branch_access(ctx, s["branch_id"])]
        if not broad_view:
            active_sessions = [s for s in active_sessions if s["machine_id"] in machine_ids or s["user_id"] == ctx.user_id]

        sessions_by_machine: dict[int, list[dict[str, Any]]] = defaultdict(list)
        for sess in active_sessions:
            sessions_by_machine[sess["machine_id"]].append(sess)

        machines_board = []
        running_machine_count = 0
        idle_machine_count = 0
        for r in machine_rows:
            mid = int(r["id"])
            live_sessions = sessions_by_machine.get(mid, [])
            if not r["is_active"]:
                live_status = "inactive"
            elif live_sessions:
                live_status = "running"
                running_machine_count += 1
            else:
                live_status = "idle"
                idle_machine_count += 1
            machines_board.append({
                "id": mid,
                "name": str(r["name"]),
                "code": str(r["code"]),
                "machine_type": str(r["machine_type"]),
                "branch_id": int(r["branch_id"]) if r["branch_id"] is not None else None,
                "branch_name": r["branch_name"],
                "manufacturer": r["manufacturer"],
                "model_number": r["model_number"],
                "is_active": bool(r["is_active"]),
                "live_status": live_status,
                "assigned_users": machine_users.get(mid, []),
                "active_sessions": live_sessions,
            })

        # Job KPIs
        job_filter = "WHERE j.industry_id = $1 AND j.is_deleted IS FALSE"
        job_params: list[Any] = [ctx.industry_id]
        branch_clause_j = _branch_sql_clause(ctx, "j", job_params)
        if branch_clause_j:
            job_filter += f" AND {branch_clause_j}"
        if not broad_view:
            job_params.append(ctx.user_id)
            job_filter += f" AND EXISTS (SELECT 1 FROM cnc_job_user_rel jr WHERE jr.job_id = j.id AND jr.user_id = ${len(job_params)})"

        job_stats = await conn.fetchrow(
            f"""
            SELECT
                COUNT(*) AS total_jobs,
                COUNT(*) FILTER (WHERE j.status = 'pending') AS pending_jobs,
                COUNT(*) FILTER (WHERE j.status = 'in_progress') AS in_progress_jobs,
                COUNT(*) FILTER (WHERE j.status = 'paused') AS paused_jobs,
                COUNT(*) FILTER (WHERE j.status = 'completed') AS completed_jobs,
                COALESCE(SUM(j.target_pieces) FILTER (WHERE j.status <> 'cancelled'), 0) AS target_pieces,
                COALESCE(SUM(j.completed_pieces) FILTER (WHERE j.status <> 'cancelled'), 0) AS completed_pieces,
                COALESCE(SUM(j.expected_hours) FILTER (WHERE j.status <> 'cancelled'), 0) AS expected_hours
            FROM cnc_job j
            {job_filter}
            """,
            *job_params,
        )

        # Actual logged seconds (closed + running) for non-cancelled jobs
        logged_seconds_row = await conn.fetchval(
            f"""
            SELECT COALESCE(SUM(
                COALESCE(s.duration_seconds, EXTRACT(EPOCH FROM (now() - s.started_at))::int)
            ), 0)
            FROM cnc_work_session s
            JOIN cnc_job j ON j.id = s.job_id
            {job_filter} AND j.status <> 'cancelled'
            """,
            *job_params,
        )

        recent_filter = "WHERE s.industry_id = $1"
        recent_params: list[Any] = [ctx.industry_id]
        branch_clause_s = _branch_sql_clause(ctx, "s", recent_params)
        if branch_clause_s:
            recent_filter += f" AND {branch_clause_s}"
        if not broad_view:
            recent_params.append(ctx.user_id)
            recent_filter += f" AND s.user_id = ${len(recent_params)}"
        recent_rows = await conn.fetch(
            f"{SESSION_SELECT_SQL} {recent_filter} ORDER BY s.started_at DESC LIMIT 12",
            *recent_params,
        )

        # Overdue / over-expected-hours alerts
        over_budget_rows = await conn.fetch(
            f"""
            SELECT j.id, j.job_code, j.title, j.expected_hours, j.target_pieces, j.completed_pieces, j.status,
                   COALESCE(SUM(COALESCE(s.duration_seconds, EXTRACT(EPOCH FROM (now() - s.started_at))::int)), 0) AS actual_seconds
            FROM cnc_job j
            LEFT JOIN cnc_work_session s ON s.job_id = j.id
            {job_filter} AND j.status IN ('in_progress', 'paused')
            GROUP BY j.id
            HAVING COALESCE(SUM(COALESCE(s.duration_seconds, EXTRACT(EPOCH FROM (now() - s.started_at))::int)), 0) > (j.expected_hours * 3600)
            ORDER BY actual_seconds DESC
            LIMIT 6
            """,
            *job_params,
        )

        # Breaks summary & lists
        break_filter = "WHERE b.industry_id = $1"
        break_params: list[Any] = [ctx.industry_id]
        branch_clause_b = _branch_sql_clause(ctx, "b", break_params)
        if branch_clause_b:
            break_filter += f" AND {branch_clause_b}"
        if not broad_view:
            break_params.append(ctx.user_id)
            break_filter += f" AND b.user_id = ${len(break_params)}"

        break_stats = await conn.fetchrow(
            f"""
            SELECT
                COUNT(*) AS total_breaks,
                COUNT(*) FILTER (WHERE b.status = 'active') AS active_breaks,
                COALESCE(SUM(
                    COALESCE(b.duration_seconds, EXTRACT(EPOCH FROM (now() - b.started_at))::int)
                ), 0) AS total_break_seconds
            FROM cnc_job_break b
            {break_filter}
            """,
            *break_params,
        )
        active_break_rows = await conn.fetch(
            f"{BREAK_SELECT_SQL} {break_filter} AND b.status = 'active' ORDER BY b.started_at ASC LIMIT 20",
            *break_params,
        )
        recent_break_rows = await conn.fetch(
            f"{BREAK_SELECT_SQL} {break_filter} ORDER BY b.started_at DESC LIMIT 12",
            *break_params,
        )

        # Job history summary (who worked, work time, breaks taken, pieces, live ETA)
        history_rows = await conn.fetch(
            f"""
            SELECT
                j.id, j.job_code, j.title, j.part_number, j.status, j.priority,
                j.target_pieces, j.completed_pieces, j.expected_hours,
                COALESCE((
                    SELECT SUM(COALESCE(s.duration_seconds, EXTRACT(EPOCH FROM (now() - s.started_at))::int))
                    FROM cnc_work_session s WHERE s.job_id = j.id
                ), 0) AS actual_seconds,
                (
                    SELECT MAX(s.ended_at) FROM cnc_work_session s WHERE s.job_id = j.id AND s.status = 'stopped'
                ) AS last_ended_at,
                (
                    SELECT COUNT(*) FROM cnc_job_break b WHERE b.job_id = j.id
                ) AS break_count,
                COALESCE((
                    SELECT SUM(COALESCE(b.duration_seconds, EXTRACT(EPOCH FROM (now() - b.started_at))::int))
                    FROM cnc_job_break b WHERE b.job_id = j.id
                ), 0) AS total_break_seconds,
                (
                    SELECT ARRAY_AGG(DISTINCT mu.name ORDER BY mu.name)
                    FROM cnc_work_session s JOIN mobile_users mu ON mu.id = s.user_id
                    WHERE s.job_id = j.id
                ) AS operators_worked,
                (
                    SELECT ARRAY_AGG(DISTINCT m.code ORDER BY m.code)
                    FROM cnc_work_session s JOIN cnc_machine m ON m.id = s.machine_id
                    WHERE s.job_id = j.id
                ) AS machines_used
            FROM cnc_job j
            {job_filter}
            ORDER BY
                CASE j.status
                    WHEN 'in_progress' THEN 1
                    WHEN 'paused' THEN 2
                    WHEN 'pending' THEN 3
                    WHEN 'completed' THEN 4
                    ELSE 5
                END,
                j.updated_at DESC
            LIMIT 15
            """,
            *job_params,
        )

    return {
        "status": True,
        "data": {
            "industry_id": ctx.industry_id,
            "industry_name": ctx.industry_name,
            "server_time": datetime.now(UTC).isoformat(),
            "break_reasons": BREAK_REASONS,
            "kpis": {
                "total_machines": len(machines_board),
                "running_machines": running_machine_count,
                "idle_machines": idle_machine_count,
                "active_operators": len({s["user_id"] for s in active_sessions}),
                "total_jobs": int(job_stats["total_jobs"] or 0),
                "pending_jobs": int(job_stats["pending_jobs"] or 0),
                "in_progress_jobs": int(job_stats["in_progress_jobs"] or 0),
                "paused_jobs": int(job_stats["paused_jobs"] or 0),
                "completed_jobs": int(job_stats["completed_jobs"] or 0),
                "target_pieces": int(job_stats["target_pieces"] or 0),
                "completed_pieces": int(job_stats["completed_pieces"] or 0),
                "expected_hours": round(float(job_stats["expected_hours"] or 0), 2),
                "actual_hours": round(float(logged_seconds_row or 0) / 3600.0, 2),
                "over_budget_jobs": len(over_budget_rows),
                "total_breaks": int(break_stats["total_breaks"] or 0),
                "active_breaks": int(break_stats["active_breaks"] or 0),
                "total_break_minutes": round(float(break_stats["total_break_seconds"] or 0) / 60.0, 1),
            },
            "machines": machines_board,
            "active_sessions": active_sessions,
            "recent_sessions": [_serialize_session(r) for r in recent_rows],
            "active_breaks": [_serialize_break(r) for r in active_break_rows],
            "recent_breaks": [_serialize_break(r) for r in recent_break_rows],
            "job_history": [
                {
                    "job_id": int(hr["id"]),
                    "job_code": str(hr["job_code"]),
                    "title": str(hr["title"]),
                    "part_number": hr["part_number"],
                    "status": str(hr["status"]),
                    "priority": str(hr["priority"]),
                    "target_pieces": int(hr["target_pieces"]),
                    "completed_pieces": int(hr["completed_pieces"] or 0),
                    "expected_hours": float(hr["expected_hours"]),
                    "actual_hours": round(float(hr["actual_seconds"] or 0) / 3600.0, 2),
                    "break_count": int(hr["break_count"] or 0),
                    "total_break_seconds": int(hr["total_break_seconds"] or 0),
                    "operators_worked": list(hr["operators_worked"] or []),
                    "machines_used": list(hr["machines_used"] or []),
                    "estimated_end_time": _compute_job_eta(
                        str(hr["status"]),
                        float(hr["expected_hours"]),
                        int(hr["actual_seconds"] or 0),
                        hr["last_ended_at"],
                    ),
                }
                for hr in history_rows
            ],
            "over_budget_alerts": [
                {
                    "job_id": int(r["id"]),
                    "job_code": str(r["job_code"]),
                    "title": str(r["title"]),
                    "expected_hours": float(r["expected_hours"]),
                    "actual_hours": round(float(r["actual_seconds"] or 0) / 3600.0, 2),
                    "target_pieces": int(r["target_pieces"]),
                    "completed_pieces": int(r["completed_pieces"]),
                    "status": str(r["status"]),
                }
                for r in over_budget_rows
            ],
        },
    }


@router.get("/machines")
async def list_machines(
    machine_type: str | None = Query(default=None),
    search: str | None = Query(default=None),
    include_inactive: bool = Query(default=True),
    ctx: CncAuthContext = Depends(require_permission("cnc.machine.view")),
) -> dict[str, Any]:
    broad_view = _has_broad_floor_view(ctx)
    params: list[Any] = [ctx.industry_id]
    clauses = ["m.industry_id = $1", "m.is_deleted IS FALSE"]
    bc = _branch_sql_clause(ctx, "m", params)
    if bc:
        clauses.append(bc)
    if machine_type:
        norm = machine_type.upper().strip()
        if norm not in {"CNC", "VMC"}:
            raise HTTPException(status_code=400, detail="machine_type must be CNC or VMC.")
        params.append(norm)
        clauses.append(f"m.machine_type = ${len(params)}")
    if not include_inactive or not broad_view:
        clauses.append("m.is_active IS TRUE")
    if search:
        params.append(f"%{search.strip()}%")
        idx = len(params)
        clauses.append(f"(m.name ILIKE ${idx} OR m.code ILIKE ${idx} OR COALESCE(m.model_number, '') ILIKE ${idx})")
    if not broad_view:
        params.append(ctx.user_id)
        clauses.append(
            f"EXISTS (SELECT 1 FROM cnc_machine_user_rel ur WHERE ur.machine_id = m.id AND ur.user_id = ${len(params)})"
        )

    async with DatabaseHandler.acquire() as conn:
        rows = await conn.fetch(
            f"""
            SELECT m.*, b.name AS branch_name
            FROM cnc_machine m
            LEFT JOIN industry_branch b ON b.id = m.branch_id
            WHERE {' AND '.join(clauses)}
            ORDER BY m.machine_type ASC, m.code ASC
            """,
            *params,
        )
        mids = [int(r["id"]) for r in rows]
        users_map = await _fetch_machine_users_map(conn, ctx.industry_id, mids)
        active_rows = (
            await conn.fetch(
                f"{SESSION_SELECT_SQL} WHERE s.industry_id = $1 AND s.status = 'running' AND s.machine_id = ANY($2::int[])",
                ctx.industry_id,
                mids,
            )
            if mids
            else []
        )
        active_map: dict[int, list[dict[str, Any]]] = defaultdict(list)
        for ar in active_rows:
            active_map[int(ar["machine_id"])].append(_serialize_session(ar))

    data = []
    for r in rows:
        mid = int(r["id"])
        live = active_map.get(mid, [])
        data.append({
            "id": mid,
            "industry_id": int(r["industry_id"]),
            "branch_id": int(r["branch_id"]) if r["branch_id"] is not None else None,
            "branch_name": r["branch_name"],
            "name": str(r["name"]),
            "code": str(r["code"]),
            "machine_type": str(r["machine_type"]),
            "manufacturer": r["manufacturer"],
            "model_number": r["model_number"],
            "notes": r["notes"],
            "is_active": bool(r["is_active"]),
            "live_status": "inactive" if not r["is_active"] else ("running" if live else "idle"),
            "assigned_users": users_map.get(mid, []),
            "active_sessions": live,
            "created_at": _iso(r["created_at"]),
        })
    return {"status": True, "data": data}


@router.post("/machines")
async def create_machine(
    body: CreateMachineRequest,
    ctx: CncAuthContext = Depends(require_permission("cnc.machine.create")),
) -> dict[str, Any]:
    code = body.code.strip().upper()
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            exists = await conn.fetchval(
                "SELECT id FROM cnc_machine WHERE industry_id = $1 AND UPPER(code) = $2 AND is_deleted IS FALSE",
                ctx.industry_id,
                code,
            )
            if exists:
                raise HTTPException(status_code=409, detail=f"Machine code '{code}' already exists.")
            branch_id = body.branch_id if body.branch_id is not None else ctx.branch_id
            if branch_id is not None:
                valid_b = await conn.fetchval(
                    "SELECT 1 FROM industry_branch WHERE id = $1 AND industry_id = $2 AND COALESCE(is_deleted, FALSE) IS FALSE",
                    branch_id,
                    ctx.industry_id,
                )
                if not valid_b:
                    raise HTTPException(status_code=400, detail="Selected branch does not belong to this industry.")
            valid_users = await _validate_industry_users(conn, ctx.industry_id, body.assigned_user_ids)
            machine_id = await conn.fetchval(
                """
                INSERT INTO cnc_machine (
                    industry_id, branch_id, name, code, machine_type,
                    manufacturer, model_number, notes, is_active, is_deleted, created_by, created_at, updated_at
                )
                VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, FALSE, $10, now(), now())
                RETURNING id
                """,
                ctx.industry_id,
                branch_id,
                body.name.strip(),
                code,
                body.machine_type,
                body.manufacturer.strip() if body.manufacturer else None,
                body.model_number.strip() if body.model_number else None,
                body.notes.strip() if body.notes else None,
                body.is_active,
                ctx.user_id,
            )
            for uid in valid_users:
                await conn.execute(
                    """
                    INSERT INTO cnc_machine_user_rel (industry_id, machine_id, user_id, assigned_by, created_at)
                    VALUES ($1, $2, $3, $4, now())
                    ON CONFLICT (machine_id, user_id) DO NOTHING
                    """,
                    ctx.industry_id,
                    machine_id,
                    uid,
                    ctx.user_id,
                )

    await ws_manager.broadcast(ctx.industry_id, "machine_updated", {"machine_id": int(machine_id), "action": "created"})
    return {"status": True, "message": "Machine created successfully.", "data": {"id": int(machine_id)}}


@router.put("/machines/{machine_id}")
async def update_machine(
    machine_id: int,
    body: UpdateMachineRequest,
    ctx: CncAuthContext = Depends(require_permission("cnc.machine.edit")),
) -> dict[str, Any]:
    if body.assigned_user_ids is not None and not ctx.has_permission("cnc.machine.assign"):
        raise HTTPException(status_code=403, detail="Permission denied: requires 'cnc.machine.assign'.")
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            existing = await conn.fetchrow(
                "SELECT * FROM cnc_machine WHERE id = $1 AND industry_id = $2 AND is_deleted IS FALSE",
                machine_id,
                ctx.industry_id,
            )
            if not existing or not check_branch_access(ctx, existing["branch_id"]):
                raise HTTPException(status_code=404, detail="Machine not found.")

            code = body.code.strip().upper() if body.code is not None else existing["code"]
            if code != existing["code"]:
                dup = await conn.fetchval(
                    "SELECT id FROM cnc_machine WHERE industry_id = $1 AND UPPER(code) = $2 AND id <> $3 AND is_deleted IS FALSE",
                    ctx.industry_id,
                    code,
                    machine_id,
                )
                if dup:
                    raise HTTPException(status_code=409, detail=f"Machine code '{code}' already exists.")

            await conn.execute(
                """
                UPDATE cnc_machine
                SET name = $1, code = $2, machine_type = $3, branch_id = $4,
                    manufacturer = $5, model_number = $6, notes = $7, is_active = $8, updated_at = now()
                WHERE id = $9 AND industry_id = $10
                """,
                body.name.strip() if body.name is not None else existing["name"],
                code,
                body.machine_type if body.machine_type is not None else existing["machine_type"],
                body.branch_id if body.branch_id is not None else existing["branch_id"],
                body.manufacturer.strip() if body.manufacturer is not None else existing["manufacturer"],
                body.model_number.strip() if body.model_number is not None else existing["model_number"],
                body.notes.strip() if body.notes is not None else existing["notes"],
                body.is_active if body.is_active is not None else existing["is_active"],
                machine_id,
                ctx.industry_id,
            )
            if body.assigned_user_ids is not None:
                valid_users = await _validate_industry_users(conn, ctx.industry_id, body.assigned_user_ids)
                await conn.execute(
                    "DELETE FROM cnc_machine_user_rel WHERE industry_id = $1 AND machine_id = $2",
                    ctx.industry_id,
                    machine_id,
                )
                for uid in valid_users:
                    await conn.execute(
                        """
                        INSERT INTO cnc_machine_user_rel (industry_id, machine_id, user_id, assigned_by)
                        VALUES ($1, $2, $3, $4)
                        ON CONFLICT (machine_id, user_id) DO NOTHING
                        """,
                        ctx.industry_id,
                        machine_id,
                        uid,
                        ctx.user_id,
                    )

    await ws_manager.broadcast(ctx.industry_id, "machine_updated", {"machine_id": machine_id, "action": "updated"})
    return {"status": True, "message": "Machine updated successfully."}


@router.put("/machines/{machine_id}/users")
async def assign_machine_users(
    machine_id: int,
    body: AssignUsersRequest,
    ctx: CncAuthContext = Depends(require_permission("cnc.machine.assign")),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            existing_branch = await conn.fetchrow(
                "SELECT branch_id FROM cnc_machine WHERE id = $1 AND industry_id = $2 AND is_deleted IS FALSE",
                machine_id,
                ctx.industry_id,
            )
            if not existing_branch or not check_branch_access(ctx, existing_branch["branch_id"]):
                raise HTTPException(status_code=404, detail="Machine not found.")
            valid_users = await _validate_industry_users(conn, ctx.industry_id, body.user_ids)
            await conn.execute(
                "DELETE FROM cnc_machine_user_rel WHERE industry_id = $1 AND machine_id = $2",
                ctx.industry_id,
                machine_id,
            )
            for uid in valid_users:
                await conn.execute(
                    """
                    INSERT INTO cnc_machine_user_rel (industry_id, machine_id, user_id, assigned_by, created_at)
                    VALUES ($1, $2, $3, $4, now())
                    """,
                    ctx.industry_id,
                    machine_id,
                    uid,
                    ctx.user_id,
                )

    await ws_manager.broadcast(ctx.industry_id, "machine_updated", {"machine_id": machine_id, "action": "users_assigned"})
    return {"status": True, "message": "Machine operators updated."}


@router.delete("/machines/{machine_id}")
async def delete_machine(
    machine_id: int,
    ctx: CncAuthContext = Depends(require_permission("cnc.machine.delete")),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            existing_branch = await conn.fetchrow(
                "SELECT branch_id FROM cnc_machine WHERE id = $1 AND industry_id = $2 AND is_deleted IS FALSE",
                machine_id,
                ctx.industry_id,
            )
            if not existing_branch or not check_branch_access(ctx, existing_branch["branch_id"]):
                raise HTTPException(status_code=404, detail="Machine not found.")
            running = await conn.fetchval(
                "SELECT 1 FROM cnc_work_session WHERE industry_id = $1 AND machine_id = $2 AND status = 'running' LIMIT 1",
                ctx.industry_id,
                machine_id,
            )
            if running:
                raise HTTPException(status_code=409, detail="Stop active work session on this machine before deleting.")
            await conn.execute(
                "UPDATE cnc_machine SET is_deleted = TRUE, is_active = FALSE, updated_at = now() WHERE id = $1 AND industry_id = $2",
                machine_id,
                ctx.industry_id,
            )

    await ws_manager.broadcast(ctx.industry_id, "machine_updated", {"machine_id": machine_id, "action": "deleted"})
    return {"status": True, "message": "Machine deleted successfully."}


async def _generate_job_code(conn: Any, industry_id: int) -> str:
    year = datetime.now(UTC).year
    count = await conn.fetchval(
        "SELECT COUNT(*) FROM cnc_job WHERE industry_id = $1",
        industry_id,
    )
    seq = int(count or 0) + 1
    while True:
        code = f"JOB-{year}-{seq:03d}"
        exists = await conn.fetchval(
            "SELECT 1 FROM cnc_job WHERE industry_id = $1 AND job_code = $2",
            industry_id,
            code,
        )
        if not exists:
            return code
        seq += 1


@router.get("/jobs")
async def list_jobs(
    status: str | None = Query(default=None),
    priority: str | None = Query(default=None),
    search: str | None = Query(default=None),
    assigned_to_me: bool = Query(default=False),
    machine_id: int | None = Query(default=None),
    ctx: CncAuthContext = Depends(require_permission("cnc.job.view")),
) -> dict[str, Any]:
    broad_view = _has_broad_floor_view(ctx)
    params: list[Any] = [ctx.industry_id]
    clauses = ["j.industry_id = $1", "j.is_deleted IS FALSE"]
    bc = _branch_sql_clause(ctx, "j", params)
    if bc:
        clauses.append(bc)
    if status:
        norm_status = status.lower().strip()
        if norm_status not in {"pending", "in_progress", "paused", "completed", "cancelled"}:
            raise HTTPException(status_code=400, detail="Invalid job status filter.")
        params.append(norm_status)
        clauses.append(f"j.status = ${len(params)}")
    if priority:
        norm_prio = priority.lower().strip()
        if norm_prio not in {"low", "medium", "high", "urgent"}:
            raise HTTPException(status_code=400, detail="Invalid job priority filter.")
        params.append(norm_prio)
        clauses.append(f"j.priority = ${len(params)}")
    if machine_id is not None:
        params.append(machine_id)
        clauses.append(f"j.default_machine_id = ${len(params)}")
    if search:
        params.append(f"%{search.strip()}%")
        idx = len(params)
        clauses.append(f"(j.job_code ILIKE ${idx} OR j.title ILIKE ${idx} OR COALESCE(j.part_number, '') ILIKE ${idx})")
    if not broad_view or assigned_to_me:
        params.append(ctx.user_id)
        clauses.append(
            f"EXISTS (SELECT 1 FROM cnc_job_user_rel jr WHERE jr.job_id = j.id AND jr.user_id = ${len(params)})"
        )

    async with DatabaseHandler.acquire() as conn:
        rows = await conn.fetch(
            f"""
            SELECT j.*,
                   m.code AS default_machine_code,
                   m.name AS default_machine_name,
                   m.machine_type AS default_machine_type,
                   COALESCE((
                       SELECT SUM(COALESCE(s.duration_seconds, EXTRACT(EPOCH FROM (now() - s.started_at))::int))
                       FROM cnc_work_session s
                       WHERE s.job_id = j.id
                   ), 0) AS actual_seconds,
                   (SELECT MAX(s.ended_at) FROM cnc_work_session s WHERE s.job_id = j.id AND s.status = 'stopped') AS last_ended_at,
                   (SELECT COUNT(*) FROM cnc_work_session s WHERE s.job_id = j.id AND s.status = 'running') AS running_count,
                   (SELECT COUNT(*) FROM cnc_job_break b WHERE b.job_id = j.id) AS break_count,
                   (SELECT COUNT(*) FROM cnc_job_break b WHERE b.job_id = j.id AND b.status = 'active') AS active_break_count,
                   COALESCE((
                       SELECT SUM(COALESCE(b.duration_seconds, EXTRACT(EPOCH FROM (now() - b.started_at))::int))
                       FROM cnc_job_break b WHERE b.job_id = j.id
                   ), 0) AS total_break_seconds,
                   (
                       SELECT ARRAY_AGG(DISTINCT mu.name ORDER BY mu.name)
                       FROM cnc_work_session s JOIN mobile_users mu ON mu.id = s.user_id
                       WHERE s.job_id = j.id
                   ) AS operators_worked,
                   (
                       SELECT ARRAY_AGG(DISTINCT cm.code ORDER BY cm.code)
                       FROM cnc_work_session s JOIN cnc_machine cm ON cm.id = s.machine_id
                       WHERE s.job_id = j.id
                   ) AS machines_used
            FROM cnc_job j
            LEFT JOIN cnc_machine m ON m.id = j.default_machine_id
            WHERE {' AND '.join(clauses)}
            ORDER BY
                CASE j.status
                    WHEN 'in_progress' THEN 1
                    WHEN 'pending' THEN 2
                    WHEN 'paused' THEN 3
                    WHEN 'completed' THEN 4
                    ELSE 5
                END,
                CASE j.priority
                    WHEN 'urgent' THEN 1
                    WHEN 'high' THEN 2
                    WHEN 'medium' THEN 3
                    ELSE 4
                END,
                j.id DESC
            """,
            *params,
        )
        jids = [int(r["id"]) for r in rows]
        users_map = await _fetch_job_users_map(conn, ctx.industry_id, jids)
        active_rows = (
            await conn.fetch(
                f"{SESSION_SELECT_SQL} WHERE s.industry_id = $1 AND s.status = 'running' AND s.job_id = ANY($2::int[])",
                ctx.industry_id,
                jids,
            )
            if jids
            else []
        )
        active_map: dict[int, list[dict[str, Any]]] = defaultdict(list)
        for ar in active_rows:
            active_map[int(ar["job_id"])].append(_serialize_session(ar))

    data = []
    for r in rows:
        jid = int(r["id"])
        target = int(r["target_pieces"])
        completed = int(r["completed_pieces"] or 0)
        actual_hrs = round(float(r["actual_seconds"] or 0) / 3600.0, 2)
        expected_hrs = float(r["expected_hours"])
        data.append({
            "id": jid,
            "industry_id": int(r["industry_id"]),
            "branch_id": int(r["branch_id"]) if r["branch_id"] is not None else None,
            "job_code": str(r["job_code"]),
            "title": str(r["title"]),
            "part_number": r["part_number"],
            "description": r["description"],
            "default_machine_id": int(r["default_machine_id"]) if r["default_machine_id"] is not None else None,
            "default_machine_code": r["default_machine_code"],
            "default_machine_name": r["default_machine_name"],
            "default_machine_type": r["default_machine_type"],
            "target_pieces": target,
            "completed_pieces": completed,
            "progress_percent": round(min(100.0, (completed / target) * 100.0), 1) if target > 0 else 0.0,
            "expected_hours": expected_hrs,
            "actual_hours": actual_hrs,
            "is_over_budget": actual_hrs > expected_hrs,
            "priority": str(r["priority"]),
            "status": str(r["status"]),
            "due_date": _iso(r["due_date"]),
            "running_count": int(r["running_count"] or 0),
            "break_count": int(r["break_count"] or 0),
            "active_break_count": int(r["active_break_count"] or 0),
            "total_break_seconds": int(r["total_break_seconds"] or 0),
            "operators_worked": list(r["operators_worked"] or []),
            "machines_used": list(r["machines_used"] or []),
            "estimated_end_time": _compute_job_eta(
                str(r["status"]),
                expected_hrs,
                int(r["actual_seconds"] or 0),
                r["last_ended_at"],
            ),
            "assigned_users": users_map.get(jid, []),
            "active_sessions": active_map.get(jid, []),
            "created_at": _iso(r["created_at"]),
        })
    return {"status": True, "data": data}


@router.get("/jobs/{job_id}")
async def get_job_detail(
    job_id: int,
    ctx: CncAuthContext = Depends(require_permission("cnc.job.view")),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        row = await conn.fetchrow(
            """
            SELECT j.*, m.code AS default_machine_code, m.name AS default_machine_name,
                   m.machine_type AS default_machine_type
            FROM cnc_job j
            LEFT JOIN cnc_machine m ON m.id = j.default_machine_id
            WHERE j.id = $1 AND j.industry_id = $2 AND j.is_deleted IS FALSE
            """,
            job_id,
            ctx.industry_id,
        )
        if not row or not check_branch_access(ctx, row["branch_id"]):
            raise HTTPException(status_code=404, detail="Job not found.")
        if not _has_broad_floor_view(ctx):
            assigned = await conn.fetchval(
                "SELECT 1 FROM cnc_job_user_rel WHERE job_id = $1 AND user_id = $2 AND industry_id = $3",
                job_id,
                ctx.user_id,
                ctx.industry_id,
            )
            if not assigned:
                raise HTTPException(status_code=403, detail="This job is not assigned to you.")
        users_map = await _fetch_job_users_map(conn, ctx.industry_id, [job_id])
        session_rows = await conn.fetch(
            f"{SESSION_SELECT_SQL} WHERE s.industry_id = $1 AND s.job_id = $2 ORDER BY s.started_at DESC",
            ctx.industry_id,
            job_id,
        )
        sessions = [_serialize_session(sr) for sr in session_rows]
        break_rows = await conn.fetch(
            f"{BREAK_SELECT_SQL} WHERE b.industry_id = $1 AND b.job_id = $2 ORDER BY b.started_at DESC",
            ctx.industry_id,
            job_id,
        )
        breaks = [_serialize_break(br) for br in break_rows]
        actual_seconds = sum(s["elapsed_seconds"] for s in sessions)
        total_break_seconds = sum(b["elapsed_seconds"] for b in breaks)
        operators_worked = sorted({s["user_name"] for s in sessions})
        machines_used = sorted({s["machine_code"] for s in sessions})
        last_ended = max(
            (sr["ended_at"] for sr in session_rows if sr["ended_at"] is not None),
            default=None,
        )

    target = int(row["target_pieces"])
    completed = int(row["completed_pieces"] or 0)
    actual_hours = round(actual_seconds / 3600.0, 2)
    return {
        "status": True,
        "data": {
            "id": int(row["id"]),
            "industry_id": int(row["industry_id"]),
            "branch_id": int(row["branch_id"]) if row["branch_id"] is not None else None,
            "job_code": str(row["job_code"]),
            "title": str(row["title"]),
            "part_number": row["part_number"],
            "description": row["description"],
            "default_machine_id": int(row["default_machine_id"]) if row["default_machine_id"] is not None else None,
            "default_machine_code": row["default_machine_code"],
            "default_machine_name": row["default_machine_name"],
            "default_machine_type": row["default_machine_type"],
            "target_pieces": target,
            "completed_pieces": completed,
            "progress_percent": round(min(100.0, (completed / target) * 100.0), 1) if target > 0 else 0.0,
            "expected_hours": float(row["expected_hours"]),
            "actual_hours": actual_hours,
            "is_over_budget": actual_hours > float(row["expected_hours"]),
            "priority": str(row["priority"]),
            "status": str(row["status"]),
            "due_date": _iso(row["due_date"]),
            "break_count": len(breaks),
            "active_break_count": sum(1 for b in breaks if b["status"] == "active"),
            "total_break_seconds": total_break_seconds,
            "operators_worked": operators_worked,
            "machines_used": machines_used,
            "estimated_end_time": _compute_job_eta(
                str(row["status"]),
                float(row["expected_hours"]),
                actual_seconds,
                last_ended,
            ),
            "assigned_users": users_map.get(job_id, []),
            "sessions": sessions,
            "breaks": breaks,
            "created_at": _iso(row["created_at"]),
        },
    }


@router.post("/jobs")
async def create_job(
    body: CreateJobRequest,
    ctx: CncAuthContext = Depends(require_permission("cnc.job.create")),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            job_code = (
                body.job_code.strip().upper()
                if body.job_code and body.job_code.strip()
                else await _generate_job_code(conn, ctx.industry_id)
            )
            dup = await conn.fetchval(
                "SELECT 1 FROM cnc_job WHERE industry_id = $1 AND UPPER(job_code) = $2 AND is_deleted IS FALSE",
                ctx.industry_id,
                job_code,
            )
            if dup:
                raise HTTPException(status_code=409, detail=f"Job code '{job_code}' already exists.")
            if body.default_machine_id is not None:
                valid_m = await conn.fetchval(
                    "SELECT 1 FROM cnc_machine WHERE id = $1 AND industry_id = $2 AND is_deleted IS FALSE",
                    body.default_machine_id,
                    ctx.industry_id,
                )
                if not valid_m:
                    raise HTTPException(status_code=400, detail="Selected default machine not found in this industry.")
            branch_id = body.branch_id if body.branch_id is not None else ctx.branch_id
            valid_users = await _validate_industry_users(conn, ctx.industry_id, body.assigned_user_ids)
            job_id = await conn.fetchval(
                """
                INSERT INTO cnc_job (
                    industry_id, branch_id, job_code, title, part_number, description,
                    default_machine_id, target_pieces, completed_pieces, expected_hours,
                    priority, status, due_date, created_by, is_deleted, created_at, updated_at
                )
                VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 0, $9, $10, 'pending', $11, $12, FALSE, now(), now())
                RETURNING id
                """,
                ctx.industry_id,
                branch_id,
                job_code,
                body.title.strip(),
                body.part_number.strip() if body.part_number else None,
                body.description.strip() if body.description else None,
                body.default_machine_id,
                body.target_pieces,
                body.expected_hours,
                body.priority,
                body.due_date,
                ctx.user_id,
            )
            for uid in valid_users:
                await conn.execute(
                    """
                    INSERT INTO cnc_job_user_rel (industry_id, job_id, user_id, assigned_by, created_at)
                    VALUES ($1, $2, $3, $4, now())
                    ON CONFLICT (job_id, user_id) DO NOTHING
                    """,
                    ctx.industry_id,
                    job_id,
                    uid,
                    ctx.user_id,
                )

    await ws_manager.broadcast(ctx.industry_id, "job_updated", {"job_id": int(job_id), "action": "created"})
    return {
        "status": True,
        "message": "Job created successfully.",
        "data": {"id": int(job_id), "job_code": job_code},
    }


@router.put("/jobs/{job_id}")
async def update_job(
    job_id: int,
    body: UpdateJobRequest,
    ctx: CncAuthContext = Depends(get_cnc_context),
) -> dict[str, Any]:
    provided_fields = body.model_dump(exclude_unset=True)
    field_keys = set(provided_fields.keys())
    if not ctx.has_permission("cnc.job.edit"):
        if field_keys == {"status"} and ctx.has_permission("cnc.job.status.update"):
            pass
        elif field_keys == {"assigned_user_ids"} and ctx.has_permission("cnc.job.assign"):
            pass
        elif field_keys == {"status", "assigned_user_ids"} and ctx.has_permission("cnc.job.status.update") and ctx.has_permission("cnc.job.assign"):
            pass
        else:
            raise HTTPException(status_code=403, detail="Permission denied: requires 'cnc.job.edit'.")
    if "status" in field_keys and not (ctx.has_permission("cnc.job.status.update") or ctx.has_permission("cnc.job.edit")):
        raise HTTPException(status_code=403, detail="Permission denied: requires 'cnc.job.status.update'.")
    if "assigned_user_ids" in field_keys and not ctx.has_permission("cnc.job.assign"):
        raise HTTPException(status_code=403, detail="Permission denied: requires 'cnc.job.assign'.")
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            existing = await conn.fetchrow(
                "SELECT * FROM cnc_job WHERE id = $1 AND industry_id = $2 AND is_deleted IS FALSE",
                job_id,
                ctx.industry_id,
            )
            if not existing or not check_branch_access(ctx, existing["branch_id"]):
                raise HTTPException(status_code=404, detail="Job not found.")
            job_code = body.job_code.strip().upper() if body.job_code is not None else existing["job_code"]
            if job_code != existing["job_code"]:
                dup = await conn.fetchval(
                    "SELECT 1 FROM cnc_job WHERE industry_id = $1 AND UPPER(job_code) = $2 AND id <> $3 AND is_deleted IS FALSE",
                    ctx.industry_id,
                    job_code,
                    job_id,
                )
                if dup:
                    raise HTTPException(status_code=409, detail=f"Job code '{job_code}' already exists.")
            if body.default_machine_id is not None:
                valid_m = await conn.fetchval(
                    "SELECT 1 FROM cnc_machine WHERE id = $1 AND industry_id = $2 AND is_deleted IS FALSE",
                    body.default_machine_id,
                    ctx.industry_id,
                )
                if not valid_m:
                    raise HTTPException(status_code=400, detail="Default machine not found in this industry.")

            await conn.execute(
                """
                UPDATE cnc_job
                SET title = $1, job_code = $2, part_number = $3, description = $4,
                    branch_id = $5, default_machine_id = $6, target_pieces = $7,
                    completed_pieces = $8, expected_hours = $9, priority = $10,
                    status = $11, due_date = $12, updated_at = now()
                WHERE id = $13 AND industry_id = $14
                """,
                body.title.strip() if body.title is not None else existing["title"],
                job_code,
                body.part_number.strip() if body.part_number is not None else existing["part_number"],
                body.description.strip() if body.description is not None else existing["description"],
                body.branch_id if body.branch_id is not None else existing["branch_id"],
                body.default_machine_id if body.default_machine_id is not None else existing["default_machine_id"],
                body.target_pieces if body.target_pieces is not None else existing["target_pieces"],
                body.completed_pieces if body.completed_pieces is not None else existing["completed_pieces"],
                body.expected_hours if body.expected_hours is not None else existing["expected_hours"],
                body.priority if body.priority is not None else existing["priority"],
                body.status if body.status is not None else existing["status"],
                body.due_date if body.due_date is not None else existing["due_date"],
                job_id,
                ctx.industry_id,
            )
            if body.status in {"completed", "cancelled"}:
                now_close = datetime.now(UTC)
                open_breaks = await conn.fetch(
                    "SELECT id, started_at FROM cnc_job_break WHERE industry_id = $1 AND job_id = $2 AND status = 'active' FOR UPDATE",
                    ctx.industry_id,
                    job_id,
                )
                for br in open_breaks:
                    b_start = br["started_at"]
                    if b_start.tzinfo is None:
                        b_start = b_start.replace(tzinfo=UTC)
                    await conn.execute(
                        "UPDATE cnc_job_break SET status = 'ended', ended_at = $1, duration_seconds = $2, updated_at = now() WHERE id = $3",
                        now_close,
                        max(1, int((now_close - b_start).total_seconds())),
                        br["id"],
                    )
            if body.assigned_user_ids is not None:
                valid_users = await _validate_industry_users(conn, ctx.industry_id, body.assigned_user_ids)
                await conn.execute(
                    "DELETE FROM cnc_job_user_rel WHERE industry_id = $1 AND job_id = $2",
                    ctx.industry_id,
                    job_id,
                )
                for uid in valid_users:
                    await conn.execute(
                        """
                        INSERT INTO cnc_job_user_rel (industry_id, job_id, user_id, assigned_by)
                        VALUES ($1, $2, $3, $4)
                        ON CONFLICT (job_id, user_id) DO NOTHING
                        """,
                        ctx.industry_id,
                        job_id,
                        uid,
                        ctx.user_id,
                    )

    await ws_manager.broadcast(ctx.industry_id, "job_updated", {"job_id": job_id, "action": "updated"})
    return {"status": True, "message": "Job updated successfully."}


@router.put("/jobs/{job_id}/users")
async def assign_job_users(
    job_id: int,
    body: AssignUsersRequest,
    ctx: CncAuthContext = Depends(require_permission("cnc.job.assign")),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            existing_branch = await conn.fetchrow(
                "SELECT branch_id FROM cnc_job WHERE id = $1 AND industry_id = $2 AND is_deleted IS FALSE",
                job_id,
                ctx.industry_id,
            )
            if not existing_branch or not check_branch_access(ctx, existing_branch["branch_id"]):
                raise HTTPException(status_code=404, detail="Job not found.")
            valid_users = await _validate_industry_users(conn, ctx.industry_id, body.user_ids)
            await conn.execute(
                "DELETE FROM cnc_job_user_rel WHERE industry_id = $1 AND job_id = $2",
                ctx.industry_id,
                job_id,
            )
            for uid in valid_users:
                await conn.execute(
                    """
                    INSERT INTO cnc_job_user_rel (industry_id, job_id, user_id, assigned_by, created_at)
                    VALUES ($1, $2, $3, $4, now())
                    """,
                    ctx.industry_id,
                    job_id,
                    uid,
                    ctx.user_id,
                )

    await ws_manager.broadcast(ctx.industry_id, "job_updated", {"job_id": job_id, "action": "users_assigned"})
    return {"status": True, "message": "Job assignees updated."}


@router.delete("/jobs/{job_id}")
async def delete_job(
    job_id: int,
    ctx: CncAuthContext = Depends(require_permission("cnc.job.delete")),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            existing_branch = await conn.fetchrow(
                "SELECT branch_id FROM cnc_job WHERE id = $1 AND industry_id = $2 AND is_deleted IS FALSE",
                job_id,
                ctx.industry_id,
            )
            if not existing_branch or not check_branch_access(ctx, existing_branch["branch_id"]):
                raise HTTPException(status_code=404, detail="Job not found.")
            running = await conn.fetchval(
                "SELECT 1 FROM cnc_work_session WHERE industry_id = $1 AND job_id = $2 AND status = 'running' LIMIT 1",
                ctx.industry_id,
                job_id,
            )
            if running:
                raise HTTPException(status_code=409, detail="Stop active work session on this job before deleting.")
            await conn.execute(
                "UPDATE cnc_job SET is_deleted = TRUE, status = 'cancelled', updated_at = now() WHERE id = $1 AND industry_id = $2",
                job_id,
                ctx.industry_id,
            )

    await ws_manager.broadcast(ctx.industry_id, "job_updated", {"job_id": job_id, "action": "deleted"})
    return {"status": True, "message": "Job deleted successfully."}


@router.get("/sessions")
async def list_sessions(
    status: str | None = Query(default=None),
    job_id: int | None = Query(default=None),
    machine_id: int | None = Query(default=None),
    user_id: int | None = Query(default=None),
    limit: int = Query(default=50, ge=1, le=200),
    ctx: CncAuthContext = Depends(require_permission("cnc.session.view")),
) -> dict[str, Any]:
    broad_view = _has_broad_floor_view(ctx)
    params: list[Any] = [ctx.industry_id]
    clauses = ["s.industry_id = $1"]
    bc = _branch_sql_clause(ctx, "s", params)
    if bc:
        clauses.append(bc)
    if status:
        norm = status.lower().strip()
        if norm not in {"running", "stopped"}:
            raise HTTPException(status_code=400, detail="status must be running or stopped.")
        params.append(norm)
        clauses.append(f"s.status = ${len(params)}")
    if job_id is not None:
        params.append(job_id)
        clauses.append(f"s.job_id = ${len(params)}")
    if machine_id is not None:
        params.append(machine_id)
        clauses.append(f"s.machine_id = ${len(params)}")
    if not broad_view:
        params.append(ctx.user_id)
        clauses.append(f"s.user_id = ${len(params)}")
    elif user_id is not None:
        params.append(user_id)
        clauses.append(f"s.user_id = ${len(params)}")
    params.append(limit)

    async with DatabaseHandler.acquire() as conn:
        rows = await conn.fetch(
            f"{SESSION_SELECT_SQL} WHERE {' AND '.join(clauses)} ORDER BY s.started_at DESC LIMIT ${len(params)}",
            *params,
        )
    return {"status": True, "data": [_serialize_session(r) for r in rows]}


@router.post("/sessions/start")
async def start_work_session(
    body: StartSessionRequest,
    ctx: CncAuthContext = Depends(require_permission("cnc.session.start")),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            # Enforce single active running session per operator.
            active = await conn.fetchrow(
                "SELECT id, job_id, machine_id FROM cnc_work_session WHERE user_id = $1 AND status = 'running' FOR UPDATE",
                ctx.user_id,
            )
            if active:
                raise HTTPException(
                    status_code=409,
                    detail="You already have a running work session. Stop it before starting a new one.",
                )

            job = await conn.fetchrow(
                "SELECT * FROM cnc_job WHERE id = $1 AND industry_id = $2 AND is_deleted IS FALSE FOR UPDATE",
                body.job_id,
                ctx.industry_id,
            )
            if not job or not check_branch_access(ctx, job["branch_id"]):
                raise HTTPException(status_code=404, detail="Job not found.")
            if job["status"] in {"completed", "cancelled"}:
                raise HTTPException(status_code=400, detail=f"Cannot start a {job['status']} job.")

            machine = await conn.fetchrow(
                "SELECT * FROM cnc_machine WHERE id = $1 AND industry_id = $2 AND is_deleted IS FALSE",
                body.machine_id,
                ctx.industry_id,
            )
            if not machine or not check_branch_access(ctx, machine["branch_id"]):
                raise HTTPException(status_code=404, detail="Machine not found.")
            if not machine["is_active"]:
                raise HTTPException(status_code=400, detail="Selected machine is currently inactive.")

            if not _has_broad_floor_view(ctx):
                job_assigned = await conn.fetchval(
                    "SELECT 1 FROM cnc_job_user_rel WHERE industry_id = $1 AND job_id = $2 AND user_id = $3",
                    ctx.industry_id,
                    body.job_id,
                    ctx.user_id,
                )
                if not job_assigned:
                    raise HTTPException(status_code=403, detail="This job is not assigned to you.")
                machine_assigned = await conn.fetchval(
                    "SELECT 1 FROM cnc_machine_user_rel WHERE industry_id = $1 AND machine_id = $2 AND user_id = $3",
                    ctx.industry_id,
                    body.machine_id,
                    ctx.user_id,
                )
                if not machine_assigned:
                    raise HTTPException(status_code=403, detail="This machine is not assigned to you.")

            session_id = await conn.fetchval(
                """
                INSERT INTO cnc_work_session (
                    industry_id, branch_id, job_id, machine_id, user_id,
                    status, started_at, pieces_completed, notes, source, created_at, updated_at
                )
                VALUES ($1, $2, $3, $4, $5, 'running', now(), 0, $6, $7, now(), now())
                RETURNING id
                """,
                ctx.industry_id,
                machine["branch_id"] or ctx.branch_id,
                body.job_id,
                body.machine_id,
                ctx.user_id,
                body.notes.strip() if body.notes else None,
                body.source,
            )
            if job["status"] in {"pending", "paused"}:
                await conn.execute(
                    "UPDATE cnc_job SET status = 'in_progress', updated_at = now() WHERE id = $1",
                    body.job_id,
                )

            # Close any active break taken by this operator on this job when work resumes.
            open_breaks = await conn.fetch(
                """
                SELECT id, started_at FROM cnc_job_break
                WHERE industry_id = $1 AND job_id = $2 AND user_id = $3 AND status = 'active'
                FOR UPDATE
                """,
                ctx.industry_id,
                body.job_id,
                ctx.user_id,
            )
            now_resume = datetime.now(UTC)
            for br in open_breaks:
                b_start = br["started_at"]
                if b_start.tzinfo is None:
                    b_start = b_start.replace(tzinfo=UTC)
                b_dur = max(1, int((now_resume - b_start).total_seconds()))
                await conn.execute(
                    """
                    UPDATE cnc_job_break
                    SET status = 'ended', ended_at = $1, duration_seconds = $2,
                        resumed_session_id = $3, updated_at = now()
                    WHERE id = $4
                    """,
                    now_resume,
                    b_dur,
                    session_id,
                    br["id"],
                )

            full_row = await conn.fetchrow(f"{SESSION_SELECT_SQL} WHERE s.id = $1", session_id)

    serialized = _serialize_session(full_row)
    await ws_manager.broadcast(ctx.industry_id, "session_started", serialized)
    return {"status": True, "message": "Work session started.", "data": serialized}


@router.post("/sessions/stop")
async def stop_work_session(
    body: StopSessionRequest,
    ctx: CncAuthContext = Depends(get_cnc_context),
) -> dict[str, Any]:
    async with DatabaseHandler.acquire() as conn:
        async with conn.transaction():
            if body.session_id is not None:
                sess = await conn.fetchrow(
                    "SELECT * FROM cnc_work_session WHERE id = $1 AND industry_id = $2 FOR UPDATE",
                    body.session_id,
                    ctx.industry_id,
                )
            else:
                sess = await conn.fetchrow(
                    "SELECT * FROM cnc_work_session WHERE industry_id = $1 AND user_id = $2 AND status = 'running' FOR UPDATE",
                    ctx.industry_id,
                    ctx.user_id,
                )
            if not sess or not check_branch_access(ctx, sess["branch_id"]):
                raise HTTPException(status_code=404, detail="Running work session not found.")
            if sess["status"] != "running":
                raise HTTPException(status_code=409, detail="Work session is already stopped.")
            if int(sess["user_id"]) == ctx.user_id:
                if not (ctx.has_permission("cnc.session.stop_own") or ctx.has_permission("cnc.session.force_stop")):
                    raise HTTPException(status_code=403, detail="Permission denied: requires 'cnc.session.stop_own'.")
            elif not ctx.has_permission("cnc.session.force_stop"):
                raise HTTPException(status_code=403, detail="Permission denied: requires 'cnc.session.force_stop'.")

            now = datetime.now(UTC)
            started = sess["started_at"]
            if started.tzinfo is None:
                started = started.replace(tzinfo=UTC)
            duration_seconds = max(1, int((now - started).total_seconds()))

            stop_reason_clean = (body.stop_reason or "").strip()
            if not body.mark_job_completed and not stop_reason_clean:
                raise HTTPException(
                    status_code=400,
                    detail="Please select a break/stop reason (e.g. Tea Break, Lunch Break, Shift End).",
                )
            if body.mark_job_completed and not stop_reason_clean:
                stop_reason_clean = "Job Completed"

            await conn.execute(
                """
                UPDATE cnc_work_session
                SET status = 'stopped', ended_at = $1, duration_seconds = $2,
                    pieces_completed = $3, stop_reason = $4,
                    notes = COALESCE($5, notes), updated_at = now()
                WHERE id = $6
                """,
                now,
                duration_seconds,
                body.pieces_completed,
                stop_reason_clean,
                body.notes.strip() if body.notes else None,
                sess["id"],
            )

            job = await conn.fetchrow(
                "SELECT id, target_pieces, completed_pieces, status FROM cnc_job WHERE id = $1 FOR UPDATE",
                sess["job_id"],
            )
            new_completed = int(job["completed_pieces"] or 0) + body.pieces_completed
            other_running = await conn.fetchval(
                "SELECT COUNT(*) FROM cnc_work_session WHERE job_id = $1 AND status = 'running'",
                sess["job_id"],
            )
            if body.mark_job_completed or new_completed >= int(job["target_pieces"]):
                new_status = "completed"
            elif other_running and int(other_running) > 0:
                new_status = "in_progress"
            else:
                new_status = "paused"

            await conn.execute(
                "UPDATE cnc_job SET completed_pieces = $1, status = $2, updated_at = now() WHERE id = $3",
                new_completed,
                new_status,
                sess["job_id"],
            )

            # Record break automatically unless the job just finished.
            created_break = None
            if new_status == "completed":
                open_breaks = await conn.fetch(
                    """
                    SELECT id, started_at FROM cnc_job_break
                    WHERE industry_id = $1 AND job_id = $2 AND status = 'active'
                    FOR UPDATE
                    """,
                    ctx.industry_id,
                    sess["job_id"],
                )
                for br in open_breaks:
                    b_start = br["started_at"]
                    if b_start.tzinfo is None:
                        b_start = b_start.replace(tzinfo=UTC)
                    await conn.execute(
                        """
                        UPDATE cnc_job_break
                        SET status = 'ended', ended_at = $1, duration_seconds = $2, updated_at = now()
                        WHERE id = $3
                        """,
                        now,
                        max(1, int((now - b_start).total_seconds())),
                        br["id"],
                    )
            elif stop_reason_clean.lower() != "job completed":
                break_id = await conn.fetchval(
                    """
                    INSERT INTO cnc_job_break (
                        industry_id, branch_id, job_id, machine_id, user_id,
                        stopped_session_id, reason, notes, started_at, status, created_at, updated_at
                    )
                    VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, 'active', now(), now())
                    RETURNING id
                    """,
                    ctx.industry_id,
                    sess["branch_id"],
                    sess["job_id"],
                    sess["machine_id"],
                    sess["user_id"],
                    sess["id"],
                    stop_reason_clean,
                    body.notes.strip() if body.notes else None,
                    now,
                )
                br_row = await conn.fetchrow(f"{BREAK_SELECT_SQL} WHERE b.id = $1", break_id)
                if br_row:
                    created_break = _serialize_break(br_row)

            full_row = await conn.fetchrow(f"{SESSION_SELECT_SQL} WHERE s.id = $1", sess["id"])

    serialized = _serialize_session(full_row)
    if created_break is not None:
        serialized["break"] = created_break
    await ws_manager.broadcast(ctx.industry_id, "session_stopped", serialized)
    return {"status": True, "message": "Work session stopped.", "data": serialized}


@router.get("/breaks")
async def list_breaks(
    status: str | None = Query(default=None),
    job_id: int | None = Query(default=None),
    machine_id: int | None = Query(default=None),
    user_id: int | None = Query(default=None),
    reason: str | None = Query(default=None),
    limit: int = Query(default=100, ge=1, le=200),
    ctx: CncAuthContext = Depends(require_permission("cnc.break.view")),
) -> dict[str, Any]:
    broad_view = _has_broad_floor_view(ctx)
    params: list[Any] = [ctx.industry_id]
    clauses = ["b.industry_id = $1"]
    bc = _branch_sql_clause(ctx, "b", params)
    if bc:
        clauses.append(bc)
    if status:
        norm = status.lower().strip()
        if norm not in {"active", "ended"}:
            raise HTTPException(status_code=400, detail="status must be active or ended.")
        params.append(norm)
        clauses.append(f"b.status = ${len(params)}")
    if job_id is not None:
        params.append(job_id)
        clauses.append(f"b.job_id = ${len(params)}")
    if machine_id is not None:
        params.append(machine_id)
        clauses.append(f"b.machine_id = ${len(params)}")
    if reason:
        params.append(reason.strip())
        clauses.append(f"LOWER(b.reason) = LOWER(${len(params)})")
    if not broad_view:
        params.append(ctx.user_id)
        clauses.append(f"b.user_id = ${len(params)}")
    elif user_id is not None:
        params.append(user_id)
        clauses.append(f"b.user_id = ${len(params)}")
    params.append(limit)

    async with DatabaseHandler.acquire() as conn:
        rows = await conn.fetch(
            f"{BREAK_SELECT_SQL} WHERE {' AND '.join(clauses)} ORDER BY b.started_at DESC LIMIT ${len(params)}",
            *params,
        )
    return {"status": True, "data": [_serialize_break(r) for r in rows]}


# ---------------------------------------------------------------------------
# WebSocket Endpoint (auth via first JSON frame — never in query string)
# ---------------------------------------------------------------------------


@router.websocket("/ws")
async def shopfloor_ws(websocket: WebSocket) -> None:
    await websocket.accept()
    ctx: CncAuthContext | None = None
    try:
        raw_auth = await asyncio.wait_for(websocket.receive_text(), timeout=10.0)
        payload = json.loads(raw_auth)
        if not isinstance(payload, dict) or payload.get("type") != "auth":
            await websocket.close(code=4401, reason="Expected auth message.")
            return
        ctx = await resolve_auth_context(str(payload.get("token") or ""))
        if not (ctx.has_permission("cnc.dashboard.view") or ctx.has_permission("cnc.session.view")):
            await websocket.close(code=4403, reason="Permission denied for live shop-floor stream.")
            return
        await ws_manager.connect(ctx.industry_id, websocket)
        await websocket.send_text(json.dumps({
            "type": "connected",
            "industry_id": ctx.industry_id,
            "role_name": ctx.role_name,
        }))
        while True:
            msg = await websocket.receive_text()
            if msg == "ping":
                await websocket.send_text("pong")
    except (TimeoutError, json.JSONDecodeError):
        await websocket.close(code=4401, reason="Authentication timeout.")
    except HTTPException as exc:
        await websocket.close(code=4401 if exc.status_code == 401 else 4403, reason=str(exc.detail)[:120])
    except WebSocketDisconnect:
        pass
    except Exception as exc:
        logger.warning("ShopFloor WebSocket closed with error: %s", exc)
    finally:
        if ctx is not None:
            await ws_manager.disconnect(ctx.industry_id, websocket)
