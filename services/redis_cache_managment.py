import asyncio
import hashlib
import json
import logging
from typing import Optional

import asyncpg
import redis.asyncio as redis
from config import cache_redis_url, cache_default_timeout, redis_cache_records_limit
from utils.db_utils import parse_database_url

cache = redis.from_url(
    cache_redis_url,
    encoding="utf-8",
    decode_responses=True,
)

CACHE_DEFAULT_TIMEOUT = cache_default_timeout
CACHE_RECORDS_LIMIT = redis_cache_records_limit
AUDIT_LOGS_CACHE_PREFIX = "audit_logs_list_v3"

_logger = logging.getLogger("uvicorn.error")


def build_audit_logs_cache_key(industry_id: Optional[int], scope_params: dict) -> str:
    """Build a deterministic Redis key scoped by industry_id and query parameters."""
    ind_segment = f"ind_{industry_id}" if industry_id is not None else "ind_all"
    canonical = json.dumps(scope_params, sort_keys=True, separators=(",", ":"), default=str)
    digest = hashlib.sha256(canonical.encode("utf-8")).hexdigest()[:24]
    return f"{AUDIT_LOGS_CACHE_PREFIX}:{ind_segment}:{digest}"


async def get_cached_audit_logs(cache_key: str) -> Optional[dict]:
    """Fetch and deserialize a cached audit log response from Redis, returning None on miss/error."""
    if not cache_key:
        return None
    try:
        raw = await cache.get(cache_key)
        if not raw:
            return None
        parsed = json.loads(raw)
        return parsed if isinstance(parsed, dict) else None
    except Exception as exc:
        _logger.warning("Audit log Redis cache get failed for %s: %s", cache_key, exc)
        return None


async def set_cached_audit_logs(cache_key: str, data: dict, timeout: Optional[int] = None) -> None:
    """Store a serialized audit log response in Redis with an explicit TTL."""
    if not cache_key or not isinstance(data, dict):
        return
    try:
        ttl = timeout if timeout and timeout > 0 else CACHE_DEFAULT_TIMEOUT
        await cache.set(cache_key, json.dumps(data, default=str), ex=ttl)
    except Exception as exc:
        _logger.warning("Audit log Redis cache set failed for %s: %s", cache_key, exc)


async def _delete_keys_by_pattern(pattern: str) -> int:
    """Scan and delete Redis keys matching pattern in batches."""
    deleted = 0
    batch: list[str] = []
    async for key in cache.scan_iter(match=pattern, count=200):
        batch.append(key)
        if len(batch) >= 200:
            deleted += int(await cache.delete(*batch) or 0)
            batch.clear()
    if batch:
        deleted += int(await cache.delete(*batch) or 0)
    return deleted


async def invalidate_audit_logs_cache(industry_id: Optional[int] = None) -> int:
    """Delete cached audit log entries for the affected industry (and admin global views)."""
    try:
        if industry_id is not None:
            ind_id = int(industry_id)
            if ind_id > 0:
                deleted = await _delete_keys_by_pattern(f"{AUDIT_LOGS_CACHE_PREFIX}:ind_{ind_id}:*")
                deleted += await _delete_keys_by_pattern(f"{AUDIT_LOGS_CACHE_PREFIX}:ind_all:*")
                return deleted
        return await _delete_keys_by_pattern(f"{AUDIT_LOGS_CACHE_PREFIX}:*")
    except Exception as exc:
        _logger.warning("Audit log Redis cache invalidation failed (industry=%s): %s", industry_id, exc)
        return 0


async def listen_audit_log_cache_invalidation(db_url: str) -> None:
    """Listen to PostgreSQL 'audit_log_changed' notifications to evict audit cache after DB triggers commit."""
    loop = asyncio.get_running_loop()
    db_params = parse_database_url(db_url)

    def _handle_notify(_conn, _pid, _channel, payload: str) -> None:
        raw = (payload or "").strip().lower()
        target_fs: Optional[int] = int(raw) if raw.isdigit() and int(raw) > 0 else None
        loop.create_task(invalidate_audit_logs_cache(target_fs))

    while True:
        conn: Optional[asyncpg.Connection] = None
        try:
            conn = await asyncpg.connect(
                user=db_params["user"],
                password=db_params["password"],
                host=db_params["host"],
                port=db_params["port"],
                database=db_params["database"],
            )
            await conn.add_listener("audit_log_changed", _handle_notify)
            while not conn.is_closed():
                await asyncio.sleep(30)
        except asyncio.CancelledError:
            if conn and not conn.is_closed():
                try:
                    await conn.remove_listener("audit_log_changed", _handle_notify)
                    await conn.close()
                except Exception:
                    pass
            raise
        except Exception as exc:
            _logger.warning("Audit log PG NOTIFY listener reconnecting after error: %s", exc)
            if conn and not conn.is_closed():
                try:
                    await conn.close()
                except Exception:
                    pass
            await asyncio.sleep(5)
