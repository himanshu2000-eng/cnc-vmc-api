from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, List, Literal


class PaymentInvoiceLinkSchema(BaseModel):
    move_id: int = Field(..., ge=1, description="Invoice (account_move) ID.", examples=[1])
    amount: float = Field(..., ge=0, description="Amount allocated to this invoice.", examples=[50.0])


class CreateAccountPaymentRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "PMT/2026/00001",
            "payment_date": "2026-08-14",
            "amount": 100.0,
            "payment_type_id": 1,
            "mobile_user_id": 1,
            "state": "draft",
            "invoices": [
                {
                    "move_id": 1,
                    "amount": 100.0
                }
            ]
        }
    })

    name: Optional[str] = Field(None, description="Payment reference (auto-generated if not provided).", examples=["PMT/2026/00001"])
    payment_date: Optional[str] = Field(None, description="Payment date (YYYY-MM-DD).", examples=["2026-08-14"])
    amount: float = Field(..., ge=0, description="Payment total amount.", examples=[100.0])
    payment_type_id: Optional[int] = Field(None, description="Payment type ID.")
    mobile_user_id: Optional[int] = Field(None, description="Mobile user ID.", examples=[1])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.", examples=[1])
    browser_id: Optional[int] = Field(None, description="Browser ID.")
    browser_day_id: Optional[int] = Field(None, description="Browser day ID.")
    daily_operation_id: Optional[int] = Field(None, description="Daily operation ID.")
    shift_id: Optional[int] = Field(None, description="Shift ID.")
    state: Optional[str] = Field("draft", description="Payment state.", examples=["draft"])
    state_id: Optional[int] = Field(None, description="Payment state master ID.")
    is_out: Optional[bool] = Field(None, description="Flag indicating out-payment / money given (True) or in-payment / money received (False). If omitted, legacy vendor inference applies.", examples=[False])
    invoices: Optional[List[PaymentInvoiceLinkSchema]] = Field(default=[], description="List of linked invoices with allocated amounts.")

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: Optional[str]) -> Optional[str]:
        if v is not None:
            v = v.strip()
            if not v:
                return None
        return v


class UpdateAccountPaymentRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "name": "PMT/2026/00001 Updated",
            "payment_date": "2026-08-14",
            "amount": 150.0,
            "payment_type_id": 1,
            "mobile_user_id": 1,
            "state": "posted",
            "is_out": False,
            "invoices": [
                {
                    "move_id": 1,
                    "amount": 150.0
                }
            ]
        }
    })

    id: int = Field(..., ge=1, description="Payment ID to update.", examples=[1])
    name: Optional[str] = Field(None, description="Updated payment reference.", examples=["PMT/2026/00001 Updated"])
    payment_date: Optional[str] = Field(None, description="Updated payment date.", examples=["2026-08-14"])
    amount: Optional[float] = Field(None, ge=0, description="Updated payment amount.", examples=[150.0])
    payment_type_id: Optional[int] = Field(None, description="Updated payment type ID.")
    mobile_user_id: Optional[int] = Field(None, description="Updated mobile user ID.", examples=[1])
    industry_id: Optional[int] = Field(None, description="Updated fuel station ID.", examples=[1])
    browser_id: Optional[int] = Field(None, description="Updated Browser ID.")
    browser_day_id: Optional[int] = Field(None, description="Updated Browser day ID.")
    daily_operation_id: Optional[int] = Field(None, description="Updated Daily operation ID.")
    shift_id: Optional[int] = Field(None, description="Updated Shift ID.")
    state: Optional[str] = Field(None, description="Updated payment state.", examples=["posted"])
    state_id: Optional[int] = Field(None, description="Updated payment state master ID.")
    is_out: Optional[bool] = Field(None, description="Flag indicating out-payment / money given (True) or in-payment / money received (False).", examples=[False])
    invoices: Optional[List[PaymentInvoiceLinkSchema]] = Field(default=None, description="Invoices list to replace or update.")

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: Optional[str]) -> Optional[str]:
        if v is not None:
            v = v.strip()
            if not v:
                raise ValueError("Payment name must not be empty.")
        return v


class ConfirmAccountPaymentRequest(BaseModel):
    id: int = Field(..., ge=1, description="Payment ID to confirm.", examples=[1])


class PaymentJournalEntryMoveRequest(BaseModel):
    move_id: int = Field(..., ge=1, description="Linked Payment Journal Entry ID.", examples=[1])


class CancelAccountPaymentRequest(BaseModel):
    id: int = Field(..., ge=1, description="Payment ID to cancel.", examples=[1])


class ResetAccountPaymentToDraftRequest(BaseModel):
    id: int = Field(..., ge=1, description="Payment ID to reset to draft.", examples=[1])


class AddAccountPaymentImageRequest(BaseModel):
    payment_id: Optional[int] = Field(None, ge=1, description="Account Payment ID.", examples=[1])
    base64_data: str = Field(..., description="Base64 encoded image data.")
    filename: str = Field(..., description="Original image filename.")
    content_type: str = Field(..., description="MIME content type (e.g. image/png).")


class DeleteAccountPaymentImageRequest(BaseModel):
    payment_id: int = Field(..., ge=1, description="Account Payment ID.", examples=[1])
    attachment_id: int = Field(..., ge=1, description="Attachment ID to delete.", examples=[10])


class GetAccountPaymentListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "search_word": "",
            "mobile_user_id": None,
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Filter by payment ID.")
    column: Optional[Literal["payment_no", "customer"]] = Field(None, description="Column name for search.")
    search_word: Optional[str] = Field(None, description="Filter by payment name.")
    mobile_user_id: Optional[int] = Field(None, description="Filter by mobile user ID.")
    industry_id: Optional[int] = Field(None, description="Filter by fuel station ID.")
    browser_id: Optional[int] = Field(None, description="Filter by browser ID.")
    browser_day_id: Optional[int] = Field(None, description="Filter by browser day ID.")
    daily_operation_id: Optional[int] = Field(None, description="Filter by daily operation ID.")
    shift_id: Optional[int] = Field(None, description="Filter by shift ID.")
    date: Optional[str] = Field(None, description="Filter by payment_date (YYYY-MM-DD).")
    from_date: Optional[str] = Field(None, description="Filter by payment_date starting from this date (YYYY-MM-DD).")
    to_date: Optional[str] = Field(None, description="Filter by payment_date up to this date (YYYY-MM-DD).")
    status_ids: Optional[List[int]] = Field(None, description="Filter by list of status IDs (e.g. [1, 2] for draft and posted).")
    state_ids: Optional[List[int]] = Field(None, description="Alias for status_ids.")
    status_id: Optional[int] = Field(None, description="Filter by single status ID.")
    state_id: Optional[int] = Field(None, description="Filter by single state ID.")
    status: Optional[str] = Field(None, description="Filter by status string.")
    type: Optional[str] = Field(None, description="Filter by payment type string.")
    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=-1, description="Limit per page.")

    @model_validator(mode="after")
    def validate_search(self):
        if bool(self.column) != bool(self.search_word):
            raise ValueError("column and search_word must be provided together.")
        return self


class AccountPaymentFormRequest(BaseModel):
    id: int = Field(..., ge=1, description="Payment ID.")


class AccountPaymentDeleteRequest(BaseModel):
    id: int = Field(..., ge=1, description="Payment ID.")


class GetVendorAccountPaymentListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "search_word": "",
            "mobile_user_id": None,
            "industry_id": None,
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Filter by payment ID.")
    column: Optional[Literal["payment_no", "vendor"]] = Field(None, description="Column name for search.")
    search_word: Optional[str] = Field(None, description="Filter by payment name or vendor name.")
    mobile_user_id: Optional[int] = Field(None, description="Filter by mobile user (vendor) ID.")
    industry_id: Optional[int] = Field(None, description="Filter by fuel station ID.")
    browser_id: Optional[int] = Field(None, description="Filter by browser ID.")
    browser_day_id: Optional[int] = Field(None, description="Filter by browser day ID.")
    daily_operation_id: Optional[int] = Field(None, description="Filter by daily operation ID.")
    shift_id: Optional[int] = Field(None, description="Filter by shift ID.")
    date: Optional[str] = Field(None, description="Filter by payment_date (YYYY-MM-DD).")
    from_date: Optional[str] = Field(None, description="Filter by payment_date starting from this date (YYYY-MM-DD).")
    status_ids: Optional[List[int]] = Field(None, description="Filter by status/state IDs.")
    state_ids: Optional[List[int]] = Field(None, description="Filter by state IDs.")
    status_id: Optional[int] = Field(None, description="Filter by status ID.")
    state_id: Optional[int] = Field(None, description="Filter by state ID.")
    status: Optional[str] = Field(None, description="Filter by status name.")
    type: Optional[str] = Field(None, description="Filter by payment type (e.g. 'bill').")
    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=-1, description="Limit per page.")

    @model_validator(mode="after")
    def validate_search(self):
        if bool(self.column) != bool(self.search_word):
            raise ValueError("column and search_word must be provided together.")
        return self


class RegisterPaymentRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "move_id": 1,
            "amount": 100.0,
            "payment_date": "2026-09-21",
            "payment_type_id": 1,
            "mobile_user_id": 1,
            "state": "posted"
        }
    })

    move_id: int = Field(..., ge=1, description="Account move (invoice/bill) ID to pay.", examples=[1])
    amount: float = Field(..., gt=0, description="Payment amount (must not exceed due amount).", examples=[100.0])
    payment_date: Optional[str] = Field(None, description="Payment date (YYYY-MM-DD). Defaults to current date.", examples=["2026-09-21"])
    payment_type_id: Optional[int] = Field(None, description="Payment type ID.", examples=[1])
    payment_account_id: Optional[int] = Field(None, description="Payment account ID.", examples=[20])
    mobile_user_id: Optional[int] = Field(None, description="Mobile user ID.", examples=[1])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.", examples=[1])
    browser_id: Optional[int] = Field(None, description="Browser ID.")
    browser_day_id: Optional[int] = Field(None, description="Browser day ID.")
    daily_operation_id: Optional[int] = Field(None, description="Daily operation ID.")
    shift_id: Optional[int] = Field(None, description="Shift ID.")
    name: Optional[str] = Field(None, description="Optional payment reference/number.")
    state: Optional[str] = Field("posted", description="Payment state.", examples=["posted"])
