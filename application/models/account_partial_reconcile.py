from sqlalchemy import CheckConstraint, Column, DateTime, ForeignKey, Integer, Numeric, func, text
from application import Base


class account_partial_reconcile(Base):
    __tablename__ = 'account_partial_reconcile'

    id = Column(Integer, primary_key=True)
    debit_move_line_id = Column(Integer, ForeignKey("account_move_line.id", ondelete="CASCADE"), nullable=False, index=True)
    credit_move_line_id = Column(Integer, ForeignKey("account_move_line.id", ondelete="CASCADE"), nullable=False, index=True)
    full_reconcile_id = Column(Integer, ForeignKey("account_full_reconcile.id", ondelete="SET NULL"), nullable=True, index=True)
    amount = Column(Numeric(14, 2), nullable=False, default=0.0)
    created_at = Column(DateTime, server_default=text("(now() AT TIME ZONE 'UTC')"), nullable=True)
    updated_at = Column(DateTime, server_default=text("(now() AT TIME ZONE 'UTC')"), onupdate=text("(now() AT TIME ZONE 'UTC')"), nullable=True)

    __table_args__ = (
        CheckConstraint('debit_move_line_id != credit_move_line_id', name='chk_partial_reconcile_distinct_lines'),
        CheckConstraint('amount > 0', name='chk_partial_reconcile_amount_pos'),
    )


AccountPartialReconcile = account_partial_reconcile
