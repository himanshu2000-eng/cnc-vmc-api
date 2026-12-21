from pydantic import BaseModel, Field, ConfigDict, field_validator
from typing import Optional
from application.schemas.request.industry import DocumentRequest


class UpdateSettingsFormRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "name": "The Nordic Bank",
            "logo_url": "https://example.com/uploads/logo.png",
            "email": "support@nordicbank.com",
            "tagline": "Seamless Currency Transfers, Anytime, Anywhere!",
            "username": "admin@example.com",
            "password": "password123",
            "server": "smtp.example.com",
            "default_sender": "admin@example.com",
            "port": 587,
            "use_tls": True,
            "use_ssl": False
        }
    })

    id: Optional[int] = Field(None, description="Settings record ID to update.", examples=[1])
    name: Optional[str] = Field(None, description="Organization name.", examples=["The Nordic Bank"])
    logo_url: Optional[str] = Field(None, description="Logo URL.", examples=["https://example.com/uploads/logo.png"])
    email: Optional[str] = Field(None, description="Contact email address.", examples=["support@nordicbank.com"])
    tagline: Optional[str] = Field(None, description="Organization tagline.", examples=["Seamless Currency Transfers, Anytime, Anywhere!"])
    session_timeout: Optional[int] = Field(None, ge=1, description="Session timeout in minutes.", examples=[30])
    loan_interest_per: Optional[float] = Field(None, ge=0, description="Loan interest percentage.", examples=[8.5])
    overdue_interest_per: Optional[float] = Field(None, ge=0, description="Overdue interest percentage.", examples=[1.0])
    saving_interest_per: Optional[float] = Field(None, ge=0, description="Saving interest percentage.", examples=[4.5])
    grace_period: Optional[int] = Field(None, ge=0, description="Grace period in days.", examples=[7])

    # Mail Server Configuration
    username: Optional[str] = Field(None, description="SMTP username.", examples=["admin@example.com"])
    password: Optional[str] = Field(None, description="SMTP password.", examples=["password123"])
    server: Optional[str] = Field(None, description="SMTP server domain or host.", examples=["smtp.example.com"])
    default_sender: Optional[str] = Field(None, description="Default sender email.", examples=["admin@example.com"])
    port: Optional[int] = Field(None, ge=1, description="SMTP port.", examples=[587])
    use_tls: Optional[bool] = Field(None, description="Use TLS flag.", examples=[True])
    use_ssl: Optional[bool] = Field(None, description="Use SSL flag.", examples=[False])

    @field_validator("email", "default_sender")
    @classmethod
    def validate_email_format(cls, v: Optional[str]) -> Optional[str]:
        if v is not None:
            v = v.strip()
            if v and "@" not in v:
                raise ValueError("Invalid email address format.")
        return v


class SaveAdminReportingRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "reporting_company_name": "Fuel Station ERP",
            "reporting_phone": "+91 9876543210",
            "reporting_email": "reports@example.com",
            "reporting_gst_number": "GST12345",
            "reporting_theme_color": "#094E90",
            "reporting_label_color": "#0f172a",
            "reporting_value_color": "#212529",
            "reporting_table_header_color": "#ffffff",
            "reporting_street": "Main Road",
            "reporting_city_id": 1,
            "reporting_state_id": 1,
            "reporting_country_id": 1,
            "reporting_pincode": "360001",
        }
    })

    reporting_company_name: Optional[str] = Field(None, description="Admin reporting company name.")
    reporting_phone: Optional[str] = Field(None, description="Admin reporting contact phone.")
    reporting_email: Optional[str] = Field(None, description="Admin reporting contact email.")
    reporting_gst_number: Optional[str] = Field(None, description="Admin reporting GST number.")
    reporting_vat_number: Optional[str] = Field(None, description="Admin reporting VAT number.")
    reporting_cin_number: Optional[str] = Field(None, description="Admin reporting CIN number.")
    reporting_logo_id: Optional[int] = Field(None, description="Attachment ID for the admin reporting logo.")
    reporting_logo: Optional[DocumentRequest] = Field(None, description="Admin reporting logo upload.")
    reporting_watermark_logo_id: Optional[int] = Field(None, description="Attachment ID for the admin reporting watermark.")
    reporting_watermark_logo: Optional[DocumentRequest] = Field(None, description="Admin reporting watermark upload.")
    reporting_theme_color: Optional[str] = Field(None, description="Admin reporting theme HEX color.")
    reporting_street: Optional[str] = Field(None, description="Admin reporting street address.")
    reporting_city_id: Optional[int] = Field(None, description="Admin reporting city ID.")
    reporting_state_id: Optional[int] = Field(None, description="Admin reporting state ID.")
    reporting_country_id: Optional[int] = Field(None, description="Admin reporting country ID.")
    reporting_pincode: Optional[str] = Field(None, description="Admin reporting postal code.")
    reporting_label_color: Optional[str] = Field(None, description="Admin reporting label HEX color.")
    reporting_value_color: Optional[str] = Field(None, description="Admin reporting value HEX color.")
    reporting_table_header_color: Optional[str] = Field(None, description="Admin reporting table header HEX color.")

    @field_validator("reporting_email")
    @classmethod
    def validate_reporting_email(cls, value: Optional[str]) -> Optional[str]:
        if value is not None:
            value = value.strip()
            if value and "@" not in value:
                raise ValueError("Invalid reporting email address format.")
        return value


class EditAccountSettingsRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "default_sales_account_id": 10,
            "default_purchase_account_id": 12,
            "default_account_receivable_id": 5,
            "default_account_payable_id": 8,
            "default_account_tax_received_id": 15,
            "default_account_tax_paid_id": 16,
            "default_payment_account_id": 20,
            "default_inventory_account_id": 6,
            "default_cogs_account_id": 16
        }
    })

    default_sales_account_id: Optional[int] = Field(None, description="Default sales account ID.", examples=[10])
    default_purchase_account_id: Optional[int] = Field(None, description="Default purchase account ID.", examples=[12])
    default_account_receivable_id: Optional[int] = Field(None, description="Default account receivable ID.", examples=[5])
    default_account_payable_id: Optional[int] = Field(None, description="Default account payable ID.", examples=[8])
    default_account_tax_received_id: Optional[int] = Field(None, description="Default account tax received ID.", examples=[15])
    default_account_tax_paid_id: Optional[int] = Field(None, description="Default account tax paid ID.", examples=[16])
    default_payment_account_id: Optional[int] = Field(None, description="Default payment account ID.", examples=[20])
    default_inventory_account_id: Optional[int] = Field(None, description="Default inventory valuation asset account ID.", examples=[6])
    default_cogs_account_id: Optional[int] = Field(None, description="Default cost of goods sold (COGS) expense account ID.", examples=[16])

