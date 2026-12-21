from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Boolean, Column, DateTime, ForeignKey, Index, Integer, String, Text
from sqlalchemy.sql import func
import json
from application import Base
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from application.models.mobile_users import admin_login_required, get_auth_dictionary
from application.schemas.request.email_template import (
    GetAdminEmailTemplateRequest,
    SaveAdminEmailTemplateRequest,
)

router = APIRouter()


class email_template(Base):
    __tablename__ = "email_template"
    __table_args__ = (
        Index("idx_email_template_code", "code"),
        Index("idx_email_template_type", "type"),
        Index("idx_email_template_user_id", "user_id"),
    )

    id = Column(Integer, primary_key=True, autoincrement=True)
    name = Column(String(150), nullable=False)
    code = Column(String(50), nullable=False)
    type = Column(String(50), nullable=False)
    template_scope = Column(String(20), nullable=True)
    subject = Column(String(255), nullable=False, default="")
    body_html = Column(Text, nullable=False, default="")
    attach_pdf = Column(Boolean, default=True, server_default="true", nullable=False)
    reminder_direction = Column(String(10), nullable=True)
    days_offset = Column(Integer, nullable=True)
    user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    is_active = Column(Boolean, default=True, nullable=False)
    created_at = Column(DateTime(timezone=True), server_default=func.now(), nullable=False)
    updated_at = Column(DateTime(timezone=True), server_default=func.now(), onupdate=func.now(), nullable=False)


@router.post("/get-admin-email-template", tags=["Email Templates"], summary="Get Admin Email Template")
@log_api_activity("EmailTemplate", "GetAdminTemplate")
@admin_login_required
async def get_admin_email_template(
    request: Request,
    body: GetAdminEmailTemplateRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_settings"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.get_admin_email_template($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Template not found.")})
    return response


@router.post("/save-admin-email-template", tags=["Email Templates"], summary="Save Admin Email Template")
@log_api_activity("EmailTemplate", "SaveAdminTemplate")
@admin_login_required
async def save_admin_email_template(
    request: Request,
    body: SaveAdminEmailTemplateRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_settings"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.save_admin_email_template($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response
