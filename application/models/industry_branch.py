from typing import Optional
from fastapi import APIRouter, Body, Request, Depends
from pydantic import BaseModel
from sqlalchemy import Boolean, Column, DateTime, ForeignKey, Integer, String
from application import Base
from application.models.mobile_users import (
    admin_login_required,
    login_required,
    get_auth_dictionary,
    apply_pagination_filter,
)
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig
import json

router = APIRouter()


class industry_branch(Base):
    __tablename__ = 'industry_branch'

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False)
    name = Column(String, nullable=False)
    code = Column(String, nullable=True)
    street = Column(String, nullable=True)
    city_id = Column(Integer, ForeignKey("city_master.id"), nullable=True)
    state_id = Column(Integer, ForeignKey("state_master.id"), nullable=True)
    country_id = Column(Integer, ForeignKey("country_master.id"), nullable=True)
    pincode = Column(String, nullable=True)
    phone = Column(String, nullable=True)
    email = Column(String, nullable=True)
    is_default = Column(Boolean, nullable=True, default=False)
    active = Column(Boolean, nullable=True, default=True)
    is_deleted = Column(Boolean, nullable=True, default=False)
    create_uid = Column(Integer, nullable=True)
    create_date = Column(DateTime, nullable=True)
    write_uid = Column(Integer, nullable=True)
    write_date = Column(DateTime, nullable=True)


class mobile_users_branch_rel(Base):
    __tablename__ = 'mobile_users_branch_rel'

    id = Column(Integer, primary_key=True)
    mobile_user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=False)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=False)


class CreateIndustryBranchRequest(BaseModel):
    industry_id: int
    name: str
    code: Optional[str] = None
    street: Optional[str] = None
    city_id: Optional[int] = None
    state_id: Optional[int] = None
    country_id: Optional[int] = None
    pincode: Optional[str] = None
    phone: Optional[str] = None
    email: Optional[str] = None
    is_default: Optional[bool] = False
    active: Optional[bool] = True


class GetIndustryBranchListRequest(BaseModel):
    industry_id: Optional[int] = None
    search: Optional[str] = None
    page: Optional[int] = None
    limit: Optional[int] = None


class GetIndustryBranchFormRequest(BaseModel):
    id: int


class UpdateIndustryBranchRequest(BaseModel):
    id: int
    name: Optional[str] = None
    code: Optional[str] = None
    street: Optional[str] = None
    city_id: Optional[int] = None
    state_id: Optional[int] = None
    country_id: Optional[int] = None
    pincode: Optional[str] = None
    phone: Optional[str] = None
    email: Optional[str] = None
    is_default: Optional[bool] = None
    active: Optional[bool] = None


class DeleteIndustryBranchRequest(BaseModel):
    id: int


class SwitchBranchRequest(BaseModel):
    branch_id: int


async def _clear_branch_cache():
    try:
        keys = await cache.keys("industry_branch:*")
        if keys:
            await cache.delete(*keys)
    except Exception:
        pass


@router.post('/create-industry-branch', tags=["Industry Branches"], summary="Create Industry Branch (Admin Only)")
@log_api_activity("IndustryBranches", "CreateIndustryBranch")
@admin_login_required
async def create_industry_branch(
    request: Request,
    body: CreateIndustryBranchRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('admin_manage_master_data')
        or dictionary['data'].get('admin_manage_users')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    data = dict(request.state.payload or {})
    data['user_id'] = dictionary['data'].get('user_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.create_industry_branch($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status') and res_data.get('success'):
        await _clear_branch_cache()
        response.update({'message': res_data.get('message', 'Branch created successfully.'), 'data': {'id': res_data.get('id')}})
    else:
        response.update({'code': 1, 'status': False, 'message': res_data.get('message', 'Failed to create branch.')})
    return response


@router.post('/get-industry-branch-list', tags=["Industry Branches"], summary="Get Industry Branch List (Admin)")
@log_api_activity("IndustryBranches", "GetIndustryBranchList")
@admin_login_required
async def get_industry_branch_list(
    request: Request,
    body: GetIndustryBranchListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query(
        "CALL public.get_industry_branch_list($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status'):
        items = res_data.get('branches', [])
        paginated = apply_pagination_filter({'data': items, 'total_records': len(items)}, data.get('page') or 1, data.get('limit') or 80)
        return {'code': 0, 'status': True, **paginated}
    return {'code': 1, 'status': False, 'message': 'Internal Server Error'}


@router.post('/get-industry-branch-form', tags=["Industry Branches"], summary="Get Industry Branch Form (Admin)")
@log_api_activity("IndustryBranches", "GetIndustryBranchForm")
@admin_login_required
async def get_industry_branch_form(
    request: Request,
    body: GetIndustryBranchFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query(
        "CALL public.get_industry_branch_form($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status') and res_data.get('success'):
        return {'code': 0, 'status': True, 'data': res_data.get('branch')}
    return {'code': 1, 'status': False, 'message': res_data.get('message', 'Branch not found.')}


@router.post('/update-industry-branch', tags=["Industry Branches"], summary="Update Industry Branch (Admin)")
@log_api_activity("IndustryBranches", "UpdateIndustryBranch")
@admin_login_required
async def update_industry_branch(
    request: Request,
    body: UpdateIndustryBranchRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('admin_manage_master_data')
        or dictionary['data'].get('admin_manage_users')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    data = dict(request.state.payload or {})
    data['user_id'] = dictionary['data'].get('user_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.update_industry_branch($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status') and res_data.get('success'):
        await _clear_branch_cache()
        return {'code': 0, 'status': True, 'message': res_data.get('message', 'Branch updated successfully.')}
    return {'code': 1, 'status': False, 'message': res_data.get('message', 'Failed to update branch.')}


@router.post('/delete-industry-branch', tags=["Industry Branches"], summary="Delete Industry Branch (Admin)")
@log_api_activity("IndustryBranches", "DeleteIndustryBranch")
@admin_login_required
async def delete_industry_branch(
    request: Request,
    body: DeleteIndustryBranchRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('admin_manage_master_data')
        or dictionary['data'].get('admin_manage_users')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    data = dict(request.state.payload or {})
    data['user_id'] = dictionary['data'].get('user_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.delete_industry_branch($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status') and res_data.get('success'):
        await _clear_branch_cache()
        return {'code': 0, 'status': True, 'message': res_data.get('message', 'Branch deleted successfully.')}
    return {'code': 1, 'status': False, 'message': res_data.get('message', 'Failed to delete branch.')}


@router.post('/get-access-branch-list', tags=["Industry Branches"], summary="Get Accessible Branches for Active Industry")
@log_api_activity("IndustryBranches", "GetAccessBranchList")
@login_required
async def get_access_branch_list(
    request: Request,
    body: GetIndustryBranchListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    payload = dict(dictionary['data'] or {})
    req_data = dict(request.state.payload or {})
    if req_data.get('industry_id') and not payload.get('industry_id'):
        payload['industry_id'] = req_data.get('industry_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.get_access_branch_list($1)",
        params=[json.dumps(payload)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status'):
        return {
            'code': 0,
            'status': True,
            'branches': res_data.get('branches', []),
            'selected_branch_id': res_data.get('selected_branch_id'),
            'selected_branch': res_data.get('selected_branch'),
        }
    return {'code': 1, 'status': False, 'message': 'Internal Server Error'}


@router.post('/switch-branch', tags=["Industry Branches"], summary="Switch Active Branch")
@log_api_activity("IndustryBranches", "SwitchBranch")
@login_required
async def switch_branch(
    request: Request,
    body: SwitchBranchRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    data = dict(request.state.payload or {})
    data['user_id'] = dictionary['data'].get('user_id')
    data['industry_id'] = dictionary['data'].get('industry_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.switch_branch($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status') and (res_data.get('code') == 0 or res_data.get('status') is True):
        return {
            'code': 0,
            'status': True,
            'message': res_data.get('message', 'Branch switched successfully.'),
            'selected_branch': res_data.get('selected_branch'),
        }
    return {'code': 1, 'status': False, 'message': res_data.get('message', 'Failed to switch branch.')}


@router.post('/get-client-branch-list', tags=["Industry Branches"], summary="Get Client Industry Branches (Manage Only)")
@log_api_activity("IndustryBranches", "GetClientBranchList")
@login_required
async def get_client_branch_list(
    request: Request,
    body: GetIndustryBranchListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_view_branches')
        or dictionary['data'].get('client_manage_branches')
        or dictionary['data'].get('client_view_configuration')
        or dictionary['data'].get('client_manage_configuration')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    data = dict(request.state.payload or {})
    data['industry_id'] = dictionary['data'].get('industry_id')
    data['user_id'] = dictionary['data'].get('user_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.get_industry_branch_list($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status'):
        items = res_data.get('branches', [])
        paginated = apply_pagination_filter({'data': items, 'total_records': len(items)}, data.get('page') or 1, data.get('limit') or 80)
        return {'code': 0, 'status': True, **paginated}
    return {'code': 1, 'status': False, 'message': 'Internal Server Error'}


@router.post('/get-client-branch-form', tags=["Industry Branches"], summary="Get Client Branch Details")
@log_api_activity("IndustryBranches", "GetClientBranchForm")
@login_required
async def get_client_branch_form(
    request: Request,
    body: GetIndustryBranchFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    data = dict(request.state.payload or {})
    data['industry_id'] = dictionary['data'].get('industry_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.get_industry_branch_form($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status') and res_data.get('success'):
        return {'code': 0, 'status': True, 'data': res_data.get('branch')}
    return {'code': 1, 'status': False, 'message': res_data.get('message', 'Branch not found.')}


@router.post('/update-client-branch', tags=["Industry Branches"], summary="Update Client Branch Details (No Create)")
@log_api_activity("IndustryBranches", "UpdateClientBranch")
@login_required
async def update_client_branch(
    request: Request,
    body: UpdateIndustryBranchRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_branches')
        or dictionary['data'].get('client_manage_configuration')
        or dictionary['data'].get('client_manage_users')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    data = dict(request.state.payload or {})
    data['industry_id'] = dictionary['data'].get('industry_id')
    data['user_id'] = dictionary['data'].get('user_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.update_industry_branch($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status') and res_data.get('success'):
        await _clear_branch_cache()
        return {'code': 0, 'status': True, 'message': res_data.get('message', 'Branch updated successfully.')}
    return {'code': 1, 'status': False, 'message': res_data.get('message', 'Failed to update branch.')}
