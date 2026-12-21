from pydantic import BaseModel, Field
from typing import Optional, List, Literal


class SubscriptionLineItemSchema(BaseModel):
    product_id: int = Field(..., gt=0)
    quantity: float = Field(1.0, gt=0)
    price: float = Field(0.0, ge=0)
    tax_amount: Optional[float] = Field(0.0, ge=0)


class CreateSubscriptionRequest(BaseModel):
    name: Optional[str] = Field(None, description="Subscription reference name.")
    industry_id: int = Field(..., gt=0, description="Industry ID.")
    mobile_user_id: Optional[int] = Field(None, gt=0, description="Owner/Dealer mobile_user_id.")
    start_date: str = Field(..., description="Subscription start date (YYYY-MM-DD).")
    end_date: str = Field(..., description="Subscription end date (YYYY-MM-DD).")
    auto_renew: Optional[bool] = Field(False)
    tax_included: Optional[bool] = Field(True)
    lines: Optional[List[SubscriptionLineItemSchema]] = Field(default_factory=list)


class UpdateSubscriptionRequest(BaseModel):
    res_id: int = Field(..., gt=0, description="Subscription ID to update.")
    name: Optional[str] = Field(None)
    industry_id: Optional[int] = Field(None, gt=0)
    mobile_user_id: Optional[int] = Field(None, gt=0)
    start_date: Optional[str] = Field(None)
    end_date: Optional[str] = Field(None)
    auto_renew: Optional[bool] = Field(None)
    tax_included: Optional[bool] = Field(None)


class RenewSubscriptionRequest(BaseModel):
    res_id: int = Field(..., gt=0, description="Subscription ID to renew.")
    new_end_date: str = Field(..., description="New end date (YYYY-MM-DD).")
    new_start_date: Optional[str] = Field(None, description="Optional new start date (YYYY-MM-DD).")
    auto_renew: Optional[bool] = Field(None)


class GetSubscriptionListRequest(BaseModel):
    page: Optional[int] = Field(1, ge=1)
    limit: Optional[int] = Field(80, ge=-1)
    industry_id: Optional[int] = Field(None)
    status_id: Optional[int] = Field(None)
    column: Optional[Literal["name", "industry", "status"]] = Field(None)
    search_word: Optional[str] = Field(None)


class SubscriptionStatusRequest(BaseModel):
    res_id: int = Field(..., gt=0, description="Subscription ID.")


class GetDealerListRequest(BaseModel):
    search_word: Optional[str] = Field(None)


class RecordSubscriptionPaymentRequest(BaseModel):
    subscription_id: int = Field(..., gt=0)
    industry_id: Optional[int] = Field(None, gt=0)
    payment_type_id: Optional[int] = Field(None, gt=0)
    amount: float = Field(..., gt=0)
    currency: Optional[str] = Field("INR")
    transaction_reference: Optional[str] = Field(None)
    payment_date: Optional[str] = Field(None, description="YYYY-MM-DD")
    status: Optional[Literal["completed", "pending", "failed", "refunded"]] = Field("completed")
    notes: Optional[str] = Field(None)


class GetSubscriptionPaymentListRequest(BaseModel):
    page: Optional[int] = Field(1, ge=1)
    limit: Optional[int] = Field(80, ge=-1)
    subscription_id: Optional[int] = Field(None)
    industry_id: Optional[int] = Field(None)
    status: Optional[Literal["completed", "pending", "failed", "refunded"]] = Field(None)
    search_word: Optional[str] = Field(None)


class UpdateSubscriptionPaymentStatusRequest(BaseModel):
    res_id: int = Field(..., gt=0)
    status: Literal["completed", "pending", "failed", "refunded"] = Field(...)
    notes: Optional[str] = Field(None)

