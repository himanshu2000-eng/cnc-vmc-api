from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, Literal

class DocumentRequest(BaseModel):
    base64_data: str = Field(..., description="Base64 encoded file content")
    filename: str = Field(..., description="File name")
    content_type: str = Field(..., description="MIME content type")


class GetIndustryListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "page": 1,
            "limit": 80,
            "search_word": "Station Alpha",
            "column": "name"
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number for pagination.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Number of records per page.", examples=[80])
    column: Optional[Literal["name", "company", "state", "city"]] = Field(None, description="Column name to apply search filter.", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search value used to filter records.", examples=["Station Alpha"])
    id: Optional[int] = Field(None, description="Optional customer/user ID to filter fuel stations by user relation.", examples=[1])
    mobile_user_id: Optional[int] = Field(None, description="Optional mobile user ID to filter fuel stations by user relation.", examples=[1])
    user_id: Optional[int] = Field(None, description="Optional user ID to filter fuel stations by user relation.", examples=[1])
    customer_id: Optional[int] = Field(None, description="Optional customer ID to filter fuel stations by user relation.", examples=[1])

    @model_validator(mode="after")
    def validate_search_filter(self):
        if bool(self.column) != bool(self.search_word):
            raise ValueError("column and search_word must be provided together.")
        return self

    @field_validator("column", "search_word")
    @classmethod
    def strip_values(cls, value):
        if value is None:
            return value
        value = value.strip()
        if not value:
            raise ValueError("Value cannot be empty")
        return value


class GetIndustryDropdownListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "search_word": "Station Alpha"
        }
    })

    search_word: Optional[str] = Field(None, description="Search value used to filter fuel station records.", examples=["Station Alpha"])

    @field_validator("search_word")
    @classmethod
    def strip_search_word(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return value
        value = value.strip()
        if not value:
            return None
        return value


class IndustryDetails(BaseModel):
    industry_type: Optional[Literal["manufacturing", "service", "hybrid"]] = None
    country_id: Optional[int] = None
    email: Optional[str] = None
    phone: Optional[str] = None
    website: Optional[str] = None
    gst_number: Optional[str] = None
    vat_number: Optional[str] = None
    cin_number: Optional[str] = None
    pincode: Optional[str] = None
    is_active: Optional[bool] = None


class CreateIndustryRequest(IndustryDetails):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Central Industry",
            "fuel_company_id": 1,
            "debit_invoice_code": "DEB001",
            "daily_invoice_code": "DLY001",
            "browser_debit_invoice_code": "BRW001",
            "browser_public_sales_invoice_code": "BRWP001",
            "day_start_time": "06:00:00"
        }
    })

    name: str = Field(..., min_length=1, description="Name of the fuel station.", examples=["Central Industry"])
    fuel_company_id: Optional[int] = Field(None, description="Associated fuel company ID.", examples=[1])
    debit_invoice_code: Optional[str] = Field(None, description="Debit invoice code.", examples=["DEB001"])
    daily_invoice_code: Optional[str] = Field(None, description="Daily invoice code.", examples=["DLY001"])
    browser_debit_invoice_code: Optional[str] = Field(None, description="Browser debit invoice code.", examples=["BRW001"])
    browser_public_sales_invoice_code: Optional[str] = Field(None, description="Browser public sales invoice code.", examples=["BRWP001"])
    day_start_time: Optional[str] = Field("06:00:00", description="Day start time (HH:MM:SS or HH:MM).", examples=["06:00:00"])
    street: Optional[str] = Field(None, description="Street address.", examples=["123 Fuel St"])
    city_id: Optional[int] = Field(None, gt=0, description="City master ID.", examples=[10])
    state_id: int = Field(..., gt=0, description="State master ID.", examples=[5])
    user_id: Optional[int] = Field(None, description="Optional mobile user ID to associate as Owner with the fuel station.", examples=[1])
    document: Optional[DocumentRequest] = Field(None, description="Station logo/profile image document attachment")
    default_sales_account_id: Optional[int] = Field(None, ge=1, description="Default Sales Income Account ID referencing account_account.")
    default_purchase_account_id: Optional[int] = Field(None, ge=1, description="Default Purchase Expense Account ID referencing account_account.")
    default_account_receivable_id: Optional[int] = Field(None, ge=1, description="Default Accounts Receivable Account ID referencing account_account.")
    default_account_payable_id: Optional[int] = Field(None, ge=1, description="Default Accounts Payable Account ID referencing account_account.")
    default_account_tax_received_id: Optional[int] = Field(None, ge=1, description="Default Output Tax Account ID referencing account_account.")
    default_account_tax_paid_id: Optional[int] = Field(None, ge=1, description="Default Input Tax Account ID referencing account_account.")
    default_payment_account_id: Optional[int] = Field(None, ge=1, description="Default Liquidity Payment Account ID referencing account_account.")
    default_inventory_account_id: Optional[int] = Field(None, ge=1, description="Default Inventory Valuation Account ID referencing account_account.")
    default_cogs_account_id: Optional[int] = Field(None, ge=1, description="Default COGS Account ID referencing account_account.")
    override_reporting: Optional[bool] = Field(False, description="Flag indicating if station overrides owner reporting details.")
    reporting_company_name: Optional[str] = Field(None, description="Station-specific reporting company name.")
    reporting_phone: Optional[str] = Field(None, description="Station-specific reporting phone.")
    reporting_email: Optional[str] = Field(None, description="Station-specific reporting email.")
    reporting_gst_number: Optional[str] = Field(None, description="Station-specific GST number.")
    reporting_vat_number: Optional[str] = Field(None, description="Station-specific VAT number.")
    reporting_cin_number: Optional[str] = Field(None, description="Station-specific CIN number.")
    reporting_logo_id: Optional[int] = Field(None, description="Attachment ID of station reporting logo.")
    reporting_logo: Optional[DocumentRequest] = Field(None, description="Station reporting logo document attachment.")
    reporting_theme_color: Optional[str] = Field("#094E90", description="Station reporting theme color.")
    reporting_street: Optional[str] = Field(None, description="Station reporting street address.")
    reporting_city_id: Optional[int] = Field(None, description="City ID for station reporting address.")
    reporting_state_id: Optional[int] = Field(None, description="State ID for station reporting address.")
    reporting_country_id: Optional[int] = Field(None, description="Country ID for station reporting address.")
    reporting_pincode: Optional[str] = Field(None, description="Pincode for station reporting address.")

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("Fuel station name cannot be empty")
        return value


class UpdateIndustryRequest(IndustryDetails):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "res_id": 1,
            "name": "Updated Central Station",
            "fuel_company_id": 1,
            "debit_invoice_code": "DEB002",
            "daily_invoice_code": "DLY002",
            "browser_debit_invoice_code": "BRW002",
            "browser_public_sales_invoice_code": "BRWP002",
            "day_start_time": "07:00:00"
        }
    })

    res_id: int = Field(..., gt=0, description="ID of the fuel station record to update.", examples=[1])
    name: Optional[str] = Field(None, min_length=1, description="Updated name of the fuel station.", examples=["Updated Central Station"])
    fuel_company_id: Optional[int] = Field(None, description="Associated fuel company ID.", examples=[1])
    debit_invoice_code: Optional[str] = Field(None, description="Debit invoice code.", examples=["DEB002"])
    daily_invoice_code: Optional[str] = Field(None, description="Daily invoice code.", examples=["DLY002"])
    browser_debit_invoice_code: Optional[str] = Field(None, description="Browser debit invoice code.", examples=["BRW002"])
    browser_public_sales_invoice_code: Optional[str] = Field(None, description="Browser public sales invoice code.", examples=["BRWP002"])
    day_start_time: Optional[str] = Field(None, description="Day start time (HH:MM:SS or HH:MM).", examples=["07:00:00"])
    street: Optional[str] = Field(None, description="Updated street address.", examples=["123 Fuel St"])
    city_id: Optional[int] = Field(None, gt=0, description="Updated city master ID.", examples=[10])
    state_id: Optional[int] = Field(None, gt=0, description="Updated state master ID.", examples=[5])
    document: Optional[DocumentRequest] = Field(None, description="Station logo/profile image document attachment")
    default_sales_account_id: Optional[int] = Field(None, ge=1, description="Default Sales Income Account ID referencing account_account.")
    default_purchase_account_id: Optional[int] = Field(None, ge=1, description="Default Purchase Expense Account ID referencing account_account.")
    default_account_receivable_id: Optional[int] = Field(None, ge=1, description="Default Accounts Receivable Account ID referencing account_account.")
    default_account_payable_id: Optional[int] = Field(None, ge=1, description="Default Accounts Payable Account ID referencing account_account.")
    default_account_tax_received_id: Optional[int] = Field(None, ge=1, description="Default Output Tax Account ID referencing account_account.")
    default_account_tax_paid_id: Optional[int] = Field(None, ge=1, description="Default Input Tax Account ID referencing account_account.")
    default_payment_account_id: Optional[int] = Field(None, ge=1, description="Default Liquidity Payment Account ID referencing account_account.")
    default_inventory_account_id: Optional[int] = Field(None, ge=1, description="Default Inventory Valuation Account ID referencing account_account.")
    default_cogs_account_id: Optional[int] = Field(None, ge=1, description="Default COGS Account ID referencing account_account.")
    override_reporting: Optional[bool] = Field(False, description="Flag indicating if station overrides owner reporting details.")
    reporting_company_name: Optional[str] = Field(None, description="Station-specific reporting company name.")
    reporting_phone: Optional[str] = Field(None, description="Station-specific reporting phone.")
    reporting_email: Optional[str] = Field(None, description="Station-specific reporting email.")
    reporting_gst_number: Optional[str] = Field(None, description="Station-specific GST number.")
    reporting_vat_number: Optional[str] = Field(None, description="Station-specific VAT number.")
    reporting_cin_number: Optional[str] = Field(None, description="Station-specific CIN number.")
    reporting_logo_id: Optional[int] = Field(None, description="Attachment ID of station reporting logo.")
    reporting_logo: Optional[DocumentRequest] = Field(None, description="Station reporting logo document attachment.")
    reporting_theme_color: Optional[str] = Field("#094E90", description="Station reporting theme color.")
    reporting_street: Optional[str] = Field(None, description="Station reporting street address.")
    reporting_city_id: Optional[int] = Field(None, description="City ID for station reporting address.")
    reporting_state_id: Optional[int] = Field(None, description="State ID for station reporting address.")
    reporting_country_id: Optional[int] = Field(None, description="Country ID for station reporting address.")
    reporting_pincode: Optional[str] = Field(None, description="Pincode for station reporting address.")

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: Optional[str]) -> Optional[str]:
        if value is not None:
            value = value.strip()
            if not value:
                raise ValueError("Fuel station name cannot be empty")
        return value


class UpdateIndustryProfileImageRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "base64_data": "data:image/png;base64,...",
            "filename": "logo.png",
            "content_type": "image/png"
        }
    })

    base64_data: str = Field(..., description="Base64 encoded file content", examples=["data:image/png;base64,..."])
    filename: str = Field(..., description="File name", examples=["logo.png"])
    content_type: str = Field(..., description="MIME content type", examples=["image/png"])
    id: Optional[int] = Field(None, description="Optional fuel station ID", examples=[1])
    res_id: Optional[int] = Field(None, description="Optional fuel station ID", examples=[1])
    industry_id: Optional[int] = Field(None, description="Optional fuel station ID", examples=[1])


class ComputeStandardDensityRequest(BaseModel):
    temperature: float = Field(..., example=25.0, description="Observed temperature in Celsius")
    density: float = Field(..., example=730.0, description="Observed density in kg/m3")


class GetIndustryReportingRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1
        }
    })

    industry_id: int = Field(..., gt=0, description="Fuel station ID to fetch reporting details for.")


class GetClientIndustryReportingRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1
        }
    })

    industry_id: Optional[int] = Field(None, gt=0, description="Fuel station ID to fetch reporting details for. If omitted, uses the active station from user session.")


class SaveIndustryReportingRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1,
            "override_reporting": True,
            "reporting_company_name": "Highway Industry",
            "reporting_phone": "+91 9876543210",
            "reporting_email": "highway@example.com",
            "reporting_gst_number": "GST12345",
            "reporting_vat_number": "VAT12345",
            "reporting_cin_number": "CIN12345",
            "reporting_theme_color": "#094E90",
            "reporting_label_color": "#0f172a",
            "reporting_value_color": "#212529",
            "reporting_table_header_color": "#ffffff",
            "reporting_street": "Main Highway 10",
            "reporting_city_id": 1,
            "reporting_state_id": 1,
            "reporting_country_id": 1,
            "reporting_pincode": "360001"
        }
    })

    industry_id: int = Field(..., gt=0, description="Fuel station ID to update reporting details for.")
    override_reporting: Optional[bool] = Field(False, description="Flag indicating if station overrides owner reporting details.")
    reporting_company_name: Optional[str] = Field(None, description="Station-specific reporting company name.")
    reporting_phone: Optional[str] = Field(None, description="Station-specific reporting phone.")
    reporting_email: Optional[str] = Field(None, description="Station-specific reporting email.")
    reporting_gst_number: Optional[str] = Field(None, description="Station-specific GST number.")
    reporting_vat_number: Optional[str] = Field(None, description="Station-specific VAT number.")
    reporting_cin_number: Optional[str] = Field(None, description="Station-specific CIN number.")
    reporting_logo_id: Optional[int] = Field(None, description="Attachment ID of station reporting logo.")
    reporting_logo: Optional[DocumentRequest] = Field(None, description="Station reporting logo document attachment.")
    reporting_theme_color: Optional[str] = Field("#094E90", description="Station reporting theme color.")
    reporting_label_color: Optional[str] = Field(None, description="HEX color for reporting document labels.", examples=["#0f172a"])
    reporting_value_color: Optional[str] = Field(None, description="HEX color for reporting document values.", examples=["#212529"])
    reporting_street: Optional[str] = Field(None, description="Station reporting street address.")
    reporting_city_id: Optional[int] = Field(None, description="City ID for station reporting address.")
    reporting_state_id: Optional[int] = Field(None, description="State ID for station reporting address.")
    reporting_country_id: Optional[int] = Field(None, description="Country ID for station reporting address.")
    reporting_pincode: Optional[str] = Field(None, description="Pincode for station reporting address.")


class SaveClientIndustryReportingRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1,
            "override_reporting": True,
            "reporting_company_name": "Highway Industry",
            "reporting_phone": "+91 9876543210",
            "reporting_email": "highway@example.com",
            "reporting_gst_number": "GST12345",
            "reporting_vat_number": "VAT12345",
            "reporting_cin_number": "CIN12345",
            "reporting_theme_color": "#094E90",
            "reporting_label_color": "#0f172a",
            "reporting_value_color": "#212529",
            "reporting_table_header_color": "#ffffff",
            "reporting_street": "Main Highway 10",
            "reporting_city_id": 1,
            "reporting_state_id": 1,
            "reporting_country_id": 1,
            "reporting_pincode": "360001"
        }
    })

    industry_id: Optional[int] = Field(None, gt=0, description="Fuel station ID to update reporting details for. If omitted, uses active station.")
    override_reporting: Optional[bool] = Field(False, description="Flag indicating if station overrides owner reporting details.")
    reporting_company_name: Optional[str] = Field(None, description="Reporting company name.")
    reporting_phone: Optional[str] = Field(None, description="Reporting phone.")
    reporting_email: Optional[str] = Field(None, description="Reporting email.")
    reporting_gst_number: Optional[str] = Field(None, description="GST number.")
    reporting_vat_number: Optional[str] = Field(None, description="VAT number.")
    reporting_cin_number: Optional[str] = Field(None, description="CIN number.")
    reporting_logo_id: Optional[int] = Field(None, description="Attachment ID of reporting logo.")
    reporting_logo: Optional[DocumentRequest] = Field(None, description="Reporting logo document attachment.")
    reporting_watermark_logo: Optional[DocumentRequest] = Field(None, description="Watermark logo image document attachment.")
    reporting_theme_color: Optional[str] = Field("#094E90", description="Reporting theme color.")
    reporting_label_color: Optional[str] = Field(None, description="HEX color for reporting document labels.", examples=["#0f172a"])
    reporting_value_color: Optional[str] = Field(None, description="HEX color for reporting document values.", examples=["#212529"])
    reporting_table_header_color: Optional[str] = Field(None, description="HEX font color for reporting table headers.", examples=["#ffffff"])
    reporting_street: Optional[str] = Field(None, description="Reporting street address.")
    reporting_city_id: Optional[int] = Field(None, description="City ID for reporting address.")
    reporting_state_id: Optional[int] = Field(None, description="State ID for reporting address.")
    reporting_country_id: Optional[int] = Field(None, description="Country ID for reporting address.")
    reporting_pincode: Optional[str] = Field(None, description="Pincode for reporting address.")


class GetClientIndustryDataRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1
        }
    })

    industry_id: Optional[int] = Field(None, gt=0, description="Fuel station ID to fetch details for. If omitted, uses active station.")


class SaveClientIndustryDataRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1,
            "name": "Central Industry",
            "debit_invoice_code": "DEB001",
            "daily_invoice_code": "DLY001",
            "browser_debit_invoice_code": "BRW001",
            "browser_public_sales_invoice_code": "BRWP001",
            "day_start_time": "06:00:00",
            "street": "123 Fuel St",
            "state_id": 5,
            "city_id": 10
        }
    })

    industry_id: Optional[int] = Field(None, gt=0, description="Fuel station ID to update. If omitted, uses active station.")
    name: Optional[str] = Field(None, description="Name of the fuel station.", examples=["Central Industry"])
    debit_invoice_code: Optional[str] = Field(None, description="Debit invoice code.", examples=["DEB001"])
    daily_invoice_code: Optional[str] = Field(None, description="Daily invoice code.", examples=["DLY001"])
    browser_debit_invoice_code: Optional[str] = Field(None, description="Browser debit invoice code.", examples=["BRW001"])
    browser_public_sales_invoice_code: Optional[str] = Field(None, description="Browser public sales invoice code.", examples=["BRWP001"])
    day_start_time: Optional[str] = Field(None, description="Day start time (HH:MM:SS or HH:MM).", examples=["06:00:00"])
    street: Optional[str] = Field(None, description="Street address.", examples=["123 Fuel St"])
    city_id: Optional[int] = Field(None, ge=0, description="City master ID.", examples=[10])
    state_id: Optional[int] = Field(None, ge=0, description="State master ID.", examples=[5])
    document: Optional[DocumentRequest] = Field(None, description="Station logo/profile image document attachment")

    @field_validator("name")
    @classmethod
    def validate_name_not_empty(cls, value: Optional[str]) -> Optional[str]:
        if value is not None:
            value = value.strip()
            if not value:
                raise ValueError("Fuel station name cannot be empty")
        return value
