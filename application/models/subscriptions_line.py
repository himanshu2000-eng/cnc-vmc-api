from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Column, Float, ForeignKey, Integer
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from application.models.mobile_users import admin_login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.subscriptions_line import (
    CreateSubscriptionLineRequest,
    UpdateSubscriptionLineRequest,
    GetSubscriptionLineListRequest,
)
import json
import math

router = APIRouter()


class subscriptions_line(Base):
    __tablename__ = "subscriptions_line"

    id = Column(Integer, primary_key=True)
    subscriptions_id = Column(Integer, ForeignKey("subscriptions.id"), nullable=True)
    product_id = Column(Integer, ForeignKey("product_product.id"), nullable=True)
    quantity = Column(Float, nullable=True, default=0.0)
    price = Column(Float, nullable=True, default=0.0)
    untaxed_amount = Column(Float, nullable=True, default=0.0)
    tax_amount = Column(Float, nullable=True, default=0.0)
    subtotal = Column(Float, nullable=True, default=0.0)


@router.post("/create-subscription-line", tags=["Subscriptions"], summary="Create Subscription Line")
@log_api_activity("Subscriptions", "CreateSubscriptionLine")
@admin_login_required
async def create_subscription_line(
    request: Request,
    body: CreateSubscriptionLineRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.create_subscription_line($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/get-subscription-line-list", tags=["Subscriptions"], summary="Get Subscription Line List")
@log_api_activity("Subscriptions", "GetSubscriptionLineList")
@admin_login_required
async def get_subscription_line_list(
    request: Request,
    body: GetSubscriptionLineListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    page = data.get("page", 1)
    limit = data.get("limit", 80)

    res = await DatabaseHandler.execute_query("CALL public.get_subscription_line_list($1)", params=[json.dumps(data)])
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


@router.get("/get-subscription-line-form/{rec_id}", tags=["Subscriptions"], summary="Get Subscription Line Form")
@log_api_activity("Subscriptions", "GetSubscriptionLineForm")
@admin_login_required
async def get_subscription_line_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    res = await DatabaseHandler.execute_query("CALL public.get_subscription_line_form($1)", params=[json.dumps({"res_id": rec_id})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Record not found.")})
    return response


@router.post("/update-subscription-line", tags=["Subscriptions"], summary="Update Subscription Line")
@log_api_activity("Subscriptions", "UpdateSubscriptionLine")
@admin_login_required
async def update_subscription_line(
    request: Request,
    body: UpdateSubscriptionLineRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.update_subscription_line($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.get("/delete-subscription-line/{rec_id}", tags=["Subscriptions"], summary="Delete Subscription Line")
@log_api_activity("Subscriptions", "DeleteSubscriptionLine")
@admin_login_required
async def delete_subscription_line(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    res = await DatabaseHandler.execute_query("CALL public.delete_subscription_line($1)", params=[json.dumps({"res_id": rec_id})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response

