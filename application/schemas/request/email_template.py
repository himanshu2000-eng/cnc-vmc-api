from pydantic import BaseModel, Field, ConfigDict, field_validator
from typing import Optional


class GetAdminEmailTemplateRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "type": "invoice",
            "template_scope": "admin",
            "move_id": 123
        }
    })
    type: str = Field(..., min_length=1, max_length=50, description="Template type ('invoice', 'bill', or 'payment')")
    template_scope: Optional[str] = Field("admin", description="Template scope: 'admin' or 'client'. Defaults to 'admin'.")
    move_id: Optional[int] = Field(None, gt=0, description="Optional invoice or bill move ID; when provided, due_date and due_amount return live values.")

    @field_validator("type")
    @classmethod
    def normalize_type(cls, value: str) -> str:
        trimmed = value.strip().lower()
        if not trimmed:
            raise ValueError("Type cannot be empty")
        return trimmed

    @field_validator("template_scope")
    @classmethod
    def normalize_template_scope(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return "admin"
        trimmed = value.strip().lower()
        if trimmed not in {"admin", "client"}:
            raise ValueError("template_scope must be either 'admin' or 'client'")
        return trimmed


class GetClientEmailTemplateRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "type": "invoice",
            "industry_id": 1,
            "force_system_default": False
        }
    })
    type: str = Field(..., min_length=1, max_length=50, description="Template type ('invoice', 'bill', or 'payment')")
    industry_id: Optional[int] = Field(None, gt=0, description="Optional fuel station ID. Uses active session station if omitted.")
    force_system_default: Optional[bool] = Field(False, description="If True, loads the global Admin System Default instead of customer override.")

    @field_validator("type")
    @classmethod
    def normalize_type(cls, value: str) -> str:
        trimmed = value.strip().lower()
        if not trimmed:
            raise ValueError("Type cannot be empty")
        return trimmed


class SaveAdminEmailTemplateRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "type": "invoice",
            "template_scope": "admin",
            "subject": "Tax Invoice {{invoice_number}} from {{industry_name}}",
            "body_html": "<p>Dear <span class=\"erp-variable\" data-var=\"customer_name\">{{customer_name}}</span>,</p>",
            "attach_pdf": True
        }
    })
    type: str = Field(..., min_length=1, max_length=50, description="Template type ('invoice', 'bill', or 'payment')")
    template_scope: Optional[str] = Field("admin", description="Template scope: 'admin' or 'client'. Defaults to 'admin'.")
    subject: str = Field(..., min_length=0, max_length=255, description="Email subject template")
    body_html: str = Field(..., min_length=0, description="Email body HTML template")
    attach_pdf: Optional[bool] = Field(True, description="Whether to attach the document PDF when sending email")

    @field_validator("type")
    @classmethod
    def normalize_type(cls, value: str) -> str:
        trimmed = value.strip().lower()
        if not trimmed:
            raise ValueError("Type cannot be empty")
        return trimmed

    @field_validator("template_scope")
    @classmethod
    def normalize_template_scope(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return "admin"
        trimmed = value.strip().lower()
        if trimmed not in {"admin", "client"}:
            raise ValueError("template_scope must be either 'admin' or 'client'")
        return trimmed


class GetInvoiceReminderTemplatesRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "template_scope": "admin"
        }
    })
    template_scope: Optional[str] = Field("admin", description="Template scope: 'admin' or 'client'. Defaults to 'admin'.")

    @field_validator("template_scope")
    @classmethod
    def normalize_template_scope(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return "admin"
        trimmed = value.strip().lower()
        if trimmed not in {"admin", "client"}:
            raise ValueError("template_scope must be either 'admin' or 'client'")
        return trimmed

    industry_id: Optional[int] = Field(
        None, gt=0, description="Fuel station ID whose owner reminder overrides are managed."
    )


class GetInvoiceReminderTemplateRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 12,
            "template_scope": "admin"
        }
    })
    id: int = Field(..., gt=0, description="Invoice reminder template ID")
    template_scope: Optional[str] = Field("admin", description="Template scope: 'admin' or 'client'. Defaults to 'admin'.")

    @field_validator("template_scope")
    @classmethod
    def normalize_template_scope(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return "admin"
        trimmed = value.strip().lower()
        if trimmed not in {"admin", "client"}:
            raise ValueError("template_scope must be either 'admin' or 'client'")
        return trimmed

    industry_id: Optional[int] = Field(
        None, gt=0, description="Fuel station ID whose owner reminder overrides are managed."
    )


class SaveInvoiceReminderTemplateRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 12,
            "template_scope": "admin",
            "reminder_direction": "after",
            "days_offset": 3,
            "subject": "Payment reminder for invoice {{invoice_number}}",
            "body_html": "<p>Dear {{customer_name}}, invoice {{invoice_number}} is due on {{due_date}}.</p>",
            "attach_pdf": True,
            "send_email": True,
            "send_cloakroom": False,
            "is_active": True
        }
    })
    id: Optional[int] = Field(None, gt=0, description="Existing reminder template ID; omit to create a new one.")
    template_scope: Optional[str] = Field("admin", description="Template scope: 'admin' or 'client'. Defaults to 'admin'.")
    reminder_direction: str = Field("after", description="Reminder direction relative to the due date: 'before' or 'after'.")
    days_offset: int = Field(3, ge=0, le=365, description="Number of days before/after the due date; 0 means on the due date.")
    subject: str = Field(..., min_length=0, max_length=255, description="Email subject template")
    body_html: str = Field(..., min_length=0, description="Email body HTML template")
    attach_pdf: Optional[bool] = Field(True, description="Whether to attach the invoice PDF when sending the reminder")

    send_email: Optional[bool] = Field(
        True, description="Deliver this reminder by email."
    )
    send_cloakroom: Optional[bool] = Field(
        False, description="Deliver this reminder as a Cloakroom chat message."
    )
    is_active: Optional[bool] = Field(
        True, description="Whether this reminder template is active and fires."
    )

    @field_validator("template_scope")
    @classmethod
    def normalize_template_scope(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return "admin"
        trimmed = value.strip().lower()
        if trimmed not in {"admin", "client"}:
            raise ValueError("template_scope must be either 'admin' or 'client'")
        return trimmed

    @field_validator("reminder_direction")
    @classmethod
    def normalize_reminder_direction(cls, value: str) -> str:
        trimmed = (value or "").strip().lower()
        if trimmed not in {"before", "after"}:
            raise ValueError("reminder_direction must be either 'before' or 'after'")
        return trimmed

    industry_id: Optional[int] = Field(
        None, gt=0, description="Fuel station ID whose owner reminder overrides are managed."
    )


class DeleteInvoiceReminderTemplateRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 12,
            "template_scope": "admin"
        }
    })
    id: int = Field(..., gt=0, description="Invoice reminder template ID")
    template_scope: Optional[str] = Field("admin", description="Template scope: 'admin' or 'client'. Defaults to 'admin'.")

    @field_validator("template_scope")
    @classmethod
    def normalize_template_scope(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return "admin"
        trimmed = value.strip().lower()
        if trimmed not in {"admin", "client"}:
            raise ValueError("template_scope must be either 'admin' or 'client'")
        return trimmed

    industry_id: Optional[int] = Field(
        None, gt=0, description="Fuel station ID whose owner reminder overrides are managed."
    )


class GetPreparedEmailRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "move_id": 123,
            "template_type": "invoice",
            "force_system_default": False
        }
    })
    move_id: int = Field(..., gt=0, description="Account move ID (invoice or bill)")
    template_type: str = Field("invoice", description="Template type ('invoice' or 'bill')")
    industry_id: Optional[int] = Field(None, gt=0, description="Optional fuel station ID. Resolved from the account move when omitted.")
    force_system_default: Optional[bool] = Field(
        False,
        description="If True, bypasses any owner custom template and returns the baseline Admin System Default with live values"
    )
    reminder_template_id: Optional[int] = Field(
        None,
        gt=0,
        description="Optional invoice overdue reminder template ID. When set, its subject/body replace the default invoice template for this prepared email."
    )


class GetPreparedPaymentEmailRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "payment_id": 123,
            "industry_id": 1,
            "force_system_default": False
        }
    })
    payment_id: int = Field(..., gt=0, description="Account payment ID")
    industry_id: Optional[int] = Field(None, gt=0, description="Optional fuel station ID. Uses active session station if omitted.")
    force_system_default: Optional[bool] = Field(
        False,
        description="If True, bypasses the owner template and uses the client-scoped system payment template."
    )


class SaveOwnerDefaultEmailTemplateRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "template_type": "invoice",
            "subject": "Tax Invoice {{invoice_number}} from {{industry_name}}",
            "body_html": "<p>Dear <span class=\"erp-variable\" data-var=\"customer_name\">{{customer_name}}</span>,</p>",
            "attach_pdf": True
        }
    })
    template_type: str = Field(..., min_length=1, max_length=50, description="Template type ('invoice', 'bill', or 'payment')")
    industry_id: Optional[int] = Field(None, gt=0, description="Optional fuel station ID.")
    subject: str = Field(..., min_length=0, max_length=255, description="Email subject template")
    body_html: str = Field(..., min_length=0, description="Email body HTML template")
    attach_pdf: Optional[bool] = Field(True, description="Whether to auto-attach the invoice/bill PDF")

    @field_validator("template_type")
    @classmethod
    def normalize_type(cls, value: str) -> str:
        trimmed = value.strip().lower()
        if not trimmed:
            raise ValueError("Template type cannot be empty")
        return trimmed


class PreviewEmailReportRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "move_id": 123,
            "report_type": "partner_ledger",
            "start_date": "2026-11-01",
            "end_date": "2026-11-30"
        }
    })
    move_id: int = Field(..., gt=0, description="Account move ID")
    report_type: str = Field(..., min_length=1, max_length=50, description="Report type ('invoice_pdf', 'partner_ledger', 'outstanding_summary')")
    start_date: Optional[str] = Field(None, description="Optional start date for partner ledger (YYYY-MM-DD)")
    end_date: Optional[str] = Field(None, description="Optional end date for partner ledger (YYYY-MM-DD)")

    @field_validator("report_type")
    @classmethod
    def normalize_report_type(cls, value: str) -> str:
        trimmed = value.strip().lower()
        if trimmed not in {"invoice_pdf", "partner_ledger", "outstanding_summary"}:
            raise ValueError("Invalid report type. Allowed: 'invoice_pdf', 'partner_ledger', 'outstanding_summary'")
        return trimmed


class SendPreparedEmailRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "move_id": 123,
            "template_type": "invoice",
            "recipient_email": "customer@example.com",
            "reply_to": "owner@station.com",
            "cc": "accounts@example.com",
            "bcc": "audit@station.com",
            "subject": "Tax Invoice INV/2026/001 from Downtown Station",
            "body_html": "<p>Dear Customer, your invoice is attached.</p>",
            "attach_pdf": True,
            "attached_reports": ["partner_ledger", "outstanding_summary"],
            "save_as_default": False
        }
    })
    move_id: int = Field(..., gt=0, description="Account move ID")
    template_type: str = Field("invoice", description="Template type ('invoice' or 'bill')")
    recipient_email: str = Field(..., min_length=3, max_length=1000, description="Recipient email address(es), comma-separated")
    reply_to: Optional[str] = Field(None, max_length=255, description="Reply-to email address")
    cc: Optional[str] = Field(None, description="Comma-separated CC emails")
    bcc: Optional[str] = Field(None, description="Comma-separated BCC emails")
    subject: str = Field(..., min_length=1, max_length=255, description="Email subject")
    body_html: str = Field(..., min_length=1, description="Email HTML body")
    attach_pdf: Optional[bool] = Field(True, description="Whether to attach the invoice PDF")
    attached_reports: Optional[list[str]] = Field(default=[], description="List of report types to attach")
    save_as_default: Optional[bool] = Field(False, description="Save changes as the station default template, or the admin master template on the admin send endpoint")
    start_date: Optional[str] = Field(None, description="Optional start date for partner ledger report (YYYY-MM-DD)")
    end_date: Optional[str] = Field(None, description="Optional end date for partner ledger report (YYYY-MM-DD)")
    manual_attachments: Optional[list[dict]] = Field(default=[], description="Manual file attachments with filename and content_base64")


class SendClientOverdueStatementEmailRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "partner_id": 45,
            "industry_id": 7,
            "recipient_email": "customer@example.com",
            "reply_to": "owner@station.com",
            "cc": "accounts@example.com",
            "bcc": "audit@station.com",
            "subject": "Overdue Statement from Downtown Station",
            "body_html": "<p>Dear Customer, please find your overdue statement attached.</p>",
            "attach_pdf": True,
            "save_as_default": False,
            "manual_attachments": [],
        }
    })
    partner_id: int = Field(..., gt=0, description="Partner ID")
    industry_id: Optional[int] = Field(None, gt=0, description="Fuel station ID the partner is assigned to")
    recipient_email: str = Field(..., min_length=3, max_length=1000, description="Recipient email address(es), comma-separated")
    reply_to: Optional[str] = Field(None, max_length=255, description="Reply-to email address")
    cc: Optional[str] = Field(None, description="Comma-separated CC emails")
    bcc: Optional[str] = Field(None, description="Comma-separated BCC emails")
    subject: str = Field(..., min_length=1, max_length=255, description="Email subject")
    body_html: str = Field(..., min_length=1, description="Email HTML body")
    attach_pdf: Optional[bool] = Field(True, description="Whether to attach the overdue statement PDF")
    save_as_default: Optional[bool] = Field(False, description="Save changes as the station default template")
    manual_attachments: Optional[list[dict]] = Field(default=[], description="Manual file attachments with filename and content_base64")


class SendPreparedPaymentEmailRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "payment_id": 123,
            "recipient_email": "customer@example.com",
            "reply_to": "owner@station.com",
            "subject": "Payment PMT/2026/00001 from Downtown Station",
            "body_html": "<p>Dear Customer, your payment receipt is attached.</p>",
            "attach_pdf": True,
            "save_as_default": False
        }
    })
    payment_id: int = Field(..., gt=0, description="Account payment ID")
    industry_id: Optional[int] = Field(None, gt=0, description="Optional fuel station ID. Uses the active session station if omitted.")
    recipient_email: str = Field(..., min_length=3, max_length=1000, description="Recipient email address(es), comma-separated")
    reply_to: Optional[str] = Field(None, max_length=255, description="Reply-to email address")
    cc: Optional[str] = Field(None, description="Comma-separated CC emails")
    bcc: Optional[str] = Field(None, description="Comma-separated BCC emails")
    subject: str = Field(..., min_length=1, max_length=255, description="Email subject")
    body_html: str = Field(..., min_length=1, description="Email HTML body")
    attach_pdf: Optional[bool] = Field(True, description="Whether to attach the payment PDF")
    save_as_default: Optional[bool] = Field(False, description="Save changes as the station payment template, or the admin payment master template on the admin send endpoint")
    manual_attachments: Optional[list[dict]] = Field(default=[], description="Manual file attachments with filename and content_base64")


class SendPreparedMessageRequest(BaseModel):
    move_id: int = Field(..., gt=0, description="Account move ID")
    template_type: str = Field("invoice", description="Template type ('invoice' or 'bill')")
    recipient_email: Optional[str] = Field(None, max_length=1000, description="Linked customer/vendor email address for Cloakroom DM lookup")
    subject: str = Field(..., min_length=1, max_length=255, description="Message subject")
    body_html: str = Field(..., min_length=1, description="Message HTML body (converted to Cloakroom Markdown)")
    attach_pdf: Optional[bool] = Field(True, description="Whether to attach the invoice/bill PDF")
    attached_reports: Optional[list[str]] = Field(default=[], description="List of report types to attach")
    save_as_default: Optional[bool] = Field(False, description="Save changes as the station default template")
    start_date: Optional[str] = Field(None, description="Optional start date for partner ledger report (YYYY-MM-DD)")
    end_date: Optional[str] = Field(None, description="Optional end date for partner ledger report (YYYY-MM-DD)")
    manual_attachments: Optional[list[dict]] = Field(default=[], description="Manual file attachments with filename and content_base64")


class SendPreparedPaymentMessageRequest(BaseModel):
    payment_id: int = Field(..., gt=0, description="Account payment ID")
    industry_id: Optional[int] = Field(None, gt=0, description="Optional fuel station ID. Uses the active session station if omitted.")
    recipient_email: Optional[str] = Field(None, max_length=1000, description="Linked customer/vendor email address for Cloakroom DM lookup")
    subject: str = Field(..., min_length=1, max_length=255, description="Message subject")
    body_html: str = Field(..., min_length=1, description="Message HTML body (converted to Cloakroom Markdown)")
    attach_pdf: Optional[bool] = Field(True, description="Whether to attach the payment PDF")
    save_as_default: Optional[bool] = Field(False, description="Save changes as the station payment template")
    manual_attachments: Optional[list[dict]] = Field(default=[], description="Manual file attachments with filename and content_base64")
