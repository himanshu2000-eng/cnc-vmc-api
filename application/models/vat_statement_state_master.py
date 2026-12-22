from sqlalchemy import Column, Integer, String
from application import Base

class vat_statement_state_master(Base):
    __tablename__ = 'vat_statement_state_master'

    id = Column(Integer, primary_key=True)
    code = Column(String)
    name = Column(String)
