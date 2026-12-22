from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Boolean, Column, ForeignKey, Integer, String
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from application.models.mobile_users import admin_login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.payment_type import (
    CreateAdminPaymentTypeRequest,
    UpdateAdminPaymentTypeRequest,
    GetAdminPaymentTypeListRequest,
)
import json
import math

router = APIRouter()


class payment_type_master(Base):
    __tablename__ = "payment_type_master"

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=False)
    code = Column(String, nullable=True)


class payment_type(Base):
    __tablename__ = "payment_type"

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    type_id = Column(Integer, ForeignKey("payment_type_master.id"), nullable=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True, index=True)
    is_template = Column(Boolean, nullable=True, default=False)

    # Platform accounting fields.
    account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)


@router.post("/create-admin-payment-type", tags=["Payment Types"], summary="Create Admin Payment Type")
@log_api_activity("PaymentType", "CreateAdmin")
@admin_login_required
async def create_admin_payment_type(
    request: Request,
    body: CreateAdminPaymentTypeRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.create_admin_payment_type($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/update-admin-payment-type", tags=["Payment Types"], summary="Update Admin Payment Type")
@log_api_activity("PaymentType", "UpdateAdmin")
@admin_login_required
async def update_admin_payment_type(
    request: Request,
    body: UpdateAdminPaymentTypeRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.update_admin_payment_type($1)", params=[json.dumps(data)])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.get("/delete-admin-payment-type/{rec_id}", tags=["Payment Types"], summary="Delete Admin Payment Type")
@log_api_activity("PaymentType", "DeleteAdmin")
@admin_login_required
async def delete_admin_payment_type(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    res = await DatabaseHandler.execute_query("CALL public.delete_admin_payment_type($1)", params=[json.dumps({"res_id": rec_id})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.post("/get-admin-payment-type-list", tags=["Payment Types"], summary="Get Admin Payment Type List")
@log_api_activity("PaymentType", "GetAdminList")
@admin_login_required
async def get_admin_payment_type_list(
    request: Request,
    body: GetAdminPaymentTypeListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    if not dictionary["data"].get("admin_manage_master_data"):
        return {"code": 0, "message": "Access Denied.", "status": True}

    data = dict(request.state.payload or {})
    page = data.get("page", 1)
    limit = data.get("limit", 80)

    res = await DatabaseHandler.execute_query("CALL public.get_admin_payment_type_list($1)", params=[json.dumps(data)])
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


@router.get("/get-admin-payment-type-dropdown", tags=["Payment Types"], summary="Get Admin Payment Type Dropdown")
@log_api_activity("PaymentType", "GetAdminDropdown")
@admin_login_required
async def get_admin_payment_type_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    res = await DatabaseHandler.execute_query("CALL public.get_admin_payment_type_dropdown($1)", params=[json.dumps({})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response


@router.get("/get-payment-type-master-dropdown", tags=["Payment Types"], summary="Get Payment Type Master Dropdown")
@log_api_activity("PaymentType", "GetMasterDropdown")
@admin_login_required
async def get_payment_type_master_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    res = await DatabaseHandler.execute_query("CALL public.get_payment_type_master_dropdown($1)", params=[json.dumps({})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response

