from pydantic import BaseModel, Field, ConfigDict, field_validator
from typing import Optional, List, Literal


class CreateVatStatementRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "from_date": "2026-10-01",
            "to_date": "2026-10-31"
        }
    })

    from_date: str = Field(..., description="Start date of the VAT period (YYYY-MM-DD).", examples=["2026-10-01"])
    to_date: str = Field(..., description="End date of the VAT period (YYYY-MM-DD).", examples=["2026-10-31"])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")
    remarks: Optional[str] = Field(None, description="Optional remarks.")


class UpdateVatStatementRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "name": "VAT/2026/01/03",
            "from_date": "2026-08-01",
            "to_date": "2026-08-31",
            "remarks": "Updated Q3 VAT Statement"
        }
    })

    statement_id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    id: Optional[int] = Field(None, description="VAT Statement ID.", examples=[1])
    rec_id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    name: Optional[str] = Field(None, description="Statement name e.g. 'VAT/2026/01/03'.")
    reference: Optional[str] = Field(None, description="Filing reference or acknowledgment number.")
    from_date: Optional[str] = Field(None, description="Start date of the VAT period (YYYY-MM-DD).", examples=["2026-08-01"])
    to_date: Optional[str] = Field(None, description="End date of the VAT period (YYYY-MM-DD).", examples=["2026-08-31"])
    file_date: Optional[str] = Field(None, description="Filing date (YYYY-MM-DD).", examples=["2026-09-05"])
    output_vat: Optional[float] = Field(None, description="Total Output VAT.")
    input_vat: Optional[float] = Field(None, description="Total Input VAT.")
    net_vat: Optional[float] = Field(None, description="Net VAT (Output VAT - Input VAT, can be negative).")
    net_payable_vat: Optional[float] = Field(None, description="Net Payable VAT.")
    excess_credit: Optional[float] = Field(None, description="Excess Credit carried forward.")
    remarks: Optional[str] = Field(None, description="Additional remarks.")
    notes: Optional[str] = Field(None, description="Additional notes alias.")


class VatStatementActionRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1
        }
    })

    statement_id: Optional[int] = Field(None, description="VAT Statement ID.", examples=[1])
    id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    rec_id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    remarks: Optional[str] = Field(None, description="Optional remarks.")


class ValidateVatStatementRequest(VatStatementActionRequest):
    pass


class MarkVatStatementInReviewRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1,
            "remarks": "Putting in review for audit"
        }
    })

    statement_id: Optional[int] = Field(None, description="VAT Statement ID.", examples=[1])
    id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    rec_id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    remarks: Optional[str] = Field(None, description="Optional remarks.")
    notes: Optional[str] = Field(None, description="Remarks alias.")
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")


class InReviewVatStatementRequest(MarkVatStatementInReviewRequest):
    pass


class SubmitVatStatementRequest(VatStatementActionRequest):
    pass


class CreateVatAdjustmentRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1,
            "amount": 150.00,
            "type": "credit",
            "date": "2026-10-15",
            "reference": "ADJ-001",
            "remarks": "Input tax correction"
        }
    })

    statement_id: Optional[int] = Field(None, description="VAT Statement ID.", examples=[1])
    id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    rec_id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    amount: float = Field(..., gt=0, description="Adjustment amount (must be > 0).", examples=[150.00])
    type: Literal["credit", "debit"] = Field(..., description="Adjustment type: 'credit' or 'debit'.", examples=["credit"])
    date: Optional[str] = Field(None, description="Adjustment date (YYYY-MM-DD). Defaults to current date if omitted.")
    reference: Optional[str] = Field(None, description="Reference note or identifier.")
    remarks: Optional[str] = Field(None, description="Adjustment remarks.")
    notes: Optional[str] = Field(None, description="Remarks alias.")
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")

    @field_validator("type", mode="before")
    @classmethod
    def validate_type(cls, v: str) -> str:
        if isinstance(v, str):
            clean_v = v.strip().lower()
            if clean_v not in ("credit", "debit"):
                raise ValueError("type must be either 'credit' or 'debit'.")
            return clean_v
        return v


class CreateVatRefundRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1,
            "refund_amount": 500.00,
            "credit_amount": 0.0,
            "payment_type_id": 1,
            "date": "2026-10-15",
            "remarks": "VAT Refund from tax authority"
        }
    })

    statement_id: Optional[int] = Field(None, description="VAT Statement ID.", examples=[1])
    id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    rec_id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    refund_amount: Optional[float] = Field(0.0, ge=0, description="Cash refund amount received back.", examples=[500.00])
    credit_amount: Optional[float] = Field(0.0, ge=0, description="Credit amount adjusted.", examples=[0.0])
    expense_account_id: Optional[int] = Field(None, description="Expense / fee account for cutting deductions.")
    payment_type_id: Optional[int] = Field(None, description="Payment method / type ID.")
    payment_method_id: Optional[int] = Field(None, description="Payment type ID alias.")
    date: Optional[str] = Field(None, description="Date (YYYY-MM-DD). Defaults to current date if omitted.")
    payment_date: Optional[str] = Field(None, description="Date alias.")
    remarks: Optional[str] = Field(None, description="Refund remarks.")
    notes: Optional[str] = Field(None, description="Remarks alias.")
    partner_id: Optional[int] = Field(None, description="Partner / tax authority vendor ID.")
    vendor_id: Optional[int] = Field(None, description="Partner ID alias.")
    customer_id: Optional[int] = Field(None, description="Partner ID alias.")
    mobile_user_id: Optional[int] = Field(None, description="Partner ID alias.")
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")


class PayVatStatementRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1,
            "amount": 2500.00,
            "payment_type_id": 1,
            "date": "2026-10-15",
            "remarks": "VAT Settlement"
        }
    })

    statement_id: Optional[int] = Field(None, description="VAT Statement ID.", examples=[1])
    id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    rec_id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    amount: float = Field(..., gt=0, description="Payment amount (must be > 0).", examples=[2500.00])
    payment_type_id: Optional[int] = Field(None, description="Payment method / type ID.")
    payment_method_id: Optional[int] = Field(None, description="Payment method ID alias.")
    date: Optional[str] = Field(None, description="Payment date (YYYY-MM-DD). Defaults to current date if omitted.")
    payment_date: Optional[str] = Field(None, description="Payment date alias.")
    remarks: Optional[str] = Field(None, description="Optional payment remarks.")
    notes: Optional[str] = Field(None, description="Remarks alias.")
    partner_id: Optional[int] = Field(None, description="Tax authority partner user ID.")
    vendor_id: Optional[int] = Field(None, description="Partner ID alias.")
    customer_id: Optional[int] = Field(None, description="Partner ID alias.")
    mobile_user_id: Optional[int] = Field(None, description="Partner ID alias.")
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")


class ResetVatStatementToDraftRequest(VatStatementActionRequest):
    pass


class CancelVatStatementRequest(VatStatementActionRequest):
    pass


class GetVatStatementListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1,
            "from_date": "2026-01-01",
            "to_date": "2026-12-31",
            "status": None,
            "state_id": None,
            "state_ids": [],
            "search_word": "",
            "page": 1,
            "limit": 80
        }
    })

    industry_id: Optional[int] = Field(None, description="Filter by fuel station ID.")
    from_date: Optional[str] = Field(None, description="Filter starting from this period date.")
    to_date: Optional[str] = Field(None, description="Filter up to this period date.")
    status: Optional[str] = Field(None, description="Filter by status ('draft', 'reviewed', 'submitted', 'paid', 'cancelled').")
    state_id: Optional[int] = Field(None, description="Filter by state ID.")
    state_ids: Optional[List[int]] = Field(None, description="Filter by multiple state IDs.")
    search_word: Optional[str] = Field(None, description="Search by reference number.")
    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=-1, description="Limit per page.")


class GetVatStatementFormRequest(BaseModel):
    statement_id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    id: Optional[int] = Field(None, description="VAT Statement ID.", examples=[1])
    rec_id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])


class DeleteVatStatementRequest(BaseModel):
    statement_id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])
    id: Optional[int] = Field(None, description="VAT Statement ID to delete.", examples=[1])
    rec_id: Optional[int] = Field(None, description="VAT Statement ID alias.", examples=[1])


class UpdateVatSettingsRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "industry_id": 1,
            "vat_start_date": "2026-01-01",
            "vat_payment_partner_id": 10,
            "vat_period_type": "monthly",
            "vat_filing_deadline_days": 20
        }
    })

    industry_id: Optional[int] = Field(None, description="Fuel station ID.")
    vat_start_date: Optional[str] = Field(None, description="Date when VAT tracking began (YYYY-MM-DD).", examples=["2026-01-01"])
    vat_payment_partner_id: Optional[int] = Field(None, description="Default Tax Authority vendor/partner user ID.")
    vat_period_type: Optional[Literal["monthly", "quarterly"]] = Field("monthly", description="Filing frequency: 'monthly' or 'quarterly'.", examples=["monthly"])
    vat_filing_deadline_days: Optional[int] = Field(20, ge=1, description="Filing deadline days after period ends.", examples=[20])

    @field_validator("vat_period_type", mode="before")
    @classmethod
    def validate_vat_period_type(cls, v: Optional[str]) -> Optional[str]:
        if v is not None and isinstance(v, str):
            clean_v = v.strip().lower()
            if clean_v not in ("monthly", "quarterly"):
                raise ValueError("vat_period_type must be either 'monthly' or 'quarterly'.")
            return clean_v
        return v


class GetVatSettingsRequest(BaseModel):
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")
