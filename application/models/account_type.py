import json
from typing import Optional
from fastapi import APIRouter, Depends, Query, Request
from sqlalchemy import Column, Integer, String

from application import Base
from application.models.mobile_users import admin_login_required, get_auth_dictionary, login_required
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from services.redis_cache_managment import CACHE_DEFAULT_TIMEOUT, cache

router = APIRouter()


class account_type(Base):
    __tablename__ = 'account_type'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=False)
    code = Column(String, nullable=True, unique=True, index=True)
    classification = Column(String, nullable=True)
    normal_balance = Column(String, nullable=True)



AccountType = account_type


@router.get(
    '/get-account-type-dropdown',
    tags=["Admin Account Types"],
    summary="Get Account Type Dropdown (Admin)",
    description="Retrieves all account types for dropdown selection in admin panel.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Account types retrieved successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Asset"},
                                    {"id": 2, "name": "Liability"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("AccountTypes", "GetAccountTypeDropdown")
@admin_login_required
async def get_account_type_dropdown(
    request: Request,
    search_word: Optional[str] = Query(None, description="Optional search keyword."),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
    Retrieves account types dropdown list for admin users.
    """
    response = {'code': 0, 'status': True}
    search_val = (search_word or '').strip()
    cache_key = f"industry_admin_account_type_dropdown_{search_val or 'all'}"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    payload = {'search_word': search_val} if search_val else {}
    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_type_dropdown($1)",
        params=[json.dumps(payload)]
    )

    if res.get('status'):
        res_data = res.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data

        try:
            await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False, 'message': 'Internal Server Error'})

    return response


@router.get(
    '/get-client-account-type-dropdown',
    tags=["Client Account Types"],
    summary="Get Client Account Type Dropdown",
    description="Retrieves all account types for dropdown selection in client panel.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Account types retrieved successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Asset"},
                                    {"id": 2, "name": "Liability"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("AccountTypes", "GetClientAccountTypeDropdown")
@login_required
async def get_client_account_type_dropdown(
    request: Request,
    search_word: Optional[str] = Query(None, description="Optional search keyword."),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
    Retrieves account types dropdown list for client users.
    """
    response = {'code': 0, 'status': True}
    search_val = (search_word or '').strip()
    cache_key = f"industry_client_account_type_dropdown_{search_val or 'all'}"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    payload = {'search_word': search_val} if search_val else {}
    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_type_dropdown($1)",
        params=[json.dumps(payload)]
    )

    if res.get('status'):
        res_data = res.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data

        try:
            await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False, 'message': 'Internal Server Error'})

    return response
