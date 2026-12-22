-- ===========================================================================
-- General Ledger report indexes
-- ===========================================================================
-- Only indexes that are actually missing are created here (audited against
-- pg_indexes on the source database). Existing indexes:
--   account_move      : account_move_pkey(id), idx_account_move_industry_id(industry_id)
--   account_move_line : account_move_line_pkey(id), idx_account_move_line_move_id(move_id),
--                       ix_account_move_line_mobile_user_id(mobile_user_id)
--   account_account   : account_account_pkey(id)
--   account_payment   : account_payment_pkey(id), ix_account_payment_move_id(move_id)
--
-- The General Ledger queries in services/general_ledger_service.py always:
--   * restrict account_move by panel scope (industry_id IS NULL for the
--     admin panel / industry_id = ANY(...) for a client) AND by the
--     accounting-date window (move_date <= date_to, and move_date < date_from
--     for the opening balance),
--   * join account_move_line -> account_move on move_id and aggregate
--     debit/credit per account_id,
--   * drill into a single account_id for the transactions view.
--
-- Nothing here changes data or duplicates an existing index; every statement
-- is a no-op when the index is already present.
-- ===========================================================================

-- 1. Client scope: station + accounting date.  The pre-existing single-column
--    industry_id index cannot satisfy the move_date range predicate, so
--    the planner would fall back to a full scan of every move of the station.
CREATE INDEX IF NOT EXISTS idx_gl_account_move_station_date
    ON public.account_move USING btree (industry_id, move_date, id);

-- 2. Admin panel scope: moves with industry_id IS NULL are a small slice
--    of a multi-tenant table; a partial index keeps the admin ledger report
--    independent of the total move volume of all stations.
CREATE INDEX IF NOT EXISTS idx_gl_account_move_admin_date
    ON public.account_move USING btree (move_date, id)
    WHERE industry_id IS NULL;

-- 3. Covering index for the scoped-move -> journal-item join.  The existing
--    idx_account_move_line_move_id would require a heap fetch per row to read
--    account_id/debit/credit; the INCLUDE payload allows an index-only scan
--    for the aggregation that feeds the summary and the export.
CREATE INDEX IF NOT EXISTS idx_gl_account_move_line_move_cover
    ON public.account_move_line USING btree (move_id)
    INCLUDE (account_id, debit, credit, mobile_user_id);

-- 4. Per-account aggregation / drilldown (transactions endpoint and the
--    opening-balance branch both filter account_move_line by account_id).
CREATE INDEX IF NOT EXISTS idx_gl_account_move_line_account_move
    ON public.account_move_line USING btree (account_id, move_id)
    INCLUDE (debit, credit, mobile_user_id);
