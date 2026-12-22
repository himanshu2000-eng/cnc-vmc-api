import json
from typing import List, Optional
from fastapi import APIRouter, Body, Request, Depends
from pydantic import BaseModel
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from application.models.mobile_users import login_required, get_auth_dictionary

router = APIRouter()


class GetSalesRegisterReportRequest(BaseModel):
    from_date: Optional[str] = None
    to_date: Optional[str] = None
    product_ids: Optional[List[int]] = None
    branch_id: Optional[int] = None
    branch_ids: Optional[List[int]] = None
    industry_id: Optional[int] = None


@router.post('/get-sales-register-report', tags=["Sales Register Report"], summary="Get Retail Sales Register Report")
@log_api_activity("SalesReport", "GetSalesRegisterReport")
@login_required
async def get_sales_register_report(
    request: Request,
    body: GetSalesRegisterReportRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {'code': 0, 'status': True}
    can_access = bool(
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_sales_register')
        or dictionary['data'].get('client_view_all_invoices')
        or dictionary['data'].get('client_manage_invoices')
    )
    if not can_access:
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    request_body = dict(request.state.payload or {})
    ind_id = dictionary['data'].get('industry_id')
    if ind_id:
        request_body['industry_id'] = ind_id
    elif not request_body.get('industry_id') and not dictionary['data'].get('is_super_user'):
        return {'code': 1, 'message': 'Industry not selected.', 'status': False}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_sales_register_report($1)",
        params=[json.dumps(request_body or {})],
    )
    if res_db.get('status') and res_db.get('data'):
        if isinstance(res_db['data'], dict):
            response.update(res_db['data'])
        else:
            response['data'] = res_db['data']
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})
    return response
