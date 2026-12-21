import asyncio
from contextlib import asynccontextmanager
from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware

from config import allow_origins, allow_credentials, allow_methods, allow_headers, db_url
from application.api_documentation import router as role_docs_router
from services.db_service import DatabaseHandler
from services.attachment_service import init_attachment_storage, close_attachment_storage
from services.garbage_collector import register_cleanup
from services.redis_cache_managment import listen_audit_log_cache_invalidation

from application.models import (
    industry_country_master,
    industry_state_master,
    industry_city_master,
    mobile_users,
    user_role,
    settings,
    subscriptions,
    subscriptions_line,
    subscription_payment,
    extra_api,
    industry,
    product_product,
    mobile_users_industry_rel,
    payment_type,
    email_template,
    audit_logs,
    models,
)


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
    title="Industry ERP Admin API",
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
    return {"status": "running", "service": "Industry ERP Admin API"}


# Router Registrations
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
app.include_router(extra_api.router)
app.include_router(industry.router)
app.include_router(product_product.router)
app.include_router(mobile_users_industry_rel.router)
app.include_router(payment_type.router)
app.include_router(email_template.router)
app.include_router(audit_logs.router)
app.include_router(models.router)

