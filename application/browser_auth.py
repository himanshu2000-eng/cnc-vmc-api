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


def signed_in(request: Request, response: Response, token: str) -> dict:
    # Browser image requests cannot send the Angular auth-token header.
    response.set_cookie(ATTACHMENT_COOKIE, token, path=ATTACHMENT_PATH, httponly=True,
                        secure=request.url.scheme == "https", samesite="strict")
    return {"login_token": token}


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
    result = await authenticate_user({
        "email": encrypt_data(body.email.strip()), "password": encrypt_data(body.password.get_secret_value()),
        "type": "admin", "turnstile_token": body.turnstile_token,
    })
    if not result.get("status") or str(result.get("type")).lower() != "admin" or not result.get("id"):
        raise HTTPException(401, "Check your administrator email and password.")
    if result.get("login_token"):
        return signed_in(request, response, result["login_token"])
    now = monotonic()
    while challenges and next(iter(challenges.values())).expires <= now:
        challenges.popitem(last=False)
    if len(challenges) >= 2048:
        raise HTTPException(429, "Too many pending sign-ins.")
    key = secrets.token_urlsafe(32)
    challenges[key] = Challenge(result["id"], False, "", monotonic() + 300)
    return {"challenge": key, "activate": False, "qr_code": None, "user_id": result["id"]}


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
