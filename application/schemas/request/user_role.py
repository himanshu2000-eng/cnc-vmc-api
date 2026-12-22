from pydantic import BaseModel, Field, ConfigDict, field_validator, model_validator
from typing import Optional, Literal

class CreateUserRoleRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "name": "Manager",
            "industry_id": 1,
            "admin_manage_users": True,
            "admin_manage_master_data": True,
            "admin_manage_subscription": False,
            "admin_manage_roles": True,
            "admin_manage_settings": True
        }
    })

    name: str = Field(..., min_length=1, description="Name of the user role.", examples=["Manager"])
    industry_id: Optional[int] = Field(None, description="ID of the fuel station.", examples=[1])
    admin_manage_users: Optional[bool] = Field(False, description="Flag indicating if role can manage users.", examples=[True])
    admin_manage_roles: Optional[bool] = Field(False, description="Flag indicating if role can manage roles.", examples=[True])
    admin_manage_master_data: Optional[bool] = Field(False, description="Flag indicating if role can manage master data.", examples=[True])
    admin_manage_subscription: Optional[bool] = Field(False, description="Flag indicating if role can manage subscriptions.", examples=[False])
    admin_manage_settings: Optional[bool] = Field(False, description="Flag indicating if role can manage settings.", examples=[True])
    client_manage_users: Optional[bool] = Field(False, description="Flag indicating client panel manage users.", examples=[False])
    client_manage_roles: Optional[bool] = Field(False, description="Flag indicating client panel manage roles.", examples=[False])
    client_manage_operation: Optional[bool] = Field(False, description="Flag indicating client panel manage operation.", examples=[False])
    client_manage_transaction: Optional[bool] = Field(False, description="Flag indicating client panel manage transactions.", examples=[False])

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("Role name must not be empty.")
        return v


class UpdateUserRoleRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1,
            "name": "Senior Manager",
            "industry_id": 1,
            "admin_manage_users": True,
            "admin_manage_master_data": True,
            "admin_manage_subscription": False,
            "admin_manage_roles": True,
            "admin_manage_settings": True
        }
    })

    id: int = Field(..., description="User role ID to update.", examples=[1])
    name: Optional[str] = Field(None, description="Updated role name.", examples=["Senior Manager"])
    industry_id: Optional[int] = Field(None, description="ID of the fuel station.", examples=[1])
    admin_manage_users: Optional[bool] = Field(None, description="Updated manage users permission.", examples=[True])
    admin_manage_roles: Optional[bool] = Field(None, description="Updated manage roles permission.", examples=[True])
    admin_manage_master_data: Optional[bool] = Field(None, description="Updated manage master data permission.", examples=[True])
    admin_manage_subscription: Optional[bool] = Field(None, description="Updated manage subscription permission.", examples=[True])
    admin_manage_settings: Optional[bool] = Field(None, description="Updated manage settings permission.", examples=[True])
    client_manage_users: Optional[bool] = Field(None, description="Updated client manage users permission.", examples=[False])
    client_manage_roles: Optional[bool] = Field(None, description="Updated client manage roles permission.", examples=[False])
    client_manage_operation: Optional[bool] = Field(None, description="Updated client manage operation permission.", examples=[False])
    client_manage_transaction: Optional[bool] = Field(None, description="Updated client manage transaction permission.", examples=[False])

    @field_validator("name")
    @classmethod
    def validate_name(cls, v: Optional[str]) -> Optional[str]:
        if v is not None:
            v = v.strip()
            if not v:
                raise ValueError("Role name must not be empty.")
        return v


class GetUserRoleListRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": None,
            "industry_id": 1,
            "column": "name",
            "search_word": "Manager",
            "page": 1,
            "limit": 80
        }
    })

    id: Optional[int] = Field(None, description="Filter by specific user role ID.", examples=[1])
    industry_id: Optional[int] = Field(None, description="Filter list by fuel station ID.", examples=[1])
    page: Optional[int] = Field(1, ge=1, description="Page number.", examples=[1])
    limit: Optional[int] = Field(80, ge=-1, description="Records limit per page.", examples=[80])
    column: Optional[Literal["name"]] = Field(None, description="Column name for search", examples=["name"])
    search_word: Optional[str] = Field(None, description="Search keyword for role name.", examples=["Manager"])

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


class CreateClientUserRoleRequest(BaseModel):
    model_config = ConfigDict(extra="allow", json_schema_extra={
        "example": {
            "name": "Station Manager",
            "industry_id": 1,
            "client_manage_layout": False,
            "client_view_layout": True,
            "client_view_positional_layout": True,
            "client_view_own_shift": True,
            "client_manage_shift": True
        }
    })

    name: str = Field(..., min_length=1, description="Name of the client user role.", examples=["Station Manager"])
    industry_id: Optional[int] = Field(None, description="ID of the fuel station.", examples=[1])
    # View / Manage Permissions for Roles, Users, Customers, Vendors, Products, Fuel Types, Shift Types, Payment Types
    client_view_roles: Optional[bool] = Field(False)
    client_manage_roles: Optional[bool] = Field(False)

    client_view_users: Optional[bool] = Field(False)
    client_manage_users: Optional[bool] = Field(False)

    client_view_customers: Optional[bool] = Field(False)
    client_manage_customers: Optional[bool] = Field(False)

    client_view_vendors: Optional[bool] = Field(False)
    client_manage_vendors: Optional[bool] = Field(False)

    client_view_products: Optional[bool] = Field(False)
    client_manage_products: Optional[bool] = Field(False)

    client_view_fuel_types: Optional[bool] = Field(False)
    client_manage_fuel_types: Optional[bool] = Field(False)

    client_view_shift_types: Optional[bool] = Field(False)
    client_manage_shift_types: Optional[bool] = Field(False)

    client_view_payment_types: Optional[bool] = Field(False)
    client_manage_payment_types: Optional[bool] = Field(False)

    # Manage/View Permissions for Vehicles, Browsers, Browser Sales
    client_manage_vehicle: Optional[bool] = Field(False)
    client_view_vehicle: Optional[bool] = Field(False)

    client_manage_browsers: Optional[bool] = Field(False)
    client_view_browsers: Optional[bool] = Field(False)

    # Load Browsers Module
    client_create_load_browser: Optional[bool] = Field(False)
    client_view_own_load_browser: Optional[bool] = Field(False)
    client_view_all_load_browser: Optional[bool] = Field(False)
    client_manage_load_browser: Optional[bool] = Field(False)
    client_load_browser_must_be_shift_member: Optional[bool] = Field(False)

    # Shift Member Enforcement Flags
    client_transaction_must_be_shift_member: Optional[bool] = Field(False)
    client_non_revenue_must_be_shift_member: Optional[bool] = Field(False)
    client_testing_transaction_must_be_shift_member: Optional[bool] = Field(False)
    client_self_use_transaction_must_be_shift_member: Optional[bool] = Field(False)
    client_debit_invoice_must_be_shift_member: Optional[bool] = Field(False)
    client_product_sale_must_be_shift_member: Optional[bool] = Field(False)
    client_cash_handover_must_be_shift_member: Optional[bool] = Field(False)

    client_manage_browser_sale: Optional[bool] = Field(False)
    client_view_browser_sale: Optional[bool] = Field(False)
    client_create_browser_sale_invoice: Optional[bool] = Field(False)
    client_create_non_revenue_invoice: Optional[bool] = Field(False)

    # Invoices Module
    client_manage_invoices: Optional[bool] = Field(False)
    client_create_invoice: Optional[bool] = Field(False)
    client_view_all_invoices: Optional[bool] = Field(False)
    client_view_own_invoices: Optional[bool] = Field(False)

    # Bills Module
    client_manage_bills: Optional[bool] = Field(False)
    client_create_bill: Optional[bool] = Field(False)
    client_view_all_bills: Optional[bool] = Field(False)
    client_view_own_bills: Optional[bool] = Field(False)

    # Payments Module
    client_manage_payments: Optional[bool] = Field(False)
    client_create_payment: Optional[bool] = Field(False)
    client_view_payments: Optional[bool] = Field(False)

    # Testing Transaction Module
    client_manage_testing_transaction: Optional[bool] = Field(False)
    client_create_testing_transaction: Optional[bool] = Field(False)
    client_view_testing_transaction: Optional[bool] = Field(False)

    # Self Use Transaction Module
    client_manage_self_use_transaction: Optional[bool] = Field(False)
    client_create_self_use_transaction: Optional[bool] = Field(False)
    client_view_self_use_transaction: Optional[bool] = Field(False)
    client_invite_to_chat: Optional[bool] = Field(False)
    client_can_chat: Optional[bool] = Field(False)

    # Reporting Module
    client_manage_vat_report: Optional[bool] = Field(False)
    client_manage_gst_report: Optional[bool] = Field(False)
    client_manage_partner_ledger: Optional[bool] = Field(False)
    client_manage_dssr_report: Optional[bool] = Field(False)
    client_manage_sales_register: Optional[bool] = Field(False)

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("Role name must not be empty.")
        return value


class UpdateClientUserRoleRequest(BaseModel):
    model_config = ConfigDict(extra="allow", json_schema_extra={
        "example": {
            "id": 1,
            "name": "Senior Station Manager",
            "industry_id": 1,
            "client_manage_layout": False,
            "client_view_layout": True,
            "client_view_positional_layout": True,
            "client_view_own_shift": True,
            "client_manage_shift": True
        }
    })

    id: int = Field(..., description="Client user role ID to update.", examples=[1])
    name: Optional[str] = Field(None, description="Updated role name.", examples=["Senior Station Manager"])
    industry_id: Optional[int] = Field(None, description="ID of the fuel station.", examples=[1])
    client_manage_operation: Optional[bool] = Field(None, description="Updated client manage operation permission.")
    client_manage_transaction: Optional[bool] = Field(None, description="Updated client manage transaction permission.")

    # View / Manage Permissions for Roles, Users, Customers, Vendors, Products, Fuel Types, Shift Types, Payment Types
    client_view_roles: Optional[bool] = Field(None)
    client_manage_roles: Optional[bool] = Field(None)

    client_view_users: Optional[bool] = Field(None)
    client_manage_users: Optional[bool] = Field(None)

    client_view_customers: Optional[bool] = Field(None)
    client_manage_customers: Optional[bool] = Field(None)

    client_view_vendors: Optional[bool] = Field(None)
    client_manage_vendors: Optional[bool] = Field(None)

    client_view_products: Optional[bool] = Field(None)
    client_manage_products: Optional[bool] = Field(None)

    client_view_fuel_types: Optional[bool] = Field(None)
    client_manage_fuel_types: Optional[bool] = Field(None)

    client_view_shift_types: Optional[bool] = Field(None)
    client_manage_shift_types: Optional[bool] = Field(None)

    client_view_payment_types: Optional[bool] = Field(None)
    client_manage_payment_types: Optional[bool] = Field(None)

    # Manage/View Permissions for Vehicles, Browsers, Browser Sales
    client_manage_vehicle: Optional[bool] = Field(None)
    client_view_vehicle: Optional[bool] = Field(None)

    client_manage_browsers: Optional[bool] = Field(None)
    client_view_browsers: Optional[bool] = Field(None)

    # Load Browsers Module
    client_create_load_browser: Optional[bool] = Field(None)
    client_view_own_load_browser: Optional[bool] = Field(None)
    client_view_all_load_browser: Optional[bool] = Field(None)
    client_manage_load_browser: Optional[bool] = Field(None)
    client_load_browser_must_be_shift_member: Optional[bool] = Field(None)

    # Shift Member Enforcement Flags
    client_transaction_must_be_shift_member: Optional[bool] = Field(None)
    client_non_revenue_must_be_shift_member: Optional[bool] = Field(None)
    client_testing_transaction_must_be_shift_member: Optional[bool] = Field(None)
    client_self_use_transaction_must_be_shift_member: Optional[bool] = Field(None)
    client_debit_invoice_must_be_shift_member: Optional[bool] = Field(None)
    client_product_sale_must_be_shift_member: Optional[bool] = Field(None)
    client_cash_handover_must_be_shift_member: Optional[bool] = Field(None)

    client_manage_browser_sale: Optional[bool] = Field(None)
    client_view_browser_sale: Optional[bool] = Field(None)
    client_create_browser_sale_invoice: Optional[bool] = Field(None)
    client_create_non_revenue_invoice: Optional[bool] = Field(None)

    # Invoices Module
    client_manage_invoices: Optional[bool] = Field(None)
    client_create_invoice: Optional[bool] = Field(None)
    client_view_all_invoices: Optional[bool] = Field(None)
    client_view_own_invoices: Optional[bool] = Field(None)

    # Bills Module
    client_manage_bills: Optional[bool] = Field(None)
    client_create_bill: Optional[bool] = Field(None)
    client_view_all_bills: Optional[bool] = Field(None)
    client_view_own_bills: Optional[bool] = Field(None)

    # Payments Module
    client_manage_payments: Optional[bool] = Field(None)
    client_create_payment: Optional[bool] = Field(None)
    client_view_payments: Optional[bool] = Field(None)

    # Testing Transaction Module
    client_manage_testing_transaction: Optional[bool] = Field(None)
    client_create_testing_transaction: Optional[bool] = Field(None)
    client_view_testing_transaction: Optional[bool] = Field(None)

    # Self Use Transaction Module
    client_manage_self_use_transaction: Optional[bool] = Field(None)
    client_create_self_use_transaction: Optional[bool] = Field(None)
    client_view_self_use_transaction: Optional[bool] = Field(None)
    client_invite_to_chat: Optional[bool] = Field(None)
    client_can_chat: Optional[bool] = Field(None)

    # Reporting Module
    client_manage_vat_report: Optional[bool] = Field(None)
    client_manage_gst_report: Optional[bool] = Field(None)
    client_manage_partner_ledger: Optional[bool] = Field(None)
    client_manage_dssr_report: Optional[bool] = Field(None)
    client_manage_sales_register: Optional[bool] = Field(None)

    @field_validator("name")
    @classmethod
    def validate_name(cls, value: Optional[str]) -> Optional[str]:
        if value is not None:
            value = value.strip()
            if not value:
                raise ValueError("Role name must not be empty.")
        return value


class GetClientUserRoleFormRequest(BaseModel):
    model_config = ConfigDict(json_schema_extra={
        "example": {
            "id": 1
        }
    })

    id: Optional[int] = Field(None, description="Optional role ID to fetch existing permission toggle values. If null, returns form structure with default false values for role creation.", examples=[1])


