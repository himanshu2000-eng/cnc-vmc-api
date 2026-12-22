import os
import logging
import datetime
import json
import ast
from functools import wraps
from typing import final

from fastapi import HTTPException, Request
from fastapi.responses import JSONResponse, Response

from config import logfolderpath
from services.crypto_service import decrypt_data


def _setup_logging(base_folder, file_name):
    log_directory = os.path.join(
        logfolderpath,
        base_folder,
        datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%d')
    )
    os.makedirs(log_directory, exist_ok=True)

    log_file_path = os.path.join(log_directory, f"{file_name}.log")

    logger = logging.getLogger(f"api_logger_{log_file_path}")
    logger.setLevel(logging.INFO)

    if not logger.handlers:
        file_handler = logging.FileHandler(log_file_path, mode='a')
        file_handler.setFormatter(logging.Formatter('%(message)s'))
        logger.addHandler(file_handler)

    return logger


def get_final_json(body, key):
    if isinstance(body, str):
        try:
            body = {"message": body}
        except (TypeError, ValueError):
            return {"error": "Internal Server Error"}

    if not isinstance(body, dict):
        return body

    if key in body and len(body) == 1:
        data = body[key]
        try:
            data = decrypt_data(data)
        except Exception:
            pass

        if key == "request":
            data = data.replace("true", "True").replace("false", "False").replace("null", "None")

        try:
            return json.loads(data)
        except Exception:
            try:
                return ast.literal_eval(data)
            except Exception:
                return data

    return body


@final
def log_api_activity(base_folder, file_name):
    """
    Decorator to log API request and response details in FastAPI.

    Usage:
        @app.post("/items")
        @log_api_activity("logs", "items")
        async def create_item(request: Request):
            ...

    NOTE: Route handler only needs `request: Request`.
          Access parsed body via `request.state.payload` inside the handler.
    """
    logger = _setup_logging(base_folder, file_name)

    def decorator(f):
        @wraps(f)
        async def decorated_function(*args, **kwargs):
            request = kwargs.get("request")
            if request is None:
                for arg in args:
                    if isinstance(arg, Request):
                        request = arg
                        break
            if request is None:
                raise RuntimeError("log_api_activity requires a Request parameter")

            # ── Timing ──────────────────────────────────────────────────────
            start_time = datetime.datetime.now(datetime.timezone.utc)
            timestamp  = start_time.strftime('%Y-%m-%d %H:%M:%S')

            # ── Request metadata ─────────────────────────────────────────────
            client_ip = request.client.host if request.client else "N/A"
            endpoint = request.scope.get("route")
            endpoint = getattr(endpoint, "path", request.url.path)
            method = request.method
            raw_body = await request.body()

            async def _receive():
                return {"type": "http.request", "body": raw_body, "more_body": False}

            request._receive = _receive

            # ── Parse request body ────────────────────────────────────────────
            try:
                content_type = request.headers.get("content-type", "")
                if "application/json" in content_type:
                    request_body = json.loads(raw_body) if raw_body else {}
                elif "application/x-www-form-urlencoded" in content_type or "multipart/form-data" in content_type:
                    form         = await request.form()
                    request_body = dict(form)
                else:
                    request_body = raw_body.decode("utf-8", errors="replace")
            except Exception:
                request_body = raw_body.decode("utf-8", errors="replace")

            # ── Form data ─────────────────────────────────────────────────────
            # ── Parse + decrypt payload, attach to request.state ─────────────
            payload = get_final_json(request_body, 'request')
            request.state.payload = payload   # <── handler reads from here

            try:
                # ── Call the actual route handler ─────────────────────────────
                response = await f(*args, **kwargs)

                # ── Normalise response ────────────────────────────────────────
                if isinstance(response, dict):
                    response = JSONResponse(content=response)
                elif isinstance(response, tuple):
                    if len(response) == 2:
                        body, status_code = response
                        response = JSONResponse(content=body, status_code=status_code)
                    elif len(response) == 3:
                        body, status_code, headers = response
                        response = JSONResponse(content=body, status_code=status_code, headers=headers)
                elif isinstance(response, str):
                    response = Response(content=response, media_type="text/plain")

                # ── Timing ────────────────────────────────────────────────────
                end_time      = datetime.datetime.now(datetime.timezone.utc)
                response_time = round((end_time - start_time).total_seconds() * 1000,2)

                # Never persist credentials, session tokens or document contents.
                logger.info(
                    "%s %s %s client=%s status=%s duration_ms=%s",
                    timestamp, method, endpoint, client_ip, response.status_code, response_time,
                )
                return response

            except HTTPException:
                raise
            except Exception:
                logger.error(
                    "An error occurred while processing the log request",
                    exc_info=True
                )
                return Response(
                    content="Internal Server Error",
                    status_code=500,
                    media_type="text/plain"
                )

        return decorated_function
    return decorator
