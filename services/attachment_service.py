import asyncio
import base64
import hashlib
import logging
import os
import uuid
from datetime import datetime, timezone

import aioboto3
from botocore.config import Config as BotoCoreConfig
from werkzeug.utils import secure_filename

import config
from services.db_service import DatabaseHandler

STORAGE_TYPE = getattr(config, "STORAGE_TYPE", "local")
filestore_path = getattr(config, "filestore_path", "Attachments")
allowed_extensions = getattr(config, "allowed_extensions", [])
AWS_S3_BUCKET = getattr(config, "AWS_S3_BUCKET", "")
AWS_ACCESS_KEY = getattr(config, "AWS_ACCESS_KEY", "")
AWS_SECRET_KEY = getattr(config, "AWS_SECRET_KEY", "")
AWS_REGION = getattr(config, "AWS_REGION", "")
AWS_S3_ENDPOINT_URL = getattr(config, "AWS_S3_ENDPOINT_URL", "")
AWS_S3_MAX_POOL_CONNECTIONS = int(getattr(config, "AWS_S3_MAX_POOL_CONNECTIONS", 50) or 50)
R2_ACCOUNT_ID = getattr(config, "R2_ACCOUNT_ID", "")
R2_BUCKET = getattr(config, "R2_BUCKET", "")
R2_ACCESS_KEY_ID = getattr(config, "R2_ACCESS_KEY_ID", "")
R2_SECRET_ACCESS_KEY = getattr(config, "R2_SECRET_ACCESS_KEY", "")
R2_ENDPOINT_URL = getattr(config, "R2_ENDPOINT_URL", "")

error_logger = logging.getLogger("uvicorn.error")


class BaseStorage:
    """
        Abstract base class for storage implementations.

        Every method is a coroutine so callers never block the event loop while
        file contents are written to, read from, or removed from a backend.
    """
    async def initialize(self):
        """
            Prepare the storage backend for use.

            Called once during FastAPI startup (lifespan). Implementations that
            need no setup keep the default no-op behaviour.
        """
        return None

    async def close(self):
        """
            Release any resources held by the storage backend.

            Called once during FastAPI shutdown (lifespan).
        """
        return None

    async def save_file(self, file_content, filename):
        """
            Save a file to the storage system.

            Args:
                file_content (bytes): The content of the file to save.
                filename (str): The name of the file.

            Raises:
                NotImplementedError: If the method is not implemented in a subclass.
        """
        raise NotImplementedError

    async def get_file(self, file_path):
        """
            Retrieve a file from the storage system.

            Args:
                file_path (str): The path to the file.

            Returns:
                bytes: Raw file content.
        """
        raise NotImplementedError

    async def delete_file(self, file_path):
        """
            Delete a file from the storage system.

            Args:
                file_path (str): The path to the file to be deleted.
        """
        raise NotImplementedError


class LocalStorage(BaseStorage):
    """
        Local file system-based storage implementation.

        All blocking disk calls are executed in a worker thread via
        asyncio.to_thread so the event loop stays responsive even in local mode.
    """
    async def save_file(self, file_content, filename):
        await asyncio.to_thread(self._write_file, file_content, filename)
        return filename

    async def get_file(self, file_path):
        return await asyncio.to_thread(self._read_file, file_path)

    async def delete_file(self, file_path):
        await asyncio.to_thread(self._remove_file, file_path)

    @staticmethod
    def _write_file(file_content, filename):
        os.makedirs(filestore_path, exist_ok=True)
        full_path = os.path.join(filestore_path, filename)
        with open(full_path, "wb") as file:
            file.write(file_content)

    @staticmethod
    def _read_file(file_path):
        full_path = os.path.join(filestore_path, file_path)
        with open(full_path, "rb") as file:
            return file.read()

    @staticmethod
    def _remove_file(file_path):
        full_path = os.path.join(filestore_path, file_path)
        if os.path.exists(full_path):
            os.remove(full_path)


class S3Storage(BaseStorage):
    """
        AWS S3-based storage implementation.

        A single aioboto3 session and a single long-lived S3 client are created
        lazily (guarded by an asyncio.Lock) and reused for every request, so TLS
        keep-alive, connection pooling and credential caching are preserved.
        The client is created during FastAPI startup and closed during shutdown.
    """
    def __init__(self):
        self._session = aioboto3.Session()
        self._client_context = None
        self._client = None
        self._client_lock = None

    def _get_lock(self):
        if self._client_lock is None:
            self._client_lock = asyncio.Lock()
        return self._client_lock

    async def initialize(self):
        """Create the shared S3 client during application startup."""
        await self._get_client()

    async def close(self):
        """Close the shared S3 client during application shutdown."""
        async with self._get_lock():
            if self._client_context is not None:
                await self._client_context.__aexit__(None, None, None)
                self._client_context = None
                self._client = None

    async def _get_client(self):
        """Return the shared S3 client, creating it once on first use."""
        if self._client is not None:
            return self._client

        async with self._get_lock():
            if self._client is None:
                context = self._session.client(
                    "s3",
                    aws_access_key_id=AWS_ACCESS_KEY or None,
                    aws_secret_access_key=AWS_SECRET_KEY or None,
                    region_name=AWS_REGION or None,
                    endpoint_url=AWS_S3_ENDPOINT_URL or None,
                    config=BotoCoreConfig(max_pool_connections=AWS_S3_MAX_POOL_CONNECTIONS),
                )
                self._client = await context.__aenter__()
                self._client_context = context

        return self._client

    async def save_file(self, file_content, filename):
        """
            Save a file to AWS S3.
        """
        client = await self._get_client()
        await client.put_object(Bucket=AWS_S3_BUCKET, Key=filename, Body=file_content)
        return filename

    async def get_file(self, file_path):
        """
            Retrieve a file from AWS S3.
        """
        client = await self._get_client()
        obj = await client.get_object(Bucket=AWS_S3_BUCKET, Key=file_path)
        async with obj['Body'] as stream:
            file_content = await stream.read()
        return file_content

    async def delete_file(self, file_path):
        """
            Delete a file from AWS S3.
        """
        client = await self._get_client()
        await client.delete_object(Bucket=AWS_S3_BUCKET, Key=file_path)


class R2Storage(S3Storage):
    """Cloudflare R2-based storage implementation (S3-compatible API)."""

    def __init__(self):
        super().__init__()
        self._bucket = R2_BUCKET
        self._access_key = R2_ACCESS_KEY_ID
        self._secret_key = R2_SECRET_ACCESS_KEY
        self._region = "auto"
        self._endpoint_url = R2_ENDPOINT_URL or (
            f"https://{R2_ACCOUNT_ID}.r2.cloudflarestorage.com" if R2_ACCOUNT_ID else None
        )

    async def _get_client(self):
        if self._client is not None:
            return self._client

        async with self._get_lock():
            if self._client is None:
                context = self._session.client(
                    "s3",
                    aws_access_key_id=self._access_key or None,
                    aws_secret_access_key=self._secret_key or None,
                    region_name=self._region,
                    endpoint_url=self._endpoint_url,
                    config=BotoCoreConfig(max_pool_connections=AWS_S3_MAX_POOL_CONNECTIONS),
                )
                self._client = await context.__aenter__()
                self._client_context = context

        return self._client

    async def save_file(self, file_content, file_path):
        client = await self._get_client()
        await client.put_object(Bucket=self._bucket, Key=file_path, Body=file_content)
        return file_path

    async def get_file(self, file_path):
        client = await self._get_client()
        response = await client.get_object(Bucket=self._bucket, Key=file_path)
        return await response["Body"].read()

    async def delete_file(self, file_path):
        client = await self._get_client()
        await client.delete_object(Bucket=self._bucket, Key=file_path)


# Select storage type
if STORAGE_TYPE == "r2":
    storage = R2Storage()
elif STORAGE_TYPE == "s3":
    storage = S3Storage()
else:
    storage = LocalStorage()


async def init_attachment_storage():
    """
        Initialize the configured attachment storage backend.

        Called once from the FastAPI lifespan on application startup.
    """
    await storage.initialize()


async def close_attachment_storage():
    """
        Release the resources held by the attachment storage backend.

        Called once from the FastAPI lifespan on application shutdown.
    """
    await storage.close()


def _decode_base64(base64_file):
    """CPU-bound Base64 decoding, executed in a worker thread."""
    return base64.b64decode(base64_file)


def _encode_base64(file_content):
    """CPU-bound Base64 encoding, executed in a worker thread."""
    return base64.b64encode(file_content).decode("utf-8")


def _sha256_hex(file_content):
    """CPU-bound SHA256 digest of the file content, executed in a worker thread."""
    return hashlib.sha256(file_content).hexdigest()


def _checksum_file(file_path):
    """Compute the SHA256 checksum of a file stored on disk."""
    sha256 = hashlib.sha256()
    try:
        with open(file_path, "rb") as file:
            for chunk in iter(lambda: file.read(4096), b""):
                sha256.update(chunk)
        return sha256.hexdigest()
    except Exception as e:
        raise IOError(f"Failed to generate checksum for file {file_path}: {e}")


async def _delete_stored_file_best_effort(file_path):
    """Best-effort removal of a stored file so a failed DB write leaves no orphan."""
    if not file_path:
        return
    try:
        await storage.delete_file(file_path)
    except Exception as e:
        error_logger.error(f"Failed to delete stored file {file_path}: {e}")


def is_allowed_file(filename):
    """
        Check if the file extension is allowed based on the configuration.

        Args:
            filename (str): The name of the file.

        Returns:
            bool: True if the file extension is allowed, False otherwise.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        Created On: 6th December 2024
        Last modified by: Vishal Kapuriya
        Last Modified on: 6th December 2024
    """
    file_extension = filename.rsplit('.', 1)[-1].lower()
    if not allowed_extensions:
        return True
    return file_extension in allowed_extensions



async def generate_checksum(file_path):
    """
        Generate a checksum (SHA256 hash) for the given file.

        Args:
            file_path (str): The path of the file to generate the checksum for.

        Returns:
            str: The checksum of the file as a hexadecimal string.

        Raises:
            IOError: If an error occurs while reading the file.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        Created On: 6th December 2024
        Last modified by: Vishal Kapuriya
        Last Modified on: 8th December 2026
    """
    return await asyncio.to_thread(_checksum_file, file_path)


async def save_attachment(base64_file, filename, content_type, res_model_id=None, res_id=None):
    """
        Save an uploaded Base64-encoded file to the configured storage folder and create a corresponding
        record in the database.

        Args:
            base64_file (str): The Base64-encoded content of the file.
            filename (str): The original file name.
            content_type (str): The MIME type of the file.
            res_model_id (int): The ID of the model/entity the file is linked to (optional).
            res_id (int): The ID of the specific record in the linked model/entity (optional).

        Returns:
            int: The database ID of the saved attachment.

        Raises:
            ValueError: If the file type is invalid.
            Exception: For any other error during saving.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        Created On: 6th December 2024
        Last modified by: Vishal Kapuriya
        Last Modified on: 8th December 2026
    """
    if base64_file.startswith("data:"):
        base64_file = base64_file.split(",", 1)[1]

    file_content = await asyncio.to_thread(_decode_base64, base64_file)
    original_filename = secure_filename(filename)
    if not is_allowed_file(original_filename):
        raise ValueError("Invalid file type. File type not allowed.")

    timestamp = datetime.now(timezone.utc).strftime('%Y%m%d%H%M%S%f')
    unique_id = uuid.uuid4().hex
    unique_filename = f"{original_filename.rsplit('.', 1)[0]}_{timestamp}_{unique_id}.{original_filename.rsplit('.', 1)[-1].lower()}"

    file_path = await storage.save_file(file_content, unique_filename)
    file_size = len(file_content)
    checksum = await asyncio.to_thread(_sha256_hex, file_content)
    file_extension = original_filename.rsplit('.', 1)[-1].lower()

    try:
        async with DatabaseHandler.transaction() as conn:
            attachment_id = await conn.fetchval(
                """
                INSERT INTO public.attachments (
                    filename,
                    file_path,
                    file_size,
                    content_type,
                    file_extension,
                    res_model_id,
                    res_id,
                    checksum
                )
                VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
                RETURNING id
                """,
                original_filename,
                file_path,
                file_size,
                content_type,
                file_extension,
                res_model_id,
                res_id,
                checksum,
            )
    except Exception:
        # The file is already written; remove it so a failed DB write leaves no orphan.
        await _delete_stored_file_best_effort(file_path)
        raise

    return attachment_id


async def get_attachment(attachment_id):
    """
        Retrieve an attachment from the storage folder and return it as a Base64-encoded string.

        Args:
            attachment_id (int): The ID of the attachment to retrieve.

        Returns:
            dict: A dictionary containing the Base64-encoded file content, file name, and content type.

        Raises:
            FileNotFoundError: If the attachment or file is not found.
            ValueError: If the file integrity check fails.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        Created On: 6th December 2024
        Last modified by: Vishal Kapuriya
        Last Modified on: 8th December 2026
    """
    attachment_id = int(attachment_id)

    res = await DatabaseHandler.execute_query(
        """
        SELECT
            filename,
            content_type,
            file_size,
            checksum,
            file_path
        FROM public.attachments
        WHERE id = $1
        """,
        params=[attachment_id],
        result="one",
    )

    if not res.get("status"):
        raise RuntimeError(res.get("message") or f"Failed to fetch attachment with ID {attachment_id}.")

    attachment = res.get("data")
    if not attachment:
        raise FileNotFoundError(f"Attachment with ID {attachment_id} not found.")

    file_content = await storage.get_file(attachment["file_path"])

    # Validate checksum
    if await asyncio.to_thread(_sha256_hex, file_content) != attachment["checksum"]:
        raise ValueError("File integrity check failed.")

    return {
        "filename": attachment["filename"],
        "content_type": attachment["content_type"],
        "base64_content": await asyncio.to_thread(_encode_base64, file_content),
        "file_size": attachment["file_size"]
    }


async def delete_attachment(attachment_id):
    """
        Delete an attachment from the storage folder and database.

        Args:
            attachment_id (int): The ID of the attachment to delete.

        Returns:
            bool: True if the attachment was successfully deleted, False if not found.

        Raises:
            Exception: For unexpected errors.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        Created On: 6th December 2024
        Last modified by: Vishal Kapuriya
        Last Modified on: 8th December 2026
    """
    attachment_id = int(attachment_id)

    async with DatabaseHandler.transaction() as conn:
        row = await conn.fetchrow(
            """
            DELETE FROM public.attachments
            WHERE id = $1
            RETURNING file_path
            """,
            attachment_id,
        )

    if row is None:
        return False

    await storage.delete_file(row["file_path"])
    return True
