import asyncio

from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Column, Integer, String, Boolean, Float, ForeignKey
from application import Base
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from services.attachment_service import save_attachment
from application.schemas.request.settings import (
    UpdateSettingsFormRequest,
    EditAccountSettingsRequest,
    SaveAdminReportingRequest,
)
from application.models.mobile_users import admin_login_required, get_auth_dictionary
from config import filestore_url
from typing import Optional
import datetime
import json
import logging

router = APIRouter()
error_logger = logging.getLogger("uvicorn.error")

class settings(Base):
    __tablename__ = 'settings'

    id = Column(Integer, primary_key=True)

    # General settings fields
    name = Column(String(255), nullable=True)
    logo_url = Column(String(500), nullable=True)
    email = Column(String(255), nullable=True)
    tagline = Column(String(255), nullable=True)

    # Outgoing Mail Server Fields
    username = Column(String(255), nullable=True)
    password = Column(String(255), nullable=True)
    server = Column(String(255), nullable=True)
    default_sender = Column(String(255), nullable=True)
    port = Column(Integer, nullable=True)
    use_tls = Column(Boolean, nullable=True)
    use_ssl = Column(Boolean, nullable=True)

    default_sales_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_purchase_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_account_receivable_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_account_payable_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_account_tax_received_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_account_tax_paid_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_payment_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_inventory_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_cogs_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)


    # Admin-side reporting and document branding fields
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


async def fetch_smtp_details():
    """
        Input Handling:
            Receives request payload or path/query parameters.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required).

        Database Integration:
            Invokes stored procedure `CALL public.fetch_smtp_details($1)`.

        Response:
            Returns code=0, status=True, and result payload.

        Purpose:
            Executes fetch smtp details logic for Settings.
    """
    data = {}
    res = await DatabaseHandler.execute_query("CALL public.get_outgoing_mail_server_parameters($1)", params=[json.dumps(data or {})])
    res = res['data'][0]
    return {
        'MAIL_SERVER': res['server'],
        'MAIL_PORT': res['port'],
        'MAIL_USE_TLS': res['use_tls'],
        'MAIL_USE_SSL': res['use_ssl'],
        'MAIL_USERNAME': res['username'],
        'MAIL_PASSWORD': res['password'],
        'MAIL_DEFAULT_SENDER': res['default_sender']
    }


async def get_email_header_footer_data():
    """
        Input Handling:
            Receives request payload or path/query parameters.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required).

        Database Integration:
            Invokes stored procedure `CALL public.get_email_header_footer_data($1)`.

        Response:
            Returns code=0, status=True, and result payload.

        Purpose:
            Executes get email header footer data logic for Settings.
    """
    res = await DatabaseHandler.execute_query("CALL public.get_email_context($1)", params=[json.dumps({})])
    res = res['data']
    current_year = datetime.datetime.now().year
    company_info = {
        'img_src': res['logo_url'],
        'company_name': res['name'],
        'tagline': res['tagline'],
        'contact_email': res['email'],
        'current_year': current_year
    }
    return company_info


@router.get('/get-general-settings',
             tags=["Settings"],
             summary="Get General Settings",
             description="Retrieve the general settings configured for the specified setting.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "General settings retrieved successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "data": {
                                             "name": "Nexora ERP",
                                             "logo_url": "https://example.com/uploads/logo.png",
                                             "email": "support@fserp.com",
                                             "tagline": ""
                                         }
                                     }
                                 },
                                 "failure": {
                                     "summary": "Failed to retrieve general settings",
                                     "value": {
                                         "code": 1,
                                         "status": False,
                                         "message": "Failed to retrieve general settings."
                                     }
                                 }
                             }
                         }
                     }
                 }
             })
@log_api_activity("Settings", "general")
@admin_login_required
async def get_general_settings(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Accepts optional `setting_id` from the request payload to retrieve the
            corresponding general settings.

        Permission Validation:
            Validates the request using the auth token and ensures the user has
            permission to read settings.

        Database Integration:
            Calls the stored procedure `public.get_general_settings($1)` to fetch the
            configured general settings.

        Response:
            Returns the general settings, including organization details,
            contact information, session timeout, interest rates, and grace
            period.
            Returns an error response if no settings are found.

        Purpose:
            Provides the general system configuration required for administrative
            management and application settings.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_settings'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.get_general_settings($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Failed to retrieve general settings.')
        })

    return response


@router.get(
    "/get-admin-reporting",
    tags=["Settings"],
    summary="Get Admin Reporting Configuration",
    description="Retrieves the global admin reporting branding and tax configuration.",
)
@log_api_activity("Settings", "GetAdminReporting")
@admin_login_required
async def get_admin_reporting(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_info = dictionary.get("data") or dictionary
    if not user_info.get("admin_manage_settings"):
        return {"code": 1, "status": False, "message": "Access denied."}

    result = await DatabaseHandler.execute_query(
        "CALL public.get_admin_reporting($1)",
        params=[json.dumps({"image_url": filestore_url})],
    )
    if not result.get("status"):
        return {"code": 1, "status": False, "message": result.get("message") or "Failed to fetch admin reporting settings."}

    reporting_data = result.get("data")
    while isinstance(reporting_data, dict) and isinstance(reporting_data.get("data"), dict):
        reporting_data = reporting_data["data"]
    if not isinstance(reporting_data, dict) or reporting_data.get("status") is False:
        return {"code": 1, "status": False, "message": "Admin reporting settings not found."}

    return {"code": 0, "status": True, "data": reporting_data}


@router.post(
    "/save-admin-reporting",
    tags=["Settings"],
    summary="Save Admin Reporting Configuration",
    description="Saves the global admin reporting branding and tax configuration.",
)
@log_api_activity("Settings", "SaveAdminReporting")
@admin_login_required
async def save_admin_reporting(
    request: Request,
    body: SaveAdminReportingRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_info = dictionary.get("data") or dictionary
    if not user_info.get("admin_manage_settings"):
        return {"code": 1, "status": False, "message": "Access denied."}

    data = dict(request.state.payload or {})
    uploads = (
        ("reporting_logo", "reporting_logo_id", "admin_reporting_logo.png"),
        ("reporting_watermark_logo", "reporting_watermark_logo_id", "admin_reporting_watermark.png"),
    )

    pending_uploads = []
    for upload_field, id_field, default_filename in uploads:
        upload = data.get(upload_field) or getattr(body, upload_field, None)
        if not upload:
            continue
        upload_data = upload if isinstance(upload, dict) else (
            upload.model_dump() if hasattr(upload, "model_dump") else getattr(upload, "__dict__", {})
        )
        if not isinstance(upload_data, dict) or not upload_data.get("base64_data"):
            continue
        pending_uploads.append((upload_field, id_field, default_filename, upload_data))

    # Upload both reporting images concurrently; keep the original per-field error handling.
    attachment_results = await asyncio.gather(
        *(
            save_attachment(
                base64_file=upload_data.get("base64_data"),
                filename=upload_data.get("filename") or default_filename,
                content_type=upload_data.get("content_type") or "image/png",
            )
            for upload_field, id_field, default_filename, upload_data in pending_uploads
        ),
        return_exceptions=True,
    )

    for (upload_field, id_field, default_filename, upload_data), attachment_result in zip(pending_uploads, attachment_results):
        if isinstance(attachment_result, Exception):
            error_logger.error("Failed to save admin reporting attachment: %s", upload_field, exc_info=attachment_result)
            return {"code": 1, "status": False, "message": f"Failed to save {upload_field.replace('_', ' ')}."}
        if attachment_result:
            data[id_field] = attachment_result

    result = await DatabaseHandler.execute_query(
        "CALL public.save_admin_reporting($1)",
        params=[json.dumps(data or {})],
    )
    if not result.get("status"):
        return {"code": 1, "status": False, "message": result.get("message") or "Failed to save admin reporting settings."}

    procedure_data = result.get("data")
    while isinstance(procedure_data, dict) and isinstance(procedure_data.get("data"), dict):
        procedure_data = procedure_data["data"]
    if isinstance(procedure_data, dict) and procedure_data.get("status") is False:
        return procedure_data

    return {
        "code": 0,
        "status": True,
        "message": "Admin reporting settings saved successfully.",
    }


@router.get('/get-mail-server-settings',
             tags=["Settings"],
             summary="Get Mail Server Settings",
             description="Retrieve the configured mail server settings and available outgoing mail servers for the specified setting.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Mail server settings retrieved successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "mail_servers": [
                                             {
                                                 "id": 1,
                                                 "name": "Outlook"
                                             }
                                         ],
                                         "record": {
                                             "username": "admin@example.com",
                                             "password": "********",
                                             "server": "smtp.example.com",
                                             "default_sender": "admin@example.com",
                                             "port": 587,
                                             "use_tls": True,
                                             "use_ssl": False
                                         }
                                     }
                                 },
                                 "failure": {
                                     "summary": "Failed to retrieve mail server settings",
                                     "value": {
                                         "code": 1,
                                         "status": False,
                                         "message": "Failed to retrieve mail server settings."
                                     }
                                 }
                             }
                         }
                     }
                 }
             })
@log_api_activity("Settings", "mail_server")
@admin_login_required
async def get_mail_server_settings(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Accepts optional `setting_id` from the request payload to retrieve the
            corresponding mail server settings.

        Permission Validation:
            Validates the request using the auth token and ensures the user has
            permission to read settings.

        Database Integration:
            Calls the stored procedure `public.get_mail_server_settings($1)` to fetch the
            configured mail server settings and available servers.

        Response:
            Returns mail server configuration records and available mail server list.

        Purpose:
            Provides mail server configuration required for administrative management.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_settings'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.get_mail_server_settings($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Failed to retrieve mail server settings.')
        })

    return response


@router.post('/update-settings-form',
             tags=["Settings"],
             summary="Update Settings Form",
             description="Update the general, mail server, integration, and crypto settings for the specified settings record.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Settings updated successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "Data has been updated successfully!"
                                     }
                                 },
                                 "failure": {
                                     "summary": "Failed to update settings",
                                     "value": {
                                         "code": 1,
                                         "status": False,
                                         "message": "Failed to update settings."
                                     }
                                 }
                             }
                         }
                     }
                 }
             })
@log_api_activity("Settings", "update")
@admin_login_required
async def update_settings_form(
    request: Request,
    body: UpdateSettingsFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Accepts settings data from the request payload and updates the
            specified settings record.

        Permission Validation:
            Validates the request using the auth token and ensures the user has
            permission to update settings.

        Database Integration:
            Calls the stored procedure `public.update_settings_form($1)` to update the
            general and mail server settings.

        Response:
            Returns a success message when the settings are updated successfully.
            Returns an error response if the update operation fails.

        Purpose:
            Updates system settings required for general configuration and mail server.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_settings'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.update_settings_form($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    elif res.get('status'):
        response['message'] = 'Data has been updated successfully!'
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Failed to update settings.')
        })

    return response


# ==========================================================
# ACCOUNT SETTINGS APIs (ADMIN)
# ==========================================================

@router.get(
    '/get-account-settings',
    tags=["Settings"],
    summary="Get Account Settings",
    description="Retrieves system default account settings for Admin."
)
@log_api_activity("Settings", "GetAccountSettings")
@admin_login_required
async def get_account_settings(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Retrieves system-wide default account settings for Admin.

        Permission Validation:
            Validates admin token via @admin_login_required and checks 'admin_manage_settings'.

        Database Integration:
            Calls the stored procedure `public.get_account_settings($1)`.

        Response:
            Returns default account IDs, names, and codes for sales, purchase, receivable, payable, and taxes.

        Purpose:
            Provides default account settings configuration for Admin.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_settings'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_settings($1)",
        params=[json.dumps({})]
    )

    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})

    return response


@router.post(
    '/edit-account-settings',
    tags=["Settings"],
    summary="Edit Account Settings",
    description="Updates system default account settings for Admin."
)
@log_api_activity("Settings", "EditAccountSettings")
@admin_login_required
async def edit_account_settings(
    request: Request,
    body: EditAccountSettingsRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Accepts default account IDs in the request body.

        Permission Validation:
            Validates admin token via @admin_login_required and checks 'admin_manage_settings'.

        Database Integration:
            Calls the stored procedure `public.edit_account_settings($1)`.

        Response:
            Returns success or failure status and message.

        Purpose:
            Updates system-wide default account settings for Admin.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_settings'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    data = dict(request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {})

    res = await DatabaseHandler.execute_query(
        "CALL public.edit_account_settings($1)",
        params=[json.dumps(data)]
    )

    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })

    return response
