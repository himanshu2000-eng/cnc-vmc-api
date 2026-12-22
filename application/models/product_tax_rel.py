from sqlalchemy import Column, ForeignKey, Integer

from application import Base

class product_tax_rel(Base):
    __tablename__ = 'product_tax_rel'

    id = Column(Integer, primary_key=True)
    product_id = Column(Integer, ForeignKey("product_product.id", ondelete="CASCADE"), nullable=True)
    tax_id = Column(Integer, ForeignKey("account_tax.id", ondelete="CASCADE"), nullable=True)
