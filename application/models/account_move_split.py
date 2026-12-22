from sqlalchemy import Column, DateTime, ForeignKey, Integer, Numeric
from application import Base


class account_move_split(Base):
    __tablename__ = 'account_move_split'

    id = Column(Integer, primary_key=True)
    original_move_id = Column(Integer, ForeignKey("account_move.id"), nullable=False)
    shift_id = Column(Integer, nullable=True)
    payment_history_id = Column(Integer, nullable=True)
    product_payment_history_id = Column(Integer, nullable=True)
    browser_id = Column(Integer, nullable=True)
    browser_payment_history_id = Column(Integer, nullable=True)
    split_amount = Column(Numeric, nullable=False)
    total_amount = Column(Numeric, nullable=False)
    number_of_splits = Column(Integer, nullable=False)
    base_sequence = Column(Integer, nullable=False)
    created_at = Column(DateTime(timezone=True), nullable=True)
    updated_at = Column(DateTime(timezone=True), nullable=True)
