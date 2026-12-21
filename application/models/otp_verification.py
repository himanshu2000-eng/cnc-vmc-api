from sqlalchemy import Column, Integer, String, DateTime, ForeignKey
from application import Base
class otp_verification(Base):
    __tablename__ = 'otp_verification'

    id = Column(Integer, primary_key=True)
    otp = Column(String, nullable=True)
    token = Column(String, nullable=True)
    generated_at = Column(DateTime, nullable=True)
    expired_at = Column(DateTime, nullable=True)
    resend_at = Column(DateTime, nullable=True)
    mobile_users_id = Column(Integer, ForeignKey('mobile_users.id'), index=True)