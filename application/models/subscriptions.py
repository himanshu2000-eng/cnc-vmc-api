from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Boolean, Column, Date, ForeignKey, Integer, String
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from application.schemas.request.subscriptions import (
    CreateSubscriptionRequest,
    UpdateSubscriptionRequest,
    RenewSubscriptionRequest,
    GetSubscriptionListRequest,
    SubscriptionStatusRequest,
    GetDealerListRequest,
)
from services.redis_cache_managment import cache
from application.models.mobile_users import get_auth_dictionary, admin_login_required, apply_pagination_filter
import json
import math

router = APIRouter()


class subscriptions(Base):
    __tablename__ = "subscriptions"

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    status_id = Column(Integer, ForeignKey("subscriptions_status_master.id"), nullable=True)
    auto_renew = Column(Boolean, nullable=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    start_date = Column(Date, nullable=True)
    end_date = Column(Date, nullable=True)
    is_invoice_cancelled = Column(Boolean, nullable=True, default=False)
    mobile_user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    tax_included = Column(Boolean, nullable=True, default=True)
    create_date = Column(Date, nullable=True)


async def _invalidate_subscription_cache():
    try:
        keys = await cache.keys("industry_subscriptions_*")
        if keys:
            await cache.delete(*keys)
    except Exception:
        pass


@router.post("/create-subscription", tags=["Subscriptions"], summary="Create Subscription")
@log_api_activity("Subscriptions", "CreateSubscription")
@admin_login_required
async def create_subscription(
    request: Request,
    body: CreateSubscriptionRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.create_subscription($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
            await _invalidate_subscription_cache()
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/get-subscription-list", tags=["Subscriptions"], summary="Get Subscription List")
@log_api_activity("Subscriptions", "GetSubscriptionList")
@admin_login_required
async def get_subscription_list(
    request: Request,
    body: GetSubscriptionListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    page = data.get("page", 1)
    limit = data.get("limit", 80)

    res = await DatabaseHandler.execute_query("CALL public.get_subscription_list($1)", params=[json.dumps(data)])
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


@router.get("/get-subscription-dropdown-list", tags=["Subscriptions"], summary="Get Subscription Dropdown")
@router.get("/get-subscription-dropdown", tags=["Subscriptions"], include_in_schema=False)
@log_api_activity("Subscriptions", "GetSubscriptionDropdown")
@admin_login_required
async def get_subscription_dropdown_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    res = await DatabaseHandler.execute_query("CALL public.get_subscription_dropdown_list($1)", params=[json.dumps({})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.get("/get-subscription-form/{rec_id}", tags=["Subscriptions"], summary="Get Subscription Form")
@log_api_activity("Subscriptions", "GetSubscriptionForm")
@admin_login_required
async def get_subscription_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    res = await DatabaseHandler.execute_query("CALL public.get_subscription_form($1)", params=[json.dumps({"res_id": rec_id})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Record not found.")})
    return response


@router.post("/get-dealer-list", tags=["Subscriptions"], summary="Get Dealer/Owner List")
@log_api_activity("Subscriptions", "GetDealerList")
@admin_login_required
async def get_dealer_list(
    request: Request,
    body: GetDealerListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.get_dealer_list($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/update-subscription", tags=["Subscriptions"], summary="Update Subscription")
@log_api_activity("Subscriptions", "UpdateSubscription")
@admin_login_required
async def update_subscription(
    request: Request,
    body: UpdateSubscriptionRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.update_subscription($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
            await _invalidate_subscription_cache()
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


async def _set_subscription_status(request: Request, dictionary: dict, target_status: str):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    data["target_status"] = target_status
    res = await DatabaseHandler.execute_query("CALL public.set_subscription_status($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
            await _invalidate_subscription_cache()
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/set-subscription-draft", tags=["Subscriptions"], summary="Set Subscription Draft")
@log_api_activity("Subscriptions", "SetDraft")
@admin_login_required
async def set_subscription_draft(
    request: Request,
    body: SubscriptionStatusRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    return await _set_subscription_status(request, dictionary, "draft")


@router.post("/set-subscription-active", tags=["Subscriptions"], summary="Activate Subscription")
@log_api_activity("Subscriptions", "SetActive")
@admin_login_required
async def set_subscription_active(
    request: Request,
    body: SubscriptionStatusRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    return await _set_subscription_status(request, dictionary, "active")


@router.post("/set-subscription-live", tags=["Subscriptions"], summary="Set Subscription Live")
@log_api_activity("Subscriptions", "SetLive")
@admin_login_required
async def set_subscription_live(
    request: Request,
    body: SubscriptionStatusRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    return await _set_subscription_status(request, dictionary, "live")


@router.post("/renew-subscription", tags=["Subscriptions"], summary="Renew Subscription")
@log_api_activity("Subscriptions", "RenewSubscription")
@admin_login_required
async def renew_subscription(
    request: Request,
    body: RenewSubscriptionRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.renew_subscription($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
            await _invalidate_subscription_cache()
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/set-subscription-expired", tags=["Subscriptions"], summary="Expire Subscription")
@log_api_activity("Subscriptions", "SetExpired")
@admin_login_required
async def set_subscription_expired(
    request: Request,
    body: SubscriptionStatusRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    return await _set_subscription_status(request, dictionary, "expired")


@router.post("/set-subscription-cancelled", tags=["Subscriptions"], summary="Cancel Subscription")
@log_api_activity("Subscriptions", "SetCancelled")
@admin_login_required
async def set_subscription_cancelled(
    request: Request,
    body: SubscriptionStatusRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    return await _set_subscription_status(request, dictionary, "cancelled")


@router.get("/delete-subscription/{rec_id}", tags=["Subscriptions"], summary="Delete Subscription")
@log_api_activity("Subscriptions", "DeleteSubscription")
@admin_login_required
async def delete_subscription(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    res = await DatabaseHandler.execute_query("CALL public.delete_subscription($1)", params=[json.dumps({"res_id": rec_id})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
            await _invalidate_subscription_cache()
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.get("/get-subscription-status-dropdown", tags=["Subscriptions"], summary="Get Subscription Status Dropdown")
@log_api_activity("Subscriptions", "GetStatusDropdown")
@admin_login_required
async def get_subscription_status_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    res = await DatabaseHandler.execute_query("CALL public.get_subscription_status_dropdown($1)", params=[json.dumps({})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.get("/admin-dashboard-stats", tags=["Dashboard"], summary="Get Admin Dashboard Statistics")
@log_api_activity("Dashboard", "GetAdminDashboardStats")
@admin_login_required
async def get_admin_dashboard_stats(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    res = await DatabaseHandler.execute_query("CALL public.get_admin_dashboard_stats($1)", params=[json.dumps({})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response

