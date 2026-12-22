from sqlalchemy import Column, Integer, String

from application import Base

class account_payment_state_master(Base):
    __tablename__ = 'account_payment_state_master'

    id = Column(Integer, primary_key=True)
    code = Column(String, nullable=True)
    name = Column(String, nullable=True)
