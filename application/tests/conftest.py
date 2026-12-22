import os
import sys

os.environ["DATABASE_URL"] = os.getenv(
    "TEST_DATABASE_URL",
    "postgresql://industry_erp:industry_erp@localhost:5432/industry_erp_test",
)

BASE_DIR = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if BASE_DIR not in sys.path:
    sys.path.insert(0, BASE_DIR)

from sqlalchemy import create_engine, text

import config
from init_db import init_database
from utils.db_utils import make_safe_url


def reset_test_db():
    engine = create_engine(make_safe_url(config.db_url))
    if not engine.url.database or not engine.url.database.endswith("_test"):
        raise RuntimeError("Integration tests require a dedicated database ending in _test")
    if engine.url.host not in {"localhost", "127.0.0.1", "::1"}:
        raise RuntimeError("Integration tests require a local database")
    from application import Base
    with engine.begin() as conn:
        # Drop only application tables together to resolve circular foreign keys.
        quote = engine.dialect.identifier_preparer.quote
        conn.execute(text("DROP VIEW IF EXISTS public.v_account_move_paid_totals, "
                          "public.v_account_payment_allocated_totals"))
        tables = [*Base.metadata.tables, "account_report_group"]
        conn.execute(text("DROP TABLE IF EXISTS " + ", ".join("public." + quote(t) for t in tables)))
    engine.dispose()
    init_database(config.db_url)


reset_test_db()
