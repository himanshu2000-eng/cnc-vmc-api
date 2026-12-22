from sqlalchemy import Boolean, Column, ForeignKey, Integer,String
from application import Base


class res_partner(Base):
    __tablename__ = 'res_partner'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    email = Column(String, nullable=True)
    website = Column(String, nullable=True)
    is_dealer = Column(Boolean, nullable=True, default=False)
    is_fuel_customer = Column(Boolean, nullable=True, default=False)
    is_fuel_company = Column(Boolean, nullable=True, default=False)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True)
