from fastapi import APIRouter, Depends, Request

from sqlalchemy import Column, String, Integer

from application import Base

from application.models.mobile_users import get_auth_dictionary, login_required

from services.db_service import DatabaseHandler

from services.log_service import log_api_activity

import json

router = APIRouter()

class account_tax_type(Base):
    __tablename__ = 'account_tax_type'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)

@router.get(
    '/get-tax-type-dropdown',
    tags=["Tax Types"],
    summary="Get Tax Type Dropdown",
    description="Retrieves all account tax types for dropdown selection.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Types Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Sales Tax"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxTypes", "GetTaxTypeDropdown")
@login_required
async def get_tax_type_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    res = await DatabaseHandler.execute_query(
        "CALL public.get_tax_type_dropdown($1)",
        params=[json.dumps({})]
    )

    if res.get('status'):
        res_data = res.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'status': False, 'message': 'Internal Server Error'})

    return response
