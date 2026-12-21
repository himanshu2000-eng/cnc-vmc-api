import gc
from fastapi import FastAPI, Request

def register_cleanup(app: FastAPI):
    """
    Registers a cleanup middleware.

    Author: Vishal Kapuriya (vishal@keypress.co.in)
    Created On: 11th March 2025
    Last modified by: Himanshu Gondaliya
    Last Modified on: 12th June 2026
    """

    @app.middleware("http")
    async def cleanup_middleware(request: Request, call_next):
        response = await call_next(request)

        # Clear request-specific state data if any
        if hasattr(request, "state"):
            request.state.__dict__.clear()


        # Force garbage collection
        gc.collect()

        return response