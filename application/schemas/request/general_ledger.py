from typing import List, Optional, Union

from pydantic import BaseModel, Field


class GeneralLedgerFilterRequest(BaseModel):
    """Shared filter body for every General Ledger endpoint.

    This project exposes reports over ``POST`` (report filters are structured
    bodies, not query strings), so the General Ledger follows the same
    convention instead of ``GET``.
    """

    date_from: Optional[str] = Field(
        default=None,
        description="Inclusive accounting start date (YYYY-MM-DD). Defaults to the fiscal-year start.",
        examples=["2026-04-01"],
    )
    date_to: Optional[str] = Field(
        default=None,
        description="Inclusive accounting end date (YYYY-MM-DD). Defaults to today.",
        examples=["2026-12-10"],
    )
    period: Optional[str] = Field(
        default=None,
        description=(
            "Informational period echo: custom|today|this_month|last_month|this_quarter|"
            "last_quarter|this_fiscal_year|last_fiscal_year. When omitting explicit dates the "
            "fiscal-year default is used."
        ),
        examples=["custom"],
    )
    fiscal_year_start_month: Optional[int] = Field(
        default=1,
        description="Fiscal year start month (1..12). Used to derive the default date_from.",
        examples=[4],
    )
    industry_ids: Optional[List[int]] = Field(
        default=None,
        description=(
            "Optional Industry IDs. Omitted for an admin user => admin panel scope "
            "(moves with industry_id IS NULL). Clients are always restricted to their "
            "authorised stations."
        ),
        examples=[[6, 7]],
    )
    branch_id: Optional[int] = Field(
        default=None,
        description="Optional single Branch ID filter within the selected industry.",
    )
    branch_ids: Optional[List[int]] = Field(
        default=None,
        description="Optional list of Branch IDs to filter within the selected industries.",
    )
    company_id: Optional[int] = Field(
        default=None,
        description="Restrict to the Industries of this Fuel Company (intersected with access).",
        examples=[1],
    )
    account_ids: Optional[List[int]] = Field(default=None, examples=[[5]])
    account_types: Optional[List[Union[int, str]]] = Field(
        default=None,
        description=(
            "account_type values: either account_type.id integers (what the UI sends) or "
            "codes such as asset_receivable / income / expense. Both are validated and the "
            "applied filter is echoed back as codes."
        ),
        examples=[[4, 10], ["asset_receivable"]],
    )
    account_group_ids: Optional[List[int]] = Field(
        default=None,
        description="account_account.parent_id values.",
        examples=[[12]],
    )
    journal_ids: Optional[List[int]] = Field(
        default=None,
        description="account_move.type_id values (this schema has no separate journal table).",
        examples=[[3]],
    )
    partner_ids: Optional[List[int]] = Field(
        default=None,
        description="mobile_users.id resolved through account_move_line/account_move.mobile_user_id.",
        examples=[[4]],
    )
    include_draft: Optional[bool] = Field(default=False)
    only_with_transactions: Optional[bool] = Field(default=False)
    only_nonzero: Optional[bool] = Field(default=False)
    search: Optional[str] = Field(
        default=None,
        description="Case-insensitive account code/name search.",
        examples=["bank"],
    )
    page: Optional[int] = Field(
        default=1,
        description="Transactions endpoint only. 1-based page number.",
        examples=[1],
    )
    page_size: Optional[int] = Field(
        default=50,
        description="Transactions endpoint only. Between 1 and 500.",
        examples=[50],
    )


class GeneralLedgerTransactionsRequest(GeneralLedgerFilterRequest):
    account_id: int = Field(
        ...,
        description="Required account_account.id whose journal items are returned.",
        examples=[5],
    )


class GeneralLedgerExportRequest(GeneralLedgerFilterRequest):
    format: Optional[str] = Field(
        default="xlsx",
        description='Export format: "xlsx" or "pdf".',
        examples=["xlsx"],
    )
    account_id: Optional[int] = Field(
        default=None,
        description=(
            "Optional. When supplied, the export contains only that account's detail "
            "(with its opening/closing rows) instead of the full filtered report."
        ),
        examples=[5],
    )
