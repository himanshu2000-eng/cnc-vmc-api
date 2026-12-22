from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, Literal


class CreateIndustryPaymentTypeRequest(BaseModel):
    name: str = Field(..., min_length=1, example="UPI / Online Pay", description="Payment type display name")
    type_id: Optional[int] = Field(None, example=2, description="Payment type master ID")
    use_for_daily_transaction_and_product_sale: Optional[bool] = Field(True, example=True, description="Flag indicating if payment type is used for daily transactions and product sales")
    account_id: Optional[int] = Field(None, description="Linked chart of account ID.", examples=[10])
    is_auto_transfer: Optional[bool] = Field(False, example=False, description="Flag indicating if automated scheduled transfer is enabled")
    auto_transfer_to_payment_type_id: Optional[int] = Field(None, example=2, description="Target payment type ID to transfer funds to")
    auto_transfer_start_datetime: Optional[str] = Field(None, example="2026-12-01 10:00:00", description="Anchor starting date and time for auto transfer (YYYY-MM-DD HH:MM:SS)")
    auto_transfer_interval_hours: Optional[int] = Field(None, ge=1, example=1, description="Interval in hours between auto transfers")

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("Payment type name cannot be empty")
        return value


class UpdateIndustryPaymentTypeRequest(BaseModel):
    res_id: int = Field(..., gt=0, example=1, description="ID of the payment type record to update")
    name: Optional[str] = Field(None, min_length=1, example="UPI / Online Pay Updated", description="Updated payment type name")
    type_id: Optional[int] = Field(None, example=2, description="Updated payment type master ID")
    use_for_daily_transaction_and_product_sale: Optional[bool] = Field(None, example=True, description="Flag indicating if payment type is used for daily transactions and product sales")
    account_id: Optional[int] = Field(None, description="Updated chart of account ID.", examples=[10])
    is_auto_transfer: Optional[bool] = Field(None, example=False, description="Flag indicating if automated scheduled transfer is enabled")
    auto_transfer_to_payment_type_id: Optional[int] = Field(None, example=2, description="Target payment type ID to transfer funds to")
    auto_transfer_start_datetime: Optional[str] = Field(None, example="2026-12-01 10:00:00", description="Anchor starting date and time for auto transfer (YYYY-MM-DD HH:MM:SS)")
    auto_transfer_interval_hours: Optional[int] = Field(None, ge=1, example=1, description="Interval in hours between auto transfers")

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: Optional[str]) -> Optional[str]:
        if value is not None:
            value = value.strip()
            if not value:
                raise ValueError("Payment type name cannot be empty")
        return value


class GetIndustryPaymentTypeListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "page": 1,
            "limit": 80,
            "search_word": "Cash",
            "column": "name"
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number for pagination.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Number of records per page.", examples=[80])
    column: Optional[Literal["name"]] = Field(None, description="Allowed: name", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search query string.", examples=["Cash"])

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


class CreateAdminPaymentTypeRequest(BaseModel):
    name: str = Field(..., min_length=1, example="UPI / Online Pay", description="Payment type display name")
    type_id: Optional[int] = Field(None, example=1, description="Master payment type ID (1=Cash, 2=Bank, 3=Wallet)")
    account_id: Optional[int] = Field(None, description="Linked chart of account ID.", examples=[10])

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("Payment type name cannot be empty")
        return value


class UpdateAdminPaymentTypeRequest(BaseModel):
    res_id: int = Field(..., gt=0, example=1, description="ID of the payment type record to update")
    name: Optional[str] = Field(None, min_length=1, example="UPI / Online Pay Updated", description="Updated payment type name")
    type_id: Optional[int] = Field(None, example=1, description="Master payment type ID (1=Cash, 2=Bank, 3=Wallet)")
    account_id: Optional[int] = Field(None, description="Updated chart of account ID.", examples=[10])

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: Optional[str]) -> Optional[str]:
        if value is not None:
            value = value.strip()
            if not value:
                raise ValueError("Payment type name cannot be empty")
        return value


class GetAdminPaymentTypeListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "page": 1,
            "limit": 80,
            "search_word": "Cash",
            "column": "name"
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number for pagination.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Number of records per page.", examples=[80])
    column: Optional[Literal["name"]] = Field(None, description="Allowed: name", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search query string.", examples=["Cash"])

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


class IndustryPaymentTypeFormRequest(BaseModel):
    id: Optional[int] = Field(None, ge=1, description="Payment type ID.")
    rec_id: Optional[int] = Field(None, ge=1, description="Payment type ID.")


class PaymentTypeTemplateFormRequest(BaseModel):
    id: Optional[int] = Field(None, ge=1, description="Payment type template ID.")
    rec_id: Optional[int] = Field(None, ge=1, description="Payment type template ID.")


class GetPaymentEntriesListRequest(BaseModel):
    payment_type_id: int = Field(..., gt=0, example=1, description="Payment type ID to fetch entries for")
    page: Optional[int] = Field(1, ge=1, example=1, description="Page number for pagination")
    limit: Optional[int] = Field(80, ge=-1, example=80, description="Number of records per page")
    from_date: Optional[str] = Field(None, example="2026-01-01", description="Filter from date (YYYY-MM-DD)")
    to_date: Optional[str] = Field(None, example="2026-11-04", description="Filter to date (YYYY-MM-DD)")
    search_word: Optional[str] = Field(None, example="PAY/2026", description="Search query string")
