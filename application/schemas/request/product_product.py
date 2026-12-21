from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, Literal


class CreateSystemProductRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Enterprise ERP Plan",
            "price": 4999.0,
            "billing_cycle": "monthly",
            "max_users": 50,
            "description": "Full Industry ERP subscription plan",
        }
    })

    name: str = Field(..., min_length=1, description="Name of the subscription plan / system product.")
    price: float = Field(..., ge=0, description="Plan price.")
    billing_cycle: Optional[Literal["monthly", "quarterly", "yearly", "one_time"]] = Field(
        "monthly", description="Billing cycle."
    )
    max_users: Optional[int] = Field(None, ge=1, description="Maximum allowed users under this plan.")
    description: Optional[str] = Field(None, description="Plan description.")
    is_active: Optional[bool] = Field(True, description="Whether the plan is active.")

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("Name cannot be empty")
        return value


class UpdateSystemProductRequest(BaseModel):
    res_id: int = Field(..., gt=0, description="ID of the system product / plan to update.")
    name: Optional[str] = Field(None, min_length=1, description="Updated name.")
    price: Optional[float] = Field(None, ge=0, description="Updated price.")
    billing_cycle: Optional[Literal["monthly", "quarterly", "yearly", "one_time"]] = Field(None)
    max_users: Optional[int] = Field(None, ge=1)
    description: Optional[str] = Field(None)
    is_active: Optional[bool] = Field(None)


class GetSystemProductListRequest(BaseModel):
    page: Optional[int] = Field(1, ge=1)
    limit: Optional[int] = Field(80, ge=-1)
    column: Optional[Literal["name", "billing_cycle"]] = Field(None)
    search_word: Optional[str] = Field(None)

    @model_validator(mode="after")
    def validate_search_filter(self):
        if bool(self.column) != bool(self.search_word):
            raise ValueError("column and search_word must be provided together.")
        return self


class ProductProductFormRequest(BaseModel):
    res_id: int = Field(..., gt=0)

