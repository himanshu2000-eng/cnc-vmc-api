from pydantic import BaseModel, Field, ConfigDict
from typing import Optional, List


class CreateAccountMoveLineRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "move_id": 1,
            "account_id": 1,
            "product_id": 1,
            "nozzle_id": None,
            "quantity": 2.0,
            "price": 50.0,
            "tax_id": 1,
            "tax_ids": [1],
            "debit": 0.0,
            "credit": 0.0
        }
    })

    move_id: int = Field(..., description="Invoice (Move) ID.", examples=[1])
    account_id: Optional[int] = Field(None, ge=1, description="Account ID referencing account_account.", examples=[1])
    product_id: Optional[int] = Field(None, description="Product ID.", examples=[1])
    nozzle_id: Optional[int] = Field(None, description="Nozzle ID.", examples=[None])
    quantity: Optional[float] = Field(1.0, ge=0, description="Quantity.", examples=[2.0])
    price: Optional[float] = Field(0.0, ge=0, description="Unit price.", examples=[50.0])
    tax_id: Optional[int] = Field(None, description="Single Tax ID.", examples=[1])
    tax_ids: Optional[List[int]] = Field(default=None, description="List of Tax IDs.", examples=[[1]])
    debit: Optional[float] = Field(0.0, ge=0, description="Debit amount.", examples=[0.0])
    credit: Optional[float] = Field(0.0, ge=0, description="Credit amount.", examples=[0.0])
    mobile_user_id: Optional[int] = Field(None, description="Partner / Customer / Vendor mobile user ID.", examples=[1])


class UpdateAccountMoveLineRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "move_id": 1,
            "account_id": 1,
            "product_id": 1,
            "nozzle_id": None,
            "quantity": 3.0,
            "price": 50.0,
            "tax_id": 1,
            "tax_ids": [1],
            "debit": 0.0,
            "credit": 0.0,
            "mobile_user_id": 1
        }
    })

    id: int = Field(..., description="Invoice Line ID.", examples=[1])
    move_id: Optional[int] = Field(None, description="Invoice (Move) ID.", examples=[1])
    account_id: Optional[int] = Field(None, ge=1, description="Account ID referencing account_account.", examples=[1])
    product_id: Optional[int] = Field(None, description="Product ID.", examples=[1])
    nozzle_id: Optional[int] = Field(None, description="Nozzle ID.", examples=[None])
    quantity: Optional[float] = Field(None, ge=0, description="Quantity.", examples=[3.0])
    price: Optional[float] = Field(None, ge=0, description="Unit price.", examples=[50.0])
    tax_id: Optional[int] = Field(None, description="Single Tax ID.", examples=[1])
    tax_ids: Optional[List[int]] = Field(default=None, description="List of Tax IDs.", examples=[[1]])
    debit: Optional[float] = Field(None, ge=0, description="Debit amount.", examples=[0.0])
    credit: Optional[float] = Field(None, ge=0, description="Credit amount.", examples=[0.0])
    mobile_user_id: Optional[int] = Field(None, description="Partner / Customer / Vendor mobile user ID.", examples=[1])


class GetAccountMoveLineListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "move_id": 1,
            "account_id": 1,
            "product_id": None,
            "nozzle_id": None,
            "mobile_user_id": None,
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Invoice Line ID filter.", examples=[1])
    move_id: Optional[int] = Field(None, description="Filter by invoice (move) ID.", examples=[1])
    account_id: Optional[int] = Field(None, ge=1, description="Filter by Account ID.", examples=[1])
    product_id: Optional[int] = Field(None, description="Filter by product ID.", examples=[1])
    nozzle_id: Optional[int] = Field(None, description="Filter by nozzle ID.", examples=[1])
    mobile_user_id: Optional[int] = Field(None, description="Filter by partner / mobile user ID.", examples=[1])
    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records limit per page.", examples=[80])
    is_journal_items: Optional[bool] = Field(False, description="Whether to include all journal items without excluding non-commercial lines.", examples=[False])
