import asyncio
import json
import os
import signal
import sys
import time

from fastapi import APIRouter, Request
from services.ip_filter_service import require_allowed_ip
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.redis_cache_managment import cache

router = APIRouter()

def _decode_json_payload(value):
    """
    Recursively decode JSON payloads that asyncpg returns as text.

    asyncpg returns json/jsonb columns as plain strings, so callers get
    '{"ok": true}' instead of {"ok": true}. Strings that look like a JSON
    object or array are parsed; any other value is returned unchanged.
    """
    if isinstance(value, str):
        text_value = value.strip()
        if text_value[:1] in ('{', '['):
            try:
                return json.loads(text_value)
            except (TypeError, ValueError):
                return value
        return value
    if isinstance(value, list):
        return [_decode_json_payload(item) for item in value]
    if isinstance(value, dict):
        return {key: _decode_json_payload(item) for key, item in value.items()}
    return value


# Internal API to execute database queries.
# Supports: SELECT, CALL, INSERT, UPDATE, and DELETE.
# Used for development, testing, debugging, and administrative tasks.
# Access is restricted to allowed IP addresses only.
@router.post('/execute-query', include_in_schema=False)
@require_allowed_ip
async def local_execute_query(request: Request):
    """
        Input Handling:
            Receives request payload or path/query parameters.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required).

        Database Integration:
            Invokes stored procedure `CALL public.local_execute_query($1)`.

        Response:
            Returns code=0, status=True, and result payload.

        Purpose:
            Executes local execute query logic for Extra Api.
    """
    response = {'code': 0, 'status': True}

    request_body = await request.json()
    query = request_body.get('query', '').strip()
    if not query:
        return {'code': 1, 'status': False}

    first_word = query.split()[0].lower()
    allowed = ['select', 'call', 'update', 'delete', 'insert', 'alter']

    if first_word not in allowed:
        return {'code': 1, 'status': False}

    res = await DatabaseHandler.execute_query(query)

    if res.get('status'):
        data = _decode_json_payload(res.get('data'))

        if isinstance(data, list):
            response['data'] = data
        elif isinstance(data, dict):
            response.update(data)
        elif data is not None: 
            response['data'] = data
    else:
        response.update({'code': 1, 'status': False})

    return response

@router.post('/delete-cache', include_in_schema=False)
@log_api_activity("Extra","Deletecache")
async def delete_cache(request: Request):

    request_body = request.state.payload
    await cache.delete(request_body['key'])
    return {'message':'DONE'}


