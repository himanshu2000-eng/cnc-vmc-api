from sqlalchemy import Boolean, Column, Integer, String
from application import Base


class tax_report_type(Base):
    __tablename__ = 'tax_report_type'

    id = Column(Integer, primary_key=True)
    code = Column(String, nullable=False)
    name = Column(String, nullable=False)
    is_active = Column(Boolean, nullable=True, default=True)


TaxReportType = tax_report_type
