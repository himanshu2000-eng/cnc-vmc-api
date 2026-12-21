import logging
from passlib.context import CryptContext
from config import  default_hash_rounds

error_logger = logging.getLogger('gunicorn.error')
error_logger.propagate = True


def get_crypt_context(rounds: int = default_hash_rounds):
    """
        Creates and returns a Passlib CryptContext instance for password hashing and verification.

        This function initializes a CryptContext configured with the PBKDF2-SHA512 hashing algorithm,
        along with optional support for plaintext passwords (used only for backward compatibility or migration).

        The hashing strength (number of iterations/rounds) is configurable via the default_hash_rounds.

        The context also supports automatic detection of deprecated hash formats and can signal when
        a stored password needs to be rehashed using updated security parameters.

        Arguments:
        rounds -- (int) Number of hashing iterations (default from default_hash_rounds)

        Returns:
        CryptContext -- Configured Passlib context instance for hashing and verification.

        Notes:
        - 'pbkdf2_sha512' is used as the primary secure hashing algorithm.
        - 'plaintext' is included only for temporary migration support.
        - 'deprecated="auto"' ensures outdated hashes are flagged for upgrade.

        Security Considerations:
        - Plaintext support should be removed once all passwords are migrated to hashed format.
        - Increasing rounds improves security but may impact performance.

        Author: Himanshu Gondaliya (himanshug@keypress.co.in)
        Created On: 13th April 2026
        Last modified by: Himanshu Gondaliya
        Last Modified on: 13th April 2026
    """
    return CryptContext(
        schemes=["pbkdf2_sha512", "plaintext"],
        deprecated="auto",
        pbkdf2_sha512__rounds=rounds
    )


def hash_password(password: str) -> str:
    """
        Generates a secure hash for the provided plaintext password.

        This function uses the configured CryptContext to hash the password
        using the PBKDF2-SHA512 algorithm with a defined number of iterations.

        Arguments:
        password -- (str) Plaintext password to be hashed.

        Returns:
        str -- Hashed password string (including algorithm, rounds, salt, and hash).

        Raises:
        Returns False if hashing fails due to unexpected errors.

        Security Notes:
        - The original password cannot be retrieved from the hash (one-way function).
        - Each hash includes a unique salt, ensuring identical passwords produce different hashes.

        Example Output Format:
        pbkdf2_sha512$25000$randomsalt$hashedvalue

        Author: Himanshu Gondaliya (himanshug@keypress.co.in)
        Created On: 13th April 2026
        Last modified by: Himanshu Gondaliya
        Last Modified on: 13th April 2026
    """
    try:
        pwd_context = get_crypt_context()
        return pwd_context.hash(password)
    except Exception as e:
        error_logger.error(f"Password hashing failed: {str(e)}")
        return False


def verify_password(password: str, stored_hash: str) -> bool:
    """
        Verifies a plaintext password against a stored password hash.

        This function checks whether the provided plaintext password matches
        the stored password (which may be hashed or plaintext in migration cases).

        It supports:
        - Secure hashed passwords (PBKDF2-SHA512)
        - Plaintext passwords (temporary migration support)

        Arguments:
        password -- (str) User-entered plaintext password.
        stored_hash -- (str) Password stored in the database.

        Returns:
        bool -- True if the password matches, False otherwise.

        Behavior:
        - Automatically detects the format of stored password.
        - Uses appropriate verification logic (hash comparison or direct match).
        - Does NOT update or modify the stored password.

        Security Notes:
        - This function does not perform rehashing; use `needs_update()` separately.
        - Plaintext support should be phased out after migration.

        Author: Himanshu Gondaliya (himanshug@keypress.co.in)
        Created On: 13th April 2026
        Last modified by: Himanshu Gondaliya
        Last Modified on: 13th April 2026
    """
    try:
        pwd_context = get_crypt_context()
        return pwd_context.verify(password, stored_hash)
    except Exception as e:
        error_logger.error(f"Password verification failed: {str(e)}")
        return False
