from pydantic import BaseModel, Field
from typing import Optional, Literal


class CreateAdminPaymentTypeRequest(BaseModel):
    name: str = Field(..., min_length=1, description="Payment mode name (e.g. Razorpay, Bank Transfer, UPI, Card).")
    type_id: int = Field(..., gt=0, description="Payment type master ID.")


class UpdateAdminPaymentTypeRequest(BaseModel):
    res_id: int = Field(..., gt=0, description="Payment type ID to update.")
    name: Optional[str] = Field(None, min_length=1)
    type_id: Optional[int] = Field(None, gt=0)


class GetAdminPaymentTypeListRequest(BaseModel):
    page: Optional[int] = Field(1, ge=1)
    limit: Optional[int] = Field(80, ge=-1)
    column: Optional[Literal["name"]] = Field(None)
    search_word: Optional[str] = Field(None)

