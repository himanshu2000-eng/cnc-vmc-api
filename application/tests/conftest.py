import os
import sys

os.environ["DATABASE_URL"] = os.getenv(
    "TEST_DATABASE_URL",
    "postgresql://industry_erp:industry_erp@localhost:5432/industry_erp_test",
)

BASE_DIR = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if BASE_DIR not in sys.path:
    sys.path.insert(0, BASE_DIR)

from sqlalchemy import create_engine, text  # noqa: E402
import config  # noqa: E402
from application import Base  # noqa: E402
from init_db import init_database  # noqa: E402
from utils.db_utils import make_safe_url  # noqa: E402


def reset_test_db():
    engine = create_engine(make_safe_url(config.db_url))
    Base.metadata.drop_all(bind=engine)
    init_database(config.db_url)


reset_test_db()
