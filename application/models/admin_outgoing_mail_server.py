from sqlalchemy import Column, Integer, String
from application import Base
import datetime
import json
from services.db_service import DatabaseHandler

class OutgoingMailServer(Base):
    __tablename__ = 'outgoing_mail_server'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=False)
    sequence = Column(Integer, nullable=True)
    

    def fetch_smtp_details(self):
        """
        Get SMTP details by calling the superclass method.
        """
        res = DatabaseHandler.execute_query("CALL public.get_outgoing_mail_server_parameters(%s)", params=[json.dumps({})])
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
    

    def get_email_header_footer_data(self):
        """
        Retrieve email header and footer data.

        Returns:
            dict: Dictionary with company info to be included in the email header and footer.
        
        """
        res = DatabaseHandler.execute_query("CALL public.get_email_context(%s)", params=[json.dumps({})])
        res = res['data']
        # img_src = "https://www.thenordicbank.com/assets/img/logo_white.png"
        current_year = datetime.datetime.now().year
        company_info = {
            'img_src' : res['logo_url'],
            'company_name': res['name'],
            'tagline': res['tagline'],
            'contact_email': res['email'],
            'current_year': current_year
        }
        return company_info

