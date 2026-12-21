from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, Literal

class GetIndustryStateMasterListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "page": 1,
            "limit": 80,
            "country_id": 1,
            "search_word": "California",
            "column": "name"
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number for pagination.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Number of records per page.", examples=[80])
    country_id: Optional[int] = Field(None, gt=0, description="Filter state records by Country ID.", examples=[1])
    column: Optional[Literal["name", "country"]] = Field(None, description="Allowed: name, country", examples=["country"])
    search_word: Optional[str] = Field(None, description="Search value used to filter records.", examples=["California"])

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


class CreateIndustryStateMasterRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "California",
            "country_id": 1
        }
    })

    name: str = Field(..., min_length=1, description="Name of the state.", examples=["California"])
    country_id: Optional[int] = Field(None, gt=0, description="Country ID associated with the state.", examples=[1])

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("State name cannot be empty")
        return value


class UpdateIndustryStateMasterRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "res_id": 1,
            "name": "California Updated",
            "country_id": 1
        }
    })

    res_id: int = Field(..., gt=0, description="ID of the state record to update.", examples=[1])
    name: Optional[str] = Field(None, min_length=1, description="Updated name of the state.", examples=["California Updated"])
    country_id: Optional[int] = Field(None, gt=0, description="Updated Country ID.", examples=[1])

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: Optional[str]) -> Optional[str]:
        if value is not None:
            value = value.strip()
            if not value:
                raise ValueError("State name cannot be empty")
        return value


class GetStateDropdownRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {}
    })

