import json
from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Column, Float, ForeignKey, Integer, String, Date, Text
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from application.models.mobile_users import login_required, get_auth_dictionary
from application.models.tax_statement import _invalidate_tax_accounting_caches, _check_tax_report_access
from application.schemas.request.vat_statement import (
    CreateVatStatementRequest,
    UpdateVatStatementRequest,
    ValidateVatStatementRequest,
    MarkVatStatementInReviewRequest,
    SubmitVatStatementRequest,
    CreateVatAdjustmentRequest,
    CreateVatRefundRequest,
    PayVatStatementRequest,
    ResetVatStatementToDraftRequest,
    CancelVatStatementRequest,
    GetVatStatementListRequest,
    GetVatStatementFormRequest,
    DeleteVatStatementRequest,
    UpdateVatSettingsRequest,
    GetVatSettingsRequest
)

router = APIRouter()


class vat_statement(Base):
    __tablename__ = 'vat_statement'

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    from_date = Column(Date, nullable=False)
    to_date = Column(Date, nullable=False)
    file_date = Column(Date, nullable=True)
    name = Column(String, nullable=True)
    reference = Column(String, nullable=True)
    remarks = Column(Text, nullable=True)
    state_id = Column(Integer, ForeignKey("vat_statement_state_master.id"), nullable=True)


def _require_vat_report_access(dictionary: dict):
    user_data = (dictionary or {}).get('data') or {}
    if user_data.get('is_super_user') or user_data.get('client_manage_vat_report'):
        return None
    return {'code': 1, 'status': False, 'message': 'Access Denied.'}


# 1. Create VAT Statement (Draft)
@router.post(
    '/create-vat-statement',
    tags=["VAT Statement"],
    summary="Create VAT Statement (Draft)",
    description="Creates a new VAT statement in Draft state for a fuel station."
)
@log_api_activity("VAT Statement", "CreateVatStatement")
@login_required
async def create_vat_statement(
    request: Request,
    body: CreateVatStatementRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.create_vat_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 1.1 Update VAT Statement (Draft only)
@router.post(
    '/update-vat-statement',
    tags=["VAT Statement"],
    summary="Update VAT Statement",
    description="Updates an existing draft VAT statement and recalculates its period."
)
@log_api_activity("VAT Statement", "UpdateVatStatement")
@login_required
async def update_vat_statement(
    request: Request,
    body: UpdateVatStatementRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.update_vat_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 2. Mark VAT Statement In Review

@router.post(
    '/mark-in-review-vat-statement',
    tags=["VAT Statement"],
    summary="Mark VAT Statement In Review ",
    description="Transitions a VAT statement from Draft to In Review state and locks invoices from modification."
)

@log_api_activity("VAT Statement", "MarkVatStatementInReview")
@login_required
async def mark_vat_statement_in_review(
    request: Request,
    body: MarkVatStatementInReviewRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.mark_vat_statement_in_review($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 2.1 Validate VAT Statement (In Review -> Reviewed)
@router.post(
    '/validate-vat-statement',
    tags=["VAT Statement"],
    summary="Validate VAT Statement (Reviewed)",
    description="Validates a statement in In Review state and marks it as Reviewed."
)
@log_api_activity("VAT Statement", "ValidateVatStatement")
@login_required
async def validate_vat_statement(
    request: Request,
    body: ValidateVatStatementRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.validate_vat_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 3. Submit VAT Statement (Reviewed -> Submitted)
@router.post(
    '/submit-vat-statement',
    tags=["VAT Statement"],
    summary="Submit VAT Statement",
    description="Marks a VAT statement as Submitted."
)
@log_api_activity("VAT Statement", "SubmitVatStatement")
@login_required
async def submit_vat_statement(
    request: Request,
    body: SubmitVatStatementRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.submit_vat_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 3.1 Create VAT Adjustment
@router.post(
    '/create-vat-adjustment',
    tags=["VAT Statement"],
    summary="Create VAT Adjustment",
    description="Creates a manual VAT credit or debit adjustment entry in the VAT ledger."
)
@log_api_activity("VAT Statement", "CreateVatAdjustment")
@login_required
async def create_vat_adjustment(
    request: Request,
    body: CreateVatAdjustmentRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.create_vat_adjustment($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 3.2 Create VAT Refund
@router.post(
    '/create-vat-refund',
    tags=["VAT Statement"],
    summary="Create VAT Refund",
    description="Records a VAT refund payment and creates an adjustment entry in the VAT ledger."
)
@log_api_activity("VAT Statement", "CreateVatRefund")
@login_required
async def create_vat_refund(
    request: Request,
    body: CreateVatRefundRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    # This endpoint is shared by the VAT and GST statement pages, so the access check
    # must follow the refund's own report type (payload report_type / report_type_id /
    # statement_id) instead of hard-coding the VAT permission. A GST-only user was
    # otherwise denied on "Add Refund" in the GST statement, while a VAT-only user
    # could create a GST refund.
    if denied := await _check_tax_report_access(dictionary, request_body, default_report_type='vat'):
        return denied

    request_body['is_out'] = False

    res_db = await DatabaseHandler.execute_query(
        "CALL public.create_vat_refund($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 4. Pay VAT Statement
@router.post(
    '/pay-vat-statement',
    tags=["VAT Statement"],
    summary="Pay VAT Statement",
    description="Records an outbound VAT payment in account_payment and vat_ledger."
)
@log_api_activity("VAT Statement", "PayVatStatement")
@login_required
async def pay_vat_statement(
    request: Request,
    body: PayVatStatementRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    request_body['is_out'] = True

    res_db = await DatabaseHandler.execute_query(
        "CALL public.pay_vat_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 5. Reset VAT Statement To Draft
@router.post(
    '/reset-vat-statement-to-draft',
    tags=["VAT Statement"],
    summary="Reset VAT Statement to Draft",
    description="Resets a VAT statement back to Draft state."
)
@log_api_activity("VAT Statement", "ResetVatStatementToDraft")
@login_required
async def reset_vat_statement_to_draft(
    request: Request,
    body: ResetVatStatementToDraftRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.reset_vat_statement_to_draft($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 6. Cancel VAT Statement
@router.post(
    '/cancel-vat-statement',
    tags=["VAT Statement"],
    summary="Cancel VAT Statement",
    description="Marks a VAT statement as Cancelled."
)
@router.post(
    '/cancel-statement',
    tags=["VAT Statement"],
    include_in_schema=False
)
@router.post(
    '/cancel-client-vat-statement',
    tags=["VAT Statement"],
    include_in_schema=False
)
@router.post(
    '/client-cancel-vat-statement',
    tags=["VAT Statement"],
    include_in_schema=False
)
@router.post(
    '/cancel-vat-statement/{rec_id}',
    tags=["VAT Statement"],
    include_in_schema=False
)
@router.get(
    '/cancel-vat-statement/{rec_id}',
    tags=["VAT Statement"],
    include_in_schema=False
)
@router.post(
    '/cancel-client-vat-statement/{rec_id}',
    tags=["VAT Statement"],
    include_in_schema=False
)
@log_api_activity("VAT Statement", "CancelVatStatement")
@login_required
async def cancel_vat_statement(
    request: Request,
    rec_id: int = None,
    body: CancelVatStatementRequest = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if body and hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    if rec_id:
        request_body['id'] = rec_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.cancel_vat_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 7. Get VAT Statement List
@router.post(
    '/get-vat-statement-list',
    tags=["VAT Statement"],
    summary="Get VAT Statement List",
    description="Retrieves a paginated list of VAT statements for a fuel station."
)
@router.post(
    '/get-client-vat-statement-list',
    tags=["VAT Statement"],
    include_in_schema=False
)
@log_api_activity("VAT Statement", "GetVatStatementList")
@login_required
async def get_vat_statement_list(
    request: Request,
    body: GetVatStatementListRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if 'report_type' not in request_body or not request_body['report_type']:
        request_body['report_type'] = 'vat'

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_statement_list($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 8. Get VAT Statement Form
@router.get(
    '/get-vat-statement-form/{id}',
    tags=["VAT Statement"],
    summary="Get VAT Statement Form",
    description="Retrieves single VAT statement details by ID in URL."
)
@router.get(
    '/get-vat-statement-form',
    tags=["VAT Statement"],
    include_in_schema=False
)
@router.post(
    '/get-vat-statement-form',
    tags=["VAT Statement"],
    include_in_schema=False
)
@router.get(
    '/get-client-vat-statement-form/{id}',
    tags=["VAT Statement"],
    include_in_schema=False
)
@router.post(
    '/get-client-vat-statement-form',
    tags=["VAT Statement"],
    include_in_schema=False
)
@log_api_activity("VAT Statement", "GetVatStatementForm")
@login_required
async def get_vat_statement_form(
    request: Request,
    id: int = None,
    rec_id: int = None,
    body: GetVatStatementFormRequest = Body(None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if body and hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    statement_id = id or rec_id or request_body.get('id') or request_body.get('rec_id')
    if statement_id:
        request_body['id'] = statement_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_vat_statement_form($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response



@router.get(
    '/delete-vat-statement/{rec_id}',
    tags=["VAT Statement"],
    include_in_schema=False
)
@log_api_activity("VAT Statement", "DeleteVatStatement")
@login_required
async def delete_vat_statement(
    request: Request,
    rec_id: int = None,
    body: DeleteVatStatementRequest = Body(None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if body and hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    if rec_id:
        request_body['id'] = rec_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.delete_vat_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 11. Get VAT Settings (Client-Side)
@router.get(
    '/get-vat-settings',
    tags=["VAT Settings"],
    summary="Get Industry VAT Settings",
    description="Retrieves the VAT settings (start date, payment partner, period type, deadline days) for a fuel station without any request body."
)
@router.post(
    '/get-vat-settings',
    tags=["VAT Settings"],
    include_in_schema=False
)
@router.get(
    '/get-client-vat-settings',
    tags=["VAT Settings"],
    include_in_schema=False
)
@router.post(
    '/get-client-vat-settings',
    tags=["VAT Settings"],
    include_in_schema=False
)
@log_api_activity("VAT Settings", "GetVatSettings")
@login_required
async def get_vat_settings(
    request: Request,
    body: GetVatSettingsRequest = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if body and hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = request_body.get('industry_id') or dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_vat_settings($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 12. Update VAT Settings (Client-Side)
@router.post(
    '/update-vat-settings',
    tags=["VAT Settings"],
    summary="Update Industry VAT Settings",
    description="Updates VAT settings (start date, payment partner ID, period type, deadline days) for a fuel station."
)
@router.post(
    '/update-client-vat-settings',
    tags=["VAT Settings"],
    include_in_schema=False
)
@log_api_activity("VAT Settings", "UpdateVatSettings")
@login_required
async def update_vat_settings(
    request: Request,
    body: UpdateVatSettingsRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if denied := _require_vat_report_access(dictionary):
        return denied

    request_body = dict(request.state.payload or {})
    if body and hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = request_body.get('industry_id') or dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.update_vat_settings($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response
