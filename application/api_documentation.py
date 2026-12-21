import copy
import secrets
from typing import Any, Callable, Dict, List, Optional
from fastapi import APIRouter, Depends, HTTPException, status, Request
from fastapi.responses import JSONResponse
from fastapi.security import HTTPBasic, HTTPBasicCredentials
from fastapi.openapi.docs import get_redoc_html
from fastapi.openapi.utils import get_openapi
from config import DOC_USERS

class UserBasedAPIRouter(APIRouter):
    def api_route(
        self,
        path: str,
        *,
        docs_roles: Optional[List[str]] = None,
        openapi_extra: Optional[Dict[str, Any]] = None,
        **kwargs: Any
    ) -> Callable[[Callable[..., Any]], Callable[..., Any]]:
        if docs_roles is not None:
            if openapi_extra is None:
                openapi_extra = {}
            openapi_extra["docs_roles"] = docs_roles
        return super().api_route(path, openapi_extra=openapi_extra, **kwargs)

    def get(
        self,
        path: str,
        *,
        docs_roles: Optional[List[str]] = None,
        openapi_extra: Optional[Dict[str, Any]] = None,
        **kwargs: Any
    ) -> Callable[[Callable[..., Any]], Callable[..., Any]]:
        if docs_roles is not None:
            if openapi_extra is None:
                openapi_extra = {}
            openapi_extra["docs_roles"] = docs_roles
        return super().get(path, openapi_extra=openapi_extra, **kwargs)

    def post(
        self,
        path: str,
        *,
        docs_roles: Optional[List[str]] = None,
        openapi_extra: Optional[Dict[str, Any]] = None,
        **kwargs: Any
    ) -> Callable[[Callable[..., Any]], Callable[..., Any]]:
        if docs_roles is not None:
            if openapi_extra is None:
                openapi_extra = {}
            openapi_extra["docs_roles"] = docs_roles
        return super().post(path, openapi_extra=openapi_extra, **kwargs)


def filter_openapi_schema(schema: dict, user_role: str, is_admin: bool) -> dict:
    """
    Filters the OpenAPI schema based on the user's role.
    - Admin gets everything.
    - Non-admin gets only endpoints matching their role in docs_roles.
    - Endpoints without docs_roles are excluded for non-admins.
    - Empty paths are removed.
    """
    filtered_schema = copy.deepcopy(schema)
    if is_admin:
        paths = filtered_schema.get("paths", {})
        for path, methods in paths.items():
            for method, operation in methods.items():
                if isinstance(operation, dict):
                    operation.pop("docs_roles", None)
        return filtered_schema

    paths = filtered_schema.get("paths", {})
    new_paths = {}
    
    # Normalize user role to lowercase
    user_role_lower = user_role.lower() if user_role else ""

    for path, methods in paths.items():
        new_methods = {}
        for method, operation in methods.items():
            if not isinstance(operation, dict):
                continue
            docs_roles = operation.get("docs_roles")
            if docs_roles:
                # Normalize docs_roles list to lowercase
                normalized_docs_roles = [r.lower() for r in docs_roles]
                if user_role_lower in normalized_docs_roles:
                    # Keep operation, clean metadata
                    op_copy = copy.deepcopy(operation)
                    op_copy.pop("docs_roles", None)
                    new_methods[method] = op_copy
            else:
                # Excluded for non-admin
                pass
        
        if new_methods:
            new_paths[path] = new_methods
            
    filtered_schema["paths"] = new_paths
    return filtered_schema


router = APIRouter()
security = HTTPBasic()


def verify_docs_user(
    credentials: HTTPBasicCredentials = Depends(security),
):
    expected_password = DOC_USERS.get(credentials.username)

    if (
        expected_password is None
        or not secrets.compare_digest(credentials.password, expected_password)
    ):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid credentials",
            headers={"WWW-Authenticate": "Basic"},
        )

    return credentials.username


@router.get("/redoc", include_in_schema=False)
async def redoc(username: str = Depends(verify_docs_user)):
    return get_redoc_html(
        openapi_url="/openapi.json",
        title="Industry ERP Admin API - ReDoc",
    )


@router.get("/openapi.json", include_in_schema=False)
async def custom_openapi(request: Request, username: str = Depends(verify_docs_user)):
    app = request.app
    schema = get_openapi(
        title=app.title,
        version=app.version,
        openapi_version=app.openapi_version,
        description=app.description,
        routes=app.routes,
        tags=app.openapi_tags,
        servers=app.servers,
        terms_of_service=app.terms_of_service,
        contact=app.contact,
        license_info=app.license_info,
    )
    is_admin = (username == "admin")
    filtered_schema = filter_openapi_schema(
        schema=schema,
        user_role=username,
        is_admin=is_admin
    )

    return JSONResponse(content=filtered_schema)

