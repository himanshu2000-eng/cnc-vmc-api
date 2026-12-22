from fastapi import APIRouter

from application.models.mobile_users import admin_login_required, get_auth_dictionary, apply_pagination_filter

import logging

router = APIRouter()

error_logger = logging.getLogger("uvicorn.error")
