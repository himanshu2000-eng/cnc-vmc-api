from contextvars import ContextVar, Token
from dataclasses import dataclass
from typing import Optional
from fastapi import Request


@dataclass
class AuditContext:
    """Per-request audit context propagated to PostgreSQL session settings."""

    user_id: Optional[int] = None
    user_name: Optional[str] = None
    user_email: Optional[str] = None
    panel_type: str = "client"  # 'admin' | 'client'
    industry_id: Optional[int] = None
    ip_address: Optional[str] = None


_audit_ctx_var: ContextVar[Optional[AuditContext]] = ContextVar("industry_audit_ctx", default=None)


def set_audit_context(ctx: Optional[AuditContext]) -> Token:
    """Bind an AuditContext for the current async execution context."""
    return _audit_ctx_var.set(ctx)


def get_audit_context() -> Optional[AuditContext]:
    """Return the active AuditContext, if any."""
    return _audit_ctx_var.get()


def reset_audit_context(token: Token) -> None:
    """Restore the previous AuditContext using the token returned by set_audit_context."""
    _audit_ctx_var.reset(token)


def extract_client_ip(request: Optional[Request]) -> Optional[str]:
    """Extract the client IP address from FastAPI Request headers or socket peer."""
    if not request:
        return None
    forwarded = request.headers.get("X-Forwarded-For")
    if forwarded:
        return forwarded.split(",")[0].strip()[:64]
    real_ip = request.headers.get("X-Real-IP")
    if real_ip:
        return real_ip.strip()[:64]
    if request.client and request.client.host:
        return str(request.client.host)[:64]
    return None

