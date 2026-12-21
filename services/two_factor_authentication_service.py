import pyotp
import qrcode
import base64
from io import BytesIO
from config import TWO_FA_ISSUER_NAME

class AuthenticationService:
    """
    Service for handling Two-Factor Authentication (2FA) setup and verification.
    
    Author: Vishal Kapuriya (vishal@keypress.co.in)
    Created On: 18th November 2024
    Last Modified By: Vishal Kapuriya
    Last Modified On: 10th December 2024
    """

    @staticmethod
    def generate_secret_key():
        """
        Generates a random secret key for 2FA.

        This method uses pyotp's random_base32 function to generate a secure, random
        base32-encoded secret key. This secret key is used in the 2FA process for 
        generating time-based OTPs (One-Time Passwords).

        Returns:
            str: A randomly generated secret key in base32 format.
            
        Example:
            secret_key = AuthenticationService.generate_secret_key()
        """
        return pyotp.random_base32()

    @staticmethod
    def generate_qr_code(secret_key, account_name):
        """
        Generates a QR code for 2FA setup that can be scanned by an authenticator app.

        This method uses the secret key and account name to generate a provisioning URI
        which is then used to create a QR code. The generated QR code is encoded in base64 format
        for easy embedding or display.

        Args:
            secret_key (str): The secret key associated with the user's account.
            account_name (str): The user's account identifier (e.g., email address) to associate with 2FA.

        Returns:
            str: The base64-encoded QR code image that can be scanned by an authenticator app.

        Example:
            qr_code_base64 = AuthenticationService.generate_qr_code(secret_key, "user@example.com")
        """
        # Generate the TOTP URI using the issuer name from config
        totp_uri = pyotp.totp.TOTP(secret_key).provisioning_uri(
            name=account_name,
            issuer_name=TWO_FA_ISSUER_NAME
        )

        # Generate the QR code
        qr = qrcode.QRCode()
        qr.add_data(totp_uri)
        qr.make(fit=True)
        img = qr.make_image(fill_color="#094e90", back_color="white")

        # Convert the image to a base64 string
        buffered = BytesIO()
        img.save(buffered, format="PNG")
        qr_code_base64 = base64.b64encode(buffered.getvalue()).decode()

        return qr_code_base64

    @staticmethod
    def verify_otp(secret_key, otp):
        """
        Verifies the provided OTP against the stored secret key.

        This method uses the provided OTP (One-Time Password) and the secret key to verify
        if the OTP is valid according to the TOTP (Time-Based One-Time Password) algorithm.
        The OTP is checked against the time window for validity.

        Args:
            secret_key (str): The secret key used to generate OTPs for the user.
            otp (str): The OTP entered by the user.

        Returns:
            bool: True if the OTP is valid, False otherwise.

        Example:
            is_valid = AuthenticationService.verify_otp(secret_key, user_entered_otp)
        """
        totp = pyotp.TOTP(secret_key)
        return totp.verify(otp)
