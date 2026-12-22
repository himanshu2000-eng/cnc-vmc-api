from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, Literal


class CreateTaxRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "VAT 15%",
            "percentage": 15.0,
            "type_id": 1,
            "account_id": 1,
            "is_active": True,
            "is_vat": True,
            "min_unit_tax": 0.0
        }
    })

    name: str = Field(..., min_length=1, description="Tax name/label.", examples=["VAT 15%"])
    percentage: float = Field(..., ge=0, description="Tax percentage.", examples=[15.0])
    type_id: Optional[int] = Field(..., ge=0, description="Tax type ID.", examples=[1])
    account_id: Optional[int] = Field(None, ge=1, description="Account ID referencing account_account.", examples=[1])
    is_active: Optional[bool] = Field(True, description="Active status of tax record.", examples=[True])
    is_vat: Optional[bool] = Field(False, description="VAT tax indicator.", examples=[True])
    min_unit_tax: Optional[float] = Field(0.0, ge=0, description="Minimum unit tax floor rate.", examples=[0.0])

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("Tax name must not be empty.")
        return v


class UpdateTaxRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "name": "VAT 15% Updated",
            "percentage": 15.0,
            "type_id": 1,
            "account_id": 1,
            "is_active": True,
            "is_vat": True,
            "min_unit_tax": 0.0
        }
    })

    id: int = Field(..., ge=1, description="Tax ID to update.", examples=[1])
    name: Optional[str] = Field(None, description="Updated tax name.", examples=["VAT 15% Updated"])
    percentage: Optional[float] = Field(None, ge=0, description="Updated tax percentage.", examples=[15.0])
    type_id: Optional[int] = Field(None, ge=1, description="Updated tax type ID.", examples=[1])
    account_id: Optional[int] = Field(None, ge=1, description="Updated Account ID referencing account_account.", examples=[1])
    is_active: Optional[bool] = Field(None, description="Updated active status of tax record.", examples=[True])
    is_vat: Optional[bool] = Field(None, description="Updated VAT tax indicator.", examples=[True])
    min_unit_tax: Optional[float] = Field(None, ge=0, description="Updated minimum unit tax floor rate.", examples=[0.0])


class GetTaxListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "search_word": "",
            "account_id": 1,
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Filter by Tax ID.")
    type_id: Optional[int] = Field(None, ge=1, description="Filter by tax type ID.")
    account_id: Optional[int] = Field(None, ge=1, description="Filter by account ID.")
    is_active: Optional[bool] = Field(None, description="Filter by active status.")
    is_vat: Optional[bool] = Field(None, description="Filter by VAT tax indicator.")
    column: Optional[str] = Field(None, description="Column to search (e.g. name, percentage)")
    search_word: Optional[str] = Field(None, description="Filter by tax name.")
    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=-1, description="Limit per page.")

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


class GetTaxDropdownListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "type": "sales",
            "account_id": 1,
            "search_word": ""
        }
    })

    type: Optional[Literal["sales", "purchase", "bill", "bills", "invoice"]] = Field(None, description="Filter by tax type: sales, purchase, bill, bills, or invoice.")
    search_word: Optional[str] = Field(None, description="Filter by tax name.")
    type_id: Optional[int] = Field(None, ge=1, description="Filter by tax type ID.")
    account_id: Optional[int] = Field(None, ge=1, description="Filter by account ID.")
    tax_type: Optional[str] = Field(None, description="Filter by tax type name.")
    is_vat: Optional[bool] = Field(None, description="Filter by VAT tax indicator.")


class TaxFormRequest(BaseModel):
    id: int = Field(..., ge=1, description="Tax ID.")


class TaxDeleteRequest(BaseModel):
    id: int = Field(..., ge=1, description="Tax ID.")
