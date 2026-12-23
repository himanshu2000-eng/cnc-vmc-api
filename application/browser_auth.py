"""Browser adapter for the existing admin authentication and OTP services."""
import os
import secrets
from collections import OrderedDict
from dataclasses import dataclass
from datetime import UTC, datetime
from time import monotonic

from fastapi import (
    APIRouter,
    BackgroundTasks,
    Depends,
    HTTPException,
    Request,
    Response,
)
from pydantic import BaseModel, Field, SecretStr

from application.models.mobile_users import (
    authenticate_user,
    change_password,
    send_reset_link,
    verify_admin_factor,
)
from config import CLOUDFLARE_TURNSTILE_SECRET_KEY, ProjectConfig
from services.crypto_service import decrypt_data, encrypt_data
from services.db_service import DatabaseHandler

router = APIRouter(prefix="/browser-auth", tags=["Admin sign-in"])


@dataclass
class Challenge:
    user_id: int
    activate: bool
    email_token: str
    expires: float
    attempts: int = 0


challenges: OrderedDict[str, Challenge] = OrderedDict()
requests: OrderedDict[str, tuple[float, int]] = OrderedDict()


def limit_requests(request: Request) -> None:
    now = monotonic()
    key = request.client.host if request.client else "local"
    while requests and next(iter(requests.values()))[0] <= now:
        requests.popitem(last=False)
    expires, count = requests.get(key, (now + 60, 0))
    if count >= 20 or (key not in requests and len(requests) >= 8192):
        raise HTTPException(429, "Too many attempts. Try again in a minute.")
    requests[key] = expires, count + 1


class EmailInput(BaseModel):
    email: str = Field(min_length=3, max_length=254)
    turnstile_token: str = Field(default="", max_length=2048)


class LoginInput(EmailInput):
    password: SecretStr = Field(min_length=1, max_length=1024)


class FactorInput(BaseModel):
    challenge: str = Field(min_length=32, max_length=128)
    auth_otp: str = Field(pattern=r"^[0-9]{6}$")
    otp: str = Field(default="", pattern=r"^(|[0-9]{6})$")


class ResetInput(BaseModel):
    token: str = Field(min_length=1, max_length=512)
    password: SecretStr = Field(min_length=8, max_length=1024)
    turnstile_token: str = Field(default="", max_length=2048)


def require_captcha(token: str) -> None:
    if CLOUDFLARE_TURNSTILE_SECRET_KEY and not token:
        raise HTTPException(400, "Complete the verification challenge.")


@router.get("/config")
async def browser_config() -> dict:
    return {"site_key": os.getenv("TURNSTILE_SITE_KEY", "")}


ATTACHMENT_COOKIE = "nexora_attachment_session"
ATTACHMENT_PATH = "/api/attachments/"


def signed_in(
    request: Request,
    response: Response,
    token: str,
    extra: dict | None = None,
) -> dict:
    # Browser image requests cannot send the Angular auth-token header.
    response.set_cookie(ATTACHMENT_COOKIE, token, path=ATTACHMENT_PATH, httponly=True,
                        secure=request.url.scheme == "https", samesite="strict")
    payload = {"login_token": token}
    if extra:
        payload.update(extra)
    return payload


@router.post("/logout")
async def logout(request: Request, response: Response) -> dict:
    response.delete_cookie(ATTACHMENT_COOKIE, path=ATTACHMENT_PATH)
    token = request.headers.get("auth-token")
    if token:
        try:
            value = decrypt_data(token)
        except (ValueError, TypeError):
            return {"status": True}
        await DatabaseHandler.execute_query("DELETE FROM login_token WHERE token=$1", params=[value])
    return {"status": True}


@router.post("/login", dependencies=[Depends(limit_requests)])
async def browser_login(body: LoginInput, request: Request, response: Response) -> dict:
    require_captcha(body.turnstile_token)
    email = body.email.strip().lower()
    result = await authenticate_user({
        "email": encrypt_data(email), "password": encrypt_data(body.password.get_secret_value()),
        "turnstile_token": body.turnstile_token,
    })
    user_type = str(result.get("type") or "").strip().lower()
    if not result.get("status") or user_type not in {"admin", "client"} or not result.get("id"):
        raise HTTPException(401, "Check your email and password.")

    user_id = int(result["id"])
    role_name = str(result.get("role") or ("Super Admin" if user_type == "admin" else "User")).strip()
    industry_id: int | None = None
    display_name = email

    if result.get("login_token"):
        try:
            if result.get("name"):
                display_name = decrypt_data(result["name"])
        except Exception:
            display_name = email

        async with DatabaseHandler.acquire() as conn:
            row = await conn.fetchrow(
                """
                SELECT mu.industry_id, COALESCE(ur_rel.name, ur.name, '') AS role_name
                FROM mobile_users mu
                LEFT JOIN mobile_users_industry_rel rel
                  ON rel.mobile_user_id = mu.id AND rel.industry_id = mu.industry_id
                LEFT JOIN user_role ur_rel ON ur_rel.id = rel.user_role_id
                LEFT JOIN user_role ur ON ur.id = mu.user_role_id
                WHERE mu.id = $1
                """,
                user_id,
            )
            if row:
                industry_id = row["industry_id"]
                if row["role_name"]:
                    role_name = str(row["role_name"]).strip()

            if user_type == "client" and industry_id is None:
                rel_row = await conn.fetchrow(
                    """
                    SELECT rel.industry_id, COALESCE(ur.name, '') AS role_name
                    FROM mobile_users_industry_rel rel
                    LEFT JOIN user_role ur ON ur.id = rel.user_role_id
                    LEFT JOIN subscriptions s ON s.industry_id = rel.industry_id
                    LEFT JOIN subscriptions_status_master st ON st.id = s.status_id
                    WHERE rel.mobile_user_id = $1
                    ORDER BY
                        CASE WHEN LOWER(TRIM(COALESCE(st.name, ''))) IN ('active', 'live')
                                  AND s.end_date > CURRENT_DATE THEN 0 ELSE 1 END,
                        rel.id ASC
                    LIMIT 1
                    """,
                    user_id,
                )
                if rel_row:
                    industry_id = int(rel_row["industry_id"])
                    if rel_row["role_name"]:
                        role_name = str(rel_row["role_name"]).strip()
                    await conn.execute(
                        "UPDATE mobile_users SET industry_id = $1 WHERE id = $2",
                        industry_id,
                        user_id,
                    )

            if user_type == "client":
                sub_ok = (
                    await conn.fetchval(
                        """
                        SELECT 1
                        FROM subscriptions s
                        JOIN subscriptions_status_master st ON st.id = s.status_id
                        WHERE s.industry_id = $1
                          AND LOWER(TRIM(st.name)) IN ('active', 'live')
                          AND s.end_date > CURRENT_DATE
                        LIMIT 1
                        """,
                        industry_id,
                    )
                    if industry_id is not None
                    else None
                )
                if not sub_ok:
                    token_plain = decrypt_data(result["login_token"])
                    await conn.execute("DELETE FROM login_token WHERE token = $1", token_plain)
                    raise HTTPException(
                        403,
                        "No active subscription found for your industry. Contact your administrator.",
                    )

        return signed_in(
            request,
            response,
            result["login_token"],
            extra={
                "user_id": user_id,
                "user_type": user_type,
                "role_name": role_name,
                "industry_id": industry_id,
                "name": display_name,
                "email": email,
            },
        )

    now = monotonic()
    while challenges and next(iter(challenges.values())).expires <= now:
        challenges.popitem(last=False)
    if len(challenges) >= 2048:
        raise HTTPException(429, "Too many pending sign-ins.")
    key = secrets.token_urlsafe(32)
    challenges[key] = Challenge(user_id, False, "", monotonic() + 300)
    return {
        "challenge": key,
        "activate": False,
        "qr_code": None,
        "user_id": user_id,
        "user_type": user_type,
        "role_name": role_name,
    }


@router.post("/verify", dependencies=[Depends(limit_requests)])
async def browser_verify(body: FactorInput, request: Request, response: Response) -> dict:
    challenge = challenges.pop(body.challenge, None)
    if challenge is None or challenge.expires <= monotonic():
        raise HTTPException(401, "Sign in again to start a new challenge.")
    result = await verify_admin_factor({
        "user_id": challenge.user_id, "activate": challenge.activate,
        "token": challenge.email_token, "otp": body.otp, "auth_otp": body.auth_otp,
        "time": datetime.now(UTC).isoformat(),
    })
    if not result.get("login_token"):
        challenge.attempts += 1
        if challenge.attempts < 5:
            challenges[body.challenge] = challenge
        raise HTTPException(401, "Check the verification code or sign in again.")
    return signed_in(request, response, result["login_token"])


@router.post("/forgot", dependencies=[Depends(limit_requests)])
async def browser_forgot(body: EmailInput, background_tasks: BackgroundTasks) -> dict:
    require_captcha(body.turnstile_token)
    url = ProjectConfig["admin_web_url"].rstrip("/")
    if not url:
        raise HTTPException(503, "Set ADMIN_WEB_URL before sending reset emails.")
    await send_reset_link({
        "email": encrypt_data(body.email), "turnstile_token": body.turnstile_token,
        "url": url + "/reset-password?source=email",
    }, background_tasks)
    return {"status": True}


@router.post("/reset", dependencies=[Depends(limit_requests)])
async def browser_reset(body: ResetInput) -> dict:
    require_captcha(body.turnstile_token)
    password = encrypt_data(body.password.get_secret_value())
    return await change_password({
        "token": body.token, "password": password, "confirm_password": password,
        "turnstile_token": body.turnstile_token,
    })
