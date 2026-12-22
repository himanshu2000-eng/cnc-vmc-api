from pydantic import BaseModel, Field, ConfigDict
from typing import Optional


class CreateMobileUsersIndustryRelRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1,
            "mobile_user_id": 1,
            "user_role_id": 1
        }
    })

    industry_id: int = Field(..., gt=0, description="ID of the fuel station.")
    mobile_user_id: Optional[int] = Field(None, gt=0, description="ID of the mobile user.")
    user_id: Optional[int] = Field(None, gt=0, description="Alternative field for mobile user ID.")
    user_role_id: Optional[int] = Field(None, gt=0, description="ID of the user role.")


class GetMobileUsersIndustryRelListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "user_id": 1,
            "mobile_user_id": 1,
            "industry_id": 1,
            "page": 1,
            "limit": 80
        }
    })

    user_id: Optional[int] = Field(None, gt=0, description="Filter list by mobile user ID.")
    mobile_user_id: Optional[int] = Field(None, gt=0, description="Filter list by mobile user ID.")
    industry_id: Optional[int] = Field(None, gt=0, description="Filter list by fuel station ID.")
    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=-1, description="Records limit.")


class GetIndustryMobileUsersRelListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1,
            "page": 1,
            "limit": 80
        }
    })

    industry_id: Optional[int] = Field(None, gt=0, description="Filter list by fuel station ID.")
    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=-1, description="Records limit.")

