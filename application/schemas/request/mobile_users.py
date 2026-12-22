from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, Union, Literal

class DocumentRequest(BaseModel):
    base64_data: str = Field(..., description="Base64 encoded attachment file content")
    filename: str = Field(..., description="File name")
    content_type: str = Field(..., description="MIME content type")


class LoginUserRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "email": "user@example.com",
            "password": "Password123!",
            "auth_token": None,
            "turnstile_token": "lkjzsfbkzxcjvnslikjgbwroiwjibn..."
        }
    })

    email: str = Field(..., description="User's email address.(encrypted)", examples=["user@example.com"])
    password: Optional[str] = Field(None, description="User's password.(encrypted)", examples=["Password123!"])
    auth_token: Optional[str] = Field(None, description="Google OAuth ID Token if logging in via Google.(encrypted)", examples=["eyJhbGciOiJSUzI1NiIs..."])
    turnstile_token: str = Field(..., description="Cloudflare turnstile token for bot validation", examples=["lkjzsfbkzxcjvnslikjgbwroiwjibn..."])

    @field_validator("email")
    @classmethod
    def validate_email(cls, v: str) -> str:
        if v is not None:
            v = v.strip().lower()
        return v


class CreateMobileUserRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "John Doe",
            "email": "john.doe@example.com",
            "mobile_number": "+1234567890",
            "industry_id": 1,
            "user_role_id": 2,
            "street": "123 Main St",
            "state_id": 5,
            "city_id": 10,
            "is_active": True,
            "is_dealer": False,
            "is_fuel_customer": True,
            "is_fuel_vendor": False,
            "is_super_user": False
        }
    })

    name: str = Field(..., min_length=1, description="Full name of the user.", examples=["John Doe"])
    email: str = Field(..., description="User's email address.", examples=["john.doe@example.com"])
    mobile_number: Optional[str] = Field(None, description="User's contact mobile number.", examples=["+1234567890"])
    industry_id: Optional[int] = Field(None, description="Associated fuel station ID.", examples=[1])
    user_role_id: Optional[int] = Field(None, description="Role ID assigned to the user.", examples=[2])
    street: Optional[str] = Field(None, description="Street address.", examples=["123 Main St"])
    state_id: Optional[int] = Field(None, description="State master ID.", examples=[5])
    city_id: Optional[int] = Field(None, description="City master ID.", examples=[10])
    is_active: Optional[bool] = Field(True, description="Whether user account is active.", examples=[True])
    is_dealer: Optional[bool] = Field(False, description="Dealer flag.", examples=[False])
    is_fuel_customer: Optional[bool] = Field(False, description="Fuel customer flag.", examples=[True])
    is_fuel_vendor: Optional[bool] = Field(False, description="Fuel vendor flag.", examples=[False])
    is_super_user: Optional[bool] = Field(False, description="Super user flag.", examples=[False])
    credit_limit: Optional[float] = Field(0.0, description="Customer credit limit amount.", examples=[1000.0])
    apply_credit: Optional[bool] = Field(False, description="Whether credit limit warning applies.", examples=[True])
    account_receivable_id: Optional[int] = Field(None, gt=0, description="Account receivable ID.", examples=[1])
    account_payable_id: Optional[int] = Field(None, gt=0, description="Account payable ID.", examples=[1])
    document: Optional[DocumentRequest] = Field(None, description="Profile image attachment document")

    @field_validator("email")
    @classmethod
    def validate_email(cls, v: str) -> str:
        v = v.strip().lower()
        if not v:
            raise ValueError("Email must not be empty.")
        return v

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("Name must not be empty.")
        return v


class UpdateMobileUserRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 10,
            "name": "John Updated",
            "mobile_number": "+1987654321",
            "street": "456 New St",
            "city_id": 10,
            "state_id": 5,
            "user_role_id": 1,
            "is_active": True,
            "is_dealer": False,
            "is_fuel_customer": True,
            "is_fuel_vendor": False,
            "is_super_user": False,
            "reporting_label_color": "#0f172a",
            "reporting_value_color": "#212529",
            "reporting_table_header_color": "#ffffff",
            "reporting_watermark_logo_id": 12
        }
    })

    id: int = Field(..., description="Mobile user record ID to update.", examples=[10])
    name: Optional[str] = Field(None, description="Updated name.", examples=["John Updated"])
    mobile_number: Optional[str] = Field(None, description="Updated mobile number.", examples=["+1987654321"])
    street: Optional[str] = Field(None, description="Updated street address.", examples=["456 New St"])
    city_id: Optional[int] = Field(None, description="Updated city master ID.", examples=[10])
    state_id: Optional[int] = Field(None, description="Updated state ID.", examples=[5])
    user_role_id: Optional[int] = Field(None, description="User role id.", examples=[1])
    is_active: Optional[bool] = Field(None, description="Active status flag.", examples=[True])
    is_dealer: Optional[bool] = Field(None, description="Dealer status flag.", examples=[False])
    is_fuel_customer: Optional[bool] = Field(None, description="Fuel customer status flag.", examples=[True])
    is_fuel_vendor: Optional[bool] = Field(None, description="Fuel vendor status flag.", examples=[False])
    is_super_user: Optional[bool] = Field(None, description="Super user status flag.", examples=[False])
    credit_limit: Optional[float] = Field(None, description="Updated customer credit limit amount.", examples=[1000.0])
    apply_credit: Optional[bool] = Field(None, description="Updated apply credit status flag.", examples=[True])
    account_receivable_id: Optional[int] = Field(None, gt=0, description="Updated account receivable ID.", examples=[1])
    account_payable_id: Optional[int] = Field(None, gt=0, description="Updated account payable ID.", examples=[1])
    document: Optional[DocumentRequest] = Field(None, description="Profile image attachment document")
    reporting_company_name: Optional[str] = Field(None, description="Reporting company/business name.", examples=["ABC Fuel Services Ltd"])
    reporting_phone: Optional[str] = Field(None, description="Reporting contact phone number.", examples=["+919876543210"])
    reporting_email: Optional[str] = Field(None, description="Reporting contact email address.", examples=["billing@abcfuel.com"])
    reporting_gst_number: Optional[str] = Field(None, description="Reporting GST number.", examples=["24ABCDE1234F1Z5"])
    reporting_vat_number: Optional[str] = Field(None, description="Reporting VAT number.", examples=["100200300400003"])
    reporting_cin_number: Optional[str] = Field(None, description="Reporting Corporate Identity Number.", examples=["U72900GJ2020PTC112233"])
    reporting_logo_id: Optional[int] = Field(None, description="Reporting logo attachment ID.", examples=[12])
    reporting_logo: Optional[DocumentRequest] = Field(None, description="Reporting logo image attachment document")
    reporting_watermark_logo_id: Optional[int] = Field(None, description="Reporting watermark logo attachment ID.", examples=[12])
    reporting_watermark_logo: Optional[DocumentRequest] = Field(None, description="Reporting watermark logo image attachment document")
    reporting_theme_color: Optional[str] = Field(None, description="Reporting theme hex color for bill printing.", examples=["#094E90"])
    reporting_label_color: Optional[str] = Field(None, description="HEX color for reporting document labels.", examples=["#0f172a"])
    reporting_value_color: Optional[str] = Field(None, description="HEX color for reporting document values.", examples=["#212529"])
    reporting_table_header_color: Optional[str] = Field(None, description="HEX font color for reporting table headers.", examples=["#ffffff"])
    reporting_street: Optional[str] = Field(None, description="Reporting street address.", examples=["Survey No. 42, Highway Road"])
    reporting_city_id: Optional[int] = Field(None, description="Reporting city ID.", examples=[10])
    reporting_state_id: Optional[int] = Field(None, description="Reporting state ID.", examples=[5])
    reporting_country_id: Optional[int] = Field(None, description="Reporting country ID.", examples=[1])
    reporting_pincode: Optional[str] = Field(None, description="Reporting postal/PIN code.", examples=["380001"])




class GetUserListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "column": "name",
            "search_word": "John",
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Filter by specific user ID.", examples=[1])
    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records limit per page.", examples=[80])
    column: Optional[Literal["name", "email", "mobile", "role", "active"]] = Field(None, description="Column name for search", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search keyword for name, email, or mobile number.", examples=["John"])
    active: Optional[bool] = Field(None, description="Filter by active status", examples=[True])
    is_2fa: Optional[bool] = Field(None, alias="2fa", description="Filter by 2fa setup status", examples=[True])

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

class SendForgotPasswordLinkRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "email": "user@example.com",
            "url": "https://example.com/reset-password?dummy=1",
            "turnstile_token": "lkjzsfbkzxcjvnslikjgbwroiwjibn..."
        }
    })

    email: str = Field(..., description="Registered email address.", examples=["user@example.com"])
    url: Optional[str] = Field(None, description="Base redirect URL for reset link.", examples=["https://example.com/reset-password?dummy=1"])
    turnstile_token: str = Field(None, description="Cloudflare turnstile token for bot validation", examples=["lkjzsfbkzxcjvnslikjgbwroiwjibn..."])


class ResetPasswordRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "token": "a1b2c3d4e5f67890",
            "password": "NewPassword123!",
            "confirm_password": "NewPassword123!",
            "turnstile_token": "lkjzsfbkzxcjvnslikjgbwroiwjibn..."
        }
    })

    token: str = Field(..., min_length=1, description="Password reset token.", examples=["a1b2c3d4e5f67890"])
    password: str = Field(..., min_length=1, description="New password.", examples=["NewPassword123!"])
    confirm_password: str = Field(..., min_length=1, description="Confirmation of new password.", examples=["NewPassword123!"])
    turnstile_token: str = Field(..., description="Cloudflare turnstile token for bot validation", examples=["lkjzsfbkzxcjvnslikjgbwroiwjibn..."])

    @field_validator("token", "password", "confirm_password")
    @classmethod
    def validate_non_empty(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("Field must not be empty.")
        return v


class MarkAutoAssignIndustryRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "user_id": 1
        }
    })

    user_id: int = Field(..., ge=1, description="ID of the user to toggle auto assign fuel station status.", examples=[1])


class ChangeIndustryRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "rec_id": 1
        }
    })

    rec_id: int = Field(..., ge=1, description="ID of the new active fuel station to set for the user.", examples=[1])


class CreateCustomerRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Jane Customer",
            "email": "jane.customer@example.com",
            "mobile_number": "+1234567890",
            "industry_id": 1,
            "street": "123 Customer St",
            "state_id": 5,
            "city_id": 10,
            "is_active": True
        }
    })

    name: str = Field(..., min_length=1, description="Full name of the customer.", examples=["Jane Customer"])
    email: str = Field(..., description="Customer's email address.", examples=["jane.customer@example.com"])
    mobile_number: Optional[str] = Field(None, description="Customer's contact mobile number.", examples=["+1234567890"])
    street: Optional[str] = Field(None, description="Street address.", examples=["123 Customer St"])
    state_id: Optional[int] = Field(None, description="State master ID.", examples=[5])
    city_id: Optional[int] = Field(None, description="City master ID.", examples=[10])
    is_active: Optional[bool] = Field(True, description="Whether customer account is active.", examples=[True])
    credit_limit: Optional[float] = Field(0.0, description="Customer credit limit amount.", examples=[1000.0])
    apply_credit: Optional[bool] = Field(False, description="Whether credit limit warning applies.", examples=[True])
    account_receivable_id: Optional[int] = Field(None, gt=0, description="Account receivable ID.", examples=[1])
    account_payable_id: Optional[int] = Field(None, gt=0, description="Account payable ID.", examples=[1])
    document: Optional[DocumentRequest] = Field(None, description="Profile image attachment document")

    @field_validator("email")
    @classmethod
    def validate_email(cls, v: str) -> str:
        v = v.strip().lower()
        if not v:
            raise ValueError("Email must not be empty.")
        return v

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("Name must not be empty.")
        return v

from typing import Optional, Literal

class GetCustomerListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "column": "name",
            "search_word": "Jane",
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Filter by specific customer ID.", examples=[1])
    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records limit per page.", examples=[80])
    column: Optional[str] = Field(None, description="Column name for search", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search keyword for customer name, email, or mobile number.", examples=["Jane"])
    active: Optional[bool] = Field(None, description="Filter by active status", examples=[True])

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


class CreateClientCustomerRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Acme Fuels",
            "email": "contact@acmefuels.com",
            "mobile_number": "+1234567890",
            "street": "123 Commercial Ave",
            "city_id": 10,
            "state_id": 5,
            "is_fuel_customer": True,
            "is_fuel_vendor": False,
            "is_active": True
        }
    })

    name: str = Field(..., min_length=1, description="Full name of customer or vendor.", examples=["Acme Fuels"])
    email: str = Field(..., description="Email address.", examples=["contact@acmefuels.com"])
    mobile_number: Optional[str] = Field(None, description="Contact mobile number.", examples=["+1234567890"])
    street: Optional[str] = Field(None, description="Street address.", examples=["123 Commercial Ave"])
    city_id: Optional[int] = Field(None, description="City master ID.", examples=[10])
    state_id: Optional[int] = Field(None, description="State master ID.", examples=[5])
    is_fuel_customer: Optional[bool] = Field(False, description="Fuel customer status flag.", examples=[True])
    is_default_customer: Optional[bool] = Field(False, description="Default customer status flag.", examples=[False])
    is_fuel_vendor: Optional[bool] = Field(False, description="Fuel vendor status flag.", examples=[False])
    is_active: Optional[bool] = Field(True, description="Whether record is active.", examples=[True])
    credit_limit: Optional[float] = Field(0.0, description="Customer credit limit amount.", examples=[1000.0])
    apply_credit: Optional[bool] = Field(False, description="Whether credit limit warning applies.", examples=[True])
    account_receivable_id: Optional[int] = Field(None, gt=0, description="Account receivable ID.", examples=[1])
    account_payable_id: Optional[int] = Field(None, gt=0, description="Account payable ID.", examples=[1])
    document: Optional[DocumentRequest] = Field(None, description="Profile image attachment document")

    @field_validator("email")
    @classmethod
    def validate_email(cls, v: str) -> str:
        v = v.strip().lower()
        if not v:
            raise ValueError("Email must not be empty.")
        return v

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("Name must not be empty.")
        return v


class UpdateClientCustomerRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 12,
            "name": "Acme Fuels Corp",
            "email": "contact@acmefuels.com",
            "mobile_number": "+1234567890",
            "street": "456 Industrial Pkwy",
            "city_id": 10,
            "state_id": 5,
            "is_fuel_customer": True,
            "is_default_customer": False,
            "is_fuel_vendor": False,
            "is_active": True
        }
    })

    id: int = Field(..., description="Customer/Vendor record ID to update.", examples=[12])
    name: Optional[str] = Field(None, description="Updated name.", examples=["Acme Fuels Corp"])
    email: Optional[str] = Field(None, description="Updated email address.", examples=["contact@acmefuels.com"])
    mobile_number: Optional[str] = Field(None, description="Updated mobile number.", examples=["+1987654321"])
    street: Optional[str] = Field(None, description="Updated street address.", examples=["456 Industrial Pkwy"])
    city_id: Optional[int] = Field(None, description="Updated city ID.", examples=[10])
    state_id: Optional[int] = Field(None, description="Updated state ID.", examples=[5])
    is_fuel_customer: Optional[bool] = Field(None, description="Fuel customer flag.", examples=[True])
    is_default_customer: Optional[bool] = Field(None, description="Default customer flag.", examples=[False])
    is_fuel_vendor: Optional[bool] = Field(None, description="Fuel vendor flag.", examples=[False])
    is_active: Optional[bool] = Field(None, description="Active status flag.", examples=[True])
    credit_limit: Optional[float] = Field(None, description="Updated customer credit limit amount.", examples=[1000.0])
    apply_credit: Optional[bool] = Field(None, description="Updated apply credit status flag.", examples=[True])
    account_receivable_id: Optional[int] = Field(None, gt=0, description="Updated account receivable ID.", examples=[1])
    account_payable_id: Optional[int] = Field(None, gt=0, description="Updated account payable ID.", examples=[1])
    document: Optional[DocumentRequest] = Field(None, description="Profile image attachment document")


class GetClientCustomerListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "column": "name",
            "search_word": "Acme",
            "is_fuel_customer": True,
            "is_fuel_vendor": None,
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Filter by specific customer ID.", examples=[1])
    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records limit per page.", examples=[80])
    column: Optional[str] = Field(None, description="Column name for search", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search keyword for name, email, or mobile number.", examples=["Acme"])
    is_fuel_customer: Optional[bool] = Field(None, description="Filter for fuel customers.", examples=[True])
    is_fuel_vendor: Optional[bool] = Field(None, description="Filter for fuel vendors.", examples=[False])
    active: Optional[bool] = Field(None, description="Filter by active status.")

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


class CreateVendorRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Global Fuel Vendor",
            "email": "vendor@globalfuel.com",
            "mobile_number": "+1234567890",
            "industry_id": 1,
            "street": "789 Supply Chain Rd",
            "state_id": 5,
            "city_id": 10
        }
    })

    name: str = Field(..., min_length=1, description="Full name of the vendor.", examples=["Global Fuel Vendor"])
    email: str = Field(..., description="Vendor's email address.", examples=["vendor@globalfuel.com"])
    mobile_number: Optional[str] = Field(None, description="Vendor's contact mobile number.", examples=["+1234567890"])
    industry_id: Optional[int] = Field(None, description="Associated fuel station ID.", examples=[1])
    street: Optional[str] = Field(None, description="Street address.", examples=["789 Supply Chain Rd"])
    state_id: Optional[int] = Field(None, description="State master ID.", examples=[5])
    city_id: Optional[int] = Field(None, description="City master ID.", examples=[10])
    is_active: Optional[bool] = Field(False, description="Active flag (enforced to False for Vendor).")
    is_fuel_vendor: Optional[bool] = Field(True, description="Fuel vendor flag (enforced to True).")
    user_type: Optional[str] = Field("admin", description="User type (enforced to 'admin').")
    account_receivable_id: Optional[int] = Field(None, gt=0, description="Account receivable ID.", examples=[1])
    account_payable_id: Optional[int] = Field(None, gt=0, description="Account payable ID.", examples=[1])
    document: Optional[DocumentRequest] = Field(None, description="Profile image attachment document")

    @field_validator("email")
    @classmethod
    def validate_email(cls, v: str) -> str:
        v = v.strip().lower()
        if not v:
            raise ValueError("Email must not be empty.")
        return v

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("Name must not be empty.")
        return v


class GetVendorListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "column": "name",
            "search_word": "Global",
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Filter by specific vendor ID.", examples=[1])
    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records limit per page.", examples=[80])
    column: Optional[str] = Field(None, description="Column name for search", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search keyword for vendor name, email, or mobile number.", examples=["Global"])
    active: Optional[bool] = Field(None, description="Filter by active status", examples=[True])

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


class GetMobileUserDueAmountRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "mobile_user_id": 1
        }
    })

    mobile_user_id: int = Field(..., description="Mobile user ID to fetch total due amount for.", examples=[1])


class GetVendorDropdownListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "search_word": None
        }
    })

    id: Optional[int] = Field(None, description="Filter by specific vendor ID.", examples=[1])
    search_word: Optional[str] = Field(None, description="Search keyword for vendor name, email, or mobile number.", examples=["Global"])

    @field_validator("search_word")
    @classmethod
    def strip_search_word(cls, value):
        if value is None:
            return value
        value = value.strip()
        if not value:
            return None
        return value


class GetIndustryCustomersRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "search_word": None
        }
    })

    id: Optional[int] = Field(None, description="Filter by specific customer ID.", examples=[1])
    search_word: Optional[str] = Field(None, description="Search keyword for customer name, email, or mobile number.", examples=["Jane"])

    @field_validator("search_word")
    @classmethod
    def strip_search_word(cls, value):
        if value is None:
            return value
        value = value.strip()
        if not value:
            return None
        return value


class UpdateProfileImageRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "base64_data": "data:image/png;base64,...",
            "filename": "profile.png",
            "content_type": "image/png"
        }
    })

    base64_data: str = Field(..., description="Base64 encoded file content", examples=["data:image/png;base64,..."])
    filename: str = Field(..., description="File name", examples=["profile.png"])
    content_type: str = Field(..., description="MIME content type", examples=["image/png"])
    id: Optional[int] = Field(None, description="Optional user ID", examples=[1])
    user_id: Optional[int] = Field(None, description="Optional user ID", examples=[1])
    rec_id: Optional[int] = Field(None, description="Optional record ID", examples=[1])


class DeleteIndustryUserRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "user_id": 10,
            "industry_id": 1
        }
    })

    user_id: int = Field(..., ge=1, description="ID of the mobile user to disassociate.", examples=[10])
    industry_id: int = Field(..., ge=1, description="ID of the fuel station.", examples=[1])


class UpdateMyProfileRequest(BaseModel):
    name: Optional[str] = Field(None, description="Updated name.")
    mobile_number: Optional[str] = Field(None, description="Updated mobile number.")
    street: Optional[str] = Field(None, description="Updated street address.")
    city_id: Optional[int] = Field(None, description="Updated city master ID.")
    state_id: Optional[int] = Field(None, description="Updated state ID.")
    country_id: Optional[int] = Field(None, description="Updated country ID.")
    document: Optional[DocumentRequest] = Field(None, description="Profile image attachment document")
    reporting_company_name: Optional[str] = Field(None, description="Company/Station reporting business name")
    reporting_phone: Optional[str] = Field(None, description="Reporting phone number")
    reporting_email: Optional[str] = Field(None, description="Reporting email address")
    reporting_gst_number: Optional[str] = Field(None, description="Reporting GSTIN")
    reporting_vat_number: Optional[str] = Field(None, description="Reporting VAT number")
    reporting_cin_number: Optional[str] = Field(None, description="Reporting CIN number")
    reporting_logo: Optional[Union[str, DocumentRequest]] = Field(None, description="Base64 logo file or document object")
    reporting_logo_id: Optional[int] = Field(None, description="Existing reporting logo attachment ID")
    reporting_theme_color: Optional[str] = Field(None, description="HEX theme color (e.g. #094E90)")
    reporting_label_color: Optional[str] = Field(None, description="HEX color for reporting document labels.", examples=["#0f172a"])
    reporting_value_color: Optional[str] = Field(None, description="HEX color for reporting document values.", examples=["#212529"])
    reporting_street: Optional[str] = Field(None, description="Reporting address street")
    reporting_city_id: Optional[int] = Field(None, description="Reporting city master ID")
    reporting_state_id: Optional[int] = Field(None, description="Reporting state master ID")
    reporting_country_id: Optional[int] = Field(None, description="Reporting country master ID")
    reporting_pincode: Optional[str] = Field(None, description="Reporting postal pincode")
