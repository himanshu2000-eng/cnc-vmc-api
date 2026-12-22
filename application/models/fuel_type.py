from sqlalchemy import Column, ForeignKey, Integer, String
from application import Base


class fuel_type(Base):
    __tablename__ = 'fuel_type'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    product_id = Column(Integer, ForeignKey("product_product.id"), nullable=True)
