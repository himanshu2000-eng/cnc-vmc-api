from sqlalchemy import Column, DateTime, Integer, String, func, text
from application import Base


class account_full_reconcile(Base):
    __tablename__ = 'account_full_reconcile'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    created_at = Column(DateTime, server_default=text("(now() AT TIME ZONE 'UTC')"), nullable=True)
    updated_at = Column(DateTime, server_default=text("(now() AT TIME ZONE 'UTC')"), onupdate=text("(now() AT TIME ZONE 'UTC')"), nullable=True)


AccountFullReconcile = account_full_reconcile
