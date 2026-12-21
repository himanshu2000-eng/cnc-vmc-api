from sqlalchemy import Column, Integer, String 
from application import Base

class user_type(Base):
    __tablename__ = 'user_type'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=False)