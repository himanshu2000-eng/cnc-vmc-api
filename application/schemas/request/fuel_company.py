from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, Literal

class DocumentRequest(BaseModel):
    base64_data: str = Field(..., description="Base64 encoded file content")
    filename: str = Field(..., description="File name")
    content_type: str = Field(..., description="MIME content type")


class GetFuelCompanyListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "page": 1,
            "limit": 80,
            "search_word": "Shell",
            "column": "name"
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number for pagination.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Number of records per page.", examples=[80])
    column: Optional[Literal["name"]] = Field(None, description="Allowed: name", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search value used to filter records.", examples=["Shell"])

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


class CreateFuelCompanyRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Shell Fuel Corporation",
            "document": {
                "base64_data": "data:image/png;base64,...",
                "filename": "profile.png",
                "content_type": "image/png"
            }
        }
    })

    name: str = Field(..., min_length=1, description="Name of the fuel company.", examples=["Shell Fuel Corporation"])
    document: Optional[DocumentRequest] = Field(None, description="Profile image attachment document")

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("Fuel company name cannot be empty")
        return value


class UpdateFuelCompanyRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "res_id": 1,
            "name": "Shell Global",
            "document": {
                "base64_data": "data:image/png;base64,...",
                "filename": "profile.png",
                "content_type": "image/png"
            }
        }
    })

    res_id: int = Field(..., gt=0, description="ID of the fuel company record to update.", examples=[1])
    name: Optional[str] = Field(None, min_length=1, description="Updated name of the fuel company.", examples=["Shell Global"])
    document: Optional[DocumentRequest] = Field(None, description="Profile image attachment document")

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: Optional[str]) -> Optional[str]:
        if value is not None:
            value = value.strip()
            if not value:
                raise ValueError("Fuel company name cannot be empty")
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
    id: Optional[int] = Field(None, description="Optional record ID", examples=[1])
    res_id: Optional[int] = Field(None, description="Optional record ID", examples=[1])
    company_id: Optional[int] = Field(None, description="Optional company ID", examples=[1])
