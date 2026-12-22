from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Column, DateTime, Float, ForeignKey, Integer, String
from application import Base
from application.models.mobile_users import login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.product_product import GetIndustryProductStockListRequest
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig
import json

router = APIRouter()


class industry_product_stock(Base):
    __tablename__ = 'industry_product_stock'

    id = Column(Integer, primary_key=True)
    product_id = Column(Integer, ForeignKey("product_product.id"), nullable=False)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=False)
    date = Column(DateTime, nullable=False)
    transaction_type_id = Column(Integer, ForeignKey("industry_product_stock_transaction_type_master.id"), nullable=False)
    quantity = Column(Float, nullable=False)
    reference = Column(String, nullable=True)
    sale_id = Column(Integer, nullable=True)


@router.post(
    "/get-industry-product-stock-list",
    tags=["Industry Products Stock"],
    summary="Get Industry Product Stock List",
    description="Returns a paginated list of stock movements (In/Out) for a specific product or active industry & branch.",
)
@log_api_activity("Products", "GetIndustryProductStockList")
@login_required
async def get_industry_product_stock_list(
    request: Request,
    body: GetIndustryProductStockListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_products')
        or dictionary['data'].get('client_view_products')
    ):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    page = body.page or 1
    limit = body.limit or 80
    product_id = body.product_id or 0
    fs_id = dictionary['data'].get('industry_id')
    branch_id = dictionary['data'].get('branch_id')
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or {})
    request_body['industry_id'] = fs_id
    if branch_id:
        request_body['branch_id'] = branch_id

    use_cache = (
        redis_cache_records_limit > 0
        and page * limit <= redis_cache_records_limit
        and not (body.search_word or getattr(body, 'column', None))
        and not branch_id
    )

    cache_key = f"industry_product_stock_list_fs_{fs_id}_prod_{product_id}_default" if (use_cache and fs_id) else None

    if use_cache and cache_key:
        try:
            cached_data = await cache.get(cache_key)
            if cached_data:
                result = apply_pagination_filter(json.loads(cached_data), page, limit)
                if isinstance(result, dict):
                    response.update(result)
                return response
        except Exception:
            pass
        request_body.update({'page': 1, 'limit': redis_cache_records_limit})

    res = await DatabaseHandler.execute_query(
        "CALL public.get_industry_product_stock_list($1)",
        params=[json.dumps(request_body or {})],
    )
    if res['status']:
        res_data = res.get('data')
    else:
        return {'code': 1, 'message': 'Internal Server Error', 'status': False}

    if use_cache and cache_key:
        cached_data = {
            'data': res_data.get('data', []) if isinstance(res_data, dict) else [],
            'total_records': res_data.get('total_records', 0) if isinstance(res_data, dict) else 0,
        }
        try:
            await cache.set(cache_key, json.dumps(cached_data), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass
        result = apply_pagination_filter(cached_data, page, limit)
        if isinstance(result, dict):
            response.update(result)
    else:
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data

    return response
