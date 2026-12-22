from typing import Optional

from pydantic import BaseModel, ConfigDict, Field, field_validator


class CreateAccountPaymentTermRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Net 30",
            "days": 30
        }
    })

    name: str = Field(..., min_length=1, description="Payment term name.")
    days: int = Field(..., ge=0, description="Number of days in the payment term.")

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("Payment term name must not be empty.")
        return value


class UpdateAccountPaymentTermRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "res_id": 1,
            "name": "Net 45",
            "days": 45
        }
    })

    res_id: int = Field(..., ge=1, description="Payment term ID.")
    name: Optional[str] = Field(None, min_length=1, description="Updated payment term name.")
    days: Optional[int] = Field(None, ge=0, description="Updated number of days.")

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return value
        value = value.strip()
        if not value:
            raise ValueError("Payment term name must not be empty.")
        return value


class GetAccountPaymentTermListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "page": 1,
            "limit": 80,
            "search_word": "Net"
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=-1, description="Number of records per page; -1 returns all records.")
    search_word: Optional[str] = Field(None, description="Filter by payment term name.")
