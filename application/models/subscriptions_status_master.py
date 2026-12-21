from sqlalchemy import Column, Integer, String
from application import Base


class subscriptions_status_master(Base):
    __tablename__ = 'subscriptions_status_master'

    id = Column(Integer, primary_key=True)
    name = Column(String)
