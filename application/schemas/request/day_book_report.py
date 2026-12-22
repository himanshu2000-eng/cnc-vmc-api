"""Request schema for the Day Book Report."""
from __future__ import annotations

from typing import List, Literal, Optional

from pydantic import BaseModel, ConfigDict


class DayBookFilterRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    date_from: Optional[str] = None
    date_to: Optional[str] = None
    industry_id: Optional[int] = None
    branch_id: Optional[int] = None
    branch_ids: Optional[List[int]] = None
    partner_id: Optional[int] = None
    export_format: Optional[Literal["xlsx", "pdf"]] = "xlsx"
    format: Optional[Literal["xlsx", "pdf"]] = None
