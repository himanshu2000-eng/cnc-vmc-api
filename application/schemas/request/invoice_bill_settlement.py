from datetime import date
from decimal import Decimal
from pydantic import AliasChoices, BaseModel, Field


class InvoiceBillSettlementRequest(BaseModel):
    invoice_id: int = Field(..., gt=0)
    bill_id: int = Field(..., gt=0)
    amount: Decimal = Field(..., gt=0, max_digits=14, decimal_places=2)


class InvoiceBillSettlementOptionsRequest(BaseModel):
    move_id: int = Field(..., gt=0, description="The invoice or bill being settled.")



class UnreconcileNetOffRequest(BaseModel):
    move_id: int = Field(..., gt=0, le=2147483647, validation_alias=AliasChoices('move_id', 'invoice_id'))
    journal_entry_id: int = Field(..., gt=0, le=2147483647)
