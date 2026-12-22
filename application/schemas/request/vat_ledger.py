from pydantic import BaseModel, Field, ConfigDict
from typing import Optional, List


class GetVatLedgerListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "from_date": "2026-08-01",
            "to_date": "2026-08-31",
            "industry_id": 1,
            "tax_id": None,
            "statement_id": None,
            "search_word": "",
            "page": 1,
            "limit": 80
        }
    })

    from_date: Optional[str] = Field(None, description="Start date (YYYY-MM-DD).", examples=["2026-08-01"])
    to_date: Optional[str] = Field(None, description="End date (YYYY-MM-DD).", examples=["2026-08-31"])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")
    tax_id: Optional[int] = Field(None, description="Filter by Tax ID.")
    statement_id: Optional[int] = Field(None, description="Filter by VAT Statement ID. If omitted, returns unassigned entries where statement_id is null.", examples=[1])
    vat_statement_id: Optional[int] = Field(None, description="Alias for statement_id.")
    id: Optional[int] = Field(None, description="Alias for statement_id.")
    statement_ids: Optional[List[int]] = Field(None, description="Filter by multiple VAT Statement IDs.")
    status: Optional[str] = Field(None, description="Filter by filing status: 'pending', 'filed', or 'all'. If omitted and statement_id is passed, returns that statement's entries.", examples=["pending"])
    search_word: Optional[str] = Field(None, description="Filter by invoice reference/name.")
    page: Optional[int] = Field(1, ge=1, description="Page number.")
    limit: Optional[int] = Field(80, ge=-1, description="Limit per page.")


class GetVatLedgerSummaryRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "from_date": "2026-08-01",
            "to_date": "2026-08-31",
            "industry_id": 1,
            "statement_id": None,
            "status": "pending"
        }
    })

    from_date: Optional[str] = Field(None, description="Start date (YYYY-MM-DD).", examples=["2026-08-01"])
    to_date: Optional[str] = Field(None, description="End date (YYYY-MM-DD).", examples=["2026-08-31"])
    industry_id: Optional[int] = Field(None, description="Fuel station ID.")
    statement_id: Optional[int] = Field(None, description="Filter by VAT Statement ID. If omitted, returns unassigned entries.", examples=[1])
    vat_statement_id: Optional[int] = Field(None, description="Alias for statement_id.")
    status: Optional[str] = Field(None, description="Filter by filing status: 'pending', 'filed', or 'all'.", examples=["pending"])


class GetVatLedgerEntriesListRequest(GetVatLedgerListRequest):
    """
    Unified VAT Ledger Entries Request:
    - If statement_id is omitted: returns both sales and purchase entries for the date period.
    - If statement_id is passed: returns sales, purchases, and related payment entries for that statement.
    """
    pass
