from typing import Optional
from pydantic import BaseModel, Field


class CreateAccountMovePaymentRelRequest(BaseModel):
    move_id: int = Field(..., description="ID of the invoice (account_move)", example=1)
    payment_id: int = Field(..., description="ID of the payment (account_payment)", example=1)
    amount: float = Field(..., description="Amount allocated between the invoice and payment", example=100.0)


class UpdateAccountMovePaymentRelRequest(BaseModel):
    id: Optional[int] = Field(None, description="ID of the allocation record", example=1)
    move_id: Optional[int] = Field(None, description="ID of the invoice (account_move)", example=1)
    payment_id: Optional[int] = Field(None, description="ID of the payment (account_payment)", example=1)
    amount: float = Field(..., description="Updated allocation amount", example=150.0)


class GetAccountMovePaymentRelListRequest(BaseModel):
    id: Optional[int] = Field(None, description="Filter by allocation ID", example=1)
    move_id: Optional[int] = Field(None, description="Filter by invoice ID", example=1)
    payment_id: Optional[int] = Field(None, description="Filter by payment ID", example=1)
    page: Optional[int] = Field(1, description="Page number", example=1)
    limit: Optional[int] = Field(80, description="Items per page", example=80)


class GetAvailablePaymentsForInvoiceRequest(BaseModel):
    move_id: Optional[int] = Field(None, description="Invoice ID to get available payments for", example=1)
    mobile_user_id: Optional[int] = Field(None, description="Mobile user ID filter", example=1)
    browser_id: Optional[int] = Field(None, description="Browser ID filter", example=1)
    browser_day_id: Optional[int] = Field(None, description="Browser day ID filter", example=1)
    daily_operation_id: Optional[int] = Field(None, description="Daily operation ID filter", example=1)
    shift_id: Optional[int] = Field(None, description="Shift ID filter", example=1)


class GetAvailableInvoicesForPaymentRequest(BaseModel):
    payment_id: Optional[int] = Field(None, description="Payment ID to get available invoices for", example=1)
    mobile_user_id: Optional[int] = Field(None, description="Mobile user ID filter", example=1)
    browser_id: Optional[int] = Field(None, description="Browser ID filter", example=1)
    browser_day_id: Optional[int] = Field(None, description="Browser day ID filter", example=1)
    daily_operation_id: Optional[int] = Field(None, description="Daily operation ID filter", example=1)
    shift_id: Optional[int] = Field(None, description="Shift ID filter", example=1)


class AccountMovePaymentRelDeleteRequest(BaseModel):
    rec_id: Optional[int] = Field(None, description="Allocation record ID to delete", example=1)
    move_id: Optional[int] = Field(None, description="Invoice ID", example=1)
    payment_id: Optional[int] = Field(None, description="Payment ID", example=1)
