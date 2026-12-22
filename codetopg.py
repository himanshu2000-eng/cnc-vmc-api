"""Apply the Nexora ERP model schema, stored procedures and baseline records.

Run with DATABASE_URL pointing at the intended PostgreSQL database. Existing
rows are preserved by SQLAlchemy create_all and insert-only baseline seeds.
"""
import argparse

from config import db_url
from init_db import init_database


def main() -> None:
    parser = argparse.ArgumentParser(description="Initialize the Nexora ERP database")
    parser.add_argument("--message", default="Nexora ERP schema", help="Migration description")
    args = parser.parse_args()
    print(f"Applying {args.message}")
    init_database(db_url)


if __name__ == "__main__":
    main()
