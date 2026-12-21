------------------------------------------------------------------------------------------
-- Station timezone helpers - SINGLE source of truth for UTC -> station-local display
-- / filtering. Business timestamps live in `timestamp without time zone` columns and
-- hold UTC wall-clock values; calendar-date comparisons must therefore convert the
-- UTC instant to the station timezone before taking ::DATE.
--
-- Timezone resolution order:
--   1. `app.station_timezone` GUC (e.g. SET app.station_timezone = 'America/New_York')
--   2. the connection/session TimeZone (server default), which also drives CURRENT_DATE
-- Default behaviour is therefore byte-identical to before this helper existed.
------------------------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.fs_station_timezone();
CREATE OR REPLACE FUNCTION public.fs_station_timezone()
RETURNS TEXT
LANGUAGE sql
STABLE
AS $BODY$
    SELECT COALESCE(
        NULLIF(BTRIM(current_setting('app.station_timezone', true)), ''),
        current_setting('TimeZone')
    );
$BODY$;

DROP FUNCTION IF EXISTS public.fs_local_timestamp(TIMESTAMP);
CREATE OR REPLACE FUNCTION public.fs_local_timestamp(p_utc_timestamp TIMESTAMP)
RETURNS TIMESTAMP
LANGUAGE sql
STABLE
AS $BODY$
    SELECT (p_utc_timestamp AT TIME ZONE 'UTC') AT TIME ZONE public.fs_station_timezone();
$BODY$;

-- NOTE: UTC audit-column defaults are declared on the SQLAlchemy models
-- (server_default=text("(now() AT TIME ZONE 'UTC')")) so the model -> DB sync
-- owns them. Do not ALTER defaults here or the next sync will revert them.
