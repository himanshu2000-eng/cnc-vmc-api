from fastapi import APIRouter, Body, Request, Depends, Response
from sqlalchemy import Boolean, Column, DateTime, ForeignKey, Index, Integer, String, Text
from sqlalchemy.sql import func
from html.parser import HTMLParser
from io import BytesIO
from decimal import Decimal
import base64
import datetime
import html
import json
import logging
import re
from typing import Optional
from xhtml2pdf import pisa

from application import Base
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from application.models.account_move import AccountMovePdfService as InvoicePdfService
from services.cloakroom_service import (
    get_cloakroom_workspace_session,
    send_cloakroom_direct_message,
)
from services.mail_service import EmailHandler
from application.models.mobile_users import (
    login_required,
    admin_login_required,
    get_auth_dictionary,
    _overdue_statement_adjustment_eligibility,
)
from application.schemas.request.email_template import (
    GetAdminEmailTemplateRequest,
    GetClientEmailTemplateRequest,
    GetInvoiceReminderTemplateRequest,
    GetInvoiceReminderTemplatesRequest,
    SaveAdminEmailTemplateRequest,
    SaveInvoiceReminderTemplateRequest,
    DeleteInvoiceReminderTemplateRequest,
    GetPreparedEmailRequest,
    GetPreparedPaymentEmailRequest,
    SaveOwnerDefaultEmailTemplateRequest,
    PreviewEmailReportRequest,
    SendPreparedEmailRequest,
    SendPreparedPaymentEmailRequest,
    SendClientOverdueStatementEmailRequest,
    SendPreparedMessageRequest,
    SendPreparedPaymentMessageRequest,
)

error_logger = logging.getLogger("uvicorn.error")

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
    # Invoice reminder templates (type = 'invoice_reminder') reuse this table.
    reminder_direction = Column(String(10), nullable=True)
    days_offset = Column(Integer, nullable=True)
    user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    is_active = Column(Boolean, default=True, nullable=False)
    created_at = Column(DateTime(timezone=True), server_default=func.now(), nullable=False)
    updated_at = Column(DateTime(timezone=True), server_default=func.now(), onupdate=func.now(), nullable=False)


# =====================================================================
# ADMIN MASTER TEMPLATE ENDPOINTS (Invoice, Bill, or Payment)
# =====================================================================

@router.post(
    "/get-admin-email-template",
    tags=["Email Templates"],
    summary="Get Admin Email Template",
    description="Loads the global master template for the requested invoice, bill, or payment type and admin/client template scope.",
)
@log_api_activity("EmailTemplate", "GetAdminTemplate")
@admin_login_required
async def get_admin_email_template(
    request: Request,
    body: GetAdminEmailTemplateRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Fetches the scoped system template for 'invoice', 'bill', or 'payment' and its available variable definitions.
    """
    response = {"code": 0, "status": True}
    if not (
        dictionary["data"].get("is_super_user")
        or dictionary["data"].get("admin_manage_master_data")
        or dictionary["data"].get("admin_manage_settings")
    ):
        return {"code": 1, "message": "Access Denied.", "status": False}

    data = dict(request.state.payload or {})
    data.update({
        "type": body.type,
        "template_scope": body.template_scope or "admin",
        "move_id": body.move_id,
    })
    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_email_template($1)",
        params=[json.dumps(data)],
    )

    if res.get("status"):
        if isinstance(res.get("data"), dict):
            response.update(res["data"])
        elif isinstance(res.get("data"), list) and len(res["data"]) > 0:
            response.update(res["data"][0])
        template_type = (body.type or "").strip().lower()
        template_scope = (body.template_scope or "admin").strip().lower()
        prepared_template = response.get("data")
        if template_scope == "admin" and isinstance(prepared_template, dict):
            variables = prepared_template.get("available_variables")
            if isinstance(variables, list):
                # Admin invoice templates may use station name, but city is
                # not exposed; bills and payments expose neither station field.
                excluded_keys = {"industry_city"}
                if template_type in {"bill", "payment"}:
                    excluded_keys.add("industry_name")
                prepared_template["available_variables"] = [
                    variable
                    for variable in variables
                    if not isinstance(variable, dict) or variable.get("key") not in excluded_keys
                ]
    else:
        response.update({"code": 1, "message": "Failed to retrieve email template.", "status": False})
    return response


@router.post(
    "/save-admin-email-template",
    tags=["Email Templates"],
    summary="Save Admin Email Template",
    description="Saves or updates the global master template for 'invoice', 'bill', or 'payment' in the requested template scope.",
)
@log_api_activity("EmailTemplate", "SaveAdminTemplate")
@admin_login_required
async def save_admin_email_template(
    request: Request,
    body: SaveAdminEmailTemplateRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Upserts the global system master template for 'invoice', 'bill', or 'payment' in the requested template scope ('admin' or 'client').
    """
    response = {"code": 0, "status": True}
    if not (
        dictionary["data"].get("is_super_user")
        or dictionary["data"].get("admin_manage_master_data")
        or dictionary["data"].get("admin_manage_settings")
    ):
        return {"code": 1, "message": "Access Denied.", "status": False}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query(
        "CALL public.save_admin_email_template($1)",
        params=[json.dumps(data)],
    )

    if res.get("status"):
        if isinstance(res.get("data"), dict):
            response.update(res["data"])
        else:
            response["message"] = "Email template saved successfully."
    else:
        response.update({"code": 1, "message": "Failed to save email template.", "status": False})
    return response


# =====================================================================
# INVOICE REMINDER TEMPLATE ENDPOINTS (multiple templates per scope)
# =====================================================================

@router.post(
    "/get-invoice-reminder-templates",
    tags=["Email Templates"],
    summary="Get Invoice Reminder Templates",
    description="Lists every active invoice reminder template for the requested admin or client scope, ordered by day offset.",
)
@log_api_activity("EmailTemplate", "GetInvoiceReminderTemplates")
@login_required
async def get_invoice_reminder_templates(
    request: Request,
    body: GetInvoiceReminderTemplatesRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Input Handling:
        Receives `template_scope` ('admin' or 'client').

    Authentication & Authorization:
        Requires an authenticated user. Client scope is isolated per industry owner via
        `industry_id`; admin scope additionally requires master-data or settings permission.

    Database Integration:
        Invokes stored procedure `CALL public.get_invoice_reminder_templates($1)`.

    Response Handling:
        Returns `data.templates` and `data.available_variables`, or an error message.

    Purpose:
        Backs the Invoice Reminders list view on the Email Templates page.
    """
    response = {"code": 0, "status": True}
    template_scope = body.template_scope or "admin"
    is_privileged = bool(
        dictionary["data"].get("is_super_user")
        or dictionary["data"].get("admin_manage_master_data")
        or dictionary["data"].get("admin_manage_settings")
    )
    if template_scope == "admin" and not is_privileged:
        return {"code": 1, "message": "Access Denied.", "status": False}

    # Client users are isolated per industry owner; never trust a caller station.
    # Privileged admins may omit industry_id to manage the global client defaults
    # shown in the admin panel's "Client Templates" tab.
    session_fs_id = dictionary["data"].get("industry_id")
    fs_id = body.industry_id if is_privileged else session_fs_id
    if template_scope == "client" and not fs_id and not is_privileged:
        return {
            "code": 1,
            "message": "Fuel station is required for client reminder templates.",
            "status": False,
        }

    data = dict(request.state.payload or {})
    data.update({"template_scope": template_scope, "industry_id": fs_id})
    res = await DatabaseHandler.execute_query(
        "CALL public.get_invoice_reminder_templates($1)",
        params=[json.dumps(data)],
    )

    if res.get("status") and isinstance(res.get("data"), dict):
        response.update(res["data"])
    else:
        response.update({"code": 1, "message": "Failed to retrieve invoice reminder templates.", "status": False})
    return response


@router.post(
    "/get-invoice-reminder-template",
    tags=["Email Templates"],
    summary="Get Invoice Reminder Template",
    description="Loads one invoice reminder template for the requested admin or client scope so it can be edited.",
)
@log_api_activity("EmailTemplate", "GetInvoiceReminderTemplate")
@login_required
async def get_invoice_reminder_template(
    request: Request,
    body: GetInvoiceReminderTemplateRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Input Handling:
        Receives the reminder `id` and `template_scope`.

    Authentication & Authorization:
        Requires an authenticated user. Client scope is isolated per industry owner via
        `industry_id`; admin scope additionally requires master-data or settings permission.

    Database Integration:
        Invokes stored procedure `CALL public.get_invoice_reminder_template($1)`.

    Response Handling:
        Returns the template plus `available_variables`, or an error message.

    Purpose:
        Backs the edit view of an invoice reminder template.
    """
    response = {"code": 0, "status": True}
    template_scope = body.template_scope or "admin"
    is_privileged = bool(
        dictionary["data"].get("is_super_user")
        or dictionary["data"].get("admin_manage_master_data")
        or dictionary["data"].get("admin_manage_settings")
    )
    if template_scope == "admin" and not is_privileged:
        return {"code": 1, "message": "Access Denied.", "status": False}

    # Client users are isolated per industry owner; never trust a caller station.
    # Privileged admins may omit industry_id to manage the global client defaults
    # shown in the admin panel's "Client Templates" tab.
    session_fs_id = dictionary["data"].get("industry_id")
    fs_id = body.industry_id if is_privileged else session_fs_id
    if template_scope == "client" and not fs_id and not is_privileged:
        return {
            "code": 1,
            "message": "Fuel station is required for client reminder templates.",
            "status": False,
        }

    data = dict(request.state.payload or {})
    data.update({
        "id": body.id,
        "template_scope": template_scope,
        "industry_id": fs_id,
    })
    res = await DatabaseHandler.execute_query(
        "CALL public.get_invoice_reminder_template($1)",
        params=[json.dumps(data)],
    )

    if res.get("status") and isinstance(res.get("data"), dict):
        response.update(res["data"])
    else:
        response.update({"code": 1, "message": "Failed to retrieve invoice reminder template.", "status": False})
    return response


@router.post(
    "/save-invoice-reminder-template",
    tags=["Email Templates"],
    summary="Save Invoice Reminder Template",
    description="Creates or updates an invoice reminder template (day offset + direction + subject/body) for the requested scope.",
)
@log_api_activity("EmailTemplate", "SaveInvoiceReminderTemplate")
@login_required
async def save_invoice_reminder_template(
    request: Request,
    body: SaveInvoiceReminderTemplateRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Input Handling:
        Receives `id` (optional), `template_scope`, `reminder_direction`, `days_offset`, `subject`, `body_html` and `attach_pdf`.

    Authentication & Authorization:
        Requires an authenticated user. Client scope is isolated per industry owner via
        `industry_id`; admin scope additionally requires master-data or settings permission.

    Database Integration:
        Invokes stored procedure `CALL public.save_invoice_reminder_template($1)`.

    Response Handling:
        Returns the saved template id and message, or an error message.

    Purpose:
        Creates the many day-based reminder templates used for invoice follow-ups.
    """
    response = {"code": 0, "status": True}
    template_scope = body.template_scope or "admin"
    is_privileged = bool(
        dictionary["data"].get("is_super_user")
        or dictionary["data"].get("admin_manage_master_data")
        or dictionary["data"].get("admin_manage_settings")
    )
    if template_scope == "admin" and not is_privileged:
        return {"code": 1, "message": "Access Denied.", "status": False}

    # Client users are isolated per industry owner; never trust a caller station.
    # Privileged admins may omit industry_id to manage the global client defaults
    # shown in the admin panel's "Client Templates" tab.
    session_fs_id = dictionary["data"].get("industry_id")
    fs_id = body.industry_id if is_privileged else session_fs_id
    if template_scope == "client" and not fs_id and not is_privileged:
        return {
            "code": 1,
            "message": "Fuel station is required for client reminder templates.",
            "status": False,
        }

    if not (body.send_email or body.send_cloakroom):
        return {
            "code": 1,
            "message": "At least one delivery channel must be enabled: send_email or send_cloakroom.",
            "status": False,
        }

    data = dict(request.state.payload or {})
    data.update({
        "id": body.id,
        "template_scope": template_scope,
        "industry_id": fs_id,
        "reminder_direction": body.reminder_direction,
        "days_offset": body.days_offset,
        "subject": body.subject,
        "body_html": body.body_html,
        "attach_pdf": body.attach_pdf,
        "send_email": bool(body.send_email),
        "send_cloakroom": bool(body.send_cloakroom),
        "is_active": bool(body.is_active) if body.is_active is not None else True,
    })
    res = await DatabaseHandler.execute_query(
        "CALL public.save_invoice_reminder_template($1)",
        params=[json.dumps(data)],
    )

    if res.get("status"):
        if isinstance(res.get("data"), dict):
            response.update(res["data"])
        else:
            response["message"] = "Invoice reminder template saved successfully."
    else:
        response.update({"code": 1, "message": "Failed to save invoice reminder template.", "status": False})
    return response


@router.post(
    "/delete-invoice-reminder-template",
    tags=["Email Templates"],
    summary="Delete Invoice Reminder Template",
    description="Deactivates one invoice reminder template so it no longer appears or fires for the requested scope.",
)
@log_api_activity("EmailTemplate", "DeleteInvoiceReminderTemplate")
@login_required
async def delete_invoice_reminder_template(
    request: Request,
    body: DeleteInvoiceReminderTemplateRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Input Handling:
        Receives the reminder `id` and `template_scope`.

    Authentication & Authorization:
        Requires an authenticated user. Client scope is isolated per industry owner via
        `industry_id`; admin scope additionally requires master-data or settings permission.

    Database Integration:
        Invokes stored procedure `CALL public.delete_invoice_reminder_template($1)`.

    Response Handling:
        Returns a success message, or an error message.

    Purpose:
        Removes a reminder template from the Invoice Reminders list.
    """
    response = {"code": 0, "status": True}
    template_scope = body.template_scope or "admin"
    is_privileged = bool(
        dictionary["data"].get("is_super_user")
        or dictionary["data"].get("admin_manage_master_data")
        or dictionary["data"].get("admin_manage_settings")
    )
    if template_scope == "admin" and not is_privileged:
        return {"code": 1, "message": "Access Denied.", "status": False}

    # Client users are isolated per industry owner; never trust a caller station.
    # Privileged admins may omit industry_id to manage the global client defaults
    # shown in the admin panel's "Client Templates" tab.
    session_fs_id = dictionary["data"].get("industry_id")
    fs_id = body.industry_id if is_privileged else session_fs_id
    if template_scope == "client" and not fs_id and not is_privileged:
        return {
            "code": 1,
            "message": "Fuel station is required for client reminder templates.",
            "status": False,
        }

    data = dict(request.state.payload or {})
    data.update({
        "id": body.id,
        "template_scope": template_scope,
        "industry_id": fs_id,
    })
    res = await DatabaseHandler.execute_query(
        "CALL public.delete_invoice_reminder_template($1)",
        params=[json.dumps(data)],
    )

    if res.get("status"):
        if isinstance(res.get("data"), dict):
            response.update(res["data"])
        else:
            response["message"] = "Invoice reminder template deleted successfully."
    else:
        response.update({"code": 1, "message": "Failed to delete invoice reminder template.", "status": False})
    return response


# =====================================================================
# CLIENT EMAIL ENDPOINTS (Invoice or Bill)
# =====================================================================

@router.post(
    "/get-client-email-template",
    tags=["Email Templates"],
    summary="Get Client Email Template",
    description="Loads the client's customized template if present, otherwise the client-scoped global fallback template.",
)
@log_api_activity("EmailTemplate", "GetClientTemplate")
@login_required
async def get_client_email_template(
    request: Request,
    body: GetClientEmailTemplateRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Fetches the client's customized template (or client-scoped global fallback) and available variable definitions.
    """
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    fs_id = data.get("industry_id") or getattr(body, "industry_id", None) or dictionary["data"].get("industry_id")
    data["industry_id"] = fs_id

    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_email_template($1)",
        params=[json.dumps(data)],
    )

    if res.get("status"):
        if isinstance(res.get("data"), dict):
            response.update(res["data"])
        elif isinstance(res.get("data"), list) and len(res["data"]) > 0:
            response.update(res["data"][0])
    else:
        response.update({"code": 1, "message": "Failed to retrieve client email template.", "status": False})
    return response


@router.post(
    "/get-prepared-email",
    tags=["Email Templates"],
    summary="Get Prepared Email for Move",
    description="Loads the email template (owner default, system default, or a selected invoice overdue reminder) and resolves all live variables for a given invoice or bill.",
)
@log_api_activity("EmailTemplate", "GetPreparedEmail")
@login_required
async def get_prepared_email(
    request: Request,
    body: GetPreparedEmailRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Loads template with live variables for a given move_id.
    - If force_system_default=False: Loads the owner's custom template if present, else falls back to system master.
    - If force_system_default=True: Directly loads the baseline system master template with live values (used by 'Load Default Template' button).
    - If reminder_template_id is provided: Renders that invoice overdue reminder template (owner/client or admin scope)
      for this invoice instead of the default invoice template, so the user can review, override, and send it manually.
    """
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    if getattr(body, "reminder_template_id", None):
        data["reminder_template_id"] = body.reminder_template_id
    fs_id = data.get("industry_id") or getattr(body, "industry_id", None) or dictionary["data"].get("industry_id")
    if not fs_id and data.get("move_id"):
        try:
            mv_res = await DatabaseHandler.execute_query(
                "SELECT industry_id FROM public.account_move WHERE id = $1 LIMIT 1;",
                params=[data["move_id"]]
            )
            raw_id = _extract_string_val(mv_res)
            if raw_id:
                fs_id = int(raw_id)
        except Exception as ex:
            error_logger.warning("Error fetching industry_id from account_move: %s", str(ex))
    data["industry_id"] = fs_id

    res = await DatabaseHandler.execute_query(
        "CALL public.get_prepared_invoice_bill_email($1)",
        params=[json.dumps(data)],
    )

    if res.get("status"):
        if isinstance(res.get("data"), dict):
            response.update(res["data"])
        elif isinstance(res.get("data"), list) and len(res["data"]) > 0:
            response.update(res["data"][0])

        # Attach true station owner email for Reply-To
        if isinstance(response.get("data"), dict) and fs_id:
            owner_email = await _resolve_station_owner_email(fs_id, dictionary["data"].get("email"))
            response["data"]["reply_to_email"] = owner_email

            st_name = (dictionary.get("data") or {}).get("industry_name") or dictionary.get("industry_name")
            if not st_name and fs_id:
                try:
                    fs_row = await DatabaseHandler.execute_query(
                        "SELECT name FROM public.industry WHERE id = $1 LIMIT 1;",
                        params=[fs_id]
                    )
                    st_name = _extract_string_val(fs_row)
                except Exception as ex:
                    error_logger.warning("Error fetching industry.name: %s", str(ex))
            response["data"]["industry_name"] = st_name or "Industry"
    else:
        response.update({"code": 1, "message": "Failed to prepare email.", "status": False})
    return response


def _render_client_email_variables(subject: str, body_html: str, variables: list) -> tuple:
    """Replace template placeholders with live client email values."""
    rendered_subject = subject or ""
    rendered_body = body_html or ""
    for variable in variables:
        key = variable.get("key")
        if not key:
            continue
        value = str(variable.get("value") or "")
        rendered_subject = rendered_subject.replace("{{" + key + "}}", value)
        rendered_subject = rendered_subject.replace("{{ " + key + " }}", value)
        rendered_body = re.sub(
            r'(<span[^>]*data-var="' + re.escape(key) + r'"[^>]*>)([^<]*)(</span>)',
            lambda match: match.group(1) + value + match.group(3),
            rendered_body,
            flags=re.IGNORECASE,
        )
        rendered_body = rendered_body.replace(
            "{{" + key + "}}",
            '<span class="erp-variable" data-var="' + key + '">' + value + "</span>",
        )
    return rendered_subject, rendered_body


@router.post(
    "/get-client-overdue-statement-email",
    tags=["Email Templates"],
    summary="Get Client Overdue Statement Email",
    description="Loads the client overdue statement template and resolves partner, station and statement variables for the selected partner.",
)
@log_api_activity("EmailTemplate", "GetClientOverdueStatementEmail")
@login_required
async def get_client_overdue_statement_email(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary),
):
    """Prepare the Send Overdue Statement email popup data for the selected partner."""
    data = dict(request.state.payload or {})
    partner_id = data.get("partner_id")
    if type(partner_id) is not int or partner_id <= 0:
        return {"code": 1, "status": False, "message": "partner_id must be a positive integer."}

    user_data = dictionary.get("data", {}) if isinstance(dictionary, dict) else {}
    if not (user_data.get("is_super_user") or user_data.get("client_manage_partner_ledger")):
        return {"code": 1, "status": False, "message": "Access Denied."}

    user_id = user_data.get("user_id")
    if type(user_id) is not int or user_id <= 0:
        return {"code": 1, "status": False, "message": "Authenticated user is required to retrieve overdue statement email."}

    fs_id = data.get("industry_id") or user_data.get("industry_id")
    if type(fs_id) is not int or fs_id <= 0:
        return {"code": 1, "status": False, "message": "industry_id must be a positive integer."}

    statement_res = await DatabaseHandler.execute_query(
        "CALL public.get_client_overdue_statement($1)",
        params=[json.dumps({"user_id": user_id, "partner_id": partner_id, "industry_id": fs_id})],
    )
    statement_data = statement_res.get("data") if statement_res.get("status") else None
    if not isinstance(statement_data, dict):
        return {"code": 1, "status": False, "message": "Unable to retrieve overdue invoices."}
    if statement_data.get("code") != 0 or statement_data.get("status") is not True:
        return statement_data
    documents = statement_data.get("data")
    if not isinstance(documents, list):
        return {"code": 1, "status": False, "message": "Unable to retrieve overdue invoices."}

    details_res = await DatabaseHandler.execute_query(
        "CALL public.get_client_overdue_statement_email_details($1)",
        params=[json.dumps({
            "user_id": user_id,
            "partner_id": partner_id,
            "industry_id": fs_id,
        })],
    )
    details_data = details_res.get("data") if details_res.get("status") else None
    if (
        not isinstance(details_data, dict)
        or details_data.get("code") != 0
        or details_data.get("status") is not True
    ):
        message = details_data.get("message") if isinstance(details_data, dict) else None
        return {"code": 1, "status": False, "message": message or "Unable to retrieve partner and fuel station details."}
    details_data = details_data.get("data")
    if not isinstance(details_data, dict):
        return {"code": 1, "status": False, "message": "Unable to retrieve partner and fuel station details."}
    partner_name = str(details_data.get("partner_name") or statement_data.get("partner_name") or "")
    partner_email = str(details_data.get("partner_email") or "")
    partner_phone = str(details_data.get("partner_phone") or "")
    industry_name = str(details_data.get("industry_name") or statement_data.get("industry_name") or "")
    industry_city = str(details_data.get("industry_city") or "")

    template_res = await DatabaseHandler.execute_query(
        "CALL public.get_client_email_template($1)",
        params=[json.dumps({"type": "overdue", "industry_id": fs_id})],
    )
    template_data = template_res.get("data") if template_res.get("status") else None
    if (
        not isinstance(template_data, dict)
        or template_data.get("code") != 0
        or template_data.get("status") is not True
    ):
        return {"code": 1, "status": False, "message": "Failed to prepare overdue statement email."}
    template_data = template_data.get("data")
    if not isinstance(template_data, dict):
        return {"code": 1, "status": False, "message": "Failed to prepare overdue statement email."}

    overdue_documents = [
        document for document in documents
        if isinstance(document, dict) and float(document.get("outstanding_amount") or 0) > 0
    ]
    overdue_amount = sum(
        (Decimal(str(document.get("outstanding_amount") or 0)) for document in overdue_documents),
        Decimal("0"),
    )
    overdue_count = len(overdue_documents)
    adjustments_eligibility = _overdue_statement_adjustment_eligibility(statement_data)
    has_available_adjustments = bool(
        adjustments_eligibility["has_advance_payment"]
        or adjustments_eligibility["has_outstanding_bill"]
    )
    statement_date = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")

    resolved_values = {
        "partner_name": partner_name,
        "partner_email": partner_email,
        "partner_phone": partner_phone,
        "customer_name": partner_name,
        "customer_email": partner_email,
        "customer_phone": partner_phone,
        "industry_name": industry_name,
        "industry_city": industry_city,
        "statement_date": statement_date,
        "overdue_amount": f"{overdue_amount:,.2f}",
    }
    variables = template_data.get("available_variables") or template_data.get("variables") or []
    if not isinstance(variables, list):
        variables = []
    resolved_variables = []
    for variable in variables:
        if not isinstance(variable, dict):
            continue
        resolved_variable = dict(variable)
        key = resolved_variable.get("key")
        if key in resolved_values:
            resolved_variable["value"] = resolved_values[key]
        else:
            resolved_variable["value"] = ""
        resolved_variables.append(resolved_variable)

    subject, body_html = _render_client_email_variables(
        template_data.get("subject") or "",
        template_data.get("body_html") or "",
        resolved_variables,
    )

    return {
        "code": 0,
        "status": True,
        "data": {
            "template_id": template_data.get("id") or template_data.get("template_id"),
            "template_name": template_data.get("name") or template_data.get("template_name"),
            "template_type": "overdue",
            "template_scope": "client",
            "is_customized": bool(template_data.get("is_customized")),
            "attach_pdf": template_data.get("attach_pdf") if template_data.get("attach_pdf") is not None else True,
            "industry_id": fs_id,
            "industry_name": industry_name,
            "subject": subject,
            "body_html": body_html,
            "recipient_email": partner_email,
            "recipient_name": partner_name,
            "overdue_amount": float(overdue_amount),
            "overdue_count": overdue_count,
            "has_available_adjustments": has_available_adjustments,
            "statement_date": statement_date,
            "reply_to_email": await _resolve_station_owner_email(fs_id, user_data.get("email")),
            "available_variables": resolved_variables,
        },
    }


@router.post(
    "/get-admin-prepared-email",
    tags=["Email Templates"],
    summary="Get Admin Prepared Invoice/Bill Email",
    description="Loads the admin-scoped invoice or bill template and resolves variables from the selected account move.",
)
@log_api_activity("EmailTemplate", "GetAdminPreparedEmail")
@admin_login_required
async def get_admin_prepared_email(
    request: Request,
    body: GetPreparedEmailRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get("data") or {}
    if not (user_data.get("is_super_user") or user_data.get("admin_manage_master_data") or user_data.get("admin_manage_settings")):
        return {"code": 1, "message": "Access Denied.", "status": False}

    data = dict(request.state.payload or {})
    data.update({
        "move_id": body.move_id,
        "template_type": body.template_type,
        "force_system_default": body.force_system_default,
        "template_scope": "admin",
        "reminder_template_id": body.reminder_template_id,
    })
    move_id = data.get("move_id") or body.move_id
    fs_id = None
    if move_id and body.template_type.lower() == "invoice":
        try:
            fs_result = await DatabaseHandler.execute_query(
                "SELECT s.industry_id FROM public.account_move m JOIN public.subscriptions s ON s.id = m.subscription_id WHERE m.id = $1 LIMIT 1;",
                params=[move_id],
            )
            raw_fs_id = _extract_string_val(fs_result)
            fs_id = int(raw_fs_id) if raw_fs_id else None
        except Exception as ex:
            error_logger.warning("Error resolving station for admin prepared email: %s", str(ex))
    data["industry_id"] = fs_id

    res = await DatabaseHandler.execute_query(
        "CALL public.get_prepared_invoice_bill_email($1)",
        params=[json.dumps(data)],
    )
    response = {"code": 0, "status": True}
    if not res.get("status"):
        return {"code": 1, "message": "Failed to prepare admin email.", "status": False}
    if isinstance(res.get("data"), dict):
        response.update(res["data"])
    elif isinstance(res.get("data"), list) and res["data"]:
        response.update(res["data"][0])
    prepared_data = response.get("data")
    if isinstance(prepared_data, dict):
        if fs_id:
            prepared_data["reply_to_email"] = await _resolve_station_owner_email(fs_id, user_data.get("email"))
        # The procedure may return its generic placeholder when the station
        # name was not resolved. Prefer the canonical name for the invoice's
        # station whenever its ID is available.
        station_name = ""
        if fs_id:
            try:
                station_result = await DatabaseHandler.execute_query(
                    "SELECT name FROM public.industry WHERE id = $1 LIMIT 1;",
                    params=[fs_id],
                )
                station_name = (_extract_string_val(station_result) or "").strip()
            except Exception as ex:
                error_logger.warning("Error resolving station name for admin prepared email: %s", str(ex))
        if not station_name:
            candidate = (prepared_data.get("industry_name") or "").strip()
            if candidate.lower() not in {"fuel station", "fuel station erp"}:
                station_name = candidate
        station_name = station_name or "Industry"
        prepared_data["industry_name"] = station_name

        # Keep the rendered email body in sync with the station value returned
        # by this endpoint, including templates whose station span was rendered
        # empty by the stored procedure.
        safe_station_name = html.escape(station_name)
        body_html = prepared_data.get("body_html") or ""
        body_html = re.sub(
            r'(<span[^>]*data-var=["\']industry_name["\'][^>]*>)(.*?)(</span>)',
            lambda match: match.group(1) + safe_station_name + match.group(3),
            body_html,
            flags=re.IGNORECASE | re.DOTALL,
        )
        body_html = re.sub(r"{{\s*industry_name\s*}}", safe_station_name, body_html, flags=re.IGNORECASE)
        prepared_data["body_html"] = body_html
        subject = prepared_data.get("subject") or ""
        prepared_data["subject"] = re.sub(
            r"{{\s*industry_name\s*}}", safe_station_name, subject, flags=re.IGNORECASE
        )
        for variable in prepared_data.get("available_variables") or []:
            if isinstance(variable, dict) and variable.get("key") == "industry_name":
                variable["value"] = station_name
    return response


@router.post(
    "/get-prepared-payment-email",
    tags=["Email Templates"],
    summary="Get Prepared Payment Email",
    description="Loads the client-scoped payment template and resolves its variables from the selected payment.",
)
@log_api_activity("EmailTemplate", "GetPreparedPaymentEmail")
@login_required
async def get_prepared_payment_email(
    request: Request,
    body: GetPreparedPaymentEmailRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """Prepare a payment email for the client email composer."""
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    session_fs_id = (dictionary.get("data") or {}).get("industry_id")
    requested_fs_id = data.get("industry_id") or getattr(body, "industry_id", None)
    if (
        session_fs_id
        and requested_fs_id
        and str(session_fs_id) != str(requested_fs_id)
        and not (dictionary.get("data") or {}).get("is_super_user")
    ):
        return {"code": 1, "status": False, "message": "Access denied for this fuel station."}
    fs_id = session_fs_id or requested_fs_id
    if not fs_id:
        return {"code": 1, "status": False, "message": "Fuel station ID is required."}
    data["industry_id"] = fs_id

    res = await DatabaseHandler.execute_query(
        "CALL public.get_prepared_payment_email($1)",
        params=[json.dumps(data)],
    )
    if not res.get("status"):
        return {"code": 1, "status": False, "message": "Failed to prepare payment email."}

    if isinstance(res.get("data"), dict):
        response.update(res["data"])
    elif isinstance(res.get("data"), list) and res["data"]:
        response.update(res["data"][0])

    prepared_data = response.get("data")
    if isinstance(prepared_data, dict):
        prepared_data["reply_to_email"] = await _resolve_station_owner_email(
            fs_id,
            (dictionary.get("data") or {}).get("email"),
        )
        prepared_data["industry_name"] = (
            prepared_data.get("industry_name")
            or (dictionary.get("data") or {}).get("industry_name")
            or "Industry"
        )
    return response


@router.post(
    "/get-admin-prepared-payment-email",
    tags=["Email Templates"],
    summary="Get Admin Prepared Payment Email",
    description="Loads the admin-scoped payment template and resolves variables from the selected payment.",
)
@log_api_activity("EmailTemplate", "GetAdminPreparedPaymentEmail")
@admin_login_required
async def get_admin_prepared_payment_email(
    request: Request,
    body: GetPreparedPaymentEmailRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get("data") or {}
    if not (user_data.get("is_super_user") or user_data.get("admin_manage_master_data") or user_data.get("admin_manage_settings")):
        return {"code": 1, "message": "Access Denied.", "status": False}

    data = dict(request.state.payload or {})
    payment_id = body.payment_id
    data.update({
        "payment_id": payment_id,
        "force_system_default": body.force_system_default,
        "template_scope": "admin",
    })

    res = await DatabaseHandler.execute_query(
        "CALL public.get_prepared_payment_email($1)",
        params=[json.dumps(data)],
    )
    if not res.get("status"):
        return {"code": 1, "status": False, "message": "Failed to prepare admin payment email."}
    response = {"code": 0, "status": True}
    if isinstance(res.get("data"), dict):
        response.update(res["data"])
    elif isinstance(res.get("data"), list) and res["data"]:
        response.update(res["data"][0])
    prepared_data = response.get("data")
    if isinstance(prepared_data, dict):
        fs_id = prepared_data.get("industry_id")
        if fs_id:
            prepared_data["reply_to_email"] = await _resolve_station_owner_email(fs_id, user_data.get("email"))
        prepared_data["industry_name"] = prepared_data.get("industry_name") or "Industry"
    return response


@router.post(
    "/save-owner-default-email-template",
    tags=["Email Templates"],
    summary="Save Owner Default Email Template",
    description="Saves or updates the customized default email template for the station's subscription owner.",
)
@log_api_activity("EmailTemplate", "SaveOwnerDefault")
@login_required
async def save_owner_default_email_template(
    request: Request,
    body: SaveOwnerDefaultEmailTemplateRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Saves or updates custom template for the active fuel station's subscription owner.
    """
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    fs_id = data.get("industry_id") or getattr(body, "industry_id", None) or dictionary["data"].get("industry_id")
    if not fs_id and data.get("move_id"):
        try:
            mv_res = await DatabaseHandler.execute_query(
                "SELECT industry_id FROM public.account_move WHERE id = $1 LIMIT 1;",
                params=[data["move_id"]]
            )
            raw_id = _extract_string_val(mv_res)
            if raw_id:
                fs_id = int(raw_id)
        except Exception as ex:
            error_logger.warning("Error fetching industry_id from account_move: %s", str(ex))
    data["industry_id"] = fs_id

    # Normalize variable spans to canonical {{key}} tokens for storage
    if data.get("body_html"):
        data["body_html"] = re.sub(
            r'<span[^>]*data-var=["\']([a-zA-Z0-9_]+)["\'][^>]*>([^<]*)</span>',
            r'<span class="erp-variable" data-var="\1">{{\1}}</span>',
            data["body_html"],
            flags=re.IGNORECASE
        )
    if data.get("subject"):
        data["subject"] = re.sub(
            r'<span[^>]*data-var=["\']([a-zA-Z0-9_]+)["\'][^>]*>([^<]*)</span>',
            r'{{\1}}',
            data["subject"],
            flags=re.IGNORECASE
        )
        data["subject"] = re.sub(r'<[^>]+>', '', data["subject"]).strip()

    res = await DatabaseHandler.execute_query(
        "CALL public.save_owner_default_email_template($1)",
        params=[json.dumps(data)],
    )

    if res.get("status"):
        if isinstance(res.get("data"), dict):
            response.update(res["data"])
        else:
            response["message"] = "Default email template saved successfully."
    else:
        response.update({"code": 1, "message": "Failed to save default email template.", "status": False})
    return response


# =====================================================================
# REPORT PDF GENERATION HELPERS (Dummy reports for Ledger & Outstanding)
# =====================================================================

def _extract_string_val(db_res: dict) -> Optional[str]:
    """
    Robustly extracts a string value from DatabaseHandler query results,
    handling single-column unwrapped string scalars, dictionaries, and lists of dicts.
    """
    if not (db_res and isinstance(db_res, dict) and db_res.get("status")):
        return None
    val = db_res.get("data")
    if not val:
        return None
    if isinstance(val, (str, int, float)):
        return str(val).strip() or None
    if isinstance(val, dict):
        return (val.get("name") or val.get("email") or next(iter(val.values()), None) or "").strip() or None
    if isinstance(val, list) and len(val) > 0:
        item = val[0]
        if isinstance(item, (str, int, float)):
            return str(item).strip() or None
        if isinstance(item, dict):
            return (item.get("name") or item.get("email") or next(iter(item.values()), None) or "").strip() or None
    return None


async def _resolve_station_owner_email(industry_id: int, fallback_email: str = None) -> str:
    """
    Queries the fuel station's true subscriber/owner from public.subscriptions (primary source of truth)
    or public.mobile_users_industry_rel (excluding fuel customers/vendors).
    """
    if not industry_id:
        return fallback_email or ""
    try:
        # 0. Check Industry override: if override_reporting is TRUE, strictly use station reporting email
        fs_check = await DatabaseHandler.execute_query(
            """
            SELECT override_reporting, reporting_email, email
            FROM public.industry
            WHERE id = $1
            LIMIT 1;
            """,
            params=[industry_id]
        )
        if fs_check.get("status") and fs_check.get("data"):
            rows = fs_check["data"] if isinstance(fs_check["data"], list) else [fs_check["data"]]
            if rows and isinstance(rows[0], dict):
                r_fs = rows[0]
                if r_fs.get("override_reporting") is True:
                    station_email = (r_fs.get("reporting_email") or r_fs.get("email") or "").strip()
                    if station_email:
                        return station_email
                    return ""

        # 1. Primary: Check public.subscriptions directly (the owner who holds the subscription for this station)
        sub_res = await DatabaseHandler.execute_query(
            """
            SELECT COALESCE(NULLIF(TRIM(mu.reporting_email), ''), mu.email) AS email
            FROM public.subscriptions s
            JOIN public.mobile_users mu ON mu.id = s.mobile_user_id
            WHERE s.industry_id = $1
              AND (
                  (mu.reporting_email IS NOT NULL AND TRIM(mu.reporting_email) != '')
                  OR (mu.email IS NOT NULL AND TRIM(mu.email) != '')
              )
            ORDER BY (CASE WHEN mu.reporting_email IS NOT NULL AND TRIM(mu.reporting_email) != '' THEN 0 ELSE 1 END), s.id DESC
            LIMIT 1;
            """,
            params=[industry_id]
        )
        sub_email = _extract_string_val(sub_res)
        if sub_email:
            return sub_email

        # 2. Fallback: Check mobile_users_industry_rel for non-customer client owners
        rel_res = await DatabaseHandler.execute_query(
            """
            SELECT COALESCE(NULLIF(TRIM(mu.reporting_email), ''), mu.email) AS email
            FROM public.mobile_users_industry_rel rel
            JOIN public.mobile_users mu ON mu.id = rel.mobile_user_id
            LEFT JOIN public.user_role ur ON ur.id = rel.user_role_id
            WHERE rel.industry_id = $1
              AND COALESCE(mu.is_fuel_customer, FALSE) = FALSE
              AND COALESCE(mu.is_fuel_vendor, FALSE) = FALSE
              AND (
                  (mu.reporting_email IS NOT NULL AND TRIM(mu.reporting_email) != '')
                  OR (mu.email IS NOT NULL AND TRIM(mu.email) != '')
              )
            ORDER BY
              (CASE WHEN mu.reporting_email IS NOT NULL AND TRIM(mu.reporting_email) != '' THEN 0 ELSE 1 END),
              (CASE WHEN LOWER(TRIM(COALESCE(ur.name, ''))) = 'owner' THEN 0 ELSE 1 END),
              rel.id DESC
            LIMIT 1;
            """,
            params=[industry_id]
        )
        owner_email = _extract_string_val(rel_res)
        if owner_email:
            return owner_email
    except Exception as e:
        error_logger.warning("Failed to resolve station owner email: %s", str(e))
    return fallback_email or ""


async def _detokenize_to_template(
    subject: str,
    body_html: str,
    move_id: int,
    template_type: str = "invoice",
    industry_id: Optional[int] = None,
) -> tuple[str, str]:
    """
    Transforms rendered subject and HTML body into a canonical template with real variables:
    - Turns variable pills (<span class="erp-variable" data-var="key">...</span>) into tokens.
    - Reverse-maps known move values (invoice number, customer/vendor name, totals, dates, station name/city)
      back into their respective canonical {{key}} tokens in both subject and body.
    Guarantees robust, reusable default templates when 'save_as_default' is checked.
    """
    clean_sub = re.sub(r'<span[^>]*data-var=["\']([a-zA-Z0-9_]+)["\'][^>]*>([^<]*)</span>', r'{{\1}}', subject or "", flags=re.IGNORECASE)
    clean_sub = re.sub(r'<[^>]+>', '', clean_sub).strip()

    clean_body = re.sub(
        r'<span[^>]*data-var=["\']([a-zA-Z0-9_]+)["\'][^>]*>([^<]*)</span>',
        r'<span class="erp-variable" data-var="\1">{{\1}}</span>',
        body_html or "",
        flags=re.IGNORECASE
    )

    if not move_id:
        return clean_sub, clean_body

    try:
        res = await DatabaseHandler.execute_query(
            """
            SELECT
                m.id,
                COALESCE(NULLIF(TRIM(m.name), ''), NULLIF(TRIM(m.ref), ''), '') AS doc_number,
                COALESCE(TO_CHAR(m.move_date, 'YYYY-MM-DD'), '') AS doc_date,
                COALESCE(sums.amount_total, 0.00) AS amount_total,
                COALESCE(sums.amount_untaxed, 0.00) AS amount_untaxed,
                GREATEST(COALESCE(sums.amount_total, 0.00) - COALESCE(paid.total_paid, 0.00), 0.00) AS due_amount,
                COALESCE(TO_CHAR(due.due_date, 'YYYY-MM-DD'), TO_CHAR(m.move_date, 'YYYY-MM-DD'), '') AS due_date,
                COALESCE(mu.name, '') AS partner_name,
                COALESCE(mu.email, '') AS partner_email,
                COALESCE(mu.mobile_number, '') AS partner_phone,
                COALESCE(fs.name, '') AS fs_name,
                COALESCE(fcm.name, '') AS fs_city
            FROM public.account_move m
            LEFT JOIN (
                SELECT move_id,
                       SUM(COALESCE(untaxed_amount, 0.00)) AS amount_untaxed,
                       SUM(COALESCE(subtotal, 0.00)) AS amount_total
                FROM public.account_move_line
                WHERE COALESCE(exclude_from_invoice_tab, FALSE) = FALSE
                GROUP BY move_id
            ) sums ON sums.move_id = m.id
            LEFT JOIN public.v_account_move_paid_totals paid ON paid.move_id = m.id
            LEFT JOIN (
                SELECT move_id, MIN(date_maturity) AS due_date
                FROM public.account_move_line
                WHERE date_maturity IS NOT NULL
                GROUP BY move_id
            ) due ON due.move_id = m.id
            LEFT JOIN public.mobile_users mu ON mu.id = m.mobile_user_id
            LEFT JOIN public.industry fs ON fs.id = COALESCE($2, m.industry_id)
            LEFT JOIN public.city_master fcm ON fcm.id = fs.city_id
            WHERE m.id = $1
            LIMIT 1;
            """,
            params=[move_id, industry_id]
        )

        if res.get("status") and res.get("data"):
            rows = res["data"] if isinstance(res["data"], list) else [res["data"]]
            if rows:
                r = rows[0]
                is_bill = str(template_type).strip().lower() == "bill"
                total_val = float(r.get("amount_total") or 0.0)
                untaxed_val = float(r.get("amount_untaxed") or total_val)
                due_val = float(r.get("due_amount") if r.get("due_amount") is not None else total_val)
                total_fmt = f"{total_val:,.2f}"
                untaxed_fmt = f"{untaxed_val:,.2f}"
                due_fmt = f"{due_val:,.2f}"

                var_mappings = []
                if is_bill:
                    var_mappings = [
                        ("bill_number", str(r.get("doc_number") or "").strip()),
                        ("vendor_name", str(r.get("partner_name") or "").strip()),
                        ("vendor_email", str(r.get("partner_email") or "").strip()),
                        ("vendor_phone", str(r.get("partner_phone") or "").strip()),
                        ("industry_name", str(r.get("fs_name") or "").strip()),
                        ("industry_city", str(r.get("fs_city") or "").strip()),
                        ("total_amount", total_fmt),
                        ("total_untaxed_amount", untaxed_fmt),
                        ("due_amount", due_fmt),
                        ("due_date", str(r.get("due_date") or "").strip()),
                        ("bill_date", str(r.get("doc_date") or "").strip()),
                    ]
                else:
                    var_mappings = [
                        ("invoice_number", str(r.get("doc_number") or "").strip()),
                        ("customer_name", str(r.get("partner_name") or "").strip()),
                        ("customer_email", str(r.get("partner_email") or "").strip()),
                        ("customer_phone", str(r.get("partner_phone") or "").strip()),
                        ("industry_name", str(r.get("fs_name") or "").strip()),
                        ("industry_city", str(r.get("fs_city") or "").strip()),
                        ("total_amount", total_fmt),
                        ("total_untaxed_amount", untaxed_fmt),
                        ("due_amount", due_fmt),
                        ("due_date", str(r.get("due_date") or "").strip()),
                        ("invoice_date", str(r.get("doc_date") or "").strip()),
                    ]

                # Sort by length descending to replace longer specific strings first
                var_mappings.sort(key=lambda x: len(x[1]), reverse=True)

                for key, val in var_mappings:
                    if not val or len(val) < 2:
                        continue
                    # Detokenize in Subject
                    if val in clean_sub:
                        clean_sub = clean_sub.replace(val, f"{{{{{key}}}}}")

                    # Detokenize in Body HTML (if not already tokenized)
                    token_tag = f'<span class="erp-variable" data-var="{key}">{{{{{key}}}}}</span>'
                    if token_tag not in clean_body and f"{{{{{key}}}}}" not in clean_body and val in clean_body:
                        clean_body = re.sub(
                            rf'(?<!data-var=["\'])(?<!["\'>]){re.escape(val)}(?!["\'<])',
                            token_tag,
                            clean_body
                        )
    except Exception as e:
        error_logger.warning("Failed in _detokenize_to_template: %s", str(e))

    return clean_sub, clean_body


def _detokenize_payment_to_template(subject: str, body_html: str, payment_data: dict) -> tuple[str, str]:
    """Convert rendered payment values and variable pills back to reusable tokens."""
    clean_sub = re.sub(
        r'<span[^>]*data-var=["\']([a-zA-Z0-9_]+)["\'][^>]*>([^<]*)</span>',
        r'{{\1}}', subject or "", flags=re.IGNORECASE,
    )
    clean_sub = re.sub(r'<[^>]+>', '', clean_sub).strip()
    clean_body = re.sub(
        r'<span[^>]*data-var=["\']([a-zA-Z0-9_]+)["\'][^>]*>([^<]*)</span>',
        r'<span class="erp-variable" data-var="\1">{{\1}}</span>',
        body_html or "", flags=re.IGNORECASE,
    )

    def format_amount(value) -> str:
        try:
            return f"{float(value or 0):,.2f}"
        except (TypeError, ValueError):
            return "0.00"

    payment_amount = payment_data.get("payment_amount", payment_data.get("amount", 0))
    is_out = bool(payment_data.get("is_out"))
    raw_date = payment_data.get("payment_date") or ""
    mappings = [
        ("partner_name", str(payment_data.get("mobile_user_name") or "").strip()),
        ("industry_name", str(payment_data.get("industry_name") or "").strip()),
        ("payment_number", str(payment_data.get("name") or "").strip()),
        ("payment_date", str(raw_date)[:10]),
        ("payment_direction", "Outgoing" if is_out else "Incoming"),
        ("payment_status", str(payment_data.get("state") or "").title()),
        ("payment_method", str(payment_data.get("payment_type_name") or "").strip()),
        ("payment_amount", format_amount(payment_amount)),
        ("allocated_amount", format_amount(payment_data.get("allocated_amount"))),
        ("unallocated_amount", format_amount(payment_data.get("remaining_amount"))),
    ]
    mappings.sort(key=lambda item: len(item[1]), reverse=True)
    for key, value in mappings:
        if not value or len(value) < 2:
            continue
        if value in clean_sub:
            clean_sub = clean_sub.replace(value, f"{{{{{key}}}}}")
        token_tag = f'<span class="erp-variable" data-var="{key}">{{{{{key}}}}}</span>'
        if token_tag not in clean_body and f"{{{{{key}}}}}" not in clean_body and value in clean_body:
            clean_body = re.sub(
                rf'(?<!data-var=["\'])(?<!["\'>]){re.escape(value)}(?!["\'<])',
                token_tag,
                clean_body,
            )
    return clean_sub, clean_body


def build_dummy_partner_ledger_pdf(customer_name: str, station_name: str, doc_date: str) -> tuple[bytes, str]:
    """
    Generates a clean A4 dummy Customer Ledger Statement PDF.
    """
    html = f"""<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<style>
    @page {{
        size: a4 portrait;
        margin: 12mm 15mm;
    }}
    body {{
        font-family: Helvetica, Arial, sans-serif;
        font-size: 11px;
        color: #0f172a;
        margin: 0;
        padding: 0;
    }}
    .header-table {{
        width: 100%;
        border-bottom: 2px solid #063bea;
        padding-bottom: 10px;
        margin-bottom: 14px;
    }}
    .station-title {{
        font-size: 18px;
        font-weight: bold;
        color: #063bea;
    }}
    .station-sub {{
        font-size: 10px;
        color: #64748b;
    }}
    .report-title {{
        text-align: right;
        font-size: 16px;
        font-weight: bold;
        color: #063bea;
    }}
    .meta-box {{
        background: #f8fafc;
        border: 1px solid #e2e8f0;
        border-radius: 4px;
        padding: 8px 12px;
        margin-bottom: 14px;
    }}
    .data-table {{
        width: 100%;
        border-collapse: collapse;
        margin-top: 8px;
    }}
    .data-table th {{
        background-color: #063bea;
        color: #ffffff;
        font-size: 10px;
        text-transform: uppercase;
        padding: 6px 8px;
        text-align: left;
    }}
    .data-table td {{
        padding: 6px 8px;
        font-size: 10.5px;
        border-bottom: 1px solid #e2e8f0;
    }}
    .summary-table {{
        width: 100%;
        margin-top: 15px;
    }}
    .total-badge {{
        font-weight: bold;
        color: #063bea;
        font-size: 13px;
        text-align: right;
        padding-top: 8px;
        border-top: 2px solid #063bea;
    }}
</style>
</head>
<body>
    <table class="header-table">
        <tr>
            <td style="width: 55%;">
                <div class="station-title">{station_name}</div>
                <div class="station-sub">Petroleum Retail & Fuel ERP</div>
            </td>
            <td style="width: 45%; text-align: right;">
                <div class="report-title">CUSTOMER LEDGER STATEMENT</div>
                <div style="font-size: 10px; color: #64748b; margin-top: 2px;">Statement Date: {doc_date or 'Current'}</div>
            </td>
        </tr>
    </table>

    <div class="meta-box">
        <table style="width: 100%;">
            <tr>
                <td style="width: 60%;">
                    <span style="font-size: 10px; color: #64748b; text-transform: uppercase;">Customer / Partner:</span><br>
                    <strong style="font-size: 13px; color: #0f172a;">{customer_name}</strong>
                </td>
                <td style="width: 40%; text-align: right;">
                    <span style="font-size: 10px; color: #64748b; text-transform: uppercase;">Currency:</span><br>
                    <strong style="font-size: 12px; color: #0f172a;">INR (₹)</strong>
                </td>
            </tr>
        </table>
    </div>

    <table class="data-table">
        <thead>
            <tr>
                <th style="width: 15%;">Date</th>
                <th style="width: 25%;">Transaction / Ref</th>
                <th style="width: 20%; text-align: right;">Debit (₹)</th>
                <th style="width: 20%; text-align: right;">Credit (₹)</th>
                <th style="width: 20%; text-align: right;">Balance (₹)</th>
            </tr>
        </thead>
        <tbody>
            <tr>
                <td>2026-11-01</td>
                <td>Opening Balance</td>
                <td style="text-align: right;">0.00</td>
                <td style="text-align: right;">0.00</td>
                <td style="text-align: right; font-weight: bold;">₹0.00</td>
            </tr>
            <tr style="background: #f8fafc;">
                <td>2026-11-05</td>
                <td>Tax Invoice (INV/2026/045)</td>
                <td style="text-align: right;">5,000.00</td>
                <td style="text-align: right;">0.00</td>
                <td style="text-align: right; font-weight: bold;">₹5,000.00</td>
            </tr>
            <tr>
                <td>2026-11-10</td>
                <td>Bank Payment Received (PMT/2026/012)</td>
                <td style="text-align: right;">0.00</td>
                <td style="text-align: right;">2,500.00</td>
                <td style="text-align: right; font-weight: bold;">₹2,500.00</td>
            </tr>
            <tr style="background: #f8fafc;">
                <td>2026-11-15</td>
                <td>Fuel Credit Sale (DSL/2026/089)</td>
                <td style="text-align: right;">1,200.00</td>
                <td style="text-align: right;">0.00</td>
                <td style="text-align: right; font-weight: bold;">₹3,700.00</td>
            </tr>
        </tbody>
    </table>

    <table class="summary-table">
        <tr>
            <td style="width: 50%;"></td>
            <td style="width: 50%;">
                <table style="width: 100%;">
                    <tr>
                        <td style="padding: 3px 0; color: #64748b;">Total Billed Debits:</td>
                        <td style="padding: 3px 0; text-align: right; font-weight: bold;">₹6,200.00</td>
                    </tr>
                    <tr>
                        <td style="padding: 3px 0; color: #64748b;">Total Payments Received:</td>
                        <td style="padding: 3px 0; text-align: right; font-weight: bold; color: #16a34a;">₹2,500.00</td>
                    </tr>
                    <tr>
                        <td class="total-badge">Closing Balance Due:</td>
                        <td class="total-badge" style="color: #b91c1c;">₹3,700.00</td>
                    </tr>
                </table>
            </td>
        </tr>
    </table>

    <div style="margin-top: 35px; border-top: 1px dashed #cbd5e1; padding-top: 8px; font-size: 10px; color: #94a3b8; text-align: center;">
        This is a computer-generated customer ledger statement issued by {station_name}.
    </div>
</body>
</html>"""
    buffer = BytesIO()
    pisa_status = pisa.CreatePDF(html, dest=buffer)
    if pisa_status.err:
        error_logger.error("xhtml2pdf ledger dummy failed with code: %s", pisa_status.err)
        raise RuntimeError("Failed to generate partner ledger PDF")

    clean_cust = "".join(c for c in customer_name if c.isalnum() or c in ("-", "_")).strip() or "Customer"
    filename = f"Customer_Ledger_{clean_cust}.pdf"
    return buffer.getvalue(), filename


def build_dummy_outstanding_summary_pdf(customer_name: str, station_name: str, doc_date: str) -> tuple[bytes, str]:
    """
    Generates a clean A4 dummy Outstanding Dues & Aging Summary PDF.
    """
    html = f"""<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<style>
    @page {{
        size: a4 portrait;
        margin: 12mm 15mm;
    }}
    body {{
        font-family: Helvetica, Arial, sans-serif;
        font-size: 11px;
        color: #0f172a;
        margin: 0;
        padding: 0;
    }}
    .header-table {{
        width: 100%;
        border-bottom: 2px solid #063bea;
        padding-bottom: 10px;
        margin-bottom: 14px;
    }}
    .station-title {{
        font-size: 18px;
        font-weight: bold;
        color: #063bea;
    }}
    .station-sub {{
        font-size: 10px;
        color: #64748b;
    }}
    .report-title {{
        text-align: right;
        font-size: 16px;
        font-weight: bold;
        color: #b91c1c;
    }}
    .meta-box {{
        background: #f8fafc;
        border: 1px solid #e2e8f0;
        border-radius: 4px;
        padding: 8px 12px;
        margin-bottom: 14px;
    }}
    .data-table {{
        width: 100%;
        border-collapse: collapse;
        margin-top: 8px;
    }}
    .data-table th {{
        background-color: #063bea;
        color: #ffffff;
        font-size: 10px;
        text-transform: uppercase;
        padding: 6px 8px;
        text-align: left;
    }}
    .data-table td {{
        padding: 6px 8px;
        font-size: 10.5px;
        border-bottom: 1px solid #e2e8f0;
    }}
    .badge-aging {{
        display: inline-block;
        padding: 2px 6px;
        border-radius: 3px;
        font-size: 9.5px;
        font-weight: bold;
        background: #fee2e2;
        color: #b91c1c;
    }}
    .badge-current {{
        display: inline-block;
        padding: 2px 6px;
        border-radius: 3px;
        font-size: 9.5px;
        font-weight: bold;
        background: #fef3c7;
        color: #b45309;
    }}
    .total-badge {{
        font-weight: bold;
        color: #b91c1c;
        font-size: 13px;
        text-align: right;
        padding-top: 8px;
        border-top: 2px solid #b91c1c;
    }}
</style>
</head>
<body>
    <table class="header-table">
        <tr>
            <td style="width: 55%;">
                <div class="station-title">{station_name}</div>
                <div class="station-sub">Petroleum Retail & Fuel ERP</div>
            </td>
            <td style="width: 45%; text-align: right;">
                <div class="report-title">OUTSTANDING DUES SUMMARY</div>
                <div style="font-size: 10px; color: #64748b; margin-top: 2px;">Statement Date: {doc_date or 'Current'}</div>
            </td>
        </tr>
    </table>

    <div class="meta-box">
        <table style="width: 100%;">
            <tr>
                <td style="width: 60%;">
                    <span style="font-size: 10px; color: #64748b; text-transform: uppercase;">Customer:</span><br>
                    <strong style="font-size: 13px; color: #0f172a;">{customer_name}</strong>
                </td>
                <td style="width: 40%; text-align: right;">
                    <span style="font-size: 10px; color: #64748b; text-transform: uppercase;">Aging Terms:</span><br>
                    <strong style="font-size: 12px; color: #0f172a;">Net 15 Days</strong>
                </td>
            </tr>
        </table>
    </div>

    <table class="data-table">
        <thead>
            <tr>
                <th style="width: 20%;">Invoice #</th>
                <th style="width: 15%;">Date</th>
                <th style="width: 15%;">Due Date</th>
                <th style="width: 17%; text-align: right;">Billed (₹)</th>
                <th style="width: 16%; text-align: right;">Paid (₹)</th>
                <th style="width: 17%; text-align: right;">Due (₹)</th>
            </tr>
        </thead>
        <tbody>
            <tr>
                <td><strong>INV/2026/045</strong></td>
                <td>2026-10-15</td>
                <td>2026-10-30</td>
                <td style="text-align: right;">₹12,000.00</td>
                <td style="text-align: right;">₹10,000.00</td>
                <td style="text-align: right; font-weight: bold; color: #b91c1c;">₹2,000.00</td>
            </tr>
            <tr style="background: #f8fafc;">
                <td><strong>INV/2026/064</strong></td>
                <td>2026-11-10</td>
                <td>2026-11-25</td>
                <td style="text-align: right;">₹5,000.00</td>
                <td style="text-align: right;">₹0.00</td>
                <td style="text-align: right; font-weight: bold; color: #b91c1c;">₹5,000.00</td>
            </tr>
        </tbody>
    </table>

    <table style="width: 100%; margin-top: 15px;">
        <tr>
            <td style="width: 50%;"></td>
            <td style="width: 50%;">
                <table style="width: 100%;">
                    <tr>
                        <td style="padding: 3px 0; color: #64748b;">Current Dues (0-15 Days):</td>
                        <td style="padding: 3px 0; text-align: right; font-weight: bold;">₹5,000.00</td>
                    </tr>
                    <tr>
                        <td style="padding: 3px 0; color: #64748b;">Overdue (16-30 Days):</td>
                        <td style="padding: 3px 0; text-align: right; font-weight: bold; color: #b45309;">₹2,000.00</td>
                    </tr>
                    <tr>
                        <td class="total-badge">Total Outstanding Dues:</td>
                        <td class="total-badge">₹7,000.00</td>
                    </tr>
                </table>
            </td>
        </tr>
    </table>

    <div style="margin-top: 35px; border-top: 1px dashed #cbd5e1; padding-top: 8px; font-size: 10px; color: #94a3b8; text-align: center;">
        Please clear the outstanding amount at your earliest convenience. Issued by {station_name}.
    </div>
</body>
</html>"""
    buffer = BytesIO()
    pisa_status = pisa.CreatePDF(html, dest=buffer)
    if pisa_status.err:
        error_logger.error("xhtml2pdf outstanding dummy failed with code: %s", pisa_status.err)
        raise RuntimeError("Failed to generate outstanding summary PDF")

    clean_cust = "".join(c for c in customer_name if c.isalnum() or c in ("-", "_")).strip() or "Customer"
    filename = f"Outstanding_Summary_{clean_cust}.pdf"
    return buffer.getvalue(), filename


# =====================================================================
# PREVIEW REPORT PDF ENDPOINT (Streams PDF directly for in-modal iframe)
# =====================================================================

@router.post(
    "/preview-email-report-pdf",
    tags=["Email Templates"],
    summary="Preview Email Report PDF",
    description="Generates and streams live PDF bytes for invoice, partner ledger, or outstanding summary so the frontend can preview it inside the compose modal.",
)
@log_api_activity("EmailTemplate", "PreviewEmailReportPdf")
@login_required
async def preview_email_report_pdf(
    request: Request,
    body: PreviewEmailReportRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Renders requested report PDF in memory and streams it as application/pdf for instant in-modal preview.
    """
    inv_data = await InvoicePdfService.get_invoice_data(body.move_id)
    cust_name = inv_data.get("mobile_user_name") or "Walk-in Customer"
    station_name = dictionary["data"].get("industry_name") or inv_data.get("industry_name") or "Nexora ERP"
    doc_date = str(inv_data.get("move_date") or "")
    user_id = (dictionary.get("data") or {}).get("user_id") or dictionary.get("user_id") or 0

    try:
        if body.report_type == "invoice_pdf":
            pdf_bytes, filename = await InvoicePdfService.generate_invoice_pdf_bytes(body.move_id)
        elif body.report_type == "partner_ledger":
            pdf_bytes, filename = await InvoicePdfService.generate_partner_ledger_pdf_bytes(
                move_id=body.move_id,
                partner_id=inv_data.get("mobile_user_id"),
                auth_user_id=user_id,
                industry_id=dictionary["data"].get("industry_id"),
                start_date=body.start_date,
                end_date=body.end_date,
            )
        elif body.report_type == "outstanding_summary":
            pdf_bytes, filename = build_dummy_outstanding_summary_pdf(cust_name, station_name, doc_date)
        else:
            return Response(content="Invalid report type", status_code=400)

        return Response(
            content=pdf_bytes,
            media_type="application/pdf",
            headers={
                "Content-Disposition": f'inline; filename="{filename}"'
            }
        )
    except Exception as e:
        error_logger.error("Preview PDF generation failed: %s", str(e))
        return Response(content=f"Failed to generate preview: {str(e)}", status_code=500)


# =====================================================================
# SEND PREPARED EMAIL ENDPOINT (Invoice + Optional Reports + Owner Reply-To)
# =====================================================================

def _strip_trailing_empty_content(html_str: str) -> str:
    """
    Strips trailing newlines, empty paragraphs (<p><br></p>, <p>&nbsp;</p>, <p></p>),
    trailing <br> tags, and whitespace after the last word/character in the email body,
    without altering any intended spacing, line breaks, or paragraphs in between words.
    Also ensures the last paragraph has margin-bottom: 0 so the gap to the footer card
    matches the exact 15px margin.
    """
    if not html_str:
        return ""
    s = html_str.strip()

    # Strip any trailing <br> or &nbsp; inside the closing tag of the last block element
    trailing_break_inside = re.compile(r'(?:<br\s*/?>|&nbsp;|\s)+(</(?:p|div|li|span|h[1-6])>)$', re.IGNORECASE)

    # Strip any trailing empty block elements, <br> tags, &nbsp;, and whitespace
    trailing_empty_tags = re.compile(
        r'(?:'
        r'<p[^>]*>(?:\s|&nbsp;|<br\s*/?>)*</p>'
        r'|<div[^>]*>(?:\s|&nbsp;|<br\s*/?>)*</div>'
        r'|<span[^>]*>(?:\s|&nbsp;|<br\s*/?>)*</span>'
        r'|<br\s*/?>'
        r'|&nbsp;'
        r'|\s+'
        r')+$',
        re.IGNORECASE
    )

    prev = None
    while prev != s:
        prev = s
        s = trailing_break_inside.sub(r'\1', s)
        s = trailing_empty_tags.sub('', s).rstrip()

    # Ensure the very last <p> or <div> block has style="margin-bottom: 0 !important;"
    # so email clients (like Gmail) that ignore :last-child don't add default browser paragraph margins
    last_block_matches = list(re.finditer(r'<(p|div)(\s+[^>]*)?>', s, re.IGNORECASE))
    if last_block_matches:
        last_m = last_block_matches[-1]
        start, end = last_m.span()
        tag_str = s[start:end]
        if 'style="' in tag_str:
            new_tag = re.sub(r'style="([^"]*)"', r'style="\1; margin-bottom: 0 !important;"', tag_str)
        elif "style='" in tag_str:
            new_tag = re.sub(r"style='([^']*)'", r"style='\1; margin-bottom: 0 !important;'", tag_str)
        else:
            new_tag = tag_str[:-1] + ' style="margin-bottom: 0 !important;">'
        s = s[:start] + new_tag + s[end:]

    return s


def _apply_prepared_email_body_spacing(html_str: str) -> str:
    """Apply compact, email-client-safe spacing to prepared email body blocks."""
    if not html_str:
        return ""

    block_pattern = re.compile(r"<(p|div)\b([^>]*)>", re.IGNORECASE)

    def set_spacing(match: re.Match) -> str:
        tag_name, attributes = match.groups()
        style_match = re.search(r"\bstyle\s*=\s*([\"'])(.*?)\1", attributes, re.IGNORECASE | re.DOTALL)
        if style_match:
            declarations = [
                declaration.strip()
                for declaration in style_match.group(2).split(";")
                if declaration.strip()
            ]
            spacing_properties = {
                "line-height",
                "margin",
                "margin-top",
                "margin-right",
                "margin-bottom",
                "margin-left",
            }
            declarations = [
                declaration
                for declaration in declarations
                if declaration.partition(":")[0].strip().lower() not in spacing_properties
            ]
            declarations.extend(("line-height: 1.5", "margin: 0 0 4px 0"))
            quote = style_match.group(1)
            updated_style = f"style={quote}{'; '.join(declarations)}{quote}"
            attributes = attributes[:style_match.start()] + updated_style + attributes[style_match.end():]
        else:
            attributes += ' style="line-height: 1.5; margin: 0 0 4px 0"'

        return f"<{tag_name}{attributes}>"

    return block_pattern.sub(set_spacing, html_str)


class _CloakroomHtmlToMarkdownParser(HTMLParser):
    """Converts composed rich-text email HTML into Cloakroom's Markdown dialect."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self._parts: list[str] = []
        self._list_stack: list[dict] = []
        self._href_stack: list[Optional[str]] = []
        self._in_pre = False
        self._skip_depth = 0

    def handle_starttag(self, tag: str, attrs: list[tuple[str, Optional[str]]]) -> None:
        t = tag.lower()
        if t in ("script", "style"):
            self._skip_depth += 1
            return
        if self._skip_depth:
            return

        attr_map = dict(attrs)
        if t == "br":
            self._parts.append("\n")
        elif t in ("p", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "div", "tr"):
            # Preserve <div> and <tr> as single line breaks (unless containing <br>/&nbsp;),
            # while <p>, headings, and blockquotes introduce a blank-line paragraph gap.
            self._ensure_newline(1 if t in ("div", "tr") else 2)
            if t in ("h1", "h2", "h3", "h4", "h5", "h6"):
                self._parts.append("**")
        elif t in ("strong", "b"):
            self._parts.append("**")
        elif t in ("em", "i"):
            self._parts.append("*")
        elif t == "u":
            self._parts.append("__")
        elif t in ("s", "strike", "del"):
            self._parts.append("~~")
        elif t == "pre":
            self._ensure_newline(2)
            self._parts.append("```\n")
            self._in_pre = True
        elif t == "code" and not self._in_pre:
            self._parts.append("`")
        elif t == "ul":
            self._ensure_newline(1)
            self._list_stack.append({"ordered": False, "count": 0})
        elif t == "ol":
            self._ensure_newline(1)
            self._list_stack.append({"ordered": True, "count": 0})
        elif t == "li":
            self._ensure_newline(1)
            indent = "  " * max(0, len(self._list_stack) - 1)
            if self._list_stack and self._list_stack[-1]["ordered"]:
                self._list_stack[-1]["count"] += 1
                self._parts.append(f"{indent}{self._list_stack[-1]['count']}. ")
            else:
                self._parts.append(f"{indent}- ")
        elif t == "a":
            href = (attr_map.get("href") or "").strip()
            valid_href = href if href.startswith(("http://", "https://")) else None
            self._href_stack.append(valid_href)
            if valid_href:
                self._parts.append("[")

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        if t in ("script", "style"):
            if self._skip_depth > 0:
                self._skip_depth -= 1
            return
        if self._skip_depth:
            return

        if t in ("h1", "h2", "h3", "h4", "h5", "h6"):
            self._parts.append("**")
            self._ensure_newline(2)
        elif t in ("p", "blockquote"):
            self._ensure_newline(2)
        elif t in ("div", "tr"):
            self._ensure_newline(1)
        elif t in ("td", "th"):
            self._parts.append("  ")
        elif t in ("strong", "b"):
            self._parts.append("**")
        elif t in ("em", "i"):
            self._parts.append("*")
        elif t == "u":
            self._parts.append("__")
        elif t in ("s", "strike", "del"):
            self._parts.append("~~")
        elif t == "pre":
            if self._in_pre:
                self._ensure_newline(1)
                self._parts.append("```")
                self._ensure_newline(2)
                self._in_pre = False
        elif t == "code" and not self._in_pre:
            self._parts.append("`")
        elif t in ("ul", "ol"):
            if self._list_stack:
                self._list_stack.pop()
            self._ensure_newline(2)
        elif t == "li":
            self._ensure_newline(1)
        elif t == "a" and self._href_stack:
            href = self._href_stack.pop()
            if href:
                self._parts.append(f"]({href})")

    def handle_data(self, data: str) -> None:
        if self._skip_depth:
            return
        if self._in_pre:
            self._parts.append(data)
            return
        cleaned = data.replace("\r", "").replace("\n", " ").replace("\xa0", " ")
        self._parts.append(cleaned)

    def _ensure_newline(self, count: int) -> None:
        joined = "".join(self._parts)
        if not joined.strip():
            return
        trailing = len(joined) - len(joined.rstrip("\n"))
        if trailing < count:
            self._parts.append("\n" * (count - trailing))

    def get_markdown(self) -> str:
        raw = "".join(self._parts)
        # Clean up empty or whitespace-only inline formatting markers (e.g. from <b>&nbsp;</b>)
        raw = re.sub(r"\*\*([ \t]*)\*\*", r"\1", raw)
        # Use [ \t]+ so adjacent bold markers "**" are never mistaken for an empty italic "* *"
        raw = re.sub(r"(?<!\*)\*([ \t]+)\*(?!\*)", r"\1", raw)
        raw = re.sub(r"__([ \t]*)__", r"\1", raw)
        raw = re.sub(r"~~([ \t]*)~~", r"\1", raw)
        # Move leading/trailing spaces inside **...** outside so Cloakroom renders bold reliably
        raw = re.sub(
            r"\*\*([ \t]*)([^\n*]+?)([ \t]*)\*\*",
            lambda m: (
                f"{m.group(1)}**{m.group(2).strip()}**{m.group(3)}"
                if m.group(2).strip()
                else m.group(1) + m.group(3)
            ),
            raw,
        )
        # Merge adjacent bold segments like **Invoice** **Details** -> **Invoice Details**
        prev_raw = None
        while prev_raw != raw:
            prev_raw = raw
            raw = re.sub(
                r"\*\*([^\n*]+?)\*\*([ \t]*)\*\*([^\n*]+?)\*\*",
                lambda m: f"**{m.group(1)}{' ' if m.group(2) else ''}{m.group(3)}**",
                raw,
            )

        lines = [line.rstrip() for line in raw.splitlines()]
        collapsed: list[str] = []
        blank_run = 0
        for line in lines:
            if not line.strip():
                blank_run += 1
                if blank_run <= 1 and collapsed:
                    collapsed.append("")
            else:
                blank_run = 0
                cleaned_line = line.lstrip() if not line.startswith("  ") else line
                cleaned_line = re.sub(r" {2,}", " ", cleaned_line)
                cleaned_line = re.sub(r" +,", ",", cleaned_line)
                collapsed.append(cleaned_line)
        return "\n".join(collapsed).strip()


def _html_to_cloakroom_markdown(subject: str, body_html: str) -> str:
    parser = _CloakroomHtmlToMarkdownParser()
    parser.feed(_strip_trailing_empty_content(body_html or ""))
    parser.close()
    md_body = parser.get_markdown()
    clean_subject = re.sub(r"\s{2,}", " ", (subject or "").strip())
    if clean_subject and md_body:
        return f"**{clean_subject}**\n\n{md_body}"
    return f"**{clean_subject}**" if clean_subject else md_body


def _decode_manual_attachments(manual_attachments: Optional[list[dict]]) -> list[dict]:
    decoded_items: list[dict] = []
    for item in manual_attachments or []:
        try:
            fname = item.get("filename") or "attachment"
            b64_str = item.get("content_base64") or item.get("base64_data") or ""
            if "," in b64_str:
                b64_str = b64_str.split(",", 1)[1]
            if b64_str:
                decoded_items.append({
                    "filename": fname,
                    "content": base64.b64decode(b64_str),
                    "mime_type": item.get("content_type") or "application/octet-stream",
                })
        except Exception as ex:
            error_logger.warning("Failed to decode manual attachment %s: %s", item.get("filename"), str(ex))
    return decoded_items


def _attachments_to_cloakroom_files(attachments: list[dict]) -> list[dict]:
    files: list[dict] = []
    for att in attachments:
        raw_bytes = att.get("content")
        if not raw_bytes:
            continue
        mime = (att.get("mime_type") or "application/octet-stream").strip()
        b64_str = base64.b64encode(raw_bytes).decode("ascii")
        files.append({
            "file": f"data:{mime};base64,{b64_str}",
            "filename": att.get("filename") or "attachment",
            "mime_type": mime,
        })
    return files


async def _resolve_move_station_context(
    *,
    move_id: Optional[int],
    user_data: dict,
    dictionary: dict,
    admin_dispatch: bool,
) -> tuple[Optional[int], str]:
    fs_id = None if admin_dispatch else (user_data.get("industry_id") or dictionary.get("industry_id"))
    if not admin_dispatch and not fs_id and move_id:
        try:
            mv_id_res = await DatabaseHandler.execute_query(
                "SELECT industry_id FROM public.account_move WHERE id = $1 LIMIT 1;",
                params=[move_id],
            )
            raw_id = _extract_string_val(mv_id_res)
            if raw_id:
                fs_id = int(raw_id)
        except Exception as ex:
            error_logger.warning("Error fetching industry_id from account_move: %s", str(ex))

    station_name = None if admin_dispatch else (
        user_data.get("industry_name") or dictionary.get("industry_name")
    )
    if not station_name and fs_id:
        try:
            fs_row = await DatabaseHandler.execute_query(
                "SELECT name FROM public.industry WHERE id = $1 LIMIT 1;",
                params=[fs_id],
            )
            station_name = _extract_string_val(fs_row)
        except Exception as ex:
            error_logger.warning("Error fetching industry.name: %s", str(ex))

    if not station_name and move_id:
        try:
            mv_res = await DatabaseHandler.execute_query(
                """SELECT fs.name
                   FROM public.account_move m
                   JOIN public.industry fs ON fs.id = m.industry_id
                   WHERE m.id = $1 LIMIT 1;""",
                params=[move_id],
            )
            station_name = _extract_string_val(mv_res)
        except Exception as ex:
            error_logger.warning("Error fetching account_move industry.name: %s", str(ex))

    return fs_id, station_name or "Industry"


async def _build_move_attachments(
    *,
    move_id: int,
    attach_pdf: bool,
    attached_reports: Optional[list[str]],
    start_date: Optional[str],
    end_date: Optional[str],
    manual_attachments: Optional[list[dict]],
    fs_id: Optional[int],
    station_name: str,
    user_id: int,
    admin_dispatch: bool,
) -> tuple[list[dict], Optional[dict]]:
    attachments: list[dict] = []

    if attach_pdf:
        try:
            pdf_bytes, pdf_filename = await InvoicePdfService.generate_invoice_pdf_bytes(
                move_id,
                is_admin=admin_dispatch,
            )
            attachments.append({
                "filename": pdf_filename,
                "content": pdf_bytes,
                "mime_type": "application/pdf",
            })
        except Exception as e:
            error_logger.error("Failed to generate invoice PDF attachment: %s", str(e))
            return [], {
                "code": 1,
                "status": False,
                "message": f"Failed to generate invoice PDF: {str(e)}",
            }

    reports = attached_reports or []
    if reports:
        inv_data = await InvoicePdfService.get_invoice_data(move_id)
        cust_name = inv_data.get("mobile_user_name") or "Walk-in Customer"
        doc_date = str(inv_data.get("move_date") or "")

        if "partner_ledger" in reports:
            try:
                ledger_bytes, ledger_filename = await InvoicePdfService.generate_partner_ledger_pdf_bytes(
                    move_id=move_id,
                    partner_id=inv_data.get("mobile_user_id"),
                    auth_user_id=user_id,
                    industry_id=fs_id,
                    start_date=start_date,
                    end_date=end_date,
                )
                attachments.append({
                    "filename": ledger_filename,
                    "content": ledger_bytes,
                    "mime_type": "application/pdf",
                })
            except Exception as e:
                error_logger.error("Failed to generate partner ledger attachment: %s", str(e))

        if "outstanding_summary" in reports:
            try:
                out_bytes, out_filename = build_dummy_outstanding_summary_pdf(cust_name, station_name, doc_date)
                attachments.append({
                    "filename": out_filename,
                    "content": out_bytes,
                    "mime_type": "application/pdf",
                })
            except Exception as e:
                error_logger.error("Failed to generate outstanding summary attachment: %s", str(e))

    attachments.extend(_decode_manual_attachments(manual_attachments))
    return attachments, None


async def _build_payment_attachments(
    *,
    payment_id: int,
    attach_pdf: bool,
    manual_attachments: Optional[list[dict]],
    industry_id: Optional[int],
    is_super_user: bool,
    admin_dispatch: bool,
) -> tuple[list[dict], Optional[dict]]:
    attachments: list[dict] = []
    if attach_pdf:
        try:
            pdf_bytes, pdf_filename = await InvoicePdfService.generate_account_payment_pdf_bytes(
                payment_id=payment_id,
                authorized_industry_id=industry_id,
                is_super_user=is_super_user,
                is_admin=admin_dispatch,
            )
            attachments.append({
                "filename": pdf_filename,
                "content": pdf_bytes,
                "mime_type": "application/pdf",
            })
        except Exception as ex:
            error_logger.error("Failed to generate payment PDF attachment: %s", str(ex))
            return [], {
                "code": 1,
                "status": False,
                "message": f"Failed to generate payment PDF: {str(ex)}",
            }

    attachments.extend(_decode_manual_attachments(manual_attachments))
    return attachments, None


async def _persist_default_template(
    *,
    template_type: str,
    subject: str,
    body_html: str,
    attach_pdf: Optional[bool],
    fs_id: Optional[int],
    admin_dispatch: bool,
) -> None:
    if admin_dispatch:
        save_payload = {
            "type": template_type,
            "template_scope": "admin",
            "subject": subject,
            "body_html": body_html,
            "attach_pdf": attach_pdf,
        }
        save_procedure = "public.save_admin_email_template"
    else:
        save_payload = {
            "template_type": template_type,
            "subject": subject,
            "body_html": body_html,
            "attach_pdf": attach_pdf,
            "industry_id": fs_id,
        }
        save_procedure = "public.save_owner_default_email_template"

    save_res = await DatabaseHandler.execute_query(
        f"CALL {save_procedure}($1)",
        params=[json.dumps(save_payload)],
    )
    if not save_res.get("status"):
        error_logger.warning(
            "Failed to save %s template during send: %s",
            "admin" if admin_dispatch else "owner",
            save_res,
        )


async def _resolve_cloakroom_dm_context(
    *,
    user_data: dict,
    dictionary: dict,
    industry_id: Optional[int],
    target_email: Optional[str],
) -> tuple[Optional[dict], Optional[dict]]:
    if not (user_data.get("is_super_user") or user_data.get("client_can_chat")):
        return None, {"code": 1, "status": False, "message": "Access Denied. Chat permission is required."}

    if not industry_id:
        return None, {"code": 1, "status": False, "message": "No active fuel station selected."}

    clean_target_email = (target_email or "").strip().lower()
    if not clean_target_email:
        return None, {
            "code": 1,
            "status": False,
            "message": "Customer/Vendor email is required to send a Cloakroom message.",
        }

    fs_res = await DatabaseHandler.execute_query(
        "SELECT cloakroom_api_key FROM industry WHERE id = $1 LIMIT 1",
        params=[int(industry_id)],
    )
    workspace_api_key = fs_res.get("data") if fs_res.get("status") else None
    if not workspace_api_key or not isinstance(workspace_api_key, str):
        return None, {
            "code": 1,
            "status": False,
            "message": "Cloakroom chat is not active for this fuel station.",
        }

    sender_user_id = user_data.get("user_id") or dictionary.get("user_id")
    if not sender_user_id:
        return None, {"code": 1, "status": False, "message": "Logged-in user session not found."}

    sender_res = await DatabaseHandler.execute_query(
        "SELECT email FROM mobile_users WHERE id = $1 LIMIT 1",
        params=[int(sender_user_id)],
    )
    sender_email = (_extract_string_val(sender_res) or "").strip().lower()
    if not sender_email:
        return None, {"code": 1, "status": False, "message": "Logged-in user email not found."}

    sess_res = await get_cloakroom_workspace_session(
        workspace_api_key=workspace_api_key,
        user_email=sender_email,
        target_email=clean_target_email,
    )
    if not sess_res.get("status"):
        return None, {
            "code": 1,
            "status": False,
            "message": sess_res.get("message") or "Unable to initialize Cloakroom workspace session.",
        }

    sess_data = sess_res.get("data") or {}
    if not sess_data.get("is_connected") or not sess_data.get("cloakroom_token") or not sess_data.get("workspace_id"):
        return None, {
            "code": 1,
            "status": False,
            "message": "Your account is not connected to Cloakroom chat on this station.",
        }

    if not sess_data.get("is_target_connected") or not sess_data.get("conversation_id"):
        return None, {
            "code": 1,
            "status": False,
            "message": "This customer/vendor has not accepted their Cloakroom workspace invitation yet.",
        }

    return {
        "cloakroom_token": sess_data["cloakroom_token"],
        "workspace_id": int(sess_data["workspace_id"]),
        "conversation_id": int(sess_data["conversation_id"]),
    }, None


@router.post(
    "/send-prepared-email",
    tags=["Email Templates"],
    summary="Send Prepared Invoice/Bill Email",
    description="Sends composed email via Admin SMTP with attached invoice and requested customer reports (Ledger, Outstanding).",
)
@log_api_activity("EmailTemplate", "SendPreparedEmail")
@login_required
async def send_prepared_email(
    request: Request,
    body: SendPreparedEmailRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Dispatches composed email through Admin SMTP.
    - If attach_pdf is True: attaches the official invoice PDF.
    - If attached_reports has 'partner_ledger': compiles and attaches Customer Ledger PDF.
    - If attached_reports has 'outstanding_summary': compiles and attaches Outstanding Dues PDF.
    - Guarantees Reply-To is set to station owner's email address.
    - If save_as_default is True: persists this subject and body structure as the station default, or as the admin master template for admin dispatch.
    """
    response = {"code": 0, "status": True}

    if not (
        dictionary["data"].get("is_super_user")
        or dictionary["data"].get("client_manage_invoices")
        or dictionary["data"].get("client_create_invoice")
        or dictionary["data"].get("client_manage_bills")
        or dictionary["data"].get("client_create_bill")
    ):
        return {"code": 1, "message": "Access Denied.", "status": False}

    admin_dispatch = bool((dictionary.get("data") or {}).get("admin_email_dispatch"))
    fs_id, station_name = await _resolve_move_station_context(
        move_id=body.move_id,
        user_data=dictionary.get("data") or {},
        dictionary=dictionary,
        admin_dispatch=admin_dispatch,
    )

    # Resolve Station Owner email
    owner_email = None if admin_dispatch else await _resolve_station_owner_email(
        fs_id, dictionary["data"].get("email")
    )
    reply_email_target = owner_email or (body.reply_to or "").strip()
    if reply_email_target:
        final_reply_to = f"{station_name} <{reply_email_target}>" if station_name else reply_email_target
    else:
        final_reply_to = None

    user_id = (dictionary.get("data") or {}).get("user_id") or dictionary.get("user_id") or 0
    attachments, attach_err = await _build_move_attachments(
        move_id=body.move_id,
        attach_pdf=bool(body.attach_pdf),
        attached_reports=body.attached_reports,
        start_date=body.start_date,
        end_date=body.end_date,
        manual_attachments=body.manual_attachments,
        fs_id=fs_id,
        station_name=station_name,
        user_id=user_id,
        admin_dispatch=admin_dispatch,
    )
    if attach_err:
        return attach_err

    # Strip any trailing blank lines/empty tags while preserving all breaks in between
    cleaned_body_html = _strip_trailing_empty_content(body.body_html or "")
    email_body_html = _apply_prepared_email_body_spacing(cleaned_body_html)

    # Render user-composed body inside the master base_email template with station branding
    try:
        header_footer_data = await EmailHandler.get_email_header_footer_data()
        template = EmailHandler._template_env.get_template("email_templates/prepared_invoice_email.html")
        email_render_data = {
            **header_footer_data,
            "industry_name": station_name,
            "show_industry_name": not admin_dispatch,
            "body_html": email_body_html,
        }
        final_html_body = template.render(**email_render_data)
    except Exception as ex:
        error_logger.warning("Error rendering base_email template for invoice dispatch: %s", str(ex))
        final_html_body = email_body_html

    # Dispatch email via Admin SMTP
    send_res = await EmailHandler.send_invoice_email_with_attachments(
        recipient_email=body.recipient_email,
        subject=body.subject,
        html_body=final_html_body,
        from_name=station_name,
        reply_to=final_reply_to,
        cc=body.cc,
        bcc=body.bcc,
        attachments=attachments,
        document_type=body.template_type,
        document_pdf_attached=bool(body.attach_pdf),
    )

    if not send_res.get("status"):
        return send_res

    # Optionally persist template changes if requested
    if body.save_as_default:
        try:
            tpl_sub, tpl_body = await _detokenize_to_template(
                subject=body.subject,
                body_html=cleaned_body_html,
                move_id=body.move_id,
                template_type=body.template_type,
                industry_id=fs_id,
            )
            await _persist_default_template(
                template_type=body.template_type,
                subject=tpl_sub,
                body_html=tpl_body,
                attach_pdf=body.attach_pdf,
                fs_id=fs_id,
                admin_dispatch=admin_dispatch,
            )
        except Exception as e:
            error_logger.warning("Failed to save email template during send: %s", str(e))

    response["message"] = send_res.get("message") or "Email sent successfully with attachments."
    return response


@router.post(
    "/send-client-overdue-statement-email",
    tags=["Email Templates"],
    summary="Send Client Overdue Statement Email",
    description="Sends a composed partner-level overdue statement email via Admin SMTP and optionally attaches the overdue statement PDF.",
)
@log_api_activity("EmailTemplate", "SendClientOverdueStatementEmail")
@login_required
async def send_client_overdue_statement_email(
    request: Request,
    body: SendClientOverdueStatementEmailRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Dispatches a partner-level overdue statement email through Admin SMTP.
    - Operates at partner level; no invoice/bill ID is required.
    - If attach_pdf is True: attaches the same overdue statement PDF generated for preview/download.
    - Manual attachments are preserved.
    - Reply-To is the station owner's email address.
    - If save_as_default is True: persists this subject/body as the station's overdue statement default.
    """
    response = {"code": 0, "status": True}

    user_data = dictionary.get("data") or {}
    if not (user_data.get("is_super_user") or user_data.get("client_manage_partner_ledger")):
        return {"code": 1, "message": "Access Denied.", "status": False}

    user_id = user_data.get("user_id") or dictionary.get("user_id")
    if type(user_id) is not int or user_id <= 0:
        return {
            "code": 1,
            "message": "Authenticated user is required to send the overdue statement email.",
            "status": False,
        }

    is_super_user = bool(user_data.get("is_super_user"))
    session_fs_id = user_data.get("industry_id") or dictionary.get("industry_id")
    requested_fs_id = body.industry_id
    if not is_super_user:
        if requested_fs_id is not None and session_fs_id and int(requested_fs_id) != int(session_fs_id):
            return {"code": 1, "message": "Access denied for this fuel station.", "status": False}
        fs_id = session_fs_id or requested_fs_id
    else:
        fs_id = requested_fs_id or session_fs_id
    if type(fs_id) is not int or fs_id <= 0:
        return {"code": 1, "message": "industry_id must be a positive integer.", "status": False}

    station_name = user_data.get("industry_name") or dictionary.get("industry_name")
    if not station_name:
        try:
            fs_row = await DatabaseHandler.execute_query(
                "SELECT name FROM public.industry WHERE id = $1 LIMIT 1;",
                params=[fs_id],
            )
            station_name = _extract_string_val(fs_row)
        except Exception as ex:
            error_logger.warning("Error fetching industry.name: %s", str(ex))
    station_name = station_name or "Industry"

    # Reuse the same stored procedure as the overdue statement preview/download so the
    # partner, fuel station and statement data are resolved and isolated identically.
    statement_res = await DatabaseHandler.execute_query(
        "CALL public.get_client_overdue_statement($1)",
        params=[json.dumps({
            "user_id": user_id,
            "partner_id": body.partner_id,
            "industry_id": fs_id,
        })],
    )
    statement_data = statement_res.get("data") if statement_res.get("status") else None
    if not isinstance(statement_data, dict):
        return {"code": 1, "message": "Unable to retrieve overdue invoices.", "status": False}
    if statement_data.get("code") != 0 or statement_data.get("status") is not True:
        return statement_data

    documents = statement_data.get("data")
    if not isinstance(documents, list):
        return {"code": 1, "message": "Unable to retrieve overdue invoices.", "status": False}
    overdue_documents = [
        document for document in documents
        if isinstance(document, dict) and float(document.get("outstanding_amount") or 0) > 0
    ]
    if body.attach_pdf and not overdue_documents:
        return {"code": 1, "message": "No overdue entries are available for this partner.", "status": False}

    attachments: list[dict] = []
    if body.attach_pdf:
        try:
            # Import lazily because account_move imports the authentication decorators
            # from the mobile users module.
            from application.models.account_move import AccountMovePdfService

            pdf_bytes, pdf_filename = await AccountMovePdfService.generate_overdue_statement_pdf_bytes(
                statement_data,
                industry_id=fs_id,
            )
            attachments.append({
                "filename": pdf_filename,
                "content": pdf_bytes,
                "mime_type": "application/pdf",
            })
        except Exception as ex:
            error_logger.error("Failed to generate overdue statement PDF attachment: %s", str(ex))
            return {
                "code": 1,
                "message": f"Failed to generate overdue statement PDF: {str(ex)}",
                "status": False,
            }

    attachments.extend(_decode_manual_attachments(body.manual_attachments))

    # Resolve the trusted sender/reply-to from the station owner.
    owner_email = await _resolve_station_owner_email(fs_id, user_data.get("email"))
    reply_email_target = owner_email or (body.reply_to or "").strip()
    if reply_email_target:
        final_reply_to = f"{station_name} <{reply_email_target}>" if station_name else reply_email_target
    else:
        final_reply_to = None

    cleaned_body_html = _strip_trailing_empty_content(body.body_html or "")
    email_body_html = _apply_prepared_email_body_spacing(cleaned_body_html)

    try:
        header_footer_data = await EmailHandler.get_email_header_footer_data()
        template = EmailHandler._template_env.get_template("email_templates/prepared_invoice_email.html")
        email_render_data = {
            **header_footer_data,
            "industry_name": station_name,
            "show_industry_name": True,
            "body_html": email_body_html,
        }
        final_html_body = template.render(**email_render_data)
    except Exception as ex:
        error_logger.warning("Error rendering base_email template for overdue statement dispatch: %s", str(ex))
        final_html_body = email_body_html

    send_res = await EmailHandler.send_invoice_email_with_attachments(
        recipient_email=body.recipient_email,
        subject=body.subject,
        html_body=final_html_body,
        from_name=station_name,
        reply_to=final_reply_to,
        cc=body.cc,
        bcc=body.bcc,
        attachments=attachments,
        document_type="overdue",
        document_pdf_attached=bool(body.attach_pdf),
    )
    if not send_res.get("status"):
        return send_res

    if body.save_as_default:
        try:
            await _persist_default_template(
                template_type="overdue",
                subject=body.subject,
                body_html=cleaned_body_html,
                attach_pdf=body.attach_pdf,
                fs_id=fs_id,
                admin_dispatch=False,
            )
        except Exception as e:
            error_logger.warning("Failed to save overdue statement email template during send: %s", str(e))

    response["message"] = send_res.get("message") or "Overdue statement email sent successfully with attachments."
    return response


@router.post(
    "/send-prepared-payment-email",
    tags=["Email Templates"],
    summary="Send Prepared Payment Email",
    description="Sends a composed payment email via Admin SMTP and optionally attaches the payment PDF.",
)
@log_api_activity("EmailTemplate", "SendPreparedPaymentEmail")
@login_required
async def send_prepared_payment_email(
    request: Request,
    body: SendPreparedPaymentEmailRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """Send a payment email using the existing Admin SMTP and attachment pipeline."""
    user_data = dictionary.get("data") or {}
    if not (
        user_data.get("is_super_user")
        or user_data.get("client_manage_payments")
        or user_data.get("client_create_payment")
    ):
        return {"code": 1, "message": "Access Denied.", "status": False}

    payment_data = await InvoicePdfService.get_payment_data(body.payment_id)
    if not payment_data:
        return {"code": 1, "message": "Payment not found.", "status": False}

    admin_dispatch = bool(user_data.get("admin_email_dispatch"))
    is_super_user = bool(user_data.get("is_super_user"))
    session_fs_id = None if admin_dispatch else (user_data.get("industry_id") or dictionary.get("industry_id"))
    requested_fs_id = None if admin_dispatch else body.industry_id
    payment_fs_id = payment_data.get("industry_id")
    if requested_fs_id and payment_fs_id and str(requested_fs_id) != str(payment_fs_id):
        return {"code": 1, "message": "Payment does not belong to the requested fuel station.", "status": False}
    if admin_dispatch:
        industry_id = None
    elif is_super_user:
        industry_id = requested_fs_id or payment_fs_id
    else:
        if not session_fs_id:
            return {"code": 1, "message": "Fuel station access is required.", "status": False}
        if requested_fs_id and str(session_fs_id) != str(requested_fs_id):
            return {"code": 1, "message": "Access denied for this fuel station.", "status": False}
        industry_id = session_fs_id
    if not admin_dispatch and not industry_id:
        return {"code": 1, "message": "Fuel station ID is required.", "status": False}
    if not admin_dispatch and not is_super_user and str(payment_fs_id) != str(industry_id):
        return {"code": 1, "message": "Access denied for this payment.", "status": False}

    station_name = (
        payment_data.get("industry_name")
        if admin_dispatch
        else user_data.get("industry_name") or dictionary.get("industry_name") or payment_data.get("industry_name")
    ) or "Industry"
    owner_email = None if admin_dispatch else await _resolve_station_owner_email(
        industry_id,
        user_data.get("email"),
    )
    reply_email_target = owner_email or (body.reply_to or "").strip()
    final_reply_to = (
        f"{station_name} <{reply_email_target}>"
        if reply_email_target else None
    )

    attachments, attach_err = await _build_payment_attachments(
        payment_id=body.payment_id,
        attach_pdf=bool(body.attach_pdf),
        manual_attachments=body.manual_attachments,
        industry_id=industry_id,
        is_super_user=is_super_user,
        admin_dispatch=admin_dispatch,
    )
    if attach_err:
        return attach_err

    cleaned_body_html = _strip_trailing_empty_content(body.body_html or "")
    email_body_html = _apply_prepared_email_body_spacing(cleaned_body_html)
    try:
        header_footer_data = await EmailHandler.get_email_header_footer_data()
        template = EmailHandler._template_env.get_template("email_templates/prepared_invoice_email.html")
        final_html_body = template.render(
            **header_footer_data,
            industry_name=station_name,
            show_industry_name=not admin_dispatch,
            body_html=email_body_html,
        )
    except Exception as ex:
        error_logger.warning("Error rendering base email template for payment dispatch: %s", str(ex))
        final_html_body = email_body_html

    send_res = await EmailHandler.send_invoice_email_with_attachments(
        recipient_email=body.recipient_email,
        subject=body.subject,
        html_body=final_html_body,
        from_name=station_name,
        reply_to=final_reply_to,
        cc=body.cc,
        bcc=body.bcc,
        attachments=attachments,
        document_type="payment",
        document_pdf_attached=bool(body.attach_pdf),
    )
    if not send_res.get("status"):
        return send_res

    if body.save_as_default:
        try:
            template_subject, template_body = _detokenize_payment_to_template(
                subject=body.subject,
                body_html=cleaned_body_html,
                payment_data=payment_data,
            )
            await _persist_default_template(
                template_type="payment",
                subject=template_subject,
                body_html=template_body,
                attach_pdf=body.attach_pdf,
                fs_id=industry_id,
                admin_dispatch=admin_dispatch,
            )
        except Exception as ex:
            error_logger.warning("Failed to save payment email template during send: %s", str(ex))

    return {
        "code": 0,
        "status": True,
        "message": send_res.get("message") or "Payment email sent successfully with attachments.",
    }


@router.post(
    "/admin-send-prepared-email",
    tags=["Email Templates"],
    summary="Admin Send Prepared Invoice/Bill Email",
    description="Sends an admin-composed invoice or bill email through the existing SMTP and attachment pipeline.",
)
@log_api_activity("EmailTemplate", "AdminSendPreparedEmail")
@admin_login_required
async def admin_send_prepared_email(
    request: Request,
    body: SendPreparedEmailRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get("data") or {}
    if not (user_data.get("is_super_user") or user_data.get("admin_manage_master_data") or user_data.get("admin_manage_settings")):
        return {"code": 1, "message": "Access Denied.", "status": False}

    dispatch_user_data = dict(user_data)
    dispatch_user_data.update({"is_super_user": True, "admin_email_dispatch": True})
    dispatch_user_data.pop("industry_id", None)
    dispatch_user_data.pop("industry_name", None)
    dispatch_dictionary = dict(dictionary)
    dispatch_dictionary["data"] = dispatch_user_data
    admin_body = body
    # Reuse the established dispatch implementation after this route has applied admin auth.
    dispatch_handler = send_prepared_email.__wrapped__.__wrapped__
    return await dispatch_handler(request=request, body=admin_body, dictionary=dispatch_dictionary)


@router.post(
    "/admin-send-prepared-payment-email",
    tags=["Email Templates"],
    summary="Admin Send Prepared Payment Email",
    description="Sends an admin-composed payment email through the existing SMTP and attachment pipeline.",
)
@log_api_activity("EmailTemplate", "AdminSendPreparedPaymentEmail")
@admin_login_required
async def admin_send_prepared_payment_email(
    request: Request,
    body: SendPreparedPaymentEmailRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get("data") or {}
    if not (user_data.get("is_super_user") or user_data.get("admin_manage_master_data") or user_data.get("admin_manage_settings")):
        return {"code": 1, "message": "Access Denied.", "status": False}

    dispatch_user_data = dict(user_data)
    dispatch_user_data.update({"is_super_user": True, "admin_email_dispatch": True})
    dispatch_user_data.pop("industry_id", None)
    dispatch_user_data.pop("industry_name", None)
    dispatch_dictionary = dict(dictionary)
    dispatch_dictionary["data"] = dispatch_user_data
    admin_body = body.model_copy(update={"industry_id": None})
    dispatch_handler = send_prepared_payment_email.__wrapped__.__wrapped__
    return await dispatch_handler(request=request, body=admin_body, dictionary=dispatch_dictionary)


@router.post(
    "/send-prepared-message",
    tags=["Email Templates"],
    summary="Send Prepared Invoice/Bill Message to Cloakroom",
    description="Converts the composed invoice/bill body to Cloakroom Markdown, generates requested PDFs/reports, and dispatches to the linked Cloakroom 1:1 DM conversation.",
)
@log_api_activity("EmailTemplate", "SendPreparedMessage")
@login_required
async def send_prepared_message(
    request: Request,
    body: SendPreparedMessageRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get("data") or {}
    if not (
        user_data.get("is_super_user")
        or user_data.get("client_manage_invoices")
        or user_data.get("client_create_invoice")
        or user_data.get("client_manage_bills")
        or user_data.get("client_create_bill")
    ):
        return {"code": 1, "message": "Access Denied.", "status": False}

    try:
        fs_id, station_name = await _resolve_move_station_context(
            move_id=body.move_id,
            user_data=user_data,
            dictionary=dictionary,
            admin_dispatch=False,
        )

        target_email = (body.recipient_email or "").strip()
        if not target_email and body.move_id:
            try:
                partner_res = await DatabaseHandler.execute_query(
                    """SELECT mu.email
                       FROM public.account_move m
                       JOIN public.mobile_users mu ON mu.id = m.mobile_user_id
                       WHERE m.id = $1 LIMIT 1;""",
                    params=[body.move_id],
                )
                target_email = (_extract_string_val(partner_res) or "").strip()
            except Exception as ex:
                error_logger.warning("Error resolving partner email for move %s: %s", body.move_id, str(ex))

        dm_ctx, dm_err = await _resolve_cloakroom_dm_context(
            user_data=user_data,
            dictionary=dictionary,
            industry_id=fs_id,
            target_email=target_email,
        )
        if dm_err:
            return dm_err

        user_id = user_data.get("user_id") or dictionary.get("user_id") or 0
        attachments, attach_err = await _build_move_attachments(
            move_id=body.move_id,
            attach_pdf=bool(body.attach_pdf),
            attached_reports=body.attached_reports,
            start_date=body.start_date,
            end_date=body.end_date,
            manual_attachments=body.manual_attachments,
            fs_id=fs_id,
            station_name=station_name,
            user_id=user_id,
            admin_dispatch=False,
        )
        if attach_err:
            return attach_err

        cleaned_body_html = _strip_trailing_empty_content(body.body_html or "")
        markdown_content = _html_to_cloakroom_markdown(body.subject, cleaned_body_html)
        cloakroom_files = _attachments_to_cloakroom_files(attachments)

        send_res = await send_cloakroom_direct_message(
            cloakroom_token=dm_ctx["cloakroom_token"],
            workspace_id=dm_ctx["workspace_id"],
            conversation_id=dm_ctx["conversation_id"],
            content=markdown_content,
            files=cloakroom_files,
        )
        if not send_res.get("status"):
            return {
                "code": 1,
                "status": False,
                "message": send_res.get("message") or "Failed to send message to Cloakroom.",
            }

        if body.save_as_default:
            try:
                tpl_sub, tpl_body = await _detokenize_to_template(
                    subject=body.subject,
                    body_html=cleaned_body_html,
                    move_id=body.move_id,
                    template_type=body.template_type,
                    industry_id=fs_id,
                )
                await _persist_default_template(
                    template_type=body.template_type,
                    subject=tpl_sub,
                    body_html=tpl_body,
                    attach_pdf=body.attach_pdf,
                    fs_id=fs_id,
                    admin_dispatch=False,
                )
            except Exception as ex:
                error_logger.warning("Failed to save template during Cloakroom message send: %s", str(ex))

        return {
            "code": 0,
            "status": True,
            "message": "Message sent to Cloakroom successfully.",
            "data": send_res.get("data"),
        }
    except Exception as ex:
        error_logger.exception("Unhandled error in send_prepared_message for move %s", body.move_id)
        return {"code": 1, "status": False, "message": f"Failed to send Cloakroom message: {str(ex)}"}


@router.post(
    "/send-prepared-payment-message",
    tags=["Email Templates"],
    summary="Send Prepared Payment Message to Cloakroom",
    description="Converts the composed payment body to Cloakroom Markdown, attaches payment PDF/files, and dispatches to the linked Cloakroom 1:1 DM conversation.",
)
@log_api_activity("EmailTemplate", "SendPreparedPaymentMessage")
@login_required
async def send_prepared_payment_message(
    request: Request,
    body: SendPreparedPaymentMessageRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get("data") or {}
    if not (
        user_data.get("is_super_user")
        or user_data.get("client_manage_payments")
        or user_data.get("client_create_payment")
    ):
        return {"code": 1, "message": "Access Denied.", "status": False}

    try:
        payment_data = await InvoicePdfService.get_payment_data(body.payment_id)
        if not payment_data:
            return {"code": 1, "message": "Payment not found.", "status": False}

        is_super_user = bool(user_data.get("is_super_user"))
        session_fs_id = user_data.get("industry_id") or dictionary.get("industry_id")
        requested_fs_id = body.industry_id
        payment_fs_id = payment_data.get("industry_id")
        if requested_fs_id and payment_fs_id and str(requested_fs_id) != str(payment_fs_id):
            return {"code": 1, "message": "Payment does not belong to the requested fuel station.", "status": False}

        if is_super_user:
            industry_id = requested_fs_id or payment_fs_id
        else:
            if not session_fs_id:
                return {"code": 1, "message": "Fuel station access is required.", "status": False}
            if requested_fs_id and str(session_fs_id) != str(requested_fs_id):
                return {"code": 1, "message": "Access denied for this fuel station.", "status": False}
            industry_id = session_fs_id

        if not industry_id:
            return {"code": 1, "message": "Fuel station ID is required.", "status": False}
        if not is_super_user and str(payment_fs_id) != str(industry_id):
            return {"code": 1, "message": "Access denied for this payment.", "status": False}

        target_email = (
            (body.recipient_email or "").strip()
            or (payment_data.get("partner_email") or "").strip()
            or (payment_data.get("email") or "").strip()
        )
        if not target_email:
            try:
                partner_res = await DatabaseHandler.execute_query(
                    """SELECT mu.email
                       FROM public.account_payment p
                       JOIN public.mobile_users mu ON mu.id = p.mobile_user_id
                       WHERE p.id = $1 LIMIT 1;""",
                    params=[body.payment_id],
                )
                target_email = (_extract_string_val(partner_res) or "").strip()
            except Exception as ex:
                error_logger.warning("Error resolving partner email for payment %s: %s", body.payment_id, str(ex))

        dm_ctx, dm_err = await _resolve_cloakroom_dm_context(
            user_data=user_data,
            dictionary=dictionary,
            industry_id=industry_id,
            target_email=target_email,
        )
        if dm_err:
            return dm_err

        attachments, attach_err = await _build_payment_attachments(
            payment_id=body.payment_id,
            attach_pdf=bool(body.attach_pdf),
            manual_attachments=body.manual_attachments,
            industry_id=industry_id,
            is_super_user=is_super_user,
            admin_dispatch=False,
        )
        if attach_err:
            return attach_err

        cleaned_body_html = _strip_trailing_empty_content(body.body_html or "")
        markdown_content = _html_to_cloakroom_markdown(body.subject, cleaned_body_html)
        cloakroom_files = _attachments_to_cloakroom_files(attachments)

        send_res = await send_cloakroom_direct_message(
            cloakroom_token=dm_ctx["cloakroom_token"],
            workspace_id=dm_ctx["workspace_id"],
            conversation_id=dm_ctx["conversation_id"],
            content=markdown_content,
            files=cloakroom_files,
        )
        if not send_res.get("status"):
            return {
                "code": 1,
                "status": False,
                "message": send_res.get("message") or "Failed to send payment message to Cloakroom.",
            }

        if body.save_as_default:
            try:
                template_subject, template_body = _detokenize_payment_to_template(
                    subject=body.subject,
                    body_html=cleaned_body_html,
                    payment_data=payment_data,
                )
                await _persist_default_template(
                    template_type="payment",
                    subject=template_subject,
                    body_html=template_body,
                    attach_pdf=body.attach_pdf,
                    fs_id=industry_id,
                    admin_dispatch=False,
                )
            except Exception as ex:
                error_logger.warning("Failed to save payment template during Cloakroom message send: %s", str(ex))

        return {
            "code": 0,
            "status": True,
            "message": "Payment message sent to Cloakroom successfully.",
            "data": send_res.get("data"),
        }
    except Exception as ex:
        error_logger.exception("Unhandled error in send_prepared_payment_message for payment %s", body.payment_id)
        return {"code": 1, "status": False, "message": f"Failed to send Cloakroom message: {str(ex)}"}
