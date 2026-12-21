from config import MailConfig
import datetime
import logging
import aiosmtplib

from email.mime.text import MIMEText
from email.mime.multipart import MIMEMultipart
from email.mime.application import MIMEApplication
import json
from jinja2 import Environment, FileSystemLoader, select_autoescape
from services.db_service import DatabaseHandler

from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent.parent

TEMPLATE_DIR = None

for path in BASE_DIR.rglob("templates"):
    if path.is_dir():
        TEMPLATE_DIR = path
        break

error_logger = logging.getLogger("uvicorn.error")
error_logger.propagate = True



class EmailHandler:

    # Template Loader
    _template_env = Environment(
        loader=FileSystemLoader(
            str(TEMPLATE_DIR)
        )
    )

    # @staticmethod
    async def fetch_smtp_details():
        """
        Get SMTP details by calling the superclass method.
        """
        data = {}
        res = await DatabaseHandler.execute_query("CALL public.get_outgoing_mail_server_parameters($1)", params=[json.dumps(data or {})])
        res = res['data'][0]
        return {
            'MAIL_SERVER': res['server'],
            'MAIL_PORT': res['port'],
            'MAIL_USE_TLS': res['use_tls'],
            'MAIL_USE_SSL': res['use_ssl'],
            'MAIL_USERNAME': res['username'],
            'MAIL_PASSWORD': res['password'],
            'MAIL_DEFAULT_SENDER': res['default_sender']
        }


    # @staticmethod
    async def get_email_header_footer_data():
        res = await DatabaseHandler.execute_query("CALL public.get_email_context($1)", params=[json.dumps({})])
        res = res['data']
        current_year = datetime.datetime.now().year
        company_info = {
            'img_src' : res['logo_url'],
            'company_name': res['name'],
            'tagline': res['tagline'],
            'contact_email': res['email'],
            'current_year': current_year
        }
        return company_info

    @classmethod
    async def send_email(
        cls,
        recipient_email,
        subject,
        content,
        template_name,
        reply_to=None,
        cc=None,
        bcc=None
    ):
        """
        Send email using SMTP.

        Returns:
        {
            "code": 0/1,
            "status": True/False,
            "message": str,
            "data": None
        }
        """

        response = {
            "code": 0,
            "status": True,
            "message": None,
            "data": None
        }

        try:

            # -----------------------------
            # Normalize recipients
            # -----------------------------
            if isinstance(recipient_email, str):
                recipient_email = [recipient_email]

            if not recipient_email:
                return {
                    "code": 1,
                    "status": False,
                    "message": "Recipient email required",
                    "data": None
                }

            # -----------------------------
            # Load Template
            # -----------------------------
            template = cls._template_env.get_template(
                f"email_templates/{template_name}"
            )

            header_footer_data = await cls.get_email_header_footer_data()

            email_data = {
                **header_footer_data,
                **(content or {})
            }

            html_content = template.render(**email_data)

            # -----------------------------
            # Create Message
            # -----------------------------
            msg = MIMEMultipart("alternative")

            msg["Subject"] = subject
            smtp_details = await cls.fetch_smtp_details()

            msg["From"] = smtp_details["MAIL_DEFAULT_SENDER"]
            msg["To"] = ", ".join(recipient_email)

            if reply_to:
                if isinstance(reply_to, list):
                    msg["Reply-To"] = ", ".join(reply_to)
                else:
                    msg["Reply-To"] = str(reply_to)

            if cc:
                if isinstance(cc, str):
                    cc = [cc]

                msg["Cc"] = ", ".join(cc)

            if bcc:
                if isinstance(bcc, str):
                    bcc = [bcc]

            msg.attach(
                MIMEText(html_content, "html")
            )

            # -----------------------------
            # Build Recipient List
            # -----------------------------
            all_recipients = list(recipient_email)

            if cc:
                all_recipients.extend(cc)

            if bcc:
                all_recipients.extend(bcc)

            # -----------------------------
            # Send Email
            # -----------------------------

            await aiosmtplib.send(
                msg,
                hostname=smtp_details["MAIL_SERVER"],
                port=smtp_details["MAIL_PORT"],
                username=smtp_details["MAIL_USERNAME"],
                password=smtp_details["MAIL_PASSWORD"],
                start_tls=smtp_details["MAIL_USE_TLS"],
                recipients=all_recipients
            )

            response["message"] = "Email sent successfully"

        except Exception as e:

            error_logger.error(
                "Email send failed: %s",
                str(e)
            )

            response.update({
                "code": 1,
                "status": False,
                "message": "Failed to send email"
            })

        return response

    @classmethod
    async def send_invoice_email_with_attachments(
        cls,
        recipient_email,
        subject: str,
        html_body: str,
        from_name: str = None,
        reply_to: str = None,
        cc=None,
        bcc=None,
        attachments: list = None,
        document_type: str = "invoice",
        document_pdf_attached: bool = True,
    ):
        """
        Sends an invoice, bill, or payment email via Admin SMTP with optional binary attachments (e.g. PDF).
        Each attachment is a dict or tuple: {'filename': str, 'content': bytes, 'mime_type': 'application/pdf'}
        """
        response = {"code": 0, "status": True, "message": None, "data": None}

        try:
            if isinstance(recipient_email, str):
                recipient_email = [r.strip() for r in recipient_email.split(",") if r.strip()]

            if not recipient_email:
                return {"code": 1, "status": False, "message": "Recipient email required", "data": None}

            smtp_details = await cls.fetch_smtp_details()
            default_sender = smtp_details["MAIL_DEFAULT_SENDER"]

            # Mixed multipart to support HTML body + binary attachments
            msg = MIMEMultipart("mixed")
            msg["Subject"] = subject

            if from_name:
                from email.header import Header
                msg["From"] = f"{Header(from_name, 'utf-8').encode()} <{default_sender}>"
            else:
                msg["From"] = default_sender

            msg["To"] = ", ".join(recipient_email)

            if reply_to:
                msg["Reply-To"] = str(reply_to).strip()

            if cc:
                if isinstance(cc, str):
                    cc = [c.strip() for c in cc.split(",") if c.strip()]
                msg["Cc"] = ", ".join(cc)

            if bcc:
                if isinstance(bcc, str):
                    bcc = [b.strip() for b in bcc.split(",") if b.strip()]

            # Attach HTML content
            msg.attach(MIMEText(html_body, "html", "utf-8"))

            # Attach files
            if attachments and isinstance(attachments, list):
                for att in attachments:
                    fname = att.get("filename") if isinstance(att, dict) else att[0]
                    content = att.get("content") if isinstance(att, dict) else att[1]
                    part = MIMEApplication(content, _subtype="pdf")
                    part.add_header("Content-Disposition", "attachment", filename=fname)
                    msg.attach(part)

            all_recipients = list(recipient_email)
            if cc:
                all_recipients.extend(cc)
            if bcc:
                all_recipients.extend(bcc)

            await aiosmtplib.send(
                msg,
                hostname=smtp_details["MAIL_SERVER"],
                port=smtp_details["MAIL_PORT"],
                username=smtp_details["MAIL_USERNAME"],
                password=smtp_details["MAIL_PASSWORD"],
                start_tls=smtp_details["MAIL_USE_TLS"],
                recipients=all_recipients,
            )

            if attachments and document_pdf_attached:
                attachment_label = {
                    "invoice": "invoice",
                    "bill": "bill",
                    "payment": "payment",
                }.get(str(document_type or "invoice").strip().lower(), "document")
                response["message"] = f"Email sent successfully with {attachment_label} attachment"
            elif attachments:
                response["message"] = "Email sent successfully with attachments"
            else:
                response["message"] = "Email sent successfully"

        except Exception as e:
            error_logger.error("Invoice email send failed: %s", str(e))
            response.update({"code": 1, "status": False, "message": f"Failed to send email: {str(e)}"})

        return response
