import re
from urllib.parse import unquote
from sqlalchemy.engine import URL
from sqlalchemy.engine.url import make_url


def parse_database_url(url_input):
    """
    Dynamically parses a database URL string or SQLAlchemy URL object into a dictionary:
    {
        'drivername': str,
        'user': str,
        'password': str,
        'host': str,
        'port': int,
        'database': str
    }
    Handles complex/secured passwords with special characters (@, #, $, %, :, /, ?, !, &, etc.)
    and works whether the input is a raw string, percent-encoded string, or SQLAlchemy URL object.
    """
    if isinstance(url_input, URL):
        return {
            "drivername": url_input.drivername or "postgresql",
            "user": url_input.username or "",
            "password": url_input.password or "",
            "host": url_input.host or "localhost",
            "port": url_input.port or 5432,
            "database": url_input.database or ""
        }

    url_str = str(url_input).strip()

    # 1. Check if url_str is ALREADY a valid percent-encoded URL (created by SQLAlchemy)
    # Standard URL has at most one '@' separating user:pass credentials from the host.
    if url_str.count("@") <= 1:
        try:
            u = make_url(url_str)
            if u.host and not any(c in u.host for c in ["@", ":", "/", "#", "?"]):
                return {
                    "drivername": u.drivername or "postgresql",
                    "user": u.username or "",
                    "password": u.password or "",
                    "host": u.host or "localhost",
                    "port": u.port or 5432,
                    "database": u.database or ""
                }
        except Exception:
            pass

    # 2. Extract @host:port/dbname from the end of the URL to handle unencoded special characters in password
    end_pattern = r'@(?P<host>[a-zA-Z0-9\.\-_]+|\[[a-fA-F0-9:]+\])(?::(?P<port>\d+))?\/(?P<database>[a-zA-Z0-9\.\-_]+)?(?:\?.*)?$'
    end_match = re.search(end_pattern, url_str)

    if end_match:
        host = end_match.group("host")
        port = int(end_match.group("port")) if end_match.group("port") else 5432
        database = end_match.group("database") or ""

        front = url_str[:end_match.start()]
        if "://" in front:
            driver, user_pass = front.split("://", 1)
        else:
            driver, user_pass = "postgresql", front

        if ":" in user_pass:
            user, password = user_pass.split(":", 1)
        else:
            user, password = user_pass, ""

        return {
            "drivername": driver,
            "user": user,
            "password": password,
            "host": host,
            "port": port,
            "database": database
        }

    # 3. Fallback to standard make_url
    try:
        u = make_url(url_str)
        return {
            "drivername": u.drivername or "postgresql",
            "user": u.username or "",
            "password": u.password or "",
            "host": u.host or "localhost",
            "port": u.port or 5432,
            "database": u.database or ""
        }
    except Exception:
        return {
            "drivername": "postgresql",
            "user": "",
            "password": url_str,
            "host": "localhost",
            "port": 5432,
            "database": ""
        }


def make_safe_url(url_input):
    """
    Converts any database URL input (raw string, percent-encoded string, or URL object)
    into a valid SQLAlchemy URL object that properly encodes credentials.
    """
    parsed = parse_database_url(url_input)
    # SQLAlchemy 2.1 defaults to psycopg 3. This project installs psycopg2-binary.
    driver = parsed["drivername"]
    if driver == "postgresql":
        driver = "postgresql+psycopg2"
    if isinstance(url_input, URL):
        return url_input.set(drivername=driver)
    return URL.create(
        drivername=driver,
        username=parsed["user"],
        password=parsed["password"],
        host=parsed["host"],
        port=parsed["port"],
        database=parsed["database"]
    )


def get_safe_url_string(url_input, for_config=False):
    """
    Returns a percent-encoded safe string representation of a database URL.
    If for_config is True, escapes '%' as '%%' for ConfigParser compatibility.
    """
    s = make_safe_url(url_input).render_as_string(hide_password=False)
    if for_config:
        s = s.replace("%", "%%")
    return s
