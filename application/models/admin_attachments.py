from sqlalchemy import Column, Integer, String, ForeignKey
from application import Base
from fastapi import APIRouter

router = APIRouter()

class Attachments(Base):
    __tablename__ = 'attachments'

    id = Column(Integer, primary_key=True)
    filename = Column(String(255), nullable=False)  # Original file name
    file_path = Column(String(255), nullable=False, unique=True)  # Unique file path
    file_size = Column(Integer, nullable=False)  # File size in bytes
    content_type = Column(String(50), nullable=False)  # MIME type
    file_extension = Column(String(10), nullable=False)  # File extension (e.g., .png)
    checksum = Column(String(64), nullable=True)
    res_model_id = Column(Integer, ForeignKey('models.id'), nullable=True)  # Foreign key to models table
    res_id = Column(Integer, nullable=True)  # Associated model ID
    move_id = Column(Integer, ForeignKey("account_move.id"), nullable=True)  # Foreign key to account_move table
    payment_id = Column(Integer, ForeignKey("account_payment.id"), nullable=True, index=True)  # Foreign key to account_payment table
    transaction_id = Column(Integer, nullable=True, index=True)  # Foreign key to fuel_shift_transaction table
    payment_history_id = Column(Integer, nullable=True, index=True)  # Foreign key to fuel_shift_payment_history table
    product_payment_history_id = Column(Integer, nullable=True, index=True)  # Foreign key to fuel_shift_product_sale_payment_history table
    browser_sale_id = Column(Integer, nullable=True, index=True)  # Foreign key to fuel_browser_sale table
    browser_payment_history_id = Column(Integer, nullable=True, index=True)  # Foreign key to fuel_browser_payment_history table



async def io_save_attachment(data):
    """
        Input Handling:
            Receives request payload containing:
                - base64_data (str): Base64 encoded file content
                - filename (str): Name of the file
                - content_type (str): MIME type of the file

        File Processing:
            Decodes and saves the file using `save_attachment`, which stores
            the file and generates a unique attachment ID.

        Response:
            Returns attachment_id if the file is saved successfully.
            Returns an error response if the file saving process fails.

        Purpose:
            Allows uploading and storing files (such as documents or images)
            in the system and returns a reference ID for further usage
            (e.g., linking with KYC, profiles, or records).
    """
    response = {'code': 0, 'status': True}
    from services.attachment_service import save_attachment
    attachment_id = await save_attachment(
        base64_file=data['base64_data'],
        filename=data['filename'],
        content_type=data['content_type']
    )
    if attachment_id:
        response['attachment_id'] = attachment_id
        return response
    return {'code': 1, 'status': False}


async def io_get_attachment(attachment_id: int):
    """
        Input Handling:
            Receives `attachment_id` as a path parameter to identify
            the requested file.

        File Retrieval:
            Fetches the attachment data using `get_attachment` based on
            the provided attachment_id.

        Response:
            Returns attachment details (such as file content or metadata)
            if the file is found.
            Returns an error response if the attachment does not exist
            or retrieval fails.

        Purpose:
            Provides access to stored files using their attachment ID,
            enabling file viewing or downloading for use in various
            modules (e.g., KYC documents, profile images, records).
    """
    response = {'code': 0, 'status': True}
    from services.attachment_service import get_attachment
    res = await get_attachment(attachment_id)
    if res:
        if isinstance(res, dict):
            response.update(res)
        return response
    return {'code': 1, 'status': False}
