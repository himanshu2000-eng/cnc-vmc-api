import os
import logging
import datetime
import json
import ast
from functools import wraps
from typing import final

from fastapi import Request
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
            request_headers = dict(request.headers)
            client_ip       = request.headers.get("X-Real-IP") or (
                               request.client.host if request.client else "N/A")
            user_agent      = request.headers.get("User-Agent", "N/A")
            source_origin   = request.headers.get("Origin", "N/A")
            endpoint        = request.url.path
            method          = request.method
            url             = str(request.url)
            query_params    = dict(request.query_params)
            cookies         = dict(request.cookies)

            # ── Read body once, replay for handler ───────────────────────────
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
            try:
                form_data = dict(await request.form()) if (
                    "form" in request.headers.get("content-type", "")) else {}
            except Exception:
                form_data = {}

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

                # ── Parse response body ───────────────────────────────────────
                try:
                    resp_body_bytes   = response.body
                    resp_content_type = response.media_type or ""
                    if "application/json" in resp_content_type:
                        response_data = json.loads(resp_body_bytes)
                    else:
                        response_data = resp_body_bytes.decode("utf-8", errors="replace")
                except Exception:
                    response_data = "<unable to read response body>"

                response_json = get_final_json(response_data, 'response')
                status_code   = response.status_code

                # ── Build + write log entry ───────────────────────────────────
                log_entry = (
                    f"Time (UTC): {timestamp} UTC\n"
                    f"Client IP: {client_ip}\n"
                    f"User Agent: {user_agent}\n"
                    f"Endpoint: {endpoint}\n"
                    f"Method: {method}\n"
                    f"URL: {url}\n"
                    f"Query Parameters: {query_params}\n"
                    f"Form Data: {form_data}\n"
                    f"Cookies: {cookies}\n"
                    f"Source Origin: {source_origin}\n"
                    f"Request Headers: {request_headers}\n"
                    f"Request Body: {request_body}\n"
                    f"Response Time: {response_time} ms\n"
                    f"Response Status Code: {status_code}\n"
                    f"Response: {response_json}\n"
                    "\n----------------------------------------------------\n\n"
                ) 
                logger.info(log_entry)

                return response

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