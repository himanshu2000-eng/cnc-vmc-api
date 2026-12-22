from sqlalchemy import Numeric, ForeignKey
from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Boolean, Column, Float, Integer, String
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from application.models.mobile_users import admin_login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.product_product import (
    CreateSystemProductRequest,
    UpdateSystemProductRequest,
    GetSystemProductListRequest,
    ProductProductFormRequest,
)
import json
import math

router = APIRouter()


class product_product(Base):
    """Subscription plans and system-level service products."""

    __tablename__ = "product_product"

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    is_service_product = Column(Boolean, nullable=True, default=True)
    price = Column(Float, nullable=True, default=0.0)
    billing_cycle = Column(String(32), nullable=True, default="monthly")
    max_users = Column(Integer, nullable=True)
    description = Column(String, nullable=True)
    is_active = Column(Boolean, nullable=True, default=True)
    is_template = Column(Boolean, nullable=True, default=False)

    # Platform accounting fields.
    is_fuel = Column(Boolean, nullable=True, default=False)
    is_cng = Column(Boolean, nullable=True, default=False)
    income_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    expense_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    inventory_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    average_cost = Column(Numeric(14, 4), nullable=True, default=0.0)
    cost_method = Column(String, nullable=True, default='avco')
    unit_id = Column(Integer, nullable=True)


@router.post("/create-system-product", tags=["Subscription Plans"], summary="Create Subscription Plan / System Product")
@router.post("/create-subscription-plan", tags=["Subscription Plans"], include_in_schema=False)
@log_api_activity("SubscriptionPlans", "CreateSystemProduct")
@admin_login_required
async def create_system_product(
    request: Request,
    body: CreateSystemProductRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not (dictionary["data"].get("admin_manage_master_data") or dictionary["data"].get("admin_manage_subscription")):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.create_system_product($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/update-system-product", tags=["Subscription Plans"], summary="Update Subscription Plan / System Product")
@router.post("/update-subscription-plan", tags=["Subscription Plans"], include_in_schema=False)
@log_api_activity("SubscriptionPlans", "UpdateSystemProduct")
@admin_login_required
async def update_system_product(
    request: Request,
    body: UpdateSystemProductRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not (dictionary["data"].get("admin_manage_master_data") or dictionary["data"].get("admin_manage_subscription")):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.update_system_product($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.get("/delete-system-product/{rec_id}", tags=["Subscription Plans"], summary="Delete Subscription Plan / System Product")
@router.get("/delete-subscription-plan/{rec_id}", tags=["Subscription Plans"], include_in_schema=False)
@log_api_activity("SubscriptionPlans", "DeleteSystemProduct")
@admin_login_required
async def delete_system_product(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not (dictionary["data"].get("admin_manage_master_data") or dictionary["data"].get("admin_manage_subscription")):
        return {"code": 0, "message": "Access Denied.", "status": True}

    res = await DatabaseHandler.execute_query("CALL public.delete_system_product($1)", params=[json.dumps({"res_id": rec_id})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/get-system-product-form", tags=["Subscription Plans"], summary="Get Subscription Plan Form")
@log_api_activity("SubscriptionPlans", "GetSystemProductForm")
@admin_login_required
async def get_system_product_form(
    request: Request,
    body: ProductProductFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not (dictionary["data"].get("admin_manage_master_data") or dictionary["data"].get("admin_manage_subscription")):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.get_system_product_form($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Record not found.")})
    return response


@router.post("/get-system-product-list", tags=["Subscription Plans"], summary="Get Subscription Plans List")
@router.post("/get-subscription-plan-list", tags=["Subscription Plans"], include_in_schema=False)
@log_api_activity("SubscriptionPlans", "GetSystemProductList")
@admin_login_required
async def get_system_product_list(
    request: Request,
    body: GetSystemProductListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not (dictionary["data"].get("admin_manage_master_data") or dictionary["data"].get("admin_manage_subscription")):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    page = data.get("page", 1)
    limit = data.get("limit", 80)

    res = await DatabaseHandler.execute_query("CALL public.get_system_product_list($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        res_data = res["data"]
        if isinstance(res_data, dict):
            records = res_data.get("data", [])
            total_records = res_data.get("total_records", len(records))
            paginated = records if limit == -1 else (apply_pagination_filter(records, page=page, limit=limit) if len(records) > limit else records)
            response.update({
                "total_records": total_records,
                "total_pages": 1 if limit == -1 else (math.ceil(total_records / limit) if limit > 0 else 1),
                "page_size": len(paginated),
                "data": paginated,
            })
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.get("/get-service-product-dropdown-list", tags=["Subscription Plans"], summary="Get Subscription Plan Dropdown")
@router.get("/get-subscription-plan-dropdown", tags=["Subscription Plans"], include_in_schema=False)
@log_api_activity("SubscriptionPlans", "GetServiceProductDropdownList")
@admin_login_required
async def get_service_product_dropdown_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    res = await DatabaseHandler.execute_query("CALL public.get_service_product_dropdown_list($1)", params=[json.dumps({})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response

