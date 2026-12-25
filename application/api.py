import asyncio
import mimetypes
from contextlib import asynccontextmanager

from fastapi import FastAPI, HTTPException, Request, Response
from fastapi.middleware.cors import CORSMiddleware

from application.api_documentation import router as role_docs_router
from application.browser_auth import ATTACHMENT_COOKIE
from application.browser_auth import router as browser_router
from application.models import (
    audit_logs,
    email_template,
    industry,
    industry_city_master,
    industry_country_master,
    industry_state_master,
    mobile_users,
    mobile_users_industry_rel,
    models,
    payment_type,
    product_product,
    settings,
    subscription_payment,
    subscriptions,
    subscriptions_line,
    user_role,
)
from config import (
    allow_credentials,
    allow_headers,
    allow_methods,
    allow_origins,
    db_url,
)
from services.attachment_service import (
    close_attachment_storage,
    init_attachment_storage,
)
from services.crypto_service import decrypt_data
from services.db_service import DatabaseHandler
from services.garbage_collector import register_cleanup
from services.redis_cache_managment import listen_audit_log_cache_invalidation


@asynccontextmanager
async def lifespan(app: FastAPI):
    await DatabaseHandler.init_pool()
    await init_attachment_storage()
    audit_notify_task = asyncio.create_task(listen_audit_log_cache_invalidation(db_url))
    try:
        yield
    finally:
        audit_notify_task.cancel()
        try:
            await audit_notify_task
        except asyncio.CancelledError:
            pass
        await close_attachment_storage()
        await DatabaseHandler.close_pool()


app = FastAPI(
    title="Nexora ERP Admin API",
    version="1.0.0",
    lifespan=lifespan,
    docs_url=None,
    redoc_url=None,
    openapi_url=None,
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=allow_origins,
    allow_credentials=allow_credentials,
    allow_methods=allow_methods,
    allow_headers=allow_headers,
)

register_cleanup(app)


@app.get("/")
async def home():
    return {"status": "running", "service": "Nexora ERP Admin API"}


@app.get("/health")
async def health() -> dict:
    return {"status": "ok", "service": "Nexora ERP Admin API"}


@app.get("/attachments/{file_path}", tags=["Attachments"])
async def serve_private_attachment(file_path: str, request: Request) -> Response:
    from services.attachment_service import storage

    token = request.headers.get("auth-token") or request.cookies.get(ATTACHMENT_COOKIE)
    if not token:
        raise HTTPException(401, "Sign in to view attachments.")
    try:
        value = decrypt_data(token)
    except ValueError:
        raise HTTPException(401, "Invalid session.") from None
    if not file_path or file_path in {".", ".."} or "\\" in file_path:
        raise HTTPException(400, "Invalid file name.")
    result = await DatabaseHandler.execute_query(
        """SELECT a.file_path FROM attachments a
           WHERE a.file_path = $1 AND EXISTS (
               SELECT 1 FROM login_token t JOIN mobile_users u ON u.id = t.mobile_users_id
               JOIN user_type kind ON kind.id = u.type_id
               WHERE t.token = $2 AND t.expired_at > (now() AT TIME ZONE 'UTC')
                 AND u.is_active AND LOWER(kind.name) = 'admin'
           )""",
        params=[file_path, value],
    )
    if not result.get("data"):
        raise HTTPException(404, "Attachment not found.")
    try:
        content = await storage.get_file(file_path)
    except FileNotFoundError:
        raise HTTPException(404, "Attachment not found.") from None
    media_type, _ = mimetypes.guess_type(file_path)
    headers = {"Cache-Control": "private, no-store", "X-Content-Type-Options": "nosniff",
               "Content-Security-Policy": "default-src 'none'; sandbox"}
    if media_type not in {"image/jpeg", "image/png", "image/webp", "image/gif", "application/pdf"}:
        headers["Content-Disposition"] = "attachment"
    return Response(content, media_type=media_type or "application/octet-stream", headers=headers)


# Router Registrations
app.include_router(browser_router)
app.include_router(role_docs_router)
app.include_router(industry_country_master.router)
app.include_router(industry_state_master.router)
app.include_router(industry_city_master.router)
app.include_router(mobile_users.router)
app.include_router(user_role.router)
app.include_router(settings.router)
app.include_router(subscriptions.router)
app.include_router(subscriptions_line.router)
app.include_router(subscription_payment.router)
# Keep internal SQL, cache and reminder maintenance handlers off the browser API.
app.include_router(industry.router)
app.include_router(product_product.router)
app.include_router(mobile_users_industry_rel.router)
app.include_router(payment_type.router)
app.include_router(email_template.router)
app.include_router(audit_logs.router)
app.include_router(models.router)


# Platform billing and financial reporting.
from application.models import (
    account_account,
    account_move,
    account_move_fuel_invoice_type_master,
    account_move_line,
    account_move_payment_rel,
    account_payment,
    account_payment_term,
    account_tax,
    account_tax_type,
    account_type,
    balance_sheet,
    cash_flow_statement,
    city_master,
    cnc_shopfloor,
    country_master,
    day_book_report,
    fuel_company,
    fuel_units,
    general_ledger,
    industry_branch,
    industry_product_stock,
    ledger_types,
    manufacturing,
    product_category,
    profit_and_loss,
    rbac,
    sales_register_report,
    shift_templates,
    state_master,
    tax_statement,
    trial_balance,
    vat_ledger,
    vat_statement,
)

app.include_router(account_account.router)
app.include_router(account_type.router)
app.include_router(account_move.router)
app.include_router(account_move_line.router)
app.include_router(account_payment.router)
app.include_router(account_payment_term.router)
app.include_router(account_tax.router)
app.include_router(account_tax_type.router)
app.include_router(account_move_payment_rel.router)
app.include_router(balance_sheet.router)
app.include_router(profit_and_loss.router)
app.include_router(general_ledger.router)
app.include_router(trial_balance.router)
app.include_router(day_book_report.router)
app.include_router(account_move_fuel_invoice_type_master.router)
app.include_router(fuel_company.router)
app.include_router(country_master.router)
app.include_router(state_master.router)
app.include_router(city_master.router)
app.include_router(industry_branch.router)
app.include_router(product_category.router)
app.include_router(industry_product_stock.router)
app.include_router(fuel_units.router)
app.include_router(ledger_types.router)
app.include_router(vat_ledger.router)
app.include_router(vat_statement.router)
app.include_router(tax_statement.router)
app.include_router(cash_flow_statement.router)
app.include_router(sales_register_report.router)
app.include_router(shift_templates.router)
app.include_router(rbac.router)
app.include_router(cnc_shopfloor.router)
app.include_router(manufacturing.router)
