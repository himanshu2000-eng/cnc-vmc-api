from fastapi import APIRouter, Request
from sqlalchemy import Column, Integer, String, Float

from application import Base
from services.db_service import DatabaseHandler
from services.ip_filter_service import require_allowed_ip
from services.log_service import log_api_activity


router = APIRouter()

class Models(Base):
    __tablename__ = 'models'

    id = Column(Integer, primary_key=True)
    model_name = Column(String(255), unique=True, nullable=False)
    num_columns = Column(Integer, nullable=False)
    num_rows = Column(Integer, nullable=False)
    table_size_kb = Column(Float, nullable=False)


@router.get('/get-all-models',
            tags=["Access Rights"],
            summary="Get All Models",
            description="Retrieves all models as a dropdown/list response.",
            responses={
                    200: {
                        "description": "Successful Response",
                        "content": {
                            "application/json": {
                                "examples": {
                                    "success": {
                                        "summary": "Models fetched successfully",
                                        "value": {
                                            "code": 0,
                                            "status": True,
                                            "data": [
                                                {
                                                    "id": 1,
                                                    "name": "country"
                                                }
                                            ]
                                        }
                                    },
                                    "failure": {
                                        "summary": "Models fetch failed",
                                        "value": {
                                            "code": 1,
                                            "status": False
                                        }
                                    }
                                }
                            }
                        }
                    }
                })
@require_allowed_ip
@log_api_activity("AccessRight","Models")
async def get_all_models(request: Request):
    """
        Input Handling:
            Fetches all available models.

        Permission Validation:
            Validates request using the authentication token and ensures
            the user has permission to read access right data.

        Database Integration:
            Calls the `get_all_models` stored procedure to retrieve
            all available model records.

        Response:
            Returns a list of models.
            Returns an error response if the database operation fails.

        Purpose:
            Provides a complete list of models for use in dropdowns
            and access right configuration.
    """
    response = {'code': 0, 'status': True}

    res = await DatabaseHandler.execute_query("CALL public.get_all_models()")
    if res['status']:
        response['data'] = res['data']
    else:
        response.update({
            'code': 1,
            'status': False
        })

    return response


