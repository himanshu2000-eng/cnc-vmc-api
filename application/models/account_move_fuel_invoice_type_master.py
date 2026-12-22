import json

from fastapi import APIRouter, Request, Depends

from sqlalchemy import Column, Integer, String

from application import Base

from services.db_service import DatabaseHandler

from services.log_service import log_api_activity

from application.models.mobile_users import login_required, get_auth_dictionary

router = APIRouter()

class account_move_fuel_invoice_type_master(Base):
    __tablename__ = 'account_move_fuel_invoice_type_master'

    id = Column(Integer, primary_key=True)
    code = Column(String)
    name = Column(String)

@router.get(
    '/get-account-move-fuel-invoice-type-master-dropdown',
    tags=["Account Move Fuel Invoice Type Master"],
    summary="Get Account Move Fuel Invoice Type Master Dropdown",
    description="Retrieves the list of fuel invoice types (id, code, name) for client dropdown selection.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Fuel Invoice Types Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Daily Transaction Fuel"},
                                    {"id": 2, "name": "Debit Bill"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("AccountMoveFuelInvoiceTypeMaster", "GetFuelInvoiceTypeDropdown")
@login_required
async def get_account_move_fuel_invoice_type_master_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Retrieves a list of fuel invoice types (id, code, name) for client-side dropdown selection.
        Requires active user login session (@login_required).
    """
    response = {'code': 0, 'status': True}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_move_fuel_invoice_type_master_dropdown($1)",
        params=[json.dumps({})]
    )

    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': 'Internal Server Error'})

    return response
