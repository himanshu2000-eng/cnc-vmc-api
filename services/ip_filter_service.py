from functools import wraps
from fastapi import Request, HTTPException
from config import allowed_ips  # Assuming allowed_ips is a list of allowed IPs in config.py

def require_allowed_ip(func):
    """
        A decorator to restrict access to the API based on allowed IP addresses.

        This decorator checks the client's IP address against a list of allowed IPs 
        defined in the `allowed_ips` configuration (in `config.py`). If the IP address 
        is not in the list, a 403 Forbidden error is raised.

        If the `allowed_ips` list is empty or not defined, the API is considered public 
        and access is granted to all IP addresses.

        Additionally, the decorator supports scenarios where the API is behind a reverse 
        proxy by checking the `X-Forwarded-For` header, which may contain the original 
        client IP address.

        Arguments:
        f -- The function to be decorated, typically a Flask route handler.

        Returns:
        A wrapped function that applies IP-based access control.
        
        Raises:
        403 Forbidden error if the client's IP is not in the allowed_ips list, unless 
        the API is public (when allowed_ips is empty or not defined).
        
        Author: Vishal Kapuriya (vishal@keypress.co.in)
        Created On: 14th November 2024
        Last modified by: Vishal Kapuriya
        Last Modified on: 14th November 2024
        
    """
    @wraps(func)
    async def wrapper(*args, **kwargs):
        request: Request = kwargs.get("request")

        if request is None:
            for arg in args:
                if isinstance(arg, Request):
                    request = arg
                    break

        if request is None:
            raise RuntimeError("Request object not found")

        # Public access
        if not allowed_ips:
            return await func(*args, **kwargs)

        ip_address = request.client.host

        # Reverse proxy support
        forwarded_for = request.headers.get("X-Forwarded-For")
        if forwarded_for:
            ip_address = forwarded_for.split(",")[0].strip()

        if ip_address not in allowed_ips:
            raise HTTPException(
                status_code=403,
                detail="Access Denied!"
            )

        return await func(*args, **kwargs)

    return wrapper
