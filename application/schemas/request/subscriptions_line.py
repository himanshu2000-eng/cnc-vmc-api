from pydantic import BaseModel, Field, ConfigDict
from typing import Optional, List


class CreateSubscriptionLineRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "subscriptions_id": 1,
            "product_id": 1,
            "quantity": 2.0,
            "price": 50.0,
            "tax_ids": [1]
        }
    })

    subscriptions_id: int = Field(..., description="Subscription ID.", examples=[1])
    product_id: Optional[int] = Field(None, description="Product ID.", examples=[1])
    quantity: Optional[float] = Field(1.0, ge=0, description="Quantity.", examples=[2.0])
    price: Optional[float] = Field(0.0, ge=0, description="Unit price.", examples=[50.0])
    tax_id: Optional[int] = Field(None, description="Single Tax ID.", examples=[1])
    tax_ids: Optional[List[int]] = Field(default=None, description="List of Tax IDs.", examples=[[1]])


class UpdateSubscriptionLineRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "subscriptions_id": 1,
            "product_id": 1,
            "quantity": 3.0,
            "price": 50.0,
            "tax_ids": [1]
        }
    })

    id: int = Field(..., description="Subscription Line ID.", examples=[1])
    subscriptions_id: Optional[int] = Field(None, description="Subscription ID.", examples=[1])
    product_id: Optional[int] = Field(None, description="Product ID.", examples=[1])
    quantity: Optional[float] = Field(None, ge=0, description="Quantity.", examples=[3.0])
    price: Optional[float] = Field(None, ge=0, description="Unit price.", examples=[50.0])
    tax_id: Optional[int] = Field(None, description="Single Tax ID.", examples=[1])
    tax_ids: Optional[List[int]] = Field(default=None, description="List of Tax IDs.", examples=[[1]])


class GetSubscriptionLineListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "subscriptions_id": 1,
            "product_id": None,
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Subscription Line ID filter.", examples=[1])
    subscriptions_id: Optional[int] = Field(None, description="Filter by subscription ID.", examples=[1])
    product_id: Optional[int] = Field(None, description="Filter by product ID.", examples=[1])
    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records limit per page.", examples=[80])
