from typing import List, Optional
from pydantic import BaseModel, Field, StrictBool


class ProfitAndLossComparisonPeriod(BaseModel):
    from_date: str = Field(
        ...,
        description="Comparison start date in YYYY-MM-DD format.",
        examples=["2025-04-01"],
    )
    to_date: str = Field(
        ...,
        description="Comparison end date in YYYY-MM-DD format.",
        examples=["2026-03-31"],
    )
    label: Optional[str] = Field(
        default=None,
        max_length=100,
        description="Optional custom column label.",
    )


class GetClientProfitAndLossRequest(BaseModel):
    industry_ids: Optional[List[int]] = Field(
        default=None,
        description="Optional list of client Industry IDs to aggregate. Falls back to the active Industry when omitted.",
        examples=[[73, 75]],
    )
    branch_id: Optional[int] = Field(
        default=None,
        description="Optional single Branch ID filter.",
    )
    branch_ids: Optional[List[int]] = Field(
        default=None,
        description="Optional list of Branch IDs to filter within the selected industries.",
    )
    from_date: Optional[str] = Field(
        default=None,
        description="Period start date in YYYY-MM-DD format (defaults to Indian FY start Apr 1).",
        examples=["2026-04-01"],
    )
    to_date: Optional[str] = Field(
        default=None,
        description="Period end date in YYYY-MM-DD format (defaults to today).",
        examples=["2026-12-04"],
    )
    comparison_periods: Optional[List[ProfitAndLossComparisonPeriod]] = Field(
        default=None,
        description="Optional list of comparison periods (up to 5).",
    )
    include_unposted: StrictBool = Field(
        default=False,
        description="Include Draft journal entries alongside Posted/Confirmed entries.",
    )
    hide_zero_lines: StrictBool = Field(
        default=False,
        description="Hide accounts whose amount is zero across all displayed columns.",
    )


class GetClientProfitAndLossAccountItemsRequest(BaseModel):
    industry_ids: Optional[List[int]] = Field(
        default=None,
        description="Optional list of client Industry IDs to aggregate. Falls back to the active Industry when omitted.",
        examples=[[73, 75]],
    )
    branch_id: Optional[int] = Field(
        default=None,
        description="Optional single Branch ID filter.",
    )
    branch_ids: Optional[List[int]] = Field(
        default=None,
        description="Optional list of Branch IDs to filter within the selected industries.",
    )
    account_id: int = Field(
        ...,
        gt=0,
        description="Account ID to drill down into.",
    )
    from_date: Optional[str] = Field(
        default=None,
        description="Period start date in YYYY-MM-DD format.",
    )
    to_date: Optional[str] = Field(
        default=None,
        description="Period end date in YYYY-MM-DD format.",
    )
    include_unposted: StrictBool = Field(
        default=False,
        description="Include Draft journal entries.",
    )
    limit: int = Field(default=200, ge=1, le=1000)
    offset: int = Field(default=0, ge=0)


class PrintClientProfitAndLossRequest(GetClientProfitAndLossRequest):
    unfold_all: StrictBool = Field(
        default=True,
        description="Include individual account rows under each group in the printed PDF.",
    )
    expanded_keys: Optional[List[str]] = Field(
        default=None,
        description="Specific group keys currently expanded in the UI when unfold_all is false.",
    )


GetAdminProfitAndLossRequest = GetClientProfitAndLossRequest
GetAdminProfitAndLossAccountItemsRequest = GetClientProfitAndLossAccountItemsRequest
PrintAdminProfitAndLossRequest = PrintClientProfitAndLossRequest
