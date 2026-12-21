from sqlalchemy import Column, Integer, String, DateTime, ForeignKey
from application import Base

class login_token(Base):
    __tablename__ = 'login_token'

    id = Column(Integer, primary_key=True)
    token = Column(String, nullable=False, index=True, unique=True)
    expired_at = Column(DateTime, nullable=False)
    mobile_users_id = Column(Integer, ForeignKey('mobile_users.id'))