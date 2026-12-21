import base64
import os
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.backends import default_backend
from cryptography.hazmat.primitives import padding
from config import encryption_key,ProjectConfig

import logging
error_logger = logging.getLogger('gunicorn.error')  # For error-level logs
# Ensure the logs propagate up to the root Gunicorn loggers
error_logger.propagate = True

def get_encryption_key(partner_encryption=None):
    """
        Retrieve and validate the encryption key.

        Checks if the encryption key is set in the configuration file.
        If the key is missing or invalid, raises a ValueError.

        Returns:
            bytes: The encryption key encoded as bytes.

        Raises:
            ValueError: If the encryption key is not set.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        Created On: 13th November 2024
        Last modified by: Vishal Kapuriya
        Last Modified on: 13th November 2024
        
    """
    if partner_encryption:
        if not ProjectConfig['partner_encryption_key']:
            raise ValueError("Partner Encryption key is not set. Please set a valid key in config.py.")
        return ProjectConfig['partner_encryption_key'].encode()
    
    if not encryption_key:
        raise ValueError("Encryption key is not set. Please set a valid key in config.py.")
    return encryption_key.encode()

def encrypt_data(data,partner_encryption=None):
    """
        Encrypts the provided data using AES encryption.

        Pads the input data to match AES block size, encrypts it using the
        AES algorithm in CBC mode, and encodes the result in base64 for safe storage.

        Args:
            data (str): The plaintext data to be encrypted.

        Returns:
            str: The base64-encoded encrypted data.

        Raises:
            ValueError: If encryption fails due to an invalid key or padding error.
            Exception: If an unexpected error occurs during encryption.

        Author: Vishal Kapuriya (vishal@keypress.co.in)
        Created On: 13th November 2024
        Last modified by: Vishal Kapuriya
        Last Modified on: 5th December 2024

    """
        
    try:
        key = get_encryption_key(partner_encryption)
        
        # Generate a random 16-byte IV
        iv = os.urandom(16)  # Random IV

        padder = padding.PKCS7(128).padder()
        padded_data = padder.update(data.encode()) + padder.finalize()

        cipher = Cipher(algorithms.AES(key), modes.CBC(iv), backend=default_backend())
        encryptor = cipher.encryptor()
        encrypted_data = encryptor.update(padded_data) + encryptor.finalize()

        # Prepend IV to encrypted data (for later extraction)
        encrypted_data_with_iv = iv + encrypted_data

        # Return base64-encoded encrypted data (including IV)
        return base64.b64encode(encrypted_data_with_iv).decode('utf-8')
    except ValueError as e:
        error_logger.error("Encryption failed: %s", str(e))
        raise
    except Exception as e:
        error_logger.error("Unexpected error during encryption.")
        raise

def decrypt_data(encrypted_data,partner_decryption=None):
    """
        Decrypts the provided encrypted data using AES decryption.

        Decodes the input data from base64, decrypts it using the AES algorithm
        in CBC mode, and removes padding to retrieve the original plaintext.

        Args:
            encrypted_data (str): The base64-encoded encrypted data.

        Returns:
            str: The decrypted plaintext data.

        Raises:
            ValueError: If decryption fails due to an invalid key or padding error.
            Exception: If an unexpected error occurs during decryption.
        
        Author: Vishal Kapuriya (vishal@keypress.co.in)
        Created On: 13th November 2024
        Last modified by: Vishal Kapuriya
        Last Modified on: 5th December 2024

    """
        
    try:
        key = get_encryption_key(partner_decryption)

        # Decode the base64-encoded encrypted data
        encrypted_data_bytes = base64.b64decode(encrypted_data)

        # Extract the IV (first 16 bytes)
        iv = encrypted_data_bytes[:16]
        encrypted_data_bytes = encrypted_data_bytes[16:]

        cipher = Cipher(algorithms.AES(key), modes.CBC(iv), backend=default_backend())
        decryptor = cipher.decryptor()
        decrypted_padded_data = decryptor.update(encrypted_data_bytes) + decryptor.finalize()

        unpadder = padding.PKCS7(128).unpadder()
        decrypted_data = unpadder.update(decrypted_padded_data) + unpadder.finalize()

        return decrypted_data.decode('utf-8')
    except ValueError as e:
        error_logger.error("Decryption failed: %s", str(e))
        raise
    except Exception as e:
        error_logger.error("Unexpected error during decryption.")
        raise


def _get_integration_encryption_key() -> bytes:
    """Return the shared 32-byte integration AES key from config."""
    import config as app_config
    key = getattr(app_config, "INTEGRATION_ENCRYPTION_KEY", "") or ""
    if not key:
        raise ValueError("INTEGRATION_ENCRYPTION_KEY is not set in config.py.")
    return key.encode("utf-8")


def encrypt_integration_data(data: str) -> str:
    """Encrypt an integration payload/key using INTEGRATION_ENCRYPTION_KEY (AES-256-CBC)."""
    key = _get_integration_encryption_key()
    iv = os.urandom(16)
    padder = padding.PKCS7(128).padder()
    padded = padder.update(data.encode("utf-8")) + padder.finalize()
    cipher = Cipher(algorithms.AES(key), modes.CBC(iv), backend=default_backend())
    encryptor = cipher.encryptor()
    encrypted = encryptor.update(padded) + encryptor.finalize()
    return base64.b64encode(iv + encrypted).decode("utf-8")


def decrypt_integration_data(encrypted_data: str) -> str:
    """Decrypt an integration payload/key using INTEGRATION_ENCRYPTION_KEY (AES-256-CBC)."""
    key = _get_integration_encryption_key()
    raw = base64.b64decode(encrypted_data)
    if len(raw) < 17:
        raise ValueError("Invalid encrypted integration payload.")
    iv, payload = raw[:16], raw[16:]
    cipher = Cipher(algorithms.AES(key), modes.CBC(iv), backend=default_backend())
    decryptor = cipher.decryptor()
    padded = decryptor.update(payload) + decryptor.finalize()
    unpadder = padding.PKCS7(128).unpadder()
    return (unpadder.update(padded) + unpadder.finalize()).decode("utf-8")
