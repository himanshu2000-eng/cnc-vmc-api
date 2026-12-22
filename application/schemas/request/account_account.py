from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, Literal


class CreateAccountAccountRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "code": "1001",
            "name": "Cash on Hand",
            "account_type_id": 1
        }
    })

    code: str = Field(..., min_length=1, description="Unique account code.", examples=["1001"])
    name: str = Field(..., min_length=1, description="Account name.", examples=["Cash on Hand"])
    account_type_id: int = Field(..., ge=1, description="Account type ID referencing account_type.id.", examples=[1])
    is_non_trade: Optional[bool] = Field(None, description="Marks Receivable/Payable accounts as non-trade.")

    @field_validator("code", "name")
    @classmethod
    def validate_non_empty(cls, v: str) -> str:
        if v is not None:
            v = v.strip()
            if not v:
                raise ValueError("Value cannot be empty.")
        return v


class UpdateAccountAccountRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "code": "1001",
            "name": "Petty Cash",
            "account_type_id": 1
        }
    })

    id: Optional[int] = Field(None, ge=1, description="Account ID to update.", examples=[1])
    res_id: Optional[int] = Field(None, ge=1, description="Alias for Account ID to update.", examples=[1])
    code: Optional[str] = Field(None, min_length=1, description="Updated account code.", examples=["1001"])
    name: Optional[str] = Field(None, min_length=1, description="Updated account name.", examples=["Petty Cash"])
    account_type_id: Optional[int] = Field(None, ge=1, description="Updated account type ID.", examples=[1])
    is_non_trade: Optional[bool] = Field(False, description="Marks Receivable/Payable accounts as non-trade.")

    @model_validator(mode="after")
    def validate_id_present(self):
        if not self.id and not self.res_id:
            raise ValueError("Either 'id' or 'res_id' must be provided.")
        return self

    @field_validator("code", "name")
    @classmethod
    def validate_optional_non_empty(cls, v: Optional[str]) -> Optional[str]:
        if v is not None:
            v = v.strip()
            if not v:
                raise ValueError("Value cannot be empty.")
        return v


class GetAccountAccountListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "page": 1,
            "limit": 80,
            "column": "name",
            "search_word": "Cash",
            "account_type_id": 1
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number for pagination.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Number of records per page.", examples=[80])
    column: Optional[Literal["name", "code"]] = Field(None, description="Allowed: name, code", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search value used to filter records.", examples=["Cash"])
    account_type_id: Optional[int] = Field(None, ge=1, description="Filter by account type ID.", examples=[1])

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
            raise ValueError("Value cannot be empty.")
        return value


class AccountAccountFormRequest(BaseModel):
    id: Optional[int] = Field(None, ge=1, description="Account ID.")
    rec_id: Optional[int] = Field(None, ge=1, description="Account ID.")


class AccountAccountDeleteRequest(BaseModel):
    id: Optional[int] = Field(None, ge=1, description="Account ID.")
    rec_id: Optional[int] = Field(None, ge=1, description="Account ID.")


class GetAccountAccountDropdownRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "search_word": "",
            "account_type_id": 1
        }
    })

    search_word: Optional[str] = Field(None, description="Optional search keyword.")
    account_type_id: Optional[int] = Field(None, ge=1, description="Filter by account type ID.")


class GetClientAccountSettingsRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1
        }
    })

    industry_id: Optional[int] = Field(None, gt=0, description="Optional Industry ID (defaults to active user station).", examples=[1])


class EditClientAccountSettingsRequest(BaseModel):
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
            "default_cogs_account_id": 18
        }
    })

    industry_id: Optional[int] = Field(None, gt=0, description="Optional Industry ID (defaults to active user station).", examples=[1])
    default_sales_account_id: Optional[int] = Field(None, description="Default sales account ID.", examples=[10])
    default_purchase_account_id: Optional[int] = Field(None, description="Default purchase account ID.", examples=[12])
    default_account_receivable_id: Optional[int] = Field(None, description="Default account receivable ID.", examples=[5])
    default_account_payable_id: Optional[int] = Field(None, description="Default account payable ID.", examples=[8])
    default_account_tax_received_id: Optional[int] = Field(None, description="Default account tax received ID.", examples=[15])
    default_account_tax_paid_id: Optional[int] = Field(None, description="Default account tax paid ID.", examples=[16])
    default_payment_account_id: Optional[int] = Field(None, description="Default payment account ID.", examples=[20])
    default_inventory_account_id: Optional[int] = Field(None, description="Default inventory valuation account ID.", examples=[6])
    default_cogs_account_id: Optional[int] = Field(None, description="Default cost of goods sold account ID.", examples=[18])


GetClientDefaultAccountsRequest = GetClientAccountSettingsRequest
EditClientDefaultAccountsRequest = EditClientAccountSettingsRequest
