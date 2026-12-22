"""Admin shift templates for the Data Template and industry setup screens."""
import json
from datetime import time
from typing import Annotated, Literal

from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import BaseModel, Field, StringConstraints
from sqlalchemy import Boolean, Column, ForeignKey, Integer, String, Time

from application import Base
from application.models.mobile_users import admin_login_required, get_auth_dictionary
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity

router = APIRouter(tags=["Shift Type Templates"])
AdminContext = Annotated[dict, Depends(get_auth_dictionary)]
Name = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=150)]


class ShiftType(Base):
    __tablename__ = "fuel_shift_type"

    id = Column(Integer, primary_key=True)
    name = Column(String(150), nullable=False)
    start_time = Column(Time, nullable=False)
    end_time = Column(Time, nullable=False)
    industry_id = Column(Integer, ForeignKey("industry.id", ondelete="CASCADE"))
    is_template = Column(Boolean, nullable=False, default=False)


class ListFilter(BaseModel):
    page: int = Field(default=1, ge=1)
    limit: int = Field(default=80, ge=1)
    column: Literal["name"] | None = None
    search_word: str | None = Field(default=None, max_length=150)


class CreateShift(BaseModel):
    name: Name
    start_time: time
    end_time: time


class UpdateShift(BaseModel):
    id: int = Field(gt=0)
    name: Name | None = None
    start_time: time | None = None
    end_time: time | None = None


def require_master_data(dictionary: dict) -> None:
    rights = dictionary["data"]
    if not (rights.get("is_super_user") or rights.get("admin_manage_master_data")):
        raise HTTPException(403, "Access Denied.")


def mutation(record_id: int | None, action: str) -> dict:
    if not record_id:
        return {"code": 1, "status": False, "message": "Shift template not found."}
    return {"code": 0, "status": True, "id": record_id, "message": f"Shift template {action}."}


@router.post("/get-fuel-shift-type-list-template")
@log_api_activity("ShiftTypes", "List")
@admin_login_required
async def list_templates(request: Request, body: ListFilter, dictionary: AdminContext) -> dict:
    require_master_data(dictionary)
    search = (body.search_word or "").strip()
    result = await DatabaseHandler.execute_query(
        """WITH matches AS (
            SELECT id, name, start_time, end_time FROM fuel_shift_type
            WHERE is_template AND industry_id IS NULL AND name ILIKE '%' || $1 || '%'
        )
        SELECT (SELECT count(*) FROM matches) AS total_records,
               COALESCE(json_agg(page ORDER BY page.id DESC), '[]'::json)::text AS rows
        FROM (SELECT * FROM matches ORDER BY id DESC LIMIT $2 OFFSET $3) AS page""",
        params=[search, body.limit, (body.page - 1) * body.limit],
    )
    if not result.get("status"):
        raise HTTPException(500, "Could not read shift templates.")
    row = result["data"]
    total = row["total_records"]
    return {"code": 0, "status": True, "total_records": total, "page_size": body.limit,
            "total_pages": (total + body.limit - 1) // body.limit, "data": json.loads(row["rows"])}


@router.get("/get-fuel-shift-type-form-template/{record_id}")
@log_api_activity("ShiftTypes", "Form")
@admin_login_required
async def get_template(request: Request, record_id: int, dictionary: AdminContext) -> dict:
    require_master_data(dictionary)
    result = await DatabaseHandler.execute_query(
        """SELECT id, name, start_time::text, end_time::text FROM fuel_shift_type
           WHERE id = $1 AND is_template AND industry_id IS NULL""", params=[record_id],
    )
    if not result.get("data"):
        raise HTTPException(404, "Shift template not found.")
    return {"code": 0, "status": True, "data": result["data"]}


@router.post("/create-fuel-shift-type-template")
@log_api_activity("ShiftTypes", "Create")
@admin_login_required
async def create_template(request: Request, body: CreateShift, dictionary: AdminContext) -> dict:
    require_master_data(dictionary)
    async with DatabaseHandler.transaction() as conn:
        record_id = await conn.fetchval(
            """INSERT INTO fuel_shift_type (name, start_time, end_time, is_template)
               VALUES ($1, $2, $3, TRUE) RETURNING id""", body.name, body.start_time, body.end_time,
        )
    return mutation(record_id, "created")


@router.post("/update-fuel-shift-type-template")
@log_api_activity("ShiftTypes", "Update")
@admin_login_required
async def update_template(request: Request, body: UpdateShift, dictionary: AdminContext) -> dict:
    require_master_data(dictionary)
    async with DatabaseHandler.transaction() as conn:
        record_id = await conn.fetchval(
            """UPDATE fuel_shift_type SET name = COALESCE($2, name), start_time = COALESCE($3, start_time),
               end_time = COALESCE($4, end_time) WHERE id = $1 AND is_template AND industry_id IS NULL
               RETURNING id""", body.id, body.name, body.start_time, body.end_time,
        )
    return mutation(record_id, "updated")


@router.get("/delete-fuel-shift-type-template/{record_id}")
@log_api_activity("ShiftTypes", "Delete")
@admin_login_required
async def delete_template(request: Request, record_id: int, dictionary: AdminContext) -> dict:
    require_master_data(dictionary)
    async with DatabaseHandler.transaction() as conn:
        deleted = await conn.fetchval(
            "DELETE FROM fuel_shift_type WHERE id = $1 AND is_template AND industry_id IS NULL RETURNING id",
            record_id,
        )
    return mutation(deleted, "deleted")
