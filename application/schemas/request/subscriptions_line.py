from pydantic import BaseModel, Field
from typing import Optional


class CreateSubscriptionLineRequest(BaseModel):
    subscriptions_id: int = Field(..., gt=0)
    product_id: int = Field(..., gt=0)
    quantity: float = Field(1.0, gt=0)
    price: float = Field(..., ge=0)
    tax_amount: Optional[float] = Field(0.0, ge=0)


class UpdateSubscriptionLineRequest(BaseModel):
    res_id: int = Field(..., gt=0)
    product_id: Optional[int] = Field(None, gt=0)
    quantity: Optional[float] = Field(None, gt=0)
    price: Optional[float] = Field(None, ge=0)
    tax_amount: Optional[float] = Field(None, ge=0)


class GetSubscriptionLineListRequest(BaseModel):
    subscriptions_id: Optional[int] = Field(None, gt=0)
    page: Optional[int] = Field(1, ge=1)
    limit: Optional[int] = Field(80, ge=-1)

