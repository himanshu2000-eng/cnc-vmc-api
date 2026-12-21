from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, Literal

class GetIndustryCityMasterListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "page": 1,
            "limit": 10,
            "state_id": 1,
            "search_word": "Los Angeles",
            "column": "name"
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number for pagination.", examples=[1])
    limit: Optional[int] = Field(10, ge=-1, description="Number of records per page.", examples=[10])
    state_id: Optional[int] = Field(None, gt=0, description="Filter city records by State ID.", examples=[1])
    column: Optional[Literal["name", "state"]] = Field(None, description="Allowed: name, state", examples=["state"])
    search_word: Optional[str] = Field(None, description="Search value used to filter records.", examples=["Los Angeles"])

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


class CreateIndustryCityMasterRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Los Angeles",
            "state_id": 1
        }
    })

    name: str = Field(..., min_length=1, description="Name of the city.", examples=["Los Angeles"])
    state_id: Optional[int] = Field(None, gt=0, description="State ID associated with the city.", examples=[1])

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("City name cannot be empty")
        return value


class UpdateIndustryCityMasterRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "res_id": 1,
            "name": "Los Angeles Updated",
            "state_id": 1
        }
    })

    res_id: int = Field(..., gt=0, description="ID of the city record to update.", examples=[1])
    name: Optional[str] = Field(None, min_length=1, description="Updated name of the city.", examples=["Los Angeles Updated"])
    state_id: Optional[int] = Field(None, gt=0, description="Updated State ID.", examples=[1])

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: Optional[str]) -> Optional[str]:
        if value is not None:
            value = value.strip()
            if not value:
                raise ValueError("City name cannot be empty")
        return value


class GetCityDropdownRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "state_id": 1
        }
    })

    state_id: Optional[int] = Field(None, gt=0, description="State ID to filter cities for dropdown.", examples=[1])

