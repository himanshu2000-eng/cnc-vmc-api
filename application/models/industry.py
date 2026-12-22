from sqlalchemy import Date
from typing import Optional
from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Column, ForeignKey, Integer, String, Boolean, DateTime
from sqlalchemy.sql import func
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.attachment_service import save_attachment, delete_attachment
from services.redis_cache_managment import cache
from config import ProjectConfig, filestore_url
from application.models.mobile_users import admin_login_required, login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.industry import (
    GetIndustryListRequest,
    GetIndustryDropdownListRequest,
    CreateIndustryRequest,
    UpdateIndustryRequest,
    UpdateIndustryProfileImageRequest,
    GetIndustryReportingRequest,
    SaveIndustryReportingRequest,
)
import asyncio
import json
import logging
import math

error_logger = logging.getLogger("uvicorn.error")

router = APIRouter()


async def _save_industry_uploads(uploads):
    """Save multiple Base64 industry uploads concurrently and return saved attachment IDs."""
    pending_uploads = []
    for upload, id_field, default_filename, error_message in uploads:
        if not upload:
            continue
        upload_dict = upload if isinstance(upload, dict) else (
            upload.model_dump() if hasattr(upload, "model_dump") else getattr(upload, "__dict__", {})
        )
        if not isinstance(upload_dict, dict) or not upload_dict.get("base64_data"):
            continue
        pending_uploads.append((id_field, default_filename, upload_dict, error_message))

    if not pending_uploads:
        return {}

    attachment_results = await asyncio.gather(
        *(
            save_attachment(
                base64_file=upload_dict.get("base64_data"),
                filename=upload_dict.get("filename", default_filename),
                content_type=upload_dict.get("content_type", "image/png"),
            )
            for id_field, default_filename, upload_dict, error_message in pending_uploads
        ),
        return_exceptions=True,
    )

    saved_attachments = {}
    for (id_field, default_filename, upload_dict, error_message), attachment_result in zip(pending_uploads, attachment_results):
        if isinstance(attachment_result, Exception):
            error_logger.error(error_message, attachment_result)
            continue
        if attachment_result:
            saved_attachments[id_field] = attachment_result
    return saved_attachments


class industry(Base):
    """Represents a subscribed manufacturing, service-based, or hybrid company (tenant)."""

    __tablename__ = "industry"

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    industry_type = Column(String(32), nullable=True, default="manufacturing")
    email = Column(String, nullable=True)
    phone = Column(String, nullable=True)
    website = Column(String, nullable=True)
    gst_number = Column(String, nullable=True)
    vat_number = Column(String, nullable=True)
    cin_number = Column(String, nullable=True)
    street = Column(String, nullable=True)
    city_id = Column(Integer, ForeignKey("industry_city_master.id"), nullable=True)
    state_id = Column(Integer, ForeignKey("industry_state_master.id"), nullable=True)
    country_id = Column(Integer, ForeignKey("industry_country_master.id"), nullable=True)
    pincode = Column(String, nullable=True)
    profile_id = Column(Integer, ForeignKey("attachments.id"), nullable=True)
    is_active = Column(Boolean, nullable=True, default=True)
    created_at = Column(DateTime(timezone=True), server_default=func.now(), nullable=True)

    # Industry Reporting & Branding Override Fields
    override_reporting = Column(Boolean, nullable=True, default=False)
    reporting_company_name = Column(String, nullable=True)
    reporting_phone = Column(String, nullable=True)
    reporting_email = Column(String, nullable=True)
    reporting_gst_number = Column(String, nullable=True)
    reporting_vat_number = Column(String, nullable=True)
    reporting_cin_number = Column(String, nullable=True)
    reporting_logo_id = Column(Integer, ForeignKey("attachments.id"), nullable=True)
    reporting_watermark_logo_id = Column(Integer, ForeignKey("attachments.id"), nullable=True)
    reporting_theme_color = Column(String, nullable=True, default="#094E90")
    reporting_street = Column(String, nullable=True)
    reporting_city_id = Column(Integer, ForeignKey("industry_city_master.id"), nullable=True)
    reporting_state_id = Column(Integer, ForeignKey("industry_state_master.id"), nullable=True)
    reporting_country_id = Column(Integer, ForeignKey("industry_country_master.id"), nullable=True)
    reporting_pincode = Column(String, nullable=True)
    reporting_label_color = Column(String, nullable=True, default="#0f172a")
    reporting_value_color = Column(String, nullable=True, default="#212529")
    reporting_table_header_color = Column(String, nullable=True, default="#ffffff")

    # Platform accounting fields.
    debit_invoice_code = Column(String, nullable=True)
    daily_invoice_code = Column(String, nullable=True)
    browser_debit_invoice_code = Column(String, nullable=True)
    browser_public_sales_invoice_code = Column(String, nullable=True)
    vat_start_date = Column(Date, nullable=True)
    vat_payment_partner_id = Column(Integer, ForeignKey('mobile_users.id'), nullable=True)
    vat_period_type = Column(String, nullable=True, default='monthly')
    vat_filing_deadline_days = Column(Integer, nullable=True, default=20)
    default_sales_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_purchase_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_account_receivable_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_account_payable_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_account_tax_received_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_account_tax_paid_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_payment_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_inventory_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_cogs_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)


@router.post("/get-industry-list", tags=["Industry"], summary="Get Industry List")
@router.get("/get-industry-list/{id}", tags=["Industry"], include_in_schema=False)
@router.post("/get-industry-list/{id}", tags=["Industry"], include_in_schema=False)
@router.get("/get-industry-list", tags=["Industry"], include_in_schema=False)
@log_api_activity("Industry", "GetIndustryList")
@admin_login_required
async def get_industry_list(
    request: Request,
    id: Optional[int] = None,
    body: Optional[GetIndustryListRequest] = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    raw_data = getattr(request.state, "payload", None) or {}
    if not raw_data and body is not None:
        raw_data = body.model_dump(exclude_none=True)
    data = dict(raw_data)

    page = data.get("page", 1)
    limit = data.get("limit", 80)

    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    if id is not None and id > 0:
        data["user_id"] = id
    elif not data.get("user_id"):
        target_user_id = data.get("mobile_user_id") or data.get("id") or data.get("customer_id")
        if target_user_id:
            data["user_id"] = target_user_id

    data["filestore_url"] = filestore_url or ""
    res = await DatabaseHandler.execute_query("CALL public.get_industry_list($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        res_data = res["data"]
        if isinstance(res_data, dict):
            records = res_data.get("data", [])
            total_records = res_data.get("total_records", len(records))
            if limit == -1:
                paginated_records = records
                total_pages = 1
                page_size = len(records)
            else:
                paginated_records = apply_pagination_filter(records, page=page, limit=limit) if len(records) > limit else records
                total_pages = math.ceil(total_records / limit) if limit > 0 else 1
                page_size = len(paginated_records)
            response.update({
                "total_records": total_records,
                "total_pages": total_pages,
                "page_size": page_size,
                "data": paginated_records,
            })
        elif isinstance(res_data, list):
            total_records = len(res_data)
            paginated_records = apply_pagination_filter(res_data, page=page, limit=limit) if limit != -1 else res_data
            response.update({
                "total_records": total_records,
                "total_pages": 1 if limit == -1 else (math.ceil(total_records / limit) if limit > 0 else 1),
                "page_size": len(paginated_records),
                "data": paginated_records,
            })
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.get("/get-industry-form/{rec_id}", tags=["Industry"], summary="Get Industry Form")
@log_api_activity("Industry", "GetIndustryForm")
@admin_login_required
async def get_industry_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    payload = {"res_id": rec_id, "filestore_url": filestore_url or ""}
    res = await DatabaseHandler.execute_query("CALL public.get_industry_form($1)", params=[json.dumps(payload)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Record not found.")})
    return response


@router.post("/create-industry", tags=["Industry"], summary="Create Industry")
@log_api_activity("Industry", "CreateIndustry")
@admin_login_required
async def create_industry(
    request: Request,
    body: CreateIndustryRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    uploads = [
        (data.pop("document", None), "profile_id", "profile.png", "Industry profile image upload failed: %s"),
        (data.pop("reporting_logo", None), "reporting_logo_id", "reporting_logo.png", "Industry reporting logo upload failed: %s"),
        (data.pop("reporting_watermark_logo", None), "reporting_watermark_logo_id", "reporting_watermark.png", "Industry watermark upload failed: %s"),
    ]
    data.update(await _save_industry_uploads(uploads))

    res = await DatabaseHandler.execute_query("CALL public.create_industry($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/update-industry", tags=["Industry"], summary="Update Industry")
@log_api_activity("Industry", "UpdateIndustry")
@admin_login_required
async def update_industry(
    request: Request,
    body: UpdateIndustryRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    uploads = [
        (data.pop("document", None), "profile_id", "profile.png", "Industry profile image upload failed: %s"),
        (data.pop("reporting_logo", None), "reporting_logo_id", "reporting_logo.png", "Industry reporting logo upload failed: %s"),
        (data.pop("reporting_watermark_logo", None), "reporting_watermark_logo_id", "reporting_watermark.png", "Industry watermark upload failed: %s"),
    ]
    data.update(await _save_industry_uploads(uploads))

    res = await DatabaseHandler.execute_query("CALL public.update_industry($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/admin-update-industry-profile/{industry_id}", tags=["Industry"], summary="Admin Update Industry Profile Image")
@router.post("/admin-update-industry-profile", tags=["Industry"], include_in_schema=False)
@log_api_activity("Industry", "AdminUpdateProfileImage")
@admin_login_required
async def admin_update_industry_profile(
    request: Request,
    industry_id: Optional[int] = None,
    body: UpdateIndustryProfileImageRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    target_id = industry_id or data.get("industry_id")
    if not target_id:
        return {"code": 1, "status": False, "message": "industry_id is required."}

    if data.get("remove_image"):
        await DatabaseHandler.execute_query(
            "UPDATE industry SET profile_id = NULL WHERE id = $1", params=[int(target_id)], result=None
        )
        return {"code": 0, "status": True, "message": "Profile image removed successfully."}

    doc = data.get("document")
    if not doc or not doc.get("base64_data"):
        return {"code": 1, "status": False, "message": "Document image is required."}

    att_id = await save_attachment(
        base64_file=doc.get("base64_data"),
        filename=doc.get("filename", "profile.png"),
        content_type=doc.get("content_type", "image/png"),
    )
    if not att_id:
        return {"code": 1, "status": False, "message": "Failed to save profile image."}

    await DatabaseHandler.execute_query(
        "UPDATE industry SET profile_id = $1 WHERE id = $2", params=[int(att_id), int(target_id)], result=None
    )
    return {"code": 0, "status": True, "message": "Profile image updated successfully.", "profile_id": att_id}


@router.get("/delete-industry/{rec_id}", tags=["Industry"], summary="Delete Industry")
@log_api_activity("Industry", "DeleteIndustry")
@admin_login_required
async def delete_industry(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    res = await DatabaseHandler.execute_query("CALL public.delete_industry($1)", params=[json.dumps({"res_id": rec_id})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/get-industry-dropdown-list", tags=["Industry"], summary="Get Industry Dropdown List")
@router.get("/get-industry-dropdown", tags=["Industry"], include_in_schema=False)
@log_api_activity("Industry", "GetIndustryDropdownList")
@admin_login_required
async def get_industry_dropdown_list(
    request: Request,
    body: Optional[GetIndustryDropdownListRequest] = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    data = dict(getattr(request.state, "payload", None) or {})
    if not data and body is not None:
        data = body.model_dump(exclude_none=True)

    res = await DatabaseHandler.execute_query("CALL public.get_industry_dropdown_list($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/get-industry-reporting", tags=["Industry"], summary="Get Industry Reporting Config")
@log_api_activity("Industry", "GetIndustryReporting")
@admin_login_required
async def get_industry_reporting(
    request: Request,
    body: GetIndustryReportingRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    data["filestore_url"] = filestore_url or ""
    res = await DatabaseHandler.execute_query("CALL public.get_industry_reporting($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/save-industry-reporting", tags=["Industry"], summary="Save Industry Reporting Config")
@log_api_activity("Industry", "SaveIndustryReporting")
@admin_login_required
async def save_industry_reporting(
    request: Request,
    body: SaveIndustryReportingRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    uploads = [
        (data.pop("reporting_logo", None), "reporting_logo_id", "reporting_logo.png", "Industry reporting logo upload failed: %s"),
        (data.pop("reporting_watermark_logo", None), "reporting_watermark_logo_id", "reporting_watermark.png", "Industry watermark upload failed: %s"),
    ]
    data.update(await _save_industry_uploads(uploads))

    res = await DatabaseHandler.execute_query("CALL public.save_industry_reporting($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response

