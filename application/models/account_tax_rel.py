from sqlalchemy import Column, ForeignKey, Index, Integer
from application import Base


class account_tax_rel(Base):
    __tablename__ = 'account_tax_rel'
    __table_args__ = (
        Index('idx_account_tax_rel_move_line_id', 'move_line_id'),
        Index('idx_account_tax_rel_subscription_line_id', 'subscription_line_id'),
    )

    id = Column(Integer, primary_key=True)
    tax_id = Column(Integer, ForeignKey("account_tax.id"), nullable=True)
    move_line_id = Column(Integer, ForeignKey("account_move_line.id", ondelete="CASCADE"), nullable=True)
    subscription_line_id = Column(Integer, ForeignKey("subscriptions_line.id", ondelete="CASCADE"), nullable=True)
