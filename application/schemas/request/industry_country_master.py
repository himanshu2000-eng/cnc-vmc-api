from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, Literal

class GetIndustryCountryMasterListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "page": 1,
            "limit": 80,
            "search_word": "United",
            "column": "name"
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number for pagination.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Number of records per page.", examples=[80])
    column: Optional[Literal["name"]] = Field(None, description="Allowed: name", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search value used to filter records.", examples=["United"])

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


class CreateIndustryCountryMasterRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "United States"
        }
    })

    name: str = Field(..., min_length=1, description="Name of the country.", examples=["United States"])

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("Country name cannot be empty")
        return value


class UpdateIndustryCountryMasterRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "res_id": 1,
            "name": "United Kingdom"
        }
    })

    res_id: int = Field(..., gt=0, description="ID of the country record to update.", examples=[1])
    name: Optional[str] = Field(None, min_length=1, description="Updated name of the country.", examples=["United Kingdom"])

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: Optional[str]) -> Optional[str]:
        if value is not None:
            value = value.strip()
            if not value:
                raise ValueError("Country name cannot be empty")
        return value


class GetCountryDropdownRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {}
    })

