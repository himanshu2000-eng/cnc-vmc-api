from pydantic import AliasChoices, BaseModel, Field, ConfigDict, StrictBool, StrictInt, field_validator, model_validator
from typing import Annotated, Optional, List, Literal
from datetime import date
from decimal import Decimal


class AccountMovePaymentLinkSchema(BaseModel):
    payment_id: int = Field(..., description="ID of the payment to link.", examples=[1])
    amount: float = Field(..., gt=0, description="Allocation amount for this payment.", examples=[100.0])


class AccountMoveTaxBreakdownSchema(BaseModel):
    id: int = Field(..., description="Tax ID.", examples=[1])
    name: str = Field(..., description="Tax Name.", examples=["SGST"])
    percentage: float = Field(..., description="Tax percentage.", examples=[2.5])
    amount: float = Field(..., description="Calculated tax amount for this account move.", examples=[500.0])


class AccountMoveLineItemSchema(BaseModel):
    id: Optional[int] = Field(None, description="Line ID if updating existing line.")
    account_id: Optional[int] = Field(None, ge=1, description="Account ID referencing account_account.", examples=[1])
    product_id: Optional[int] = Field(None, description="Product ID.", examples=[1])
    nozzle_id: Optional[int] = Field(None, description="Nozzle ID.", examples=[1])
    quantity: Optional[float] = Field(1.0, ge=0, description="Quantity.", examples=[2.0])
    price: Optional[float] = Field(0.0, ge=0, description="Unit price.", examples=[50.0])
    tax_id: Optional[int] = Field(None, description="Single Tax ID.", examples=[1])
    tax_ids: Optional[List[int]] = Field(default=None, description="List of Tax IDs.", examples=[[1]])
    debit: Optional[float] = Field(0.0, ge=0, description="Debit amount.", examples=[0.0])
    credit: Optional[float] = Field(0.0, ge=0, description="Credit amount.", examples=[0.0])



class AccountMovePaymentDetailsSchema(BaseModel):
    amount: Optional[float] = Field(None, ge=0, description="Payment amount. Defaults to total invoice amount if omitted.", examples=[100.0])
    payment_date: Optional[str] = Field(None, description="Payment date (YYYY-MM-DD).", examples=["2026-08-14"])
    payment_type_id: Optional[int] = Field(None, description="Payment type ID.", examples=[1])
    mobile_user_id: Optional[int] = Field(None, description="Mobile user ID.", examples=[1])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.", examples=[1])
    browser_id: Optional[int] = Field(None, description="Browser ID.")
    browser_day_id: Optional[int] = Field(None, description="Browser day ID.")
    daily_operation_id: Optional[int] = Field(None, description="Daily operation ID.")
    shift_id: Optional[int] = Field(None, description="Shift ID.")
    name: Optional[str] = Field(None, description="Payment reference.")
    state: Optional[str] = Field("posted", description="Payment state.", examples=["posted"])


class CreateAccountMoveRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "INV/2026/00001",
            "subscription_id": 1,
            "move_date": "2026-08-14",
            "state": "draft",
            "industry_id": 1,
            "mobile_user_id": 1,
            "register_payment": True,
            "lines": [
                {
                    "product_id": 1,
                    "quantity": 2.0,
                    "price": 50.0,
                    "tax_id": 1
                }
            ],
            "payments": [
                {
                    "payment_id": 1,
                    "amount": 100.0
                }
            ]
        }
    })

    type: Optional[str] = Field("Invoice", description="Account move type: 'Invoice' or 'Bill'.", examples=["Invoice"])
    type_id: Optional[int] = Field(None, description="Explicit account move type ID.", examples=[1])
    name: Optional[str] = Field(None, description="Invoice reference/number. Auto-generated if not provided.", examples=["INV/2026/00001"])
    subscription_id: Optional[int] = Field(None, description="Linked subscription ID.", examples=[1])
    payment_term_id: Optional[int] = Field(None, description="Payment term ID.", examples=[1])
    move_date: Optional[str] = Field(None, description="Invoice date (YYYY-MM-DD).", examples=["2026-08-14"])
    state: Optional[str] = Field("draft", description="Invoice status.", examples=["draft"])
    tax_included: Optional[bool] = Field(default=True, description="Whether prices are tax included.", examples=[True])
    shift_id: Optional[int] = Field(None, description="Shift ID.")
    payment_history_id: Optional[int] = Field(None, description="Payment History ID.")
    vehicle_id: Optional[int] = Field(None, description="Customer Vehicle ID.", examples=[1])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.", examples=[1])
    browser_id: Optional[int] = Field(None, description="Browser ID.")
    browser_day_id: Optional[int] = Field(None, description="Browser day ID.")
    daily_operation_id: Optional[int] = Field(None, description="Daily operation ID.")
    invoice_type: Optional[str] = Field(None, description="Fuel invoice type code (e.g. 'debit', 'credit').", examples=["debit"])
    filler_id: Optional[int] = Field(None, description="Filler user ID.")
    mobile_user_id: Optional[int] = Field(None, description="Mobile user / Customer ID.", examples=[1])
    is_invoice_split: Optional[bool] = Field(default=False, description="Whether this invoice is marked for amount-based splitting.", examples=[True])
    register_payment: Optional[bool] = Field(default=False, description="If True, automatically confirms invoice and registers payment in a single atomic transaction.", examples=[True])
    payment: Optional[AccountMovePaymentDetailsSchema] = Field(default=None, description="Payment details required when register_payment is True.")
    lines: Optional[List[AccountMoveLineItemSchema]] = Field(default=[], description="Invoice lines list.")
    payments: Optional[List[AccountMovePaymentLinkSchema]] = Field(default=[], description="Linked payments list.")

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: Optional[str]) -> Optional[str]:
        if v is not None:
            v = v.strip()
            if not v:
                return None
        return v


class UpdateAccountMoveRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "name": "INV/2026/00001 Updated",
            "type": "Invoice",
            "subscription_id": 1,
            "move_date": "2026-08-14",
            "state": "posted",
            "tax_included": True,
            "industry_id": 1,
            "mobile_user_id": 1,
            "lines": [
                {
                    "product_id": 1,
                    "quantity": 3.0,
                    "price": 50.0,
                    "tax_id": 1
                }
            ],
            "payments": [
                {
                    "payment_id": 1,
                    "amount": 100.0
                }
            ]
        }
    })

    id: int = Field(..., description="Invoice ID to update.", examples=[1])
    type: Optional[str] = Field(None, description="Account move type: 'Invoice' or 'Bill'.", examples=["Invoice"])
    type_id: Optional[int] = Field(None, description="Explicit account move type ID.", examples=[1])
    name: Optional[str] = Field(None, description="Updated invoice name.", examples=["INV/2026/00001 Updated"])
    subscription_id: Optional[int] = Field(None, description="Updated subscription ID.", examples=[1])
    payment_term_id: Optional[int] = Field(None, description="Updated payment term ID.", examples=[1])
    move_date: Optional[str] = Field(None, description="Updated invoice date.", examples=["2026-08-14"])
    state: Optional[str] = Field(None, description="Updated invoice state.", examples=["posted"])
    tax_included: Optional[bool] = Field(default=None, description="Whether prices are tax included.", examples=[True])
    shift_id: Optional[int] = Field(None, description="Shift ID.")
    payment_history_id: Optional[int] = Field(None, description="Payment History ID.")
    vehicle_id: Optional[int] = Field(None, description="Customer Vehicle ID.", examples=[1])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.", examples=[1])
    browser_id: Optional[int] = Field(None, description="Browser ID.")
    browser_day_id: Optional[int] = Field(None, description="Browser day ID.")
    daily_operation_id: Optional[int] = Field(None, description="Daily operation ID.")
    invoice_type: Optional[str] = Field(None, description="Fuel invoice type code (e.g. 'debit', 'credit').", examples=["debit"])
    filler_id: Optional[int] = Field(None, description="Filler user ID.")
    mobile_user_id: Optional[int] = Field(None, description="Mobile user ID.", examples=[1])
    lines: Optional[List[AccountMoveLineItemSchema]] = Field(default=None, description="Lines list to replace or update.")
    payments: Optional[List[AccountMovePaymentLinkSchema]] = Field(default=None, description="Payments list to replace or update.")

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: Optional[str]) -> Optional[str]:
        if v is not None:
            v = v.strip()
            if not v:
                raise ValueError("Invoice name must not be empty.")
        return v


class GetAccountMoveListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "type": None,
            "state_id": None,
            "search_word": "",
            "subscription_id": None,
            "industry_id": None,
            "mobile_user_id": None,
            "shift_id": None,
            "browser_id": None,
            "browser_day_id": None,
            "daily_operation_id": None,
            "filler_id": None,
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Filter by invoice ID.")
    type: Optional[str] = Field(None, description="Filter by account move type ('Invoice' or 'Bill').")
    type_id: Optional[int] = Field(None, description="Filter by account move type ID.")
    state_id: Optional[int] = Field(None, description="Filter by account move state ID.")
    column: Optional[Literal["name", "customer", "subscription", "status"]] = Field(None, description="Column name for search.")
    search_word: Optional[str] = Field(None, description="Filter by invoice name/number.")
    subscription_id: Optional[int] = Field(None, description="Filter by subscription ID.")
    industry_id: Optional[int] = Field(None, description="Filter by fuel station ID.")
    mobile_user_id: Optional[int] = Field(None, description="Filter by mobile user ID.")
    shift_id: Optional[int] = Field(None, description="Filter by shift ID.")
    browser_id: Optional[int] = Field(None, description="Filter by browser ID.")
    browser_day_id: Optional[int] = Field(None, description="Filter by browser day ID.")
    daily_operation_id: Optional[int] = Field(None, description="Filter by daily operation ID.")
    filler_id: Optional[int] = Field(None, description="Filter by filler user ID.")
    invoice_type: Optional[str] = Field(None, description="Filter by fuel invoice type code (e.g. 'debit', 'credit', 'split').")
    status_ids: Optional[List[int]] = Field(default=None, description="Filter by list of state IDs.")
    payment_status: Optional[List[str]] = Field(default=None, description="Filter by list of payment statuses (e.g., ['Not Paid', 'Paid', 'Partial']).")
    due_filter: Optional[Literal["due", "overdue"]] = Field(None, description="Filter invoices by outstanding amount and due date.")
    date: Optional[str] = Field(None, description="Filter by move_date (YYYY-MM-DD).")
    from_date: Optional[str] = Field(None, description="Filter by move_date starting from this date (YYYY-MM-DD).")
    to_date: Optional[str] = Field(None, description="Filter by move_date up to this date (YYYY-MM-DD).")
    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=-1, description="Limit per page.")

    @field_validator("due_filter", mode="before")
    @classmethod
    def normalize_due_filter(cls, v):
        if v is None or (isinstance(v, str) and not v.strip()):
            return None
        if isinstance(v, str):
            return v.strip().lower()
        return v

    @model_validator(mode="after")
    def validate_search(self):
        if bool(self.column) != bool(self.search_word):
            raise ValueError("column and search_word must be provided together.")
        return self


class GetAgedReceivableReportRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1,
            "search_word": "Customer",
            "page": 1,
            "limit": 80
        }
    })

    industry_id: Optional[int] = Field(None, ge=1, description="Admin filter by fuel station. Client requests always use the authenticated user's station.")
    search_word: Optional[str] = Field(None, description="Search customer name, email, or mobile number.")
    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=1, le=500, description="Records per page.")


class GetJournalEntryListRequest(BaseModel):
    """Filters for the Admin and Client Journal Entries listings."""

    model_config = ConfigDict(json_schema_extra={
        "example": {
            "status_ids": [1, 2],
            "start_date": "2026-01-01",
            "end_date": "2026-01-31",
            "search": "INV/2026",
            "column":"number",
            "page": 1,
            "limit": 80,
        }
    })

    status_ids: Optional[List[int]] = Field(None, description="Filter by account move state IDs.")
    from_date: Optional[str] = Field(None, validation_alias=AliasChoices("from_date", "start_date"), description="Filter from this accounting date (YYYY-MM-DD).")
    to_date: Optional[str] = Field(None, validation_alias=AliasChoices("to_date", "end_date"), description="Filter through this accounting date (YYYY-MM-DD).")
    search_word: Optional[str] = Field(None, validation_alias=AliasChoices("search_word", "search"), description="Search entry number, reference, partner name, narration, or entry type.")
    column: Optional[Literal["number", "partner"]] = Field(None, description="Column name for search.")
    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=1, le=500, description="Records per page.")


class GetClientJournalEntryReconciliationListRequest(BaseModel):
    """Selected client Manual Direct Journal Entry for reconciliation candidates."""

    move_id: int = Field(..., ge=1, description="ID of the selected Manual Direct Journal Entry.", examples=[125700])


class GetAdminJournalEntryReconciliationListRequest(BaseModel):
    """Selected Admin Manual Direct Journal Entry for reconciliation candidates."""

    move_id: int = Field(..., ge=1, description="ID of the selected Manual Direct Journal Entry.", examples=[125700])


class ReconcileClientJournalEntryRequest(BaseModel):
    """Two Manual Direct Journal Entries selected for reconciliation."""

    selected_move_id: int = Field(..., ge=1, description="Selected Manual Direct Journal Entry ID.", examples=[125874])
    candidate_move_id: int = Field(..., ge=1, description="Candidate Manual Direct Journal Entry ID.", examples=[125875])


class UnreconcileClientJournalEntryRequest(BaseModel):
    move_id: int = Field(..., ge=1)
    move_line_ids: list[Annotated[int, Field(strict=True, ge=1, le=2147483647)]] | None = Field(
        None, min_length=1
    )
    partial_reconcile_ids: list[Annotated[int, Field(strict=True, ge=1, le=2147483647)]] | None = Field(
        None, min_length=1
    )

    @model_validator(mode='after')
    def validate_selection(self):
        if (self.move_line_ids is None) == (self.partial_reconcile_ids is None):
            raise ValueError('Provide either move_line_ids or partial_reconcile_ids.')
        return self


class ReconcileAdminJournalEntryRequest(BaseModel):
    """Two Admin Manual Direct Journal Entries selected for reconciliation."""

    selected_move_id: int = Field(..., ge=1, description="Selected Manual Direct Journal Entry ID.", examples=[125880])
    candidate_move_id: int = Field(..., ge=1, description="Candidate Manual Direct Journal Entry ID.", examples=[125881])


class UnreconcileAdminJournalEntryRequest(UnreconcileClientJournalEntryRequest):
    move_id: int = Field(..., ge=1, le=2147483647)


class AccountMoveFormRequest(BaseModel):
    id: int = Field(..., description="Invoice ID.")


class ConfirmAccountMoveRequest(BaseModel):
    id: int = Field(..., description="Account move ID to confirm.", examples=[1])

class ConfirmAccountJounralRequest(BaseModel):
    move_id: int = Field(..., description="Account move ID to confirm.", examples=[1])


class DraftAccountJournalEntryRequest(BaseModel):
    move_id: int = Field(..., ge=1, description="Direct Journal Entry ID to draft.", examples=[125700])


class ResetAccountMoveToDraftRequest(BaseModel):
    id: int = Field(..., description="Account move ID to reset to draft.", examples=[1])


class AccountMoveDeleteRequest(BaseModel):
    id: int = Field(..., description="Invoice ID.")


class AddAccountMoveImageRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "move_id": 123,
            "base64_data": "data:image/png;base64,...",
            "filename": "document.png",
            "content_type": "image/png"
        }
    })

    move_id: int = Field(..., description="ID of the account move to link image.", examples=[123])
    base64_data: str = Field(..., description="Base64 encoded file content", examples=["data:image/png;base64,..."])
    filename: str = Field(..., description="File name", examples=["document.png"])
    content_type: str = Field(..., description="MIME content type", examples=["image/png"])


class DeleteAccountMoveImageRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "move_id": 123,
            "attachment_id": 456
        }
    })

    move_id: int = Field(..., gt=0, description="ID of the account move the image belongs to.", examples=[123])
    attachment_id: int = Field(..., gt=0, description="ID of the attachment record to delete.", examples=[456])


class GetAccountMoveSplitFormRequest(BaseModel):
    id: Optional[int] = Field(None, description="Invoice ID.")
    move_id: Optional[int] = Field(None, description="Invoice ID.")
    rec_id: Optional[int] = Field(None, description="Invoice ID.")

    @model_validator(mode="after")
    def validate_move_id(self):
        target_id = self.id or self.move_id or self.rec_id
        if target_id is None:
            raise ValueError("Invoice ID (id, move_id, or rec_id) is required.")
        return self


class SplitAccountMoveRequest(BaseModel):
    id: Optional[int] = Field(None, description="Invoice ID to split.")
    move_id: Optional[int] = Field(None, description="Invoice ID to split.")
    rec_id: Optional[int] = Field(None, description="Invoice ID to split.")
    shift_id: Optional[int] = Field(None, description="Shift ID.")
    payment_history_id: Optional[int] = Field(None, description="Payment History ID.")
    split_amount: float = Field(..., gt=0, description="Amount for each split invoice.")

    @model_validator(mode="after")
    def validate_move_id(self):
        target_id = self.id or self.move_id or self.rec_id
        if target_id is None:
            raise ValueError("Invoice ID (id, move_id, or rec_id) is required.")
        return self


class CreateFuelShiftPaymentInvoiceRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "shift_id": 32,
            "payment_type_id": 1
        }
    })

    shift_id: int = Field(..., gt=0, description="Fuel shift ID.", examples=[32])
    payment_type_id: int = Field(..., gt=0, description="Payment type ID.", examples=[1])


class CreateBrowserPublicPaymentInvoiceRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "browser_id": 15,
            "payment_type_id": 1
        }
    })

    browser_id: int = Field(..., gt=0, description="Fuel browser trip ID.", examples=[15])
    payment_type_id: int = Field(..., gt=0, description="Payment type ID.", examples=[1])



class CreateInternalTransferMoveRequest(BaseModel):
    from_payment_type_id: int = Field(..., gt=0, example=1, description="Source payment method ID (transfer from)")
    to_payment_type_id: int = Field(..., gt=0, example=2, description="Destination payment method ID (transfer to)")
    amount: float = Field(..., gt=0, example=1000.0, description="Amount to transfer (must be greater than 0)")
    date: Optional[str] = Field(None, example="2026-11-04", description="Date of transfer (YYYY-MM-DD), defaults to current date")
    narration: Optional[str] = Field(None, example="Cash deposited to Bank", description="Optional memo or description for the transfer")

    @model_validator(mode="after")
    def validate_payment_methods(self):
        if self.from_payment_type_id == self.to_payment_type_id:
            raise ValueError("Source payment method and Destination payment method cannot be the same.")
        return self


class UpdateInternalTransferMoveRequest(BaseModel):
    id: Optional[int] = Field(None, description="Internal Transfer Move ID to update. If 0, the record is deleted. If null, no action is taken.")
    from_payment_type_id: Optional[int] = Field(None, gt=0, example=1, description="Source payment method ID (transfer from)")
    to_payment_type_id: Optional[int] = Field(None, gt=0, example=2, description="Destination payment method ID (transfer to)")
    amount: Optional[float] = Field(None, gt=0, example=1500.0, description="Updated amount to transfer")
    date: Optional[str] = Field(None, example="2026-11-04", description="Date of transfer (YYYY-MM-DD)")
    narration: Optional[str] = Field(None, example="Cash deposited to Bank", description="Optional memo or description for the transfer")

    @model_validator(mode="after")
    def validate_payment_methods(self):
        if self.from_payment_type_id is not None and self.to_payment_type_id is not None:
            if self.from_payment_type_id == self.to_payment_type_id:
                raise ValueError("Source payment method and Destination payment method cannot be the same.")
        return self



class GetInternalTransferMoveListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "search_word": "",
            "from_payment_type_id": None,
            "to_payment_type_id": None,
            "date": None,
            "from_date": None,
            "to_date": None,
            "page": 1,
            "limit": 80
        }
    })

    search_word: Optional[str] = Field(None, description="Search by transfer reference/name or payment method.")
    from_payment_type_id: Optional[int] = Field(None, description="Filter by source payment type ID.")
    to_payment_type_id: Optional[int] = Field(None, description="Filter by destination payment type ID.")
    payment_type_id: Optional[int] = Field(None, description="Filter by either source or destination payment type ID.")
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")
    date: Optional[str] = Field(None, description="Filter by transfer date (YYYY-MM-DD).")
    from_date: Optional[str] = Field(None, description="Filter transfers starting from this date (YYYY-MM-DD).")
    to_date: Optional[str] = Field(None, description="Filter transfers up to this date (YYYY-MM-DD).")
    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=-1, description="Limit per page (-1 for all).")


class DirectJournalEntryLineRequest(BaseModel):
    account_id: int = Field(..., gt=0, description="Account ID from the authorized chart of accounts.")
    mobile_user_id: Optional[int] = Field(None, gt=0, description="Optional customer/vendor partner ID.")
    name: Optional[str] = Field(None, max_length=255, description="Journal item label or description.")
    debit: Decimal = Field(Decimal('0.00'), ge=0, max_digits=14, decimal_places=2)
    credit: Decimal = Field(Decimal('0.00'), ge=0, max_digits=14, decimal_places=2)

    @model_validator(mode='after')
    def validate_line_amounts(self):
        if self.debit > 0 and self.credit > 0:
            raise ValueError("A journal item cannot have both debit and credit amounts.")
        if self.debit == 0 and self.credit == 0:
            raise ValueError("A journal item must have a positive debit or credit amount.")
        return self


class CreateDirectJournalEntryRequest(BaseModel):
    """Direct Journal Entry draft using existing account_move tables."""

    model_config = ConfigDict(json_schema_extra={
        "example": {
            "move_date": "2026-11-16",
            "ref": "ADJ/2026/11",
            "narration": "Monthly adjustment",
            "industry_id": 10,
            "lines": [
                {"account_id": 10, "name": "Adjustment expense", "debit": "1000.00", "credit": "0.00"},
                {"account_id": 20, "name": "Accrued expense", "debit": "0.00", "credit": "1000.00"},
            ],
        }
    })

    move_date: date = Field(..., description="Accounting date.")
    ref: Optional[str] = Field(None, max_length=255, description="Journal Entry reference.")
    narration: Optional[str] = Field(None, description="Journal Entry memo.")
    industry_id: Optional[int] = Field(None, gt=0, description="Admin-only optional station scope.")
    lines: List[DirectJournalEntryLineRequest] = Field(..., min_length=2, description="At least two journal items.")


class CreateClientDirectJournalEntryRequest(BaseModel):
    """Client Journal Entry request; station ownership is always server injected."""

    model_config = ConfigDict(json_schema_extra={
        "example": {
            "move_date": "2026-11-16",
            "ref": "ADJ/2026/11",
            "narration": "Monthly adjustment",
            "lines": [
                {"account_id": 10, "name": "Adjustment expense", "debit": "1000.00", "credit": "0.00"},
                {"account_id": 20, "name": "Accrued expense", "debit": "0.00", "credit": "1000.00"},
            ],
        }
    })

    move_date: date = Field(..., description="Accounting date.")
    ref: Optional[str] = Field(None, max_length=255, description="Journal Entry reference.")
    narration: Optional[str] = Field(None, description="Journal Entry memo.")
    lines: List[DirectJournalEntryLineRequest] = Field(..., min_length=2, description="At least two journal items.")


class UpdateDirectJournalEntryLineRequest(DirectJournalEntryLineRequest):
    id: Optional[int] = Field(None, gt=0, description="Existing Journal Item ID; omit to add a new item.")


class UpdateDirectJournalEntryRequest(BaseModel):
    """Editable Direct Journal Entry header fields and complete item set."""

    move_id: int = Field(..., gt=0, description="Draft Direct Journal Entry ID.")
    move_date: Optional[date] = Field(None, description="Updated accounting date when supplied.")
    ref: Optional[str] = Field(None, max_length=255, description="Updated reference when supplied.")
    lines: List[UpdateDirectJournalEntryLineRequest] = Field(..., min_length=2, description="At least two journal items after update.")


class PrintAccountMovePdfRequest(BaseModel):
    """Request payload for generating and printing Account Move (Invoice or Bill) PDF."""

    move_id: int = Field(..., gt=0, description="Account Move ID (Invoice or Bill ID)", examples=[1])


class PrintPaymentPdfRequest(BaseModel):
    """Request payload for generating and printing an account payment PDF."""

    payment_id: int = Field(..., gt=0, validation_alias=AliasChoices("payment_id", "id"), description="Account Payment ID.", examples=[1])


class PrintPartnerLedgerPdfRequest(BaseModel):
    """Request payload for generating and printing Customer/Partner Ledger PDF."""

    move_id: int = Field(..., gt=0, description="Account Move ID associated with the partner", examples=[1])
    user_id: Optional[int] = Field(None, validation_alias=AliasChoices("user_id", "partner_id"), description="Optional partner/user ID")
    start_date: Optional[str] = Field(None, description="Start date for statement period (YYYY-MM-DD)")
    end_date: Optional[str] = Field(None, description="End date for statement period (YYYY-MM-DD)")


class PrintPartnerLedgerReportRequest(BaseModel):
    """Request payload for a filtered ledger PDF for one selected partner."""

    partner_id: int = Field(..., gt=0, validation_alias=AliasChoices("partner_id", "user_id"), description="Selected partner ID.", examples=[233])
    industry_ids: Optional[List[StrictInt]] = Field(None, min_length=1, description="Industry IDs selected in the Partner Ledger report.", examples=[[1]])
    start_date: Optional[str] = Field(None, description="Start date for the statement period (YYYY-MM-DD).")
    end_date: Optional[str] = Field(None, description="End date for the statement period (YYYY-MM-DD).")
    account_classifications: Optional[List[str]] = Field(None, description="Same ledger account-classification filter used by get-partner-ledger.", examples=[["receivable", "non_trade_receivable"]])
    include_draft: StrictBool = Field(False, description="Include draft entries using get-partner-ledger filtering.")


class PrintAdminPartnerLedgerReportRequest(BaseModel):
    """Admin ledger PDF filters; admin ledger spans stations, so no station filter is exposed."""

    partner_id: int = Field(..., gt=0, validation_alias=AliasChoices("partner_id", "user_id"), description="Selected partner ID.", examples=[233])
    start_date: Optional[str] = Field(None, description="Start date for the statement period (YYYY-MM-DD).")
    end_date: Optional[str] = Field(None, description="End date for the statement period (YYYY-MM-DD).")
    account_classifications: Optional[List[str]] = Field(None, description="Ledger account-classification filter.", examples=[["receivable", "non_trade_receivable"]])
    include_draft: StrictBool = Field(False, description="Include draft entries.")


class PartnerLedgerTransactionPreviewRequest(BaseModel):
    """Request payload for previewing an invoice or bill from the Partner Ledger."""

    move_id: int = Field(..., gt=0, description="Selected Invoice or Bill account move ID", examples=[1])
