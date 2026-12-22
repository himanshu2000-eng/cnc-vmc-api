from typing import Optional
from fastapi import APIRouter, Body, Request, Depends
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.attachment_service import save_attachment, delete_attachment
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig, filestore_url
from application.models.mobile_users import admin_login_required, login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.industry import (
    GetIndustryListRequest,
    GetIndustryDropdownListRequest,
    CreateIndustryRequest,
    UpdateIndustryRequest,
    UpdateIndustryProfileImageRequest,
    GetIndustryReportingRequest,
    GetClientIndustryReportingRequest,
    SaveIndustryReportingRequest,
    SaveClientIndustryReportingRequest,
    GetClientIndustryDataRequest,
    SaveClientIndustryDataRequest,
)
from sqlalchemy import Column, Float, ForeignKey, Integer, String, Time, Date, Boolean
from application import Base
import asyncio
import json
import logging
import math

error_logger = logging.getLogger("uvicorn.error")

router = APIRouter()


async def _has_industry_reporting_access(
    industry_id: int,
    user_id: Optional[int],
    active_industry_id: Optional[int],
    is_admin: bool,
) -> bool:
    result = await DatabaseHandler.execute_query(
        "CALL public.check_industry_reporting_access($1)",
        params=[json.dumps({
            "industry_id": industry_id,
            "user_id": user_id,
            "active_industry_id": active_industry_id,
            "is_admin": is_admin,
        })],
    )
    if not result.get("status"):
        raise RuntimeError(result.get("message") or "Unable to validate fuel station access.")

    procedure_data = result.get("data")
    if isinstance(procedure_data, list) and procedure_data and isinstance(procedure_data[0], dict):
        procedure_data = procedure_data[0]
    while isinstance(procedure_data, dict) and isinstance(procedure_data.get("data"), dict):
        procedure_data = procedure_data["data"]
    if not isinstance(procedure_data, dict) or procedure_data.get("status") is False:
        raise RuntimeError("Fuel station access procedure returned an invalid response.")
    return bool(procedure_data.get("access_allowed"))


async def _save_station_uploads(uploads):
    """
        Save multiple Base64 fuel station uploads concurrently and return the saved attachment IDs.

        Args:
            uploads (tuple): Items of (upload, id_field, default_filename, error_message).

        Returns:
            dict: Mapping of id_field to the saved attachment ID for every successful upload.

        Each upload is awaited in parallel through asyncio.gather, while a failed upload is
        logged with its own message and never aborts the other uploads (same behaviour as the
        previous per-upload try/except blocks).
    """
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
                content_type=upload_dict.get("content_type", "image/png")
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
    __tablename__ = 'industry'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    industry_type = Column(String(32), nullable=True, default="manufacturing")
    country_id = Column(Integer, ForeignKey("country_master.id"), nullable=True)
    email = Column(String, nullable=True)
    phone = Column(String, nullable=True)
    website = Column(String, nullable=True)
    gst_number = Column(String, nullable=True)
    vat_number = Column(String, nullable=True)
    cin_number = Column(String, nullable=True)
    pincode = Column(String, nullable=True)
    is_active = Column(Boolean, nullable=True, default=True)
    fuel_company_id = Column(Integer, ForeignKey("fuel_company.id"), nullable=True)
    debit_invoice_code = Column(String, nullable=True)
    daily_invoice_code = Column(String, nullable=True)
    browser_debit_invoice_code = Column(String, nullable=True)
    browser_public_sales_invoice_code = Column(String, nullable=True)
    day_start_time = Column(Time, nullable=True, default="06:00:00")
    street = Column(String, nullable=True)
    city_id = Column(Integer, ForeignKey("city_master.id"), nullable=True)
    state_id = Column(Integer, ForeignKey("state_master.id"), nullable=True)
    profile_id = Column(Integer, ForeignKey("attachments.id"), nullable=True)
    vat_start_date = Column(Date, nullable=True)
    vat_payment_partner_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    vat_period_type = Column(String, nullable=True, default="monthly")
    vat_filing_deadline_days = Column(Integer, nullable=True, default=20)

    # Default account configuration fields

    default_sales_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_purchase_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)

    default_account_receivable_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_account_payable_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)

    default_account_tax_received_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_account_tax_paid_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)

    default_payment_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)

    default_inventory_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_cogs_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)

    # Station Reporting & Invoicing Override Fields
    override_reporting = Column(Boolean, nullable=True, default=False)
    reporting_company_name = Column(String, nullable=True)
    reporting_phone = Column(String, nullable=True)
    reporting_email = Column(String, nullable=True)
    reporting_gst_number = Column(String, nullable=True)
    reporting_vat_number = Column(String, nullable=True)
    reporting_cin_number = Column(String, nullable=True)
    reporting_logo_id = Column(Integer, ForeignKey("attachments.id"), nullable=True)
    reporting_watermark_logo_id = Column(Integer, ForeignKey("attachments.id"), nullable=True)
    reporting_theme_color = Column(String, nullable=True, default="#063bea")
    reporting_street = Column(String, nullable=True)
    reporting_city_id = Column(Integer, ForeignKey("city_master.id"), nullable=True)
    reporting_state_id = Column(Integer, ForeignKey("state_master.id"), nullable=True)
    reporting_country_id = Column(Integer, ForeignKey("country_master.id"), nullable=True)
    reporting_pincode = Column(String, nullable=True)
    reporting_label_color = Column(String, nullable=True, default="#0f172a")
    reporting_value_color = Column(String, nullable=True, default="#212529")
    reporting_table_header_color = Column(String, nullable=True, default="#ffffff")

    # Cloakroom Workspace Mapping (1 Industry = 1 Cloakroom Workspace)
    cloakroom_workspace_id = Column(Integer, nullable=True)
    cloakroom_api_key = Column(String, nullable=True)



@router.post(
    "/get-industry-list",
    tags=["Industry"],
    summary="Get Industry List",
    description="Endpoint for retrieving a paginated list of fuel stations.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "List Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Central Industry",
                                        "fuel_company_id": 1,
                                        "fuel_company_name": "Shell",
                                        "debit_invoice_code": "DEB001",
                                        "daily_invoice_code": "DLY001",
                                        "browser_debit_invoice_code": "BRW001",
                                        "browser_public_sales_invoice_code": "BRWP001",
                                        "day_start_time": "06:00:00"
                                    }
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.get(
    "/get-industry-list/{id}",
    tags=["Industry"],
    summary="Get Industry List for Customer/User",
    include_in_schema=False
)
@router.post(
    "/get-industry-list/{id}",
    tags=["Industry"],
    summary="Get Industry List for Customer/User",
    include_in_schema=False
)
@router.get(
    "/get-industry-list",
    tags=["Industry"],
    summary="Get Industry List",
    include_in_schema=False
)
@log_api_activity("Industry", "List")
@admin_login_required
async def get_industry_list(
    request: Request,
    id: Optional[int] = None,
    body: GetIndustryListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives optional path parameter `id` or request payload containing `page`, `limit`, `column`, `search_word`, and optional `id`/`customer_id`/`mobile_user_id`.

        Authentication & Authorization:
            Checks `admin_manage_subscription` permission.

        Database Integration:
            Executes stored procedure `public.get_industry_list($1)` to fetch paginated fuel station records, filtered by user relation if ID provided.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'total_records': ..., 'data': [...] }`.
    """
    response = {"code": 0, "status": True}

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    page = body.page or 1
    limit = body.limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or {})
    target_user_id = id or getattr(body, 'id', None) or getattr(body, 'mobile_user_id', None) or getattr(body, 'customer_id', None) or getattr(body, 'user_id', None)
    if target_user_id:
        request_body['id'] = target_user_id
    request_body['image_url'] = filestore_url
    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (body.search_word or body.column or target_user_id)
    )

    cache_key = "industry_list_default_all_records" if use_cache else None

    if use_cache and cache_key:
        try:
            cached_data = await cache.get(cache_key)
            if cached_data:
                result = apply_pagination_filter(json.loads(cached_data), page, limit)
                if isinstance(result, dict):
                    response.update(result)
                return response
        except Exception:
            pass

        request_body.update({
            'page': 1,
            'limit': redis_cache_records_limit
        })

    res_db = await DatabaseHandler.execute_query("CALL public.get_industry_list($1)", params=[json.dumps(request_body or {})])
    if res_db['status']:
        res_data = res_db.get('data')
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if use_cache:
        cached_data = {
            'data': res_data.get('data', []) if isinstance(res_data, dict) else [],
            'total_records': res_data.get('total_records', 0) if isinstance(res_data, dict) else 0
        }
        if cache_key:
            try:
                await cache.set(cache_key, json.dumps(cached_data), ex=CACHE_DEFAULT_TIMEOUT)
            except Exception:
                pass
        result = apply_pagination_filter(cached_data, page, limit)
        if isinstance(result, dict):
            response.update(result)
    else:
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data

    return response


@router.get(
    "/get-industry-form/{rec_id}",
    tags=["Industry"],
    summary="Get Industry Form",
    description="Endpoint for retrieving details of a single fuel station by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Form Data Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 1,
                                    "name": "Central Industry"
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Industry", "Form")
@admin_login_required
async def get_industry_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives `rec_id` path parameter.

        Authentication & Authorization:
            Checks `admin_manage_subscription` permission.

        Database Integration:
            Executes stored procedure `public.get_industry_form($1)`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': {...} }`.
    """
    response = {"code": 0, "status": True}

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.get_industry_form($1)", params=[json.dumps({'rec_id': rec_id, 'image_url': filestore_url})])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response['data'] = res['data']
        else:
            response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    "/create-industry",
    tags=["Industry"],
    summary="Create Industry",
    description="Endpoint for creating a new fuel station record. Automatically links user if auto_assign_industry is enabled.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Fuel station created successfully!"
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Industry", "Create")
@admin_login_required
async def create_industry(
    request: Request,
    body: CreateIndustryRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    doc = data.get('document') or getattr(body, 'document', None)
    rep_logo = data.get('reporting_logo') or getattr(body, 'reporting_logo', None)

    data.update(await _save_station_uploads((
        (doc, 'profile_id', 'logo.png', "save_attachment failed in create_industry: %s"),
        (rep_logo, 'reporting_logo_id', 'station_reporting_logo.png', "save_attachment failed for station reporting_logo in create_industry: %s"),
    )))

    res = await DatabaseHandler.execute_query("CALL public.create_industry($1)", params=[json.dumps(data or {})])
    if res['status'] and isinstance(res.get('data'), dict) and res['data'].get('success'):
        response['id'] = res['data'].get('id')
        response['message'] = "Industry created successfully!"
        try:
            keys = await cache.keys("industry_*list_*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    else:
        details = res.get("data") if isinstance(res.get("data"), dict) else {}
        response.update({"code": 1, "status": False, "message": details.get("message") or "Unable to create industry."})
    return response


@router.post(
    "/update-industry",
    tags=["Industry"],
    summary="Update Industry",
    description="Endpoint for updating an existing fuel station record.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Data has been updated successfully!"
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Industry", "Update")
@admin_login_required
async def update_industry(
    request: Request,
    body: UpdateIndustryRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    doc = data.get('document') or getattr(body, 'document', None)
    rep_logo = data.get('reporting_logo') or getattr(body, 'reporting_logo', None)

    data.update(await _save_station_uploads((
        (doc, 'profile_id', 'logo.png', "save_attachment failed in update_industry: %s"),
        (rep_logo, 'reporting_logo_id', 'station_reporting_logo.png', "save_attachment failed for station reporting_logo in update_industry: %s"),
    )))

    res = await DatabaseHandler.execute_query("CALL public.update_industry($1)", params=[json.dumps(data or {})])
    if res['status']:
        response['message'] = "Data has been updated successfully!"
        try:
            keys = await cache.keys("industry_*list_*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    '/admin-update-industry-profile/{industry_id}',
    tags=["Industry"],
    summary="Update Industry Profile Image",
    description="Updates the logo/profile image attachment of a fuel station."
)
@router.post(
    '/admin-update-industry-profile',
    tags=["Industry"],
    include_in_schema=False
)
@log_api_activity("Industry", "UpdateProfileImage")
@admin_login_required
async def update_industry_profile(
    request: Request,
    industry_id: Optional[int] = None,
    body: UpdateIndustryProfileImageRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    target_id = industry_id or getattr(body, 'industry_id', None) or getattr(body, 'res_id', None) or getattr(body, 'id', None)
    if not target_id:
        payload = dict(request.state.payload or {})
        target_id = payload.get('industry_id') or payload.get('res_id') or payload.get('id')

    if not target_id:
        return {'code': 1, 'status': False, 'message': 'Fuel station ID is required.'}

    query_res = await DatabaseHandler.execute_query(
        "SELECT id, profile_id FROM industry WHERE id = $1",
        params=[target_id]
    )
    if not query_res['status'] or not query_res.get('data'):
        return {'code': 1, 'status': False, 'message': 'Fuel station record not found.'}

    db_data = query_res.get('data')
    rec_id = None
    if isinstance(db_data, list) and len(db_data) > 0:
        rec_id = db_data[0].get('profile_id')
    elif isinstance(db_data, dict):
        rec_id = db_data.get('profile_id')

    try:
        attachment_id = await save_attachment(
            base64_file=body.base64_data,
            filename=body.filename,
            content_type=body.content_type
        )
    except Exception as e:
        error_logger.error(f"save_attachment failed: {e}")
        return {'code': 1, 'status': False, 'message': f'Failed to save attachment: {str(e)}'}

    if not attachment_id:
        return {'code': 1, 'status': False, 'message': 'Failed to save attachment.'}

    update_res = await DatabaseHandler.execute_query(
        "UPDATE industry SET profile_id = $1 WHERE id = $2",
        params=[attachment_id, target_id]
    )

    if not update_res['status']:
        return {'code': 1, 'status': False, 'message': 'Failed to update fuel station profile.'}

    if rec_id:
        try:
            await delete_attachment(rec_id)
        except Exception as e:
            error_logger.error(f"Failed to delete old attachment {rec_id}: {e}")

    try:
        keys = await cache.keys("industry_*list_*")
        if keys:
            await cache.delete(*keys)
    except Exception:
        pass

    response['message'] = 'Profile image updated successfully!'
    return response


@router.get(

    "/delete-industry/{rec_id}",
    tags=["Industry"],
    summary="Delete Industry",
    description="Endpoint for deleting a fuel station record.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Record has been deleted successfully!"
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Industry", "Delete")
@admin_login_required
async def delete_industry(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives `rec_id` path parameter.

        Authentication & Authorization:
            Checks `admin_manage_subscription` permission.

        Database Integration:
            Executes stored procedure `public.delete_industry($1)`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'Record has been deleted successfully!' }`.
    """
    response = {"code": 0, "status": True}

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.delete_industry($1)", params=[json.dumps({'rec_id': rec_id})])
    if res['status']:
        if isinstance(res.get('data'), dict) and res['data'].get('success') is False:
            response.update({'code': 1, 'status': False, 'message': 'Cannot delete records because they are referenced in another table.'})
        else:
            response['message'] = "Record has been deleted successfully!"
            try:
                keys = await cache.keys("industry_*list_*")
                if keys:
                    await cache.delete(*keys)
            except Exception:
                pass
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    "/get-industry-dropdown-list",
    tags=["Industry"],
    summary="Get Industry Dropdown List",
    description="Endpoint for retrieving all fuel stations without pagination (select all at once) for dropdown select lists.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Dropdown List Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Central Industry",
                                        "fuel_company_id": 1,
                                        "fuel_company_name": "Shell",
                                        "debit_invoice_code": "DEB001",
                                        "daily_invoice_code": "DLY001",
                                        "browser_debit_invoice_code": "BRW001",
                                        "browser_public_sales_invoice_code": "BRWP001",
                                        "day_start_time": "06:00:00"
                                    }
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    "/get-industry-dropdown",
    tags=["Industry"],
    summary="Get Industry Dropdown",
    description="Endpoint for retrieving all fuel stations without pagination (select all at once) for dropdown select lists.",
    include_in_schema=False
)
@log_api_activity("Industry", "DropdownList")
@admin_login_required
async def get_industry_dropdown_list(
    request: Request,
    body: GetIndustryDropdownListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives optional search_word in `GetIndustryDropdownListRequest` body.

        Authentication & Authorization:
            Checks `admin_manage_subscription` permission.

        Database Integration:
            Executes stored procedure `public.get_industry_dropdown_list($1)` without offset/limit to select all fuel stations.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': [...] }`.

        Purpose:
            Retrieves all fuel stations simultaneously without offset/limit for dropdown selection.
    """
    response = {"code": 0, "status": True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    request_body = dict(request.state.payload or {})
    request_body['image_url'] = filestore_url
    use_cache = not body.search_word
    cache_key = "industry_dropdown_list_default_all_records" if use_cache else None

    if use_cache and cache_key:
        try:
            cached_data = await cache.get(cache_key)
            if cached_data:
                response['data'] = json.loads(cached_data)
                return response
        except Exception:
            pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_industry_dropdown_list($1)", params=[json.dumps(request_body or {})])
    if res_db['status']:
        res_data = res_db.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if use_cache and response.get('status') and cache_key:
        try:
            await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass

    return response


@router.post(
    "/get-industry-reporting",
    tags=["Industry"],
    summary="Get Industry Reporting Details",
    description="Endpoint for retrieving reporting branding and tax identifiers for a fuel station (Admin & Client)."
)
@log_api_activity("Industry", "GetReporting")
@admin_login_required
async def get_industry_reporting(
    request: Request,
    body: GetIndustryReportingRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    target_fs_id = data.get("industry_id") or getattr(body, "industry_id", None)
    if not target_fs_id:
        return {"code": 1, "status": False, "message": "industry_id is required."}

    user_info = dictionary.get("data") or {}
    user_id = user_info.get("id")
    is_admin = bool(
        user_info.get("is_super_user")
        or user_info.get("admin_manage_subscription")
        or user_info.get("admin_manage_settings")
    )
    if not is_admin:
        try:
            has_access = await _has_industry_reporting_access(
                target_fs_id,
                user_id,
                user_info.get("industry_id"),
                is_admin,
            )
        except Exception:
            error_logger.exception("Failed to validate reporting access for industry_id=%s", target_fs_id)
            return {"code": 1, "status": False, "message": "Unable to validate fuel station access."}
        if not has_access:
            return {"code": 1, "status": False, "message": "Access Denied to this fuel station."}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_industry_reporting($1)",
        params=[json.dumps({"industry_id": target_fs_id, "image_url": filestore_url})]
    )
    if res.get("status"):
        res_data = res.get("data")
        if isinstance(res_data, dict):
            if "data" in res_data and isinstance(res_data.get("data"), dict):
                response["data"] = res_data["data"]
            else:
                response["data"] = res_data
        elif isinstance(res_data, list) and len(res_data) > 0:
            first_item = res_data[0]
            if isinstance(first_item, dict) and "data" in first_item and isinstance(first_item.get("data"), dict):
                response["data"] = first_item["data"]
            else:
                response["data"] = first_item
        else:
            response["data"] = {}
        if isinstance(response.get("data"), dict):
            response["data"].pop("owner_defaults", None)
            response["data"].pop("station_custom", None)
            response["data"].pop("reporting_label_color", None)
            response["data"].pop("reporting_value_color", None)
    else:
        response.update({"code": 1, "status": False, "message": "Failed to fetch reporting details."})
    return response


@router.post(
    "/get-client-industry-reporting",
    tags=["Industry"],
    summary="Get Client Industry Reporting Details",
    description="Endpoint for retrieving reporting branding and tax identifiers for a client fuel station."
)
@log_api_activity("Industry", "GetClientReporting")
@login_required
async def get_client_industry_reporting(
    request: Request,
    body: GetClientIndustryReportingRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    user_info = dictionary.get("data") or {}
    user_id = user_info.get("id") or user_info.get("user_id")

    target_fs_id = (
        data.get("industry_id")
        or getattr(body, "industry_id", None)
        or user_info.get("industry_id")
    )
    if not target_fs_id:
        return {"code": 1, "status": False, "message": "industry_id is required."}

    is_admin = bool(
        user_info.get("is_super_user")
        or user_info.get("admin_manage_subscription")
        or user_info.get("admin_manage_settings")
    )
    if not is_admin and user_id:
        try:
            has_access = await _has_industry_reporting_access(
                target_fs_id,
                user_id,
                user_info.get("industry_id"),
                is_admin,
            )
        except Exception:
            error_logger.exception("Failed to validate client reporting access for industry_id=%s", target_fs_id)
            return {"code": 1, "status": False, "message": "Unable to validate fuel station access."}
        if not has_access:
            return {"code": 1, "status": False, "message": "Access Denied to this fuel station."}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_industry_reporting($1)",
        params=[json.dumps({"industry_id": target_fs_id, "image_url": filestore_url})]
    )
    if res.get("status"):
        res_data = res.get("data")
        if isinstance(res_data, dict):
            if "data" in res_data and isinstance(res_data.get("data"), dict):
                response["data"] = res_data["data"]
            else:
                response["data"] = res_data
        elif isinstance(res_data, list) and len(res_data) > 0:
            first_item = res_data[0]
            if isinstance(first_item, dict) and "data" in first_item and isinstance(first_item.get("data"), dict):
                response["data"] = first_item["data"]
            else:
                response["data"] = first_item
        else:
            response["data"] = {}
        if isinstance(response.get("data"), dict):
            response["data"].pop("owner_defaults", None)
            response["data"].pop("station_custom", None)
    else:
        response.update({"code": 1, "status": False, "message": "Failed to fetch reporting details."})
    return response


@router.post(
    "/save-industry-reporting",
    tags=["Industry"],
    summary="Save Industry Reporting Details",
    description="Endpoint for saving station-specific reporting branding and tax identifiers (Admin & Client)."
)
@log_api_activity("Industry", "SaveReporting")
@admin_login_required
async def save_industry_reporting(
    request: Request,
    body: SaveIndustryReportingRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    target_fs_id = data.get("industry_id") or getattr(body, "industry_id", None)
    if not target_fs_id:
        return {"code": 1, "status": False, "message": "industry_id is required."}

    user_info = dictionary.get("data") or {}
    user_id = user_info.get("id")
    is_admin = bool(
        user_info.get("is_super_user")
        or user_info.get("admin_manage_subscription")
        or user_info.get("admin_manage_settings")
    )
    if not is_admin:
        try:
            has_access = await _has_industry_reporting_access(
                target_fs_id,
                user_id,
                user_info.get("industry_id"),
                is_admin,
            )
        except Exception:
            error_logger.exception("Failed to validate reporting update access for industry_id=%s", target_fs_id)
            return {"code": 1, "status": False, "message": "Unable to validate fuel station access."}
        if not has_access:
            return {"code": 1, "status": False, "message": "Access Denied to update this fuel station."}

    rep_logo = data.get("reporting_logo") or getattr(body, "reporting_logo", None)

    data.update(await _save_station_uploads((
        (rep_logo, "reporting_logo_id", "station_reporting_logo.png", "save_attachment failed for station reporting_logo: %s"),
    )))

    res = await DatabaseHandler.execute_query(
        "CALL public.save_industry_reporting($1)",
        params=[json.dumps(data or {})]
    )
    if res.get("status"):
        response["message"] = "Reporting details saved successfully!"
        try:
            keys = await cache.keys("industry_*list_*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    else:
        response.update({"code": 1, "status": False, "message": "Failed to save reporting details."})
    return response


@router.post(
    "/save-client-industry-reporting",
    tags=["Industry"],
    summary="Save Client Industry Reporting Details",
    description="Endpoint for saving client station-specific or owner-level reporting branding and tax identifiers."
)
@log_api_activity("Industry", "SaveClientReporting")
@login_required
async def save_client_industry_reporting(
    request: Request,
    body: SaveClientIndustryReportingRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    # The watermark attachment ID is generated after upload; clients only send the image.
    user_info = dictionary.get("data") or {}
    user_id = user_info.get("id") or user_info.get("user_id")

    target_fs_id = (
        data.get("industry_id")
        or getattr(body, "industry_id", None)
        or user_info.get("industry_id")
    )
    if not target_fs_id:
        return {"code": 1, "status": False, "message": "industry_id is required."}

    data["industry_id"] = target_fs_id
    data["override_reporting"] = bool(data.get("override_reporting") if "override_reporting" in data else getattr(body, "override_reporting", False))

    is_admin = bool(
        user_info.get("is_super_user")
        or user_info.get("admin_manage_subscription")
        or user_info.get("admin_manage_settings")
    )
    if not is_admin and user_id:
        try:
            has_access = await _has_industry_reporting_access(
                target_fs_id,
                user_id,
                user_info.get("industry_id"),
                is_admin,
            )
        except Exception:
            error_logger.exception("Failed to validate client reporting update access for industry_id=%s", target_fs_id)
            return {"code": 1, "status": False, "message": "Unable to validate fuel station access."}
        if not has_access:
            return {"code": 1, "status": False, "message": "Access Denied to update this fuel station."}

    rep_logo = data.get("reporting_logo") or getattr(body, "reporting_logo", None)
    watermark_logo = data.get("reporting_watermark_logo") or getattr(body, "reporting_watermark_logo", None)

    data.update(await _save_station_uploads((
        (rep_logo, "reporting_logo_id", "station_reporting_logo.png", "save_attachment failed for client station reporting_logo: %s"),
        (watermark_logo, "reporting_watermark_logo_id", "station_reporting_watermark.png", "save_attachment failed for client station reporting watermark logo: %s"),
    )))

    res = await DatabaseHandler.execute_query(
        "CALL public.save_industry_reporting($1)",
        params=[json.dumps(data or {})]
    )
    if res.get("status"):
        response["message"] = "Reporting details saved successfully!"
        try:
            keys = await cache.keys("industry_*list_*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    else:
        response.update({"code": 1, "status": False, "message": "Failed to save reporting details."})
    return response


@router.post(
    "/get-client-industry-data",
    tags=["Industry"],
    summary="Get Client Industry Data",
    description="Endpoint for retrieving editable station details (codes, start time, address, photo, and readonly company) for the client's fuel station."
)
@log_api_activity("Industry", "GetClientData")
@login_required
async def get_client_industry_data(
    request: Request,
    body: GetClientIndustryDataRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    user_info = dictionary.get("data") or {}
    user_id = user_info.get("id") or user_info.get("user_id")

    target_fs_id = (
        data.get("industry_id")
        or getattr(body, "industry_id", None)
        or user_info.get("industry_id")
    )
    if not target_fs_id:
        return {"code": 1, "status": False, "message": "industry_id is required."}

    is_admin = bool(
        user_info.get("is_super_user")
        or user_info.get("admin_manage_subscription")
        or user_info.get("admin_manage_settings")
    )
    if not is_admin and user_id:
        try:
            has_access = await _has_industry_reporting_access(
                target_fs_id,
                user_id,
                user_info.get("industry_id"),
                is_admin,
            )
        except Exception:
            error_logger.exception("Failed to validate client station access for industry_id=%s", target_fs_id)
            return {"code": 1, "status": False, "message": "Unable to validate fuel station access."}
        if not has_access:
            return {"code": 1, "status": False, "message": "Access Denied to this fuel station."}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_industry_data($1)",
        params=[json.dumps({"industry_id": target_fs_id, "image_url": filestore_url})]
    )
    if res.get("status"):
        res_data = res.get("data")
        if isinstance(res_data, dict):
            if "data" in res_data and isinstance(res_data.get("data"), dict):
                response["data"] = res_data["data"]
            else:
                response["data"] = res_data
        elif isinstance(res_data, list) and len(res_data) > 0:
            first_item = res_data[0]
            if isinstance(first_item, dict) and "data" in first_item and isinstance(first_item.get("data"), dict):
                response["data"] = first_item["data"]
            else:
                response["data"] = first_item
        else:
            response["data"] = {}
    else:
        response.update({"code": 1, "status": False, "message": res.get("message") or "Failed to fetch fuel station details."})
    return response


@router.post(
    "/save-client-industry-data",
    tags=["Industry"],
    summary="Save Client Industry Data",
    description="Endpoint for updating editable station details (name, invoice codes, start time, address, photo) for the client's fuel station. Fuel company cannot be edited."
)
@log_api_activity("Industry", "SaveClientData")
@login_required
async def save_client_industry_data(
    request: Request,
    body: SaveClientIndustryDataRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    data.pop("fuel_company_id", None)

    user_info = dictionary.get("data") or {}
    user_id = user_info.get("id") or user_info.get("user_id")

    target_fs_id = (
        data.get("industry_id")
        or getattr(body, "industry_id", None)
        or user_info.get("industry_id")
    )
    if not target_fs_id:
        return {"code": 1, "status": False, "message": "industry_id is required."}

    data["industry_id"] = target_fs_id

    is_admin = bool(
        user_info.get("is_super_user")
        or user_info.get("admin_manage_subscription")
        or user_info.get("admin_manage_settings")
    )
    if not is_admin and user_id:
        try:
            has_access = await _has_industry_reporting_access(
                target_fs_id,
                user_id,
                user_info.get("industry_id"),
                is_admin,
            )
        except Exception:
            error_logger.exception("Failed to validate client station update access for industry_id=%s", target_fs_id)
            return {"code": 1, "status": False, "message": "Unable to validate fuel station access."}
        if not has_access:
            return {"code": 1, "status": False, "message": "Access Denied to update this fuel station."}

    doc = data.get("document") or getattr(body, "document", None)

    data.update(await _save_station_uploads((
        (doc, "profile_id", "logo.png", "save_attachment failed in save_client_industry_data: %s"),
    )))

    res = await DatabaseHandler.execute_query(
        "CALL public.save_client_industry_data($1)",
        params=[json.dumps(data or {})]
    )
    if res.get("status"):
        response["message"] = "Fuel station details saved successfully!"
        try:
            keys = await cache.keys("industry_*list_*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    else:
        response.update({"code": 1, "status": False, "message": res.get("message") or "Failed to save fuel station details."})
    return response


def calculate_rho15(rho_obs, t_obs):
    """
    ASTM D1250-80 / API MPMS 11.1 – Table 53B
    Generalized Products – Density correction to 15 °C
    Includes soft-glass hydrometer correction + density-band coefficients.
    """
    if t_obs == 15.0:
        return round(rho_obs, 1)

    # Soft-glass hydrometer correction (base 15 °C)
    dt = t_obs - 15.0
    HYC = 1.0 - 0.000023 * dt - 0.00000002 * (dt ** 2)
    rho_true = rho_obs * HYC

    # Iterate to find ρ15
    rho15 = rho_true
    for _ in range(30):
        # Density-band specific coefficients for Generalized Products
        if rho15 < 770.0:          # Gasoline
            K0, K1, K2 = 346.4228, 0.4388, 0.0
        elif rho15 < 788.0:        # Transition
            K0, K1, K2 = 2680.3206, 0.0, -0.00336312
        elif rho15 < 839.0:        # Jet fuels
            K0, K1, K2 = 594.5418, 0.0, 0.0
        else:                      # Fuel oils
            K0, K1, K2 = 186.9696, 0.4862, 0.0

        alpha15 = K0 / (rho15 ** 2) + K1 / rho15 + K2
        vcf = math.exp(-alpha15 * dt * (1.0 + 0.8 * alpha15 * dt))
        rho15_new = rho_true / vcf

        if abs(rho15_new - rho15) < 1e-8:
            rho15 = rho15_new
            break
        rho15 = rho15_new

    return round(rho15, 1)
