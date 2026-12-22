from typing import List, Optional, Literal
from pydantic import BaseModel, Field, StrictBool


class GetAdminBalanceSheetRequest(BaseModel):
    industry_ids: Optional[List[int]] = Field(
        default=None,
        description="Optional list of client Industry IDs to aggregate. Falls back to the active Industry when omitted.",
        examples=[[73, 75]],
    )
    as_of_date: Optional[str] = Field(
        default=None,
        description="Balance Sheet cutoff date in YYYY-MM-DD format (defaults to today).",
        examples=["2026-12-04"],
    )
    comparison_dates: Optional[List[str]] = Field(
        default=None,
        description="Optional list of comparison cutoff dates (YYYY-MM-DD, up to 5).",
        examples=[["2026-11-30", "2025-12-31"]],
    )
    include_unposted: StrictBool = Field(
        default=False,
        description="Include Draft journal entries alongside Posted/Confirmed entries.",
    )
    hide_zero_lines: StrictBool = Field(
        default=False,
        description="Hide accounts whose balance is zero across all displayed columns.",
    )
    fiscal_year_start_month: int = Field(
        default=1,
        ge=1,
        le=12,
        description="Starting month of the fiscal year (1 = January, 4 = April).",
    )


class GetAdminBalanceSheetAccountItemsRequest(BaseModel):
    industry_ids: Optional[List[int]] = Field(
        default=None,
        description="Optional list of client Industry IDs to aggregate. Falls back to the active Industry when omitted.",
        examples=[[73, 75]],
    )
    account_id: Optional[int] = Field(
        default=None,
        gt=0,
        description="Account ID to drill down into when drilldown_type is 'account'.",
    )
    drilldown_type: Literal["account", "current_year_profit", "previous_year_profit"] = Field(
        default="account",
        description="Drilldown source: 'account', 'current_year_profit', or 'previous_year_profit'.",
    )
    as_of_date: Optional[str] = Field(
        default=None,
        description="Balance Sheet cutoff date in YYYY-MM-DD format.",
    )
    include_unposted: StrictBool = Field(
        default=False,
        description="Include Draft journal entries.",
    )
    fiscal_year_start_month: int = Field(
        default=1,
        ge=1,
        le=12,
        description="Starting month of the fiscal year (1 = January, 4 = April).",
    )
    limit: int = Field(default=200, ge=1, le=1000)
    offset: int = Field(default=0, ge=0)


class PrintAdminBalanceSheetRequest(GetAdminBalanceSheetRequest):
    unfold_all: StrictBool = Field(
        default=True,
        description="Include individual account rows under each group in the printed PDF.",
    )
    expanded_keys: Optional[List[str]] = Field(
        default=None,
        description="Specific group keys currently expanded in the UI when unfold_all is false.",
    )
