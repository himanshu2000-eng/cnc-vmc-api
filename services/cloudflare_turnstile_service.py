import asyncio
import logging

import httpx


logger = logging.getLogger(__name__)
timeout = 10.0


async def verify_turnstile(token):
    """
        Verify Cloudflare Turnstile token received from client-side.

        Sends the provided Turnstile response token to Cloudflare's
        siteverify API endpoint using the secret key configured in the system.
        Validates whether the token is legitimate and returns the verification status.

        Args:
            token (str): Turnstile response token generated on the client side.

        Returns:
            bool: True if verification succeeds; False if it fails or times out.

        Author: Himanshu Gondaliya (himanshug@keypress.co.in)
        Created On: 24th April 2026
        Last modified by: Himanshu Gondaliya
        Last Modified on: 23th July 2026

    """

    from config import CLOUDFLARE_TURNSTILE_SECRET_KEY, CLOUDFLARE_TURNSTILE_URL

    if not CLOUDFLARE_TURNSTILE_SECRET_KEY:
        return True

    try:
        async with httpx.AsyncClient(timeout=timeout) as client:
            response = await asyncio.wait_for(
                client.post(
                    CLOUDFLARE_TURNSTILE_URL,
                    data={
                        "secret": CLOUDFLARE_TURNSTILE_SECRET_KEY,
                        "response": token
                    },
                ),
                timeout=timeout,
            )
        response.raise_for_status()
        result = response.json()
    except (asyncio.TimeoutError, httpx.TimeoutException):
        logger.warning(
            "Cloudflare Turnstile verification timed out after %.1f seconds",
            timeout,
        )
        return False
    except (httpx.HTTPError, ValueError) as exc:
        logger.warning("Cloudflare Turnstile verification failed: %s", exc)
        return False

    return isinstance(result, dict) and result.get("success") is True