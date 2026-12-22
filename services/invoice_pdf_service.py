"""
Deprecated: Invoice, Bill and Customer Ledger PDF logic has moved to
application.models.account_move.AccountMovePdfService as part of the
architecture consolidation (no business logic in services/).
This module re-exports AccountMovePdfService as InvoicePdfService for backwards compatibility.
"""
from application.models.account_move import AccountMovePdfService as InvoicePdfService

__all__ = ["InvoicePdfService"]
