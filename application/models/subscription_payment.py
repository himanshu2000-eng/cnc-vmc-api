from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Column, Date, DateTime, Float, ForeignKey, Integer, String
from sqlalchemy.sql import func
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from application.models.mobile_users import admin_login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.subscriptions import (
    RecordSubscriptionPaymentRequest,
    GetSubscriptionPaymentListRequest,
    UpdateSubscriptionPaymentStatusRequest,
)
import json
import math

router = APIRouter()


class subscription_payment(Base):
    """Subscription payment and transaction history for Industry ERP."""

    __tablename__ = "subscription_payment"

    id = Column(Integer, primary_key=True)
    subscription_id = Column(Integer, ForeignKey("subscriptions.id"), nullable=False, index=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True, index=True)
    payment_type_id = Column(Integer, ForeignKey("payment_type.id"), nullable=True)
    amount = Column(Float, nullable=False, default=0.0)
    currency = Column(String(10), nullable=True, default="INR")
    transaction_reference = Column(String(255), nullable=True)
    payment_date = Column(Date, nullable=True)
    status = Column(String(32), nullable=False, default="completed")
    notes = Column(String, nullable=True)
    created_by = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    created_at = Column(DateTime(timezone=True), server_default=func.now(), nullable=True)


@router.post("/record-subscription-payment", tags=["Subscription Payments"], summary="Record Subscription Payment")
@log_api_activity("SubscriptionPayments", "RecordPayment")
@admin_login_required
async def record_subscription_payment(
    request: Request,
    body: RecordSubscriptionPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    data["created_by"] = dictionary["data"].get("user_id")
    res = await DatabaseHandler.execute_query("CALL public.record_subscription_payment($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/get-subscription-payment-list", tags=["Subscription Payments"], summary="Get Subscription Payment History")
@log_api_activity("SubscriptionPayments", "GetPaymentList")
@admin_login_required
async def get_subscription_payment_list(
    request: Request,
    body: GetSubscriptionPaymentListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    page = data.get("page", 1)
    limit = data.get("limit", 80)

    res = await DatabaseHandler.execute_query("CALL public.get_subscription_payment_list($1)", params=[json.dumps(data)])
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


@router.get("/get-subscription-payment-form/{rec_id}", tags=["Subscription Payments"], summary="Get Subscription Payment Detail")
@log_api_activity("SubscriptionPayments", "GetPaymentForm")
@admin_login_required
async def get_subscription_payment_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    res = await DatabaseHandler.execute_query("CALL public.get_subscription_payment_form($1)", params=[json.dumps({"res_id": rec_id})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Record not found.")})
    return response


@router.post("/update-subscription-payment-status", tags=["Subscription Payments"], summary="Update Subscription Payment Status")
@log_api_activity("SubscriptionPayments", "UpdatePaymentStatus")
@admin_login_required
async def update_subscription_payment_status(
    request: Request,
    body: UpdateSubscriptionPaymentStatusRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.update_subscription_payment_status($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response

