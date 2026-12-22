from pydantic import BaseModel, Field, ConfigDict, field_validator
from typing import Optional, List, Literal


class GetTaxDashboardReportRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "report_type": "vat",
            "from_date": "2026-10-01",
            "to_date": "2026-10-31",
            "page": 1,
            "limit": 50
        }
    })

    report_type: str = Field("vat", description="Tax report type ('vat' or 'gst').", examples=["vat"])
    report_type_id: Optional[int] = Field(None, description="Optional tax report type ID.", examples=[1])
    from_date: str = Field(..., description="Start date of the period (YYYY-MM-DD).", examples=["2026-10-01"])
    to_date: str = Field(..., description="End date of the period (YYYY-MM-DD).", examples=["2026-10-31"])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")
    page: Optional[int] = Field(1, description="Page number for pagination.", examples=[1])
    limit: Optional[int] = Field(50, description="Page limit for pagination.", examples=[50])
    search_word: Optional[str] = Field(None, description="Search term for invoice number, customer, etc.")


class CreateTaxStatementRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "report_type": "vat",
            "from_date": "2026-10-01",
            "to_date": "2026-10-31",
            "remarks": "October 2026 VAT Statement"
        }
    })

    report_type: str = Field("vat", description="Tax report type ('vat' or 'gst').", examples=["vat"])
    report_type_id: Optional[int] = Field(None, description="Optional tax report type ID.", examples=[1])
    from_date: str = Field(..., description="Start date of the statement period (YYYY-MM-DD).", examples=["2026-10-01"])
    to_date: str = Field(..., description="End date of the statement period (YYYY-MM-DD).", examples=["2026-10-31"])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")
    name: Optional[str] = Field(None, description="Custom statement name/code.")
    reference: Optional[str] = Field(None, description="External reference or filing acknowledgement number.")
    remarks: Optional[str] = Field(None, description="Optional remarks.")


class CreateReportStatementRequest(CreateTaxStatementRequest):
    industry_ids: Optional[List[int]] = Field(default=[], description="List of fuel station IDs to consolidate into this statement. If empty, uses industry_id or all accessible stations.", examples=[[1, 2]])


class GetTaxStatementListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "report_type": "vat",
            "industry_ids": [1, 2],
            "status": "all",
            "from_date": "2026-01-01",
            "to_date": "2026-12-31",
            "page": 1,
            "limit": 50,
            "search_word": ""
        }
    })

    report_type: Optional[str] = Field(None, description="Filter by tax report type ('vat' or 'gst').", examples=["vat"])
    report_type_id: Optional[int] = Field(None, description="Filter by tax report type ID (1 for VAT, 2 for GST).")
    industry_ids: Optional[List[int]] = Field(default=[], description="List of fuel station IDs. Empty combines all accessible stations.", examples=[[1, 2]])
    industry_id: Optional[int] = Field(None, description="Filter by single fuel station ID.")
    state_id: Optional[int] = Field(None, description="Filter by state ID.")
    status: Optional[str] = Field(None, description="Filter by state code (draft, in_review, reviewed, submitted, paid, cancelled, or all).")
    from_date: Optional[str] = Field(None, description="Filter period from date (YYYY-MM-DD).")
    to_date: Optional[str] = Field(None, description="Filter period to date (YYYY-MM-DD).")
    search_word: Optional[str] = Field(None, description="Search keyword for statement name, reference, or station name.")
    page: Optional[int] = Field(1, description="Page number.")
    limit: Optional[int] = Field(50, description="Records per page.")


class GetStatementListRequest(GetTaxStatementListRequest):
    pass


class TaxStatementFormRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1
        }
    })

    statement_id: int = Field(..., description="Tax Statement ID.", examples=[1])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")


class TaxStatementActionRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1,
            "remarks": "Validated and ready"
        }
    })

    statement_id: int = Field(..., description="Tax Statement ID.", examples=[1])
    remarks: Optional[str] = Field(None, description="Optional remarks.")
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")


class MarkTaxStatementInReviewRequest(TaxStatementActionRequest):
    pass


class ValidateTaxStatementRequest(TaxStatementActionRequest):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1,
            "payment_type_id": 1,
            "payment_date": "2026-12-31",
            "remarks": "Validated and paid via Cash"
        }
    })

    payment_type_id: Optional[int] = Field(None, description="Payment method (payment_type) ID. When provided and the statement has a net payable amount, the closing entry credits this payment method's configured account instead of the Tax Payable account.", examples=[1])
    payment_account_id: Optional[int] = Field(None, description="Optional explicit Cash/Bank account ID for the payment. Takes precedence over the payment method's configured account.")
    payment_date: Optional[str] = Field(None, description="Payment date (YYYY-MM-DD). When a payment method is supplied, the closing entry is dated with this payment date so the Cash/Bank movement lands in the correct period (defaults to today).")
    payment_method_name: Optional[str] = Field(None, description="Display name of the selected payment method (used in the journal entry description).")


class SubmitTaxStatementRequest(TaxStatementActionRequest):
    pass


class PayTaxStatementRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1,
            "amount": 50000.00,
            "payment_date": "2026-11-10",
            "reference": "CHALLAN-987654",
            "remarks": "VAT Challan Paid via Net Banking"
        }
    })

    statement_id: int = Field(..., description="Tax Statement ID.", examples=[1])
    amount: Optional[float] = Field(None, description="Amount paid. If omitted, automatically defaults to the statement net payable amount.", examples=[50000.00])
    payment_date: Optional[str] = Field(None, description="Payment date (YYYY-MM-DD).")
    payment_account_id: Optional[int] = Field(None, description="Bank/Cash payment account ID.")
    payment_type_id: Optional[int] = Field(None, description="Payment type ID.")
    reference: Optional[str] = Field(None, description="Challan / Bank reference / CIN.")
    remarks: Optional[str] = Field(None, description="Payment remarks.")
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")


class CreateTaxAdjustmentRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1,
            "amount": 500.00,
            "adjustment_type": "credit",
            "date": "2026-10-31",
            "reference": "PENALTY-OCT",
            "remarks": "Late filing penalty / surcharge"
        }
    })

    statement_id: int = Field(..., description="Tax Statement ID.", examples=[1])
    amount: float = Field(..., description="Adjustment amount (must be positive).", examples=[500.00])
    adjustment_type: str = Field(..., description="'credit' (increases tax liability / penalty) or 'debit' (decreases tax liability / tax relief). Also supports 'increase_tax' and 'decrease_tax'.", examples=["credit"])
    date: Optional[str] = Field(None, description="Adjustment entry date (YYYY-MM-DD).")
    payment_type_id: Optional[int] = Field(None, description="Payment method ID whose configured account is used as the Asset/Cash/Bank account.")
    account_id: Optional[int] = Field(None, description="Deprecated; tax account is auto-resolved from applied fuel station taxes / Owner defaults and asset account uses payment_type_id (or Owner default payment account).")
    reference: Optional[str] = Field(None, description="Reference number.")
    remarks: Optional[str] = Field(None, description="Adjustment remarks/notes.")
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")


class CancelTaxStatementRequest(TaxStatementActionRequest):
    pass


class ResetTaxStatementToDraftRequest(TaxStatementActionRequest):
    pass


class GetReportsLedgerEntriesRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "report_type": "vat",
            "from_date": "2026-10-01",
            "to_date": "2026-10-31",
            "status": "all",
            "page": 1,
            "limit": 80
        }
    })

    report_type: Optional[str] = Field("vat", description="Tax report type ('vat' or 'gst').", examples=["vat"])
    type: Optional[str] = Field(None, description="Tax report type ('vat' or 'gst').", examples=["vat"])
    report_type_id: Optional[int] = Field(None, description="Optional tax report type ID.")
    from_date: Optional[str] = Field(None, description="Start date (YYYY-MM-DD).")
    to_date: Optional[str] = Field(None, description="End date (YYYY-MM-DD).")
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")
    statement_id: Optional[int] = Field(None, description="Statement ID to filter filed entries.")
    status: Optional[str] = Field("all", description="Status filter: 'pending', 'filed', or 'all'.")
    search_word: Optional[str] = Field(None, description="Search keyword for move name or reference.")
    page: Optional[int] = Field(1, description="Page number.")
    limit: Optional[int] = Field(80, description="Records per page.")


class GetReportSummaryRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "report_type": "vat",
            "industry_ids": [1, 2],
            "from_date": "2026-10-01",
            "to_date": "2026-10-31"
        }
    })

    report_type: Optional[str] = Field("vat", description="Tax report type ('vat' or 'gst').", examples=["vat"])
    industry_ids: Optional[List[int]] = Field(default=[], description="List of fuel station IDs. Empty combines all accessible stations.", examples=[[1, 2]])
    from_date: Optional[str] = Field(None, description="Start date of filing period (YYYY-MM-DD). Auto-calculated if omitted.", examples=["2026-10-01"])
    to_date: Optional[str] = Field(None, description="End date of filing period (YYYY-MM-DD). Auto-calculated if omitted.", examples=["2026-10-31"])


class GetReportEntriesRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "report_type": "vat",
            "industry_ids": [1, 2],
            "from_date": "2026-10-01",
            "to_date": "2026-10-31",
            "page": 1,
            "limit": 80,
            "search_word": ""
        }
    })

    report_type: Optional[str] = Field("vat", description="Tax report type ('vat' or 'gst').", examples=["vat"])
    industry_ids: Optional[List[int]] = Field(default=[], description="List of fuel station IDs. Empty combines all accessible stations.", examples=[[1, 2]])
    from_date: Optional[str] = Field(None, description="Start date of filing period (YYYY-MM-DD).", examples=["2026-10-01"])
    to_date: Optional[str] = Field(None, description="End date of filing period (YYYY-MM-DD).", examples=["2026-10-31"])
    page: Optional[int] = Field(1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, description="Records per page.", examples=[80])
    search_word: Optional[str] = Field(None, description="Search keyword for move name, partner, or label.")


class GetReportFormRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1
        }
    })

    statement_id: int = Field(..., description="Report Statement ID.", examples=[1])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")


class GetClosingEntryFormRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 105
        }
    })

    id: Optional[int] = Field(None, description="Closing Account Move ID or Statement ID.", examples=[105])
    closing_move_id: Optional[int] = Field(None, description="Closing Move ID.", examples=[105])
    statement_id: Optional[int] = Field(None, description="Tax Statement ID.", examples=[1])


class UpdateReportSettingsRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "vat_start_date": "2026-01-01",
            "vat_payment_partner_id": 10,
            "vat_period_type": "monthly",
            "vat_filing_deadline_days": 20,
            "gst_start_date": "2026-01-01",
            "gst_payment_partner_id": 11,
            "gst_period_type": "monthly",
            "gst_filing_deadline_days": 20
        }
    })

    vat_start_date: Optional[str] = Field(None, description="Date when VAT tracking began (YYYY-MM-DD).", examples=["2026-01-01"])
    vat_payment_partner_id: Optional[int] = Field(None, description="Default VAT Tax Authority vendor/partner user ID.", examples=[10])
    vat_period_type: Optional[Literal["monthly", "quarterly"]] = Field(None, description="VAT filing frequency: 'monthly' or 'quarterly'.", examples=["monthly"])
    vat_filing_deadline_days: Optional[int] = Field(None, ge=1, description="VAT filing deadline days after period ends.", examples=[20])
    gst_start_date: Optional[str] = Field(None, description="Date when GST tracking began (YYYY-MM-DD).", examples=["2026-01-01"])
    gst_payment_partner_id: Optional[int] = Field(None, description="Default GST Tax Authority vendor/partner user ID.", examples=[11])
    gst_period_type: Optional[Literal["monthly", "quarterly"]] = Field(None, description="GST filing frequency: 'monthly' or 'quarterly'.", examples=["monthly"])
    gst_filing_deadline_days: Optional[int] = Field(None, ge=1, description="GST filing deadline days after period ends.", examples=[20])

    @field_validator("vat_period_type", "gst_period_type", mode="before")
    @classmethod
    def normalize_period_type(cls, value):
        """Normalize period type casing/whitespace and treat empty string as None."""
        if value is None:
            return None
        if isinstance(value, str):
            cleaned = value.strip().lower()
            return cleaned or None
        return value


class GetTaxRefundListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "statement_id": 1,
            "industry_ids": [1],
            "from_date": "2026-10-01",
            "to_date": "2026-10-31",
            "page": 1,
            "limit": 50,
            "search_word": ""
        }
    })

    statement_id: Optional[int] = Field(None, description="Tax Statement ID.", examples=[1])
    industry_id: Optional[int] = Field(None, description="Industry ID.")
    industry_ids: Optional[List[int]] = Field(default=[], description="List of Industry IDs.")
    from_date: Optional[str] = Field(None, description="Start date (YYYY-MM-DD).", examples=["2026-10-01"])
    to_date: Optional[str] = Field(None, description="End date (YYYY-MM-DD).", examples=["2026-10-31"])
    page: Optional[int] = Field(1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(50, description="Records per page.", examples=[50])
    search_word: Optional[str] = Field(None, description="Search term.")


class GetTaxRefundFormRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "move_id": 101,
            "statement_id": 1
        }
    })

    id: Optional[int] = Field(None, description="Refund Move ID or Statement ID.", examples=[101])
    move_id: Optional[int] = Field(None, description="Refund Account Move ID.", examples=[101])
    statement_id: Optional[int] = Field(None, description="Tax Statement ID.", examples=[1])
