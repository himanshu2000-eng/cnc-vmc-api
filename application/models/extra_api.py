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


@router.get('/run-invoice-reminder-cron', include_in_schema=False)
@require_allowed_ip
@log_api_activity("Extra", "RunInvoiceReminderCron")
async def run_invoice_reminder_cron(request: Request):
    """
        Input Handling:
            Accepts optional query parameters:
            - dry_run=true|1|yes : run the cron without sending mail or writing state.
            - timeout=<seconds>  : subprocess timeout, clamped between 30 and 3600 (default 900).

        Permission Validation:
            Internal staging/debug route. No user login; access is restricted to
            allowed IP addresses via @require_allowed_ip and the route is hidden
            from the OpenAPI schema.

        Execution:
            Runs application/cron_jobs/invoice_reminder_everyday.py with the same
            Python interpreter/venv as the API, from the API project root, using
            an async subprocess so the FastAPI event loop is never blocked.
            stdout and stderr are captured for the response.

        Response:
            Returns code, status, exit_code, duration_seconds, dry_run and the
            captured output tail so staging can verify a real cron execution.

        Purpose:
            Allows testing the daily invoice reminder cron immediately after a
            deployment without waiting for the Ubuntu crontab schedule.
    """
    response = {"code": 0, "status": True}

    cron_path = os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
        "cron_jobs",
        "invoice_reminder_everyday.py",
    )
    if not os.path.isfile(cron_path):
        return {
            "code": 1,
            "status": False,
            "message": f"Invoice reminder cron file not found: {cron_path}",
        }

    dry_run = str(request.query_params.get("dry_run", "")).strip().lower() in {
        "1", "true", "yes", "y", "on",
    }
    try:
        timeout_seconds = max(30, min(3600, int(request.query_params.get("timeout", "900"))))
    except (TypeError, ValueError):
        timeout_seconds = 900

    project_root = os.path.dirname(os.path.dirname(os.path.dirname(cron_path)))
    env = os.environ.copy()
    env["INVOICE_REMINDER_DRY_RUN"] = "1" if dry_run else "0"

    started = time.monotonic()
    subprocess_kwargs = {
        "cwd": project_root,
        "env": env,
        "stdout": asyncio.subprocess.PIPE,
        "stderr": asyncio.subprocess.STDOUT,
    }
    if os.name != "nt":
        subprocess_kwargs["start_new_session"] = True

    process = await asyncio.create_subprocess_exec(
        sys.executable,
        cron_path,
        **subprocess_kwargs,
    )

    try:
        output, _ = await asyncio.wait_for(process.communicate(), timeout=timeout_seconds)
    except asyncio.TimeoutError:
        try:
            if os.name != "nt":
                os.killpg(os.getpgid(process.pid), signal.SIGKILL)
            else:
                process.kill()
        except ProcessLookupError:
            pass
        await process.wait()
        return {
            "code": 1,
            "status": False,
            "message": f"Invoice reminder cron timed out after {timeout_seconds} seconds.",
            "dry_run": dry_run,
        }

    duration_seconds = round(time.monotonic() - started, 2)
    output_text = (output or b"").decode("utf-8", errors="replace")

    parsed_summary = None
    log_lines = []
    for raw_line in output_text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.startswith("SUMMARY_JSON:"):
            try:
                parsed_summary = json.loads(line[len("SUMMARY_JSON:"):])
            except ValueError:
                pass
            continue
        log_lines.append(line)

    if parsed_summary and isinstance(parsed_summary, dict):
        counts = parsed_summary.get("summary") or {}
        if process.returncode != 0:
            msg = "Invoice reminder cron failed."
        elif dry_run:
            msg = (
                f"Dry run complete: {counts.get('would_send', 0)} reminder(s) would send, "
                f"{counts.get('failed', 0)} failed."
            )
        else:
            msg = (
                f"Sent {counts.get('sent', 0)} reminder email(s), "
                f"{counts.get('failed', 0)} failed."
            )

        response.update({
            "message": msg,
            "exit_code": process.returncode,
            "duration_seconds": duration_seconds,
            "dry_run": dry_run,
            "summary": counts,
            "sent_to": parsed_summary.get("sent_to", []),
            "would_send_to": parsed_summary.get("would_send_to", []),
            "failed": parsed_summary.get("failed", []),
            "skipped": parsed_summary.get("skipped", []),
            "logs": log_lines[-100:],
        })
    else:
        response.update({
            "message": (
                "Invoice reminder cron completed successfully."
                if process.returncode == 0
                else "Invoice reminder cron failed."
            ),
            "exit_code": process.returncode,
            "duration_seconds": duration_seconds,
            "dry_run": dry_run,
            "logs": log_lines[-100:],
        })

    if process.returncode != 0:
        response.update({"code": 1, "status": False})
    return response
