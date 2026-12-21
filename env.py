from logging.config import fileConfig
from sqlalchemy import create_engine, pool
from alembic import context
from application import *
target_metadata = Base.metadata

# Import log path from conf.py
from config import dbupgradelog, db_url
from utils.db_utils import get_safe_url_string, make_safe_url
import logging
import time

# Set UTC as the timezone for logging
logging.Formatter.converter = time.gmtime

# this is the Alembic Config object, which provides access to the values within the .ini file in use.
config = context.config
config.set_main_option("sqlalchemy.url", get_safe_url_string(db_url, for_config=True))

# Interpret the config file for Python logging.
# This line sets up loggers basically.
if config.config_file_name is not None:
    fileConfig(config.config_file_name)


# Set up additional logging for UTC-based logs in db_upgrade_log
file_handler = logging.FileHandler(dbupgradelog)
file_handler.setLevel(logging.INFO)
file_handler.setFormatter(
    logging.Formatter("[%(asctime)s UTC] [%(levelname)s] [%(name)s] %(message)s", datefmt="%Y-%m-%d %H:%M:%S")
)

# Attach the handler to Alembic's logger
alembic_logger = logging.getLogger("alembic")
alembic_logger.addHandler(file_handler)


def run_migrations_offline() -> None:
    """Run migrations in 'offline' mode.

    This configures the context with just a URL
    and not an Engine, though an Engine is acceptable
    here as well.  By skipping the Engine creation
    we don't even need a DBAPI to be available.

    Calls to context.execute() here emit the given string to the
    script output.
    """
    url = config.get_main_option("sqlalchemy.url")
    context.configure(
        url=url,
        target_metadata=target_metadata,
        literal_binds=True,
        dialect_opts={"paramstyle": "named"},
    )

    with context.begin_transaction():
        context.run_migrations()

def run_migrations_online() -> None:
    """Run migrations in 'online' mode.

    In this scenario, we need to create an Engine and associate a connection with the context.
    """
    safe_url = make_safe_url(config.get_main_option("sqlalchemy.url"))
    connectable = create_engine(
        safe_url,
        poolclass=pool.NullPool,
    )

    with connectable.connect() as connection:
        context.configure(
            connection=connection, target_metadata=target_metadata
        )

        with context.begin_transaction():
            context.run_migrations()

if context.is_offline_mode():
    run_migrations_offline()
else:
    run_migrations_online()