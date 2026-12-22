from sqlalchemy import Column, String, Integer
from application import Base

class account_move_state(Base):
    __tablename__ = 'account_move_state'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    code = Column(String, nullable=True)


AccountMoveState = account_move_state
