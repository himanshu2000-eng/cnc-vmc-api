from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, List


# ==========================================
# Category 1: Fuel Type Request Schemas
# ==========================================

class CreateFuelTypeRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Super Petrol 95",
            "color_code": "#10b981",
            "unit_id": 1,
            "average_cost": 0.0
        }
    })

    name: str = Field(..., min_length=1, description="Name of the fuel type / fuel product.", examples=["Super Petrol 95"])
    color_code: Optional[str] = Field(default="#10b981", description="HEX color code for fuel product visual representation.", examples=["#10b981"])
    unit_id: int = Field(..., ge=1, description="Fuel unit ID referencing fuel_units.", examples=[1])
    is_cng: Optional[bool] = Field(False, description="Whether this fuel product is CNG (excluded from DSSR reports).", examples=[False])
    average_cost: Optional[float] = Field(0.0, description="Average product cost.", examples=[0.0])
    income_account_id: Optional[int] = Field(None, ge=1, description="Income account ID referencing account_account.", examples=[1])
    expense_account_id: Optional[int] = Field(None, ge=1, description="Expense account ID referencing account_account.", examples=[2])
    inventory_account_id: Optional[int] = Field(None, ge=1, description="Inventory valuation account ID referencing account_account.", examples=[3])
    sales_tax_ids: Optional[List[int]] = Field(default=[], description="List of associated sales tax IDs", examples=[[1]])
    purchase_tax_ids: Optional[List[int]] = Field(default=[], description="List of associated purchase tax IDs", examples=[[2]])

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("Fuel type name must not be empty.")
        return v


class UpdateFuelTypeRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "name": "Super Petrol 95 Updated",
            "color_code": "#10b981",
            "unit_id": 1,
            "average_cost": 10.0,
            "income_account_id": 1,
            "expense_account_id": 2,
            "sales_tax_ids": [1],
            "purchase_tax_ids": [2]
        }
    })

    id: int = Field(..., ge=1, description="Product ID of the fuel type to update.", examples=[1])
    name: Optional[str] = Field(None, description="Updated name of the fuel type.", examples=["Super Petrol 95 Updated"])
    color_code: Optional[str] = Field(None, description="Updated HEX color code.", examples=["#10b981"])
    unit_id: Optional[int] = Field(None, ge=1, description="Updated fuel unit ID referencing fuel_units.", examples=[1])
    is_cng: Optional[bool] = Field(None, description="Updated CNG flag (excluded from DSSR reports).", examples=[False])
    average_cost: Optional[float] = Field(None, description="Updated average product cost.", examples=[10.0])
    income_account_id: Optional[int] = Field(None, ge=1, description="Updated income account ID referencing account_account.", examples=[1])
    expense_account_id: Optional[int] = Field(None, ge=1, description="Updated expense account ID referencing account_account.", examples=[2])
    inventory_account_id: Optional[int] = Field(None, ge=1, description="Updated inventory valuation account ID referencing account_account.", examples=[3])
    sales_tax_ids: Optional[List[int]] = Field(default=None, description="Updated list of associated sales tax IDs", examples=[[1]])
    purchase_tax_ids: Optional[List[int]] = Field(default=None, description="Updated list of associated purchase tax IDs", examples=[[2]])

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: Optional[str]) -> Optional[str]:
        if v is not None:
            v = v.strip()
            if not v:
                raise ValueError("Fuel type name must not be empty.")
        return v


class GetFuelTypeListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "column": "name",
            "search_word": "Petrol",
            "page": 1,
            "limit": 80
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records per page limit.", examples=[80])
    column: Optional[str] = Field(None, description="Column name to search", examples=["name"])
    search_word: Optional[str] = Field(None, description="Keyword filter for fuel type name.", examples=["Petrol"])

    @model_validator(mode="after")
    def validate_search_filter(self):
        if bool(self.column) != bool(self.search_word):
            raise ValueError("column and search_word must be provided together.")
        return self

    @field_validator("column", "search_word")
    @classmethod
    def strip_values(cls, value):
        if value is None:
            return value
        value = value.strip()
        if not value:
            raise ValueError("Value cannot be empty")
        return value


# ==========================================
# Category 2: System Product Request Schemas
# ==========================================

class CreateSystemProductRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "System Standard Fee",
            "price": 49.99,
            "income_account_id": 1,
            "expense_account_id": 2
        }
    })

    name: str = Field(..., min_length=1, description="Name of the system product.", examples=["System Standard Fee"])
    price: Optional[float] = Field(0.0, ge=0, description="Price of the system product.", examples=[49.99])
    income_account_id: Optional[int] = Field(None, ge=1, description="Income account ID referencing account_account.", examples=[1])
    expense_account_id: Optional[int] = Field(None, ge=1, description="Expense account ID referencing account_account.", examples=[2])
    inventory_account_id: Optional[int] = Field(None, ge=1, description="Inventory valuation account ID referencing account_account.", examples=[3])
    sales_tax_ids: Optional[List[int]] = Field(default=[], description="List of associated sales tax IDs", examples=[[1]])
    purchase_tax_ids: Optional[List[int]] = Field(default=[], description="List of associated purchase tax IDs", examples=[[2]])

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("System product name must not be empty.")
        return v


class UpdateSystemProductRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 5,
            "name": "Updated System Fee",
            "price": 59.99,
            "income_account_id": 1,
            "expense_account_id": 2,
            "sales_tax_ids": [1],
            "purchase_tax_ids": [2]
        }
    })

    id: int = Field(..., ge=1, description="Product ID to update.", examples=[5])
    name: Optional[str] = Field(None, description="Updated name of the system product.", examples=["Updated System Fee"])
    price: Optional[float] = Field(None, ge=0, description="Updated price.", examples=[59.99])
    income_account_id: Optional[int] = Field(None, ge=1, description="Updated income account ID referencing account_account.", examples=[1])
    expense_account_id: Optional[int] = Field(None, ge=1, description="Updated expense account ID referencing account_account.", examples=[2])
    inventory_account_id: Optional[int] = Field(None, ge=1, description="Updated inventory valuation account ID referencing account_account.", examples=[3])
    sales_tax_ids: Optional[List[int]] = Field(default=None, description="Updated list of associated sales tax IDs", examples=[[1]])
    purchase_tax_ids: Optional[List[int]] = Field(default=None, description="Updated list of associated purchase tax IDs", examples=[[2]])


class GetSystemProductListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "column": "name",
            "search_word": "Fee",
            "page": 1,
            "limit": 80
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records per page limit.", examples=[80])
    column: Optional[str] = Field(None, description="Column name to search", examples=["name"])
    search_word: Optional[str] = Field(None, description="Keyword filter for system product name.", examples=["Fee"])

    @model_validator(mode="after")
    def validate_search_filter(self):
        if bool(self.column) != bool(self.search_word):
            raise ValueError("column and search_word must be provided together.")
        return self

    @field_validator("column", "search_word")
    @classmethod
    def strip_values(cls, value):
        if value is None:
            return value
        value = value.strip()
        if not value:
            raise ValueError("Value cannot be empty")
        return value

# ==========================================
# Category 3: Station Product Request Schemas
# ==========================================

class CreateIndustryProductRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Engine Oil 5W-30",
            "price": 25.50,
            "available_quantity": 100.0,
            "average_cost": 12.5,
            "income_account_id": 1,
            "expense_account_id": 2
        }
    })

    name: str = Field(..., min_length=1, description="Name of the product.", examples=["Engine Oil 5W-30"])
    sku: Optional[str] = Field(None, description="Product SKU / code.")
    category_id: Optional[int] = Field(None, ge=1, description="Product category ID referencing product_category.")
    price: Optional[float] = Field(0.0, ge=0, description="Unit price of the product.", examples=[25.50])
    available_quantity: Optional[float] = Field(0.0, ge=0, description="Available stock quantity at the station.", examples=[100.0])
    average_cost: Optional[float] = Field(0.0, description="Average product cost.", examples=[12.5])
    income_account_id: Optional[int] = Field(None, ge=1, description="Income account ID referencing account_account.", examples=[1])
    expense_account_id: Optional[int] = Field(None, ge=1, description="Expense account ID referencing account_account.", examples=[2])
    inventory_account_id: Optional[int] = Field(None, ge=1, description="Inventory valuation account ID referencing account_account.", examples=[3])
    sales_tax_ids: Optional[List[int]] = Field(default=[], description="List of associated sales tax IDs", examples=[[1]])
    purchase_tax_ids: Optional[List[int]] = Field(default=[], description="List of associated purchase tax IDs", examples=[[2]])

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("Product name must not be empty.")
        return v


class UpdateIndustryProductRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 10,
            "name": "Engine Oil 5W-30 Premium",
            "price": 28.00,
            "available_quantity": 150.0,
            "average_cost": 13.0,
            "income_account_id": 1,
            "expense_account_id": 2,
            "sales_tax_ids": [1],
            "purchase_tax_ids": [2]
        }
    })

    id: int = Field(..., ge=1, description="Product ID to update.", examples=[10])
    name: Optional[str] = Field(None, description="Updated product name.", examples=["Engine Oil 5W-30 Premium"])
    sku: Optional[str] = Field(None, description="Updated product SKU / code.")
    category_id: Optional[int] = Field(None, ge=1, description="Updated product category ID.")
    price: Optional[float] = Field(None, ge=0, description="Updated unit price.", examples=[28.00])
    available_quantity: Optional[float] = Field(None, ge=0, description="Updated available quantity.", examples=[150.0])
    average_cost: Optional[float] = Field(None, description="Updated average product cost.", examples=[13.0])
    income_account_id: Optional[int] = Field(None, ge=1, description="Updated income account ID referencing account_account.", examples=[1])
    expense_account_id: Optional[int] = Field(None, ge=1, description="Updated expense account ID referencing account_account.", examples=[2])
    inventory_account_id: Optional[int] = Field(None, ge=1, description="Updated inventory valuation account ID referencing account_account.", examples=[3])
    sales_tax_ids: Optional[List[int]] = Field(default=None, description="Updated list of associated sales tax IDs", examples=[[1]])
    purchase_tax_ids: Optional[List[int]] = Field(default=None, description="Updated list of associated purchase tax IDs", examples=[[2]])


class GetIndustryProductListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "column": "name",
            "search_word": "Engine Oil",
            "page": 1,
            "limit": 80
        }
    })

    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records per page limit.", examples=[80])
    column: Optional[str] = Field(None, description="Column name to search", examples=["name"])
    search_word: Optional[str] = Field(None, description="Keyword filter for product name.", examples=["Engine Oil"])

    @model_validator(mode="after")
    def validate_search_filter(self):
        if bool(self.column) != bool(self.search_word):
            raise ValueError("column and search_word must be provided together.")
        return self

    @field_validator("column", "search_word")
    @classmethod
    def strip_values(cls, value):
        if value is None:
            return value
        value = value.strip()
        if not value:
            raise ValueError("Value cannot be empty")
        return value



# ==========================================
# Common Request Schemas (Form)
# ==========================================

class ProductProductFormRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1
        }
    })

    id: int = Field(..., ge=1, description="ID of the record to fetch details for.", examples=[1])


class GetIndustryProductStockListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "product_id": 10,
            "column": "reference",
            "search_word": "Manual",
            "page": 1,
            "limit": 80
        }
    })

    product_id: Optional[int] = Field(None, ge=1, description="Filter stock movements by Product ID.", examples=[10])
    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records per page limit.", examples=[80])
    column: Optional[str] = Field(None, description="Column name to search", examples=["reference"])
    search_word: Optional[str] = Field(None, description="Keyword filter.", examples=["Manual"])

    @model_validator(mode="after")
    def validate_search_filter(self):
        if bool(self.column) != bool(self.search_word):
            raise ValueError("column and search_word must be provided together.")
        return self

    @field_validator("column", "search_word")
    @classmethod
    def strip_values(cls, value):
        if value is None:
            return value
        value = value.strip()
        if not value:
            raise ValueError("Value cannot be empty")
        return value

