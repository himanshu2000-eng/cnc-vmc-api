from fastapi import APIRouter
from sqlalchemy import Column, Integer, String
from application import Base

router = APIRouter()


class ledger_types(Base):
    __tablename__ = 'ledger_types'

    id = Column(Integer, primary_key=True)
    code = Column(String, nullable=True)
    name = Column(String, nullable=True)
