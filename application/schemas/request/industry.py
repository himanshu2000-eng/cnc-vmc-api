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
            "search_word": "Apex Manufacturing",
            "column": "name",
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number for pagination.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Number of records per page.", examples=[80])
    column: Optional[Literal["name", "industry_type", "state", "city", "email"]] = Field(
        None, description="Column name to apply search filter.", examples=["name"]
    )
    search_word: Optional[str] = Field(None, description="Search value used to filter records.")
    id: Optional[int] = Field(None, description="Optional user ID to filter industries by user relation.")
    mobile_user_id: Optional[int] = Field(None, description="Optional mobile user ID to filter industries.")
    user_id: Optional[int] = Field(None, description="Optional user ID to filter industries.")
    customer_id: Optional[int] = Field(None, description="Optional owner/customer ID to filter industries.")
    industry_type: Optional[Literal["manufacturing", "service", "hybrid"]] = Field(
        None, description="Optional filter by industry type."
    )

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
    model_config = ConfigDict(json_schema_extra={"example": {"search_word": "Apex"}})

    search_word: Optional[str] = Field(None, description="Search value used to filter industry records.")

    @field_validator("search_word")
    @classmethod
    def strip_search_word(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return value
        value = value.strip()
        return value or None


class CreateIndustryRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Apex Manufacturing Pvt Ltd",
            "industry_type": "manufacturing",
            "email": "info@apexmfg.com",
            "phone": "+91-9876543210",
            "street": "Plot 42, Industrial Estate",
            "state_id": 1,
            "city_id": 1,
            "country_id": 1,
        }
    })

    name: str = Field(..., min_length=1, description="Name of the industry / company.")
    industry_type: Literal["manufacturing", "service", "hybrid"] = Field(
        "manufacturing", description="Industry classification: manufacturing, service, or hybrid."
    )
    email: Optional[str] = Field(None, description="Primary contact email.")
    phone: Optional[str] = Field(None, description="Primary contact phone.")
    website: Optional[str] = Field(None, description="Company website URL.")
    gst_number: Optional[str] = Field(None, description="GST registration number.")
    vat_number: Optional[str] = Field(None, description="VAT registration number.")
    cin_number: Optional[str] = Field(None, description="Corporate Identification Number (CIN).")
    street: Optional[str] = Field(None, description="Street address.")
    city_id: Optional[int] = Field(None, gt=0, description="City master ID.")
    state_id: Optional[int] = Field(None, gt=0, description="State master ID.")
    country_id: Optional[int] = Field(None, gt=0, description="Country master ID.")
    pincode: Optional[str] = Field(None, description="Postal/PIN code.")
    is_active: Optional[bool] = Field(True, description="Whether the industry is active.")
    user_id: Optional[int] = Field(None, description="Optional mobile user ID to associate as Owner.")
    document: Optional[DocumentRequest] = Field(None, description="Industry logo/profile image attachment.")
    override_reporting: Optional[bool] = Field(False, description="Override owner reporting details.")
    reporting_company_name: Optional[str] = Field(None, description="Reporting company name.")
    reporting_phone: Optional[str] = Field(None, description="Reporting phone.")
    reporting_email: Optional[str] = Field(None, description="Reporting email.")
    reporting_gst_number: Optional[str] = Field(None, description="Reporting GST number.")
    reporting_vat_number: Optional[str] = Field(None, description="Reporting VAT number.")
    reporting_cin_number: Optional[str] = Field(None, description="Reporting CIN number.")
    reporting_logo_id: Optional[int] = Field(None, description="Attachment ID of reporting logo.")
    reporting_logo: Optional[DocumentRequest] = Field(None, description="Reporting logo attachment.")
    reporting_watermark_logo_id: Optional[int] = Field(None, description="Watermark logo attachment ID.")
    reporting_watermark_logo: Optional[DocumentRequest] = Field(None, description="Watermark logo attachment.")
    reporting_theme_color: Optional[str] = Field("#094E90", description="Reporting theme color.")
    reporting_street: Optional[str] = Field(None, description="Reporting street address.")
    reporting_city_id: Optional[int] = Field(None, description="Reporting city ID.")
    reporting_state_id: Optional[int] = Field(None, description="Reporting state ID.")
    reporting_country_id: Optional[int] = Field(None, description="Reporting country ID.")
    reporting_pincode: Optional[str] = Field(None, description="Reporting pincode.")
    reporting_label_color: Optional[str] = Field("#0f172a", description="Reporting label color.")
    reporting_value_color: Optional[str] = Field("#212529", description="Reporting value color.")
    reporting_table_header_color: Optional[str] = Field("#ffffff", description="Reporting table header color.")

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("Industry name cannot be empty")
        return value


class UpdateIndustryRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "res_id": 1,
            "name": "Apex Manufacturing & Services Ltd",
            "industry_type": "hybrid",
        }
    })

    res_id: int = Field(..., gt=0, description="ID of the industry record to update.")
    name: Optional[str] = Field(None, min_length=1, description="Updated industry name.")
    industry_type: Optional[Literal["manufacturing", "service", "hybrid"]] = Field(
        None, description="Updated industry type."
    )
    email: Optional[str] = Field(None, description="Updated contact email.")
    phone: Optional[str] = Field(None, description="Updated contact phone.")
    website: Optional[str] = Field(None, description="Updated website URL.")
    gst_number: Optional[str] = Field(None, description="Updated GST number.")
    vat_number: Optional[str] = Field(None, description="Updated VAT number.")
    cin_number: Optional[str] = Field(None, description="Updated CIN number.")
    street: Optional[str] = Field(None, description="Updated street address.")
    city_id: Optional[int] = Field(None, gt=0, description="Updated city master ID.")
    state_id: Optional[int] = Field(None, gt=0, description="Updated state master ID.")
    country_id: Optional[int] = Field(None, gt=0, description="Updated country master ID.")
    pincode: Optional[str] = Field(None, description="Updated postal/PIN code.")
    is_active: Optional[bool] = Field(None, description="Updated active status.")
    document: Optional[DocumentRequest] = Field(None, description="Updated profile image attachment.")
    override_reporting: Optional[bool] = Field(None, description="Override owner reporting details.")
    reporting_company_name: Optional[str] = Field(None)
    reporting_phone: Optional[str] = Field(None)
    reporting_email: Optional[str] = Field(None)
    reporting_gst_number: Optional[str] = Field(None)
    reporting_vat_number: Optional[str] = Field(None)
    reporting_cin_number: Optional[str] = Field(None)
    reporting_logo_id: Optional[int] = Field(None)
    reporting_logo: Optional[DocumentRequest] = Field(None)
    reporting_watermark_logo_id: Optional[int] = Field(None)
    reporting_watermark_logo: Optional[DocumentRequest] = Field(None)
    reporting_theme_color: Optional[str] = Field(None)
    reporting_street: Optional[str] = Field(None)
    reporting_city_id: Optional[int] = Field(None)
    reporting_state_id: Optional[int] = Field(None)
    reporting_country_id: Optional[int] = Field(None)
    reporting_pincode: Optional[str] = Field(None)
    reporting_label_color: Optional[str] = Field(None)
    reporting_value_color: Optional[str] = Field(None)
    reporting_table_header_color: Optional[str] = Field(None)


class UpdateIndustryProfileImageRequest(BaseModel):
    industry_id: Optional[int] = Field(None, gt=0, description="Industry ID.")
    document: Optional[DocumentRequest] = Field(None, description="Profile image document.")
    remove_image: Optional[bool] = Field(False, description="Remove existing profile image.")


class GetIndustryReportingRequest(BaseModel):
    industry_id: int = Field(..., gt=0, description="Industry ID.")


class SaveIndustryReportingRequest(BaseModel):
    industry_id: int = Field(..., gt=0, description="Industry ID.")
    override_reporting: Optional[bool] = Field(False)
    reporting_company_name: Optional[str] = Field(None)
    reporting_phone: Optional[str] = Field(None)
    reporting_email: Optional[str] = Field(None)
    reporting_gst_number: Optional[str] = Field(None)
    reporting_vat_number: Optional[str] = Field(None)
    reporting_cin_number: Optional[str] = Field(None)
    reporting_logo_id: Optional[int] = Field(None)
    reporting_logo: Optional[DocumentRequest] = Field(None)
    reporting_watermark_logo_id: Optional[int] = Field(None)
    reporting_watermark_logo: Optional[DocumentRequest] = Field(None)
    reporting_theme_color: Optional[str] = Field(None)
    reporting_street: Optional[str] = Field(None)
    reporting_city_id: Optional[int] = Field(None)
    reporting_state_id: Optional[int] = Field(None)
    reporting_country_id: Optional[int] = Field(None)
    reporting_pincode: Optional[str] = Field(None)
    reporting_label_color: Optional[str] = Field(None)
    reporting_value_color: Optional[str] = Field(None)
    reporting_table_header_color: Optional[str] = Field(None)
