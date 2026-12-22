from datetime import date

from pydantic import AliasChoices, BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, List, Literal


class SubscriptionLineItemSchema(BaseModel):
    id: Optional[int] = Field(None, description="Line ID if updating an existing line.")
    product_id: Optional[int] = Field(None, description="Product ID.", examples=[1])
    quantity: Optional[float] = Field(1.0, ge=0, description="Quantity.", examples=[2.0])
    price: Optional[float] = Field(0.0, ge=0, description="Unit price.", examples=[50.0])
    tax_ids: Optional[List[int]] = Field(default=None, description="List of Tax IDs.", examples=[[1]])


class CreateSubscriptionRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "auto_renew": True,
            "industry_id": 1,
            "start_date": "2026-08-10",
            "end_date": "2026-09-10",
            "is_invoice_cancelled": False,
            "mobile_user_id": 1,
            "lines": [
                {
                    "product_id": 1,
                    "quantity": 2.0,
                    "price": 50.0,
                    "tax_ids": [1]
                }
            ]
        }
    })

    auto_renew: Optional[bool] = Field(False, description="Auto renew flag.", examples=[True])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.", examples=[1])
    start_date: Optional[str] = Field(None, description="Subscription start date (YYYY-MM-DD).", examples=["2026-08-10"])
    end_date: Optional[str] = Field(None, description="Subscription end date (YYYY-MM-DD).", examples=["2026-09-10"])
    is_invoice_cancelled: Optional[bool] = Field(False, description="Flag indicating if invoice is cancelled.", examples=[False])
    mobile_user_id: Optional[int] = Field(None, description="Mobile user ID.", examples=[1])
    tax_included: Optional[bool] = Field(True, description="Tax mode: True for Tax Included, False for Tax Excluded.", examples=[True])
    lines: Optional[List[SubscriptionLineItemSchema]] = Field(default=[], description="List of subscription line items.")


class UpdateSubscriptionRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "auto_renew": True,
            "industry_id": 1,
            "start_date": "2026-08-10",
            "end_date": "2027-08-10",
            "is_invoice_cancelled": False,
            "mobile_user_id": 1,
            "tax_included": True,
            "lines": [
                {
                    "product_id": 1,
                    "quantity": 3.0,
                    "price": 50.0,
                    "tax_ids": [1]
                }
            ]
        }
    })

    id: int = Field(..., description="Subscription ID to update.", examples=[1])
    auto_renew: Optional[bool] = Field(False, description="Updated auto renew flag.", examples=[True])
    industry_id: Optional[int] = Field(None, description="Updated fuel station ID.", examples=[1])
    start_date: Optional[str] = Field(None, description="Updated start date.", examples=["2026-08-10"])
    end_date: Optional[str] = Field(None, description="Updated end date.", examples=["2027-08-10"])
    is_invoice_cancelled: Optional[bool] = Field(None, description="Updated is invoice cancelled flag.", examples=[False])
    mobile_user_id: Optional[int] = Field(None, description="Updated mobile user ID.", examples=[1])
    tax_included: Optional[bool] = Field(None, description="Updated tax mode flag: True for Tax Included, False for Tax Excluded.", examples=[True])
    lines: Optional[List[SubscriptionLineItemSchema]] = Field(default=None, description="Subscription lines list to replace or update.")



class GetSubscriptionListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "column": "name",
            "search_word": "Fuel",
            "mobile_user_id": None,
            "industry_id": None,
            "status_id": None,
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Filter by subscription ID.", examples=[1])
    mobile_user_id: Optional[int] = Field(None, description="Filter by mobile user ID.", examples=[1])
    industry_id: Optional[int] = Field(None, description="Filter by fuel station ID.", examples=[1])
    status_id: Optional[int] = Field(None, description="Filter by generic status ID.", examples=[1])
    status_ids: Optional[List[int]] = Field(default=[], description="Filter by multiple status IDs.", examples=[[1, 2]])
    date: Optional[str] = Field(None, description="Filter strictly by create_date (YYYY-MM-DD).", examples=["2026-10-01"])
    from_date: Optional[str] = Field(None, description="Filter by create_date starting from this date (YYYY-MM-DD).", examples=["2026-10-01"])
    to_date: Optional[str] = Field(None, description="Filter by create_date up to this date (YYYY-MM-DD).", examples=["2026-10-31"])
    period_date: Optional[str] = Field(None, description="Filter if this date falls between start_date and end_date.", examples=["2026-10-15"])
    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records limit per page.", examples=[80])
    column: Optional[Literal["name", "customer", "industry", "status"]] = Field(None, description="Column name for search", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search keyword for subscription name.", examples=["Fuel"])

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

class RenewSubscriptionRequest(BaseModel):
    res_id: int = Field(gt=0)
    new_end_date: date
    new_start_date: Optional[date] = None
    auto_renew: Optional[bool] = None


class SubscriptionStatusRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1
        }
    })

    id: int = Field(gt=0, validation_alias=AliasChoices("id", "res_id"))


class SubscriptionChatToggleRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "enable_chat": True
        }
    })

    id: int = Field(..., description="Subscription ID.", examples=[1])
    enable_chat: bool = Field(..., description="Whether Cloakroom chat is enabled for this subscription.", examples=[True])


class GetDealerListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "column": "name",
            "search_word": "John"
        }
    })

    column: Optional[str] = Field(None, description="Column name for search", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search keyword for dealer mobile user name.", examples=["John"])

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

