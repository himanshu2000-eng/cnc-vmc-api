from config import db_url, min_db_connections, max_db_connections, max_db_connections_lifetime # asyncpg format: postgresql://user:pass@host/db

import asyncpg
import json
import logging
import re

from contextlib import asynccontextmanager
from services.audit_context import get_audit_context
from services.redis_cache_managment import invalidate_audit_logs_cache

# Use uvicorn logger for async FastAPI apps
error_logger = logging.getLogger('uvicorn.error')
error_logger.propagate = True


class DatabaseHandler:

    _pool: asyncpg.Pool = None  # Shared connection pool (initialized once at startup)
    _loop = None

    @classmethod
    @asynccontextmanager
    async def acquire(cls):
        """Acquire a pooled asyncpg connection, initializing if needed on the current loop."""
        import asyncio
        if cls._pool is None or cls._loop != asyncio.get_running_loop():
            await cls.init_pool()
        async with cls._pool.acquire() as conn:
            yield conn

    @classmethod
    @asynccontextmanager
    async def transaction(cls):
        """
        Async context manager to execute multiple queries in a single database transaction.
        Acquires a connection from the pool, starts a transaction, and yields the connection.
        If an exception occurs or transaction fails, the transaction is automatically rolled back.
        """
        if cls._pool is None:
            raise RuntimeError("Connection pool not initialized. Call init_pool() at startup.")

        ctx = get_audit_context()
        async with cls._pool.acquire() as conn:
            async with conn.transaction():
                if ctx is not None:
                    await cls._apply_audit_session_config(conn, ctx)
                yield conn
        await invalidate_audit_logs_cache(ctx.industry_id if ctx else None)

    @classmethod
    def _is_read_only_query(cls, query_clean: str) -> bool:
        """Return True for pure read queries that never mutate audited tables."""
        return (
            query_clean.startswith("SELECT")
            or query_clean.startswith("WITH")
            or re.match(r"^CALL\s+(?:PUBLIC\.)?GET_", query_clean) is not None
        )

    @classmethod
    async def _apply_audit_session_config(cls, conn, ctx):
        """Apply transaction-local PostgreSQL settings for the audit trail trigger."""
        await conn.execute(
            """
            SELECT
                set_config('app.audit_user_id', $1, true),
                set_config('app.audit_user_name', $2, true),
                set_config('app.audit_user_email', $3, true),
                set_config('app.audit_panel', $4, true),
                set_config('app.audit_industry_id', $5, true),
                set_config('app.audit_ip', $6, true)
            """,
            str(ctx.user_id) if ctx.user_id is not None else "",
            ctx.user_name or "",
            ctx.user_email or "",
            ctx.panel_type or "",
            str(ctx.industry_id) if ctx.industry_id is not None else "",
            ctx.ip_address or "",
        )

    @classmethod
    async def init_pool(cls):
        """
        Initialize the asyncpg connection pool.

        Should be called once during FastAPI app startup via lifespan.
        Creates a pool with a minimum of 2 and maximum of 10 connections.
        Skips initialization if the pool already exists.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        """
        import asyncio
        from utils.db_utils import parse_database_url
        current_loop = asyncio.get_running_loop()
        if cls._pool is not None and cls._loop != current_loop:
            cls._pool = None

        if cls._pool is None:
            cls._loop = current_loop
            db_params = parse_database_url(db_url)
            cls._pool = await asyncpg.create_pool(
                user = db_params['user'],
                password = db_params['password'],
                host = db_params['host'],
                port = db_params['port'],
                database = db_params['database'],
                min_size = min_db_connections,   
                max_size = max_db_connections,
                max_inactive_connection_lifetime = max_db_connections_lifetime
            )

    @classmethod
    def execute_query_sync(cls, query, params=None, result='one'):
        """
        Synchronous wrapper to execute a query. Useful in legacy/synchronous code.
        """
        import asyncio
        coro = cls.execute_query(query, params, result)
        loop = cls._loop
        if loop and loop.is_running():
            return asyncio.run_coroutine_threadsafe(coro, loop).result()
        else:
            try:
                return asyncio.run(coro)
            except RuntimeError:
                new_loop = asyncio.new_event_loop()
                try:
                    return new_loop.run_until_complete(coro)
                finally:
                    new_loop.close()

    @classmethod
    async def close_pool(cls):
        """
        Gracefully close the asyncpg connection pool.

        Should be called during FastAPI app shutdown via lifespan
        to ensure all PostgreSQL connections are properly released.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        """
        if cls._pool:
            import asyncio
            try:
                current_loop = asyncio.get_running_loop()
            except RuntimeError:
                current_loop = None
            if cls._loop is not None and current_loop is not None and cls._loop is not current_loop:
                # Pool is bound to a previous (now closed) event loop; do not await
                # on a foreign/closed loop. Drop the reference so a fresh pool is created.
                cls._pool = None
                cls._loop = None
                return
            await cls._pool.close()
            cls._pool = None
            cls._loop = None

    @classmethod
    async def _execute_query(cls, conn, query, params=None, result='one'):
        """
        Internal method to execute a SQL query on an existing asyncpg connection.

        Handles SELECT and CALL (stored procedure) queries with flexible result
        fetching. Non-SELECT/CALL queries are executed without returning data.

        Args:
            conn (asyncpg.Connection): Active database connection from the pool.
            query (str): SQL query string. Use $1, $2, ... for parameters.
            params (list, optional): List of parameter values. Defaults to None.
            result (str, optional): Fetch mode — 'one' for single row, 'all' for all rows.

        Returns:
            dict: Response dictionary with keys:
                - 'code' (int): 0 for success, 1 for failure.
                - 'status' (bool): True if successful, False otherwise.
                - 'message' (str | None): Error message if failed, else None.
                - 'data' (dict | list | str | None): Query result data.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        """
        response = {"code": 0, "message": None, "status": True, "data": None}

        try:
            # Strip leading comments and normalize query for type detection
            query_clean = re.sub(r'^\s*(--.*|/\*[\s\S]*?\*/)', '', query).strip().upper()

            if query_clean.startswith("SELECT") or query_clean.startswith("WITH"):
                if result == 'all':
                    # Fetch all rows as a list of dicts
                    rows = await conn.fetch(query, *(params or []))
                    response['data'] = [dict(r) for r in rows]
                else:
                    # Fetch a single row as a dict
                    row = await conn.fetchrow(query, *(params or []))
                    response['data'] = dict(row) if row else None

                    # Unwrap single-key dict to match psycopg2 behaviour
                    if response['data'] and len(response['data']) == 1:
                        response['data'] = next(iter(response['data'].values()))

            elif query_clean.startswith("CALL"):
                # Stored procedures with INOUT params return a Record row in asyncpg
                row = await conn.fetchrow(query, *(params or []))
                response['data'] = dict(row) if row else None

                # Unwrap single-key dict
                if response['data'] and len(response['data']) == 1:
                    response['data'] = next(iter(response['data'].values()))

                # INOUT result comes back as a JSON string — parse it
                if isinstance(response['data'], str):
                    response['data'] = json.loads(response['data'])

            else:
                # INSERT, UPDATE, DELETE, DDL — no result expected
                await conn.execute(query, *(params or []))
                response['data'] = None

        except asyncpg.PostgresError as e:
            error_logger.error("Database error: %s", str(e))
            err_msg = str(e) or "Internal server error"
            response.update({"code": 1, "message": err_msg, "status": False})

        except Exception as e:
            error_logger.error("Unexpected error: %s", str(e))
            err_msg = str(e) or "Internal server error"
            response.update({"code": 1, "message": err_msg, "status": False})

        return response

    @classmethod
    async def execute_query(cls, query, params=None, result='one', conn=None):
        """
        Public interface to execute a SQL query with automatic connection management.

        Acquires a connection from the pool if none is provided, executes the query,
        and releases the connection back to the pool automatically.

        Args:
            query (str): SQL query string. Use $1, $2, ... for parameters.
            params (list, optional): List of parameter values. Defaults to None.
            result (str, optional): Fetch mode — 'one' for single row, 'all' for all rows.
            conn (asyncpg.Connection, optional): Reuse an existing connection. Defaults to None.

        Returns:
            dict: Response dictionary with keys:
                - 'code' (int): 0 for success, 1 for failure.
                - 'status' (bool): True if successful, False otherwise.
                - 'message' (str | None): Error message if failed, else None.
                - 'data' (dict | list | str | None): Query result data.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        """
        # Reuse provided connection (e.g. for transactions)
        if conn is not None:
            return await cls._execute_query(conn, query, params, result)
            

        # Pool must be initialized before executing any query
        if cls._pool is None:
            return {"code": 1, "status": False, "message": "Connection pool not initialized. Call init_pool() at startup."}

        ctx = get_audit_context()
        query_clean = re.sub(r'^\s*(--.*|/\*[\s\S]*?\*/)', '', query).strip().upper()
        is_read_only = cls._is_read_only_query(query_clean)
        needs_audit_tx = ctx is not None and not is_read_only

        # Acquire a connection from the pool, execute, then auto-release
        async with cls._pool.acquire() as conn:
            if needs_audit_tx:
                async with conn.transaction():
                    await cls._apply_audit_session_config(conn, ctx)
                    res = await cls._execute_query(conn, query, params, result)
            else:
                res = await cls._execute_query(conn, query, params, result)

        if not is_read_only and res.get("status"):
            data = res.get("data")
            sp_succeeded = not isinstance(data, dict) or data.get("status", True) is not False
            if sp_succeeded:
                await invalidate_audit_logs_cache(ctx.industry_id if ctx else None)
        return res

    @classmethod
    async def get_model_ids(cls, model_names):
        """
        Fetch database IDs for one or more model names via the get_model_ids stored procedure.

        Calls the PostgreSQL stored procedure 'get_model_ids' which accepts a JSON payload
        containing model name(s) and returns the corresponding integer ID(s).

        Args:
            model_names (str | list[str]): Single model name or list of model names to look up.

        Returns:
            int | list[int] | None: 
                - Single int if one model found.
                - List of ints if multiple models found.
                - None if no match or error occurred.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        """
        try:
            data = {"model": model_names}
            res = await cls.execute_query(
                'CALL get_model_ids($1)',
                params=[json.dumps(data or {})]
            )

            if res.get('data') is not None:
                d = res['data']
                # Result could be a dict with 'model_ids' key or a direct value
                if isinstance(d, dict):
                    return d.get('model_ids')
                return d

            error_logger.error("get_model_ids returned no data for: %s", model_names)
            return None

        except Exception as e:
            error_logger.error("get_model_ids failed for %s: %s", model_names, e)
            return None