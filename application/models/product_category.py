from typing import Optional
from fastapi import APIRouter, Body, Request, Depends
from pydantic import BaseModel
from sqlalchemy import Boolean, Column, DateTime, ForeignKey, Integer, String
from application import Base
from application.models.mobile_users import login_required, get_auth_dictionary, apply_pagination_filter
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig
import json

router = APIRouter()


class product_category(Base):
    __tablename__ = 'product_category'

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True)
    parent_id = Column(Integer, ForeignKey("product_category.id"), nullable=True)
    name = Column(String, nullable=False)
    code = Column(String, nullable=True)
    income_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    expense_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    inventory_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    active = Column(Boolean, nullable=True, default=True)
    is_deleted = Column(Boolean, nullable=True, default=False)
    create_uid = Column(Integer, nullable=True)
    create_date = Column(DateTime, nullable=True)
    write_uid = Column(Integer, nullable=True)
    write_date = Column(DateTime, nullable=True)


class CreateProductCategoryRequest(BaseModel):
    name: str
    code: Optional[str] = None
    parent_id: Optional[int] = None
    income_account_id: Optional[int] = None
    expense_account_id: Optional[int] = None
    inventory_account_id: Optional[int] = None
    active: Optional[bool] = True


class GetProductCategoryListRequest(BaseModel):
    search: Optional[str] = None
    page: Optional[int] = None
    limit: Optional[int] = None


class GetProductCategoryFormRequest(BaseModel):
    id: int


class UpdateProductCategoryRequest(BaseModel):
    id: int
    name: Optional[str] = None
    code: Optional[str] = None
    parent_id: Optional[int] = None
    income_account_id: Optional[int] = None
    expense_account_id: Optional[int] = None
    inventory_account_id: Optional[int] = None
    active: Optional[bool] = None


class DeleteProductCategoryRequest(BaseModel):
    id: int


async def _clear_category_cache():
    try:
        keys = await cache.keys("product_category:*")
        if keys:
            await cache.delete(*keys)
    except Exception:
        pass


@router.post('/create-product-category', tags=["Product Categories"], summary="Create Product Category")
@log_api_activity("ProductCategories", "CreateProductCategory")
@login_required
async def create_product_category(
    request: Request,
    body: CreateProductCategoryRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_products')):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    data = dict(request.state.payload or {})
    data['industry_id'] = dictionary['data'].get('industry_id')
    data['branch_id'] = dictionary['data'].get('branch_id')
    data['user_id'] = dictionary['data'].get('user_id')

    res = await DatabaseHandler.execute_query(
        "CALL public.create_product_category($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status') and res_data.get('success'):
        await _clear_category_cache()
        return {'code': 0, 'status': True, 'message': res_data.get('message', 'Product category created successfully.'), 'data': {'id': res_data.get('id')}}
    return {'code': 1, 'status': False, 'message': res_data.get('message', 'Failed to create product category.')}


@router.post('/get-product-category-list', tags=["Product Categories"], summary="Get Product Category List")
@log_api_activity("ProductCategories", "GetProductCategoryList")
@login_required
async def get_product_category_list(
    request: Request,
    body: GetProductCategoryListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_view_products')
        or dictionary['data'].get('client_manage_products')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    data = dict(request.state.payload or {})
    data['industry_id'] = dictionary['data'].get('industry_id')
    data['branch_id'] = dictionary['data'].get('branch_id')

    res = await DatabaseHandler.execute_query(
        "CALL public.get_product_category_list($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status'):
        items = res_data.get('categories', [])
        paginated = apply_pagination_filter({'data': items, 'total_records': len(items)}, data.get('page') or 1, data.get('limit') or 80)
        return {'code': 0, 'status': True, **paginated}
    return {'code': 1, 'status': False, 'message': 'Internal Server Error'}


@router.post('/get-product-category-form', tags=["Product Categories"], summary="Get Product Category Form")
@log_api_activity("ProductCategories", "GetProductCategoryForm")
@login_required
async def get_product_category_form(
    request: Request,
    body: GetProductCategoryFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    data = dict(request.state.payload or {})
    data['industry_id'] = dictionary['data'].get('industry_id')
    data['branch_id'] = dictionary['data'].get('branch_id')

    res = await DatabaseHandler.execute_query(
        "CALL public.get_product_category_form($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status') and res_data.get('success'):
        return {'code': 0, 'status': True, 'data': res_data.get('category')}
    return {'code': 1, 'status': False, 'message': res_data.get('message', 'Product category not found.')}


@router.post('/update-product-category', tags=["Product Categories"], summary="Update Product Category")
@log_api_activity("ProductCategories", "UpdateProductCategory")
@login_required
async def update_product_category(
    request: Request,
    body: UpdateProductCategoryRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_products')):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    data = dict(request.state.payload or {})
    data['industry_id'] = dictionary['data'].get('industry_id')
    data['branch_id'] = dictionary['data'].get('branch_id')
    data['user_id'] = dictionary['data'].get('user_id')

    res = await DatabaseHandler.execute_query(
        "CALL public.update_product_category($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status') and res_data.get('success'):
        await _clear_category_cache()
        return {'code': 0, 'status': True, 'message': res_data.get('message', 'Product category updated successfully.')}
    return {'code': 1, 'status': False, 'message': res_data.get('message', 'Failed to update product category.')}


@router.post('/delete-product-category', tags=["Product Categories"], summary="Delete Product Category")
@log_api_activity("ProductCategories", "DeleteProductCategory")
@login_required
async def delete_product_category(
    request: Request,
    body: DeleteProductCategoryRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_products')):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    data = dict(request.state.payload or {})
    data['industry_id'] = dictionary['data'].get('industry_id')
    data['branch_id'] = dictionary['data'].get('branch_id')
    data['user_id'] = dictionary['data'].get('user_id')

    res = await DatabaseHandler.execute_query(
        "CALL public.delete_product_category($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status') and res_data.get('success'):
        await _clear_category_cache()
        return {'code': 0, 'status': True, 'message': res_data.get('message', 'Product category deleted successfully.')}
    return {'code': 1, 'status': False, 'message': res_data.get('message', 'Failed to delete product category.')}


@router.post('/get-product-category-dropdown-list', tags=["Product Categories"], summary="Get Product Category Dropdown")
@log_api_activity("ProductCategories", "GetProductCategoryDropdown")
@login_required
async def get_product_category_dropdown_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary),
):
    data = {
        'industry_id': dictionary['data'].get('industry_id'),
        'branch_id': dictionary['data'].get('branch_id'),
    }
    res = await DatabaseHandler.execute_query(
        "CALL public.get_product_category_list($1)",
        params=[json.dumps(data)],
    )
    res_data = res.get('data') if isinstance(res.get('data'), dict) else {}
    if res.get('status'):
        items = [
            {
                'id': c.get('id'),
                'name': c.get('name'),
                'code': c.get('code'),
                'income_account_id': c.get('income_account_id'),
                'expense_account_id': c.get('expense_account_id'),
                'inventory_account_id': c.get('inventory_account_id'),
            }
            for c in res_data.get('categories', [])
            if c.get('active', True)
        ]
        return {'code': 0, 'status': True, 'data': items}
    return {'code': 1, 'status': False, 'message': 'Internal Server Error'}
