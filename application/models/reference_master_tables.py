"""Reference admin schema tables used by stock, branch and tax routines."""

from sqlalchemy import Column, Integer, String

from application import Base


class IndustryProductStockTransactionType(Base):
    __tablename__ = "industry_product_stock_transaction_type_master"

    id = Column(Integer, primary_key=True)
    code = Column(String(50), nullable=False)
    name = Column(String(100), nullable=False)
