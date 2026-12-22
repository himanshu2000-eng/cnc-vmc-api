from sqlalchemy import Column, String, Integer
from application import Base

class account_move_type(Base):
    __tablename__ = 'account_move_type'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    code = Column(String, nullable=True)


AccountMoveType = account_move_type
