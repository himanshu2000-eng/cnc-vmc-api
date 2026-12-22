from fastapi import APIRouter, Request, Depends
from sqlalchemy import Column, Integer, String
from application import Base
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from application.models.mobile_users import login_required, admin_login_required, get_auth_dictionary
import json

router = APIRouter()


class fuel_units(Base):
    __tablename__ = 'fuel_units'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=False)


@router.get(
    '/get-unit-dropdown',
    tags=["Fuel Units"],
    summary="Get Unit Dropdown",
    description="Retrieves bootstrapped fuel units (id and name) for client-side dropdown selection.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Units Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Litres"},
                                    {"id": 2, "name": "KG"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("FuelUnits", "GetUnitDropdown")
@login_required
async def get_unit_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            No query parameters required.

        Permission Validation:
            Requires authentication (@login_required).

        Database Integration:
            Invokes stored procedure `CALL public.get_unit_dropdown($1)`.

        Response:
            Returns `{ 'code': 0, 'status': True, 'data': [ { 'id': 1, 'name': 'Litres' }, ... ] }`.
    """
    response = {'code': 0, 'status': True}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_unit_dropdown($1)",
        params=[json.dumps({})]
    )

    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.get(
    '/get-unit-dropdown-template',
    tags=["Fuel Units"],
    summary="Get Unit Dropdown (Admin Template)",
    description="Retrieves bootstrapped fuel units (id and name) for admin template dropdown selection.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Units Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Litres"},
                                    {"id": 2, "name": "KG"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("FuelUnits", "GetUnitDropdownTemplate")
@admin_login_required
async def get_unit_dropdown_template(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            No query parameters required.

        Permission Validation:
            Requires authentication (@admin_login_required).

        Database Integration:
            Invokes stored procedure `CALL public.get_unit_dropdown($1)`.

        Response:
            Returns `{ 'code': 0, 'status': True, 'data': [ { 'id': 1, 'name': 'Litres' }, ... ] }`.
    """
    response = {'code': 0, 'status': True}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_unit_dropdown($1)",
        params=[json.dumps({})]
    )

    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False})

    return response
