-- =============================================================================
-- Immutable Audit Trail / Tracking History Infrastructure (FK -> public.models)
-- =============================================================================

CREATE TABLE IF NOT EXISTS public.models (
    id            SERIAL PRIMARY KEY,
    model_name    VARCHAR(255) NOT NULL UNIQUE,
    num_columns   INTEGER NOT NULL DEFAULT 0,
    num_rows      INTEGER NOT NULL DEFAULT 0,
    table_size_kb DOUBLE PRECISION NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS public.audit_logs (
    id               BIGSERIAL PRIMARY KEY,
    model_id         INTEGER NOT NULL REFERENCES public.models(id),
    record_id        BIGINT NOT NULL DEFAULT 0,
    record_label     VARCHAR(255) NULL,
    parent_model_id  INTEGER NULL REFERENCES public.models(id),
    parent_record_id BIGINT NULL,
    action           VARCHAR(20) NOT NULL,
    panel_type       VARCHAR(20) NOT NULL,
    industry_id  INTEGER NULL,
    actor_user_id    INTEGER NULL,
    actor_name       VARCHAR(255) NULL,
    actor_email      VARCHAR(255) NULL,
    changed_fields   JSONB NOT NULL DEFAULT '{}'::jsonb,
    ip_address       VARCHAR(64) NULL,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- =============================================================================
-- Idempotent Migration from legacy string columns (entity_type/table_name) to model_id FK
-- =============================================================================

DO $MIGRATE$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM information_schema.columns
        WHERE table_schema = 'public'
          AND table_name   = 'audit_logs'
          AND column_name  = 'entity_type'
    ) THEN
        -- Temporarily disable immutability trigger for one-time column backfill
        IF EXISTS (
            SELECT 1 FROM pg_trigger
            WHERE tgrelid = 'public.audit_logs'::regclass
              AND tgname = 'trg_audit_logs_immutable'
        ) THEN
            ALTER TABLE public.audit_logs DISABLE TRIGGER trg_audit_logs_immutable;
        END IF;

        ALTER TABLE public.audit_logs
            ADD COLUMN IF NOT EXISTS model_id        INTEGER NULL REFERENCES public.models(id),
            ADD COLUMN IF NOT EXISTS parent_model_id INTEGER NULL REFERENCES public.models(id);

        INSERT INTO public.models (model_name, num_columns, num_rows, table_size_kb)
        SELECT DISTINCT src.name, 0, 0, 0
        FROM (
            SELECT LOWER(TRIM(COALESCE(table_name, entity_type))) AS name FROM public.audit_logs
            UNION
            SELECT LOWER(TRIM(parent_entity_type)) AS name FROM public.audit_logs WHERE parent_entity_type IS NOT NULL
        ) src
        WHERE src.name IS NOT NULL AND src.name <> ''
        ON CONFLICT (model_name) DO NOTHING;

        UPDATE public.audit_logs al
        SET model_id = m.id
        FROM public.models m
        WHERE m.model_name = LOWER(TRIM(COALESCE(al.table_name, al.entity_type)))
          AND al.model_id IS NULL;

        IF EXISTS (
            SELECT 1
            FROM information_schema.columns
            WHERE table_schema = 'public'
              AND table_name   = 'audit_logs'
              AND column_name  = 'parent_entity_type'
        ) THEN
            UPDATE public.audit_logs al
            SET parent_model_id = pm.id
            FROM public.models pm
            WHERE pm.model_name = LOWER(TRIM(al.parent_entity_type))
              AND al.parent_entity_type IS NOT NULL
              AND al.parent_model_id IS NULL;
        END IF;

        IF EXISTS (
            SELECT 1 FROM pg_trigger
            WHERE tgrelid = 'public.audit_logs'::regclass
              AND tgname = 'trg_audit_logs_immutable'
        ) THEN
            ALTER TABLE public.audit_logs ENABLE TRIGGER trg_audit_logs_immutable;
        END IF;

        DROP INDEX IF EXISTS public.idx_audit_logs_entity_record;
        DROP INDEX IF EXISTS public.idx_audit_logs_parent_record;
        DROP INDEX IF EXISTS public.idx_audit_logs_panel_ind_entity;

        ALTER TABLE public.audit_logs
            DROP COLUMN IF EXISTS entity_type,
            DROP COLUMN IF EXISTS table_name,
            DROP COLUMN IF EXISTS parent_entity_type;

        IF NOT EXISTS (SELECT 1 FROM public.audit_logs WHERE model_id IS NULL) THEN
            ALTER TABLE public.audit_logs ALTER COLUMN model_id SET NOT NULL;
        END IF;
    END IF;
END;
$MIGRATE$;

CREATE INDEX IF NOT EXISTS idx_audit_logs_model_record
    ON public.audit_logs (model_id, record_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_audit_logs_parent_model_record
    ON public.audit_logs (parent_model_id, parent_record_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_audit_logs_panel_ind
    ON public.audit_logs (panel_type, industry_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_audit_logs_panel_ind_model
    ON public.audit_logs (panel_type, industry_id, model_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_audit_logs_created_at
    ON public.audit_logs (created_at DESC);


-- =============================================================================
-- Immutability Trigger: Nobody (not even admins) can UPDATE or DELETE audit_logs
-- =============================================================================

CREATE OR REPLACE FUNCTION public.fn_block_audit_log_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $BODY$
BEGIN
    RAISE EXCEPTION 'Audit logs are immutable and cannot be modified or deleted.';
END;
$BODY$;

DROP TRIGGER IF EXISTS trg_audit_logs_immutable ON public.audit_logs;
CREATE TRIGGER trg_audit_logs_immutable
    BEFORE UPDATE OR DELETE ON public.audit_logs
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_block_audit_log_mutation();


-- =============================================================================
-- Helper: Get or register model_id in public.models
-- =============================================================================

CREATE OR REPLACE FUNCTION public.fn_get_or_create_audit_model_id(p_model_name TEXT)
RETURNS INTEGER
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_clean_name TEXT := LOWER(NULLIF(TRIM(COALESCE(p_model_name, '')), ''));
    v_model_id   INTEGER;
BEGIN
    IF v_clean_name IS NULL THEN
        RETURN NULL;
    END IF;

    SELECT id INTO v_model_id
    FROM public.models
    WHERE model_name = v_clean_name
    LIMIT 1;

    IF v_model_id IS NULL THEN
        INSERT INTO public.models (model_name, num_columns, num_rows, table_size_kb)
        VALUES (v_clean_name, 0, 0, 0)
        ON CONFLICT (model_name) DO UPDATE SET model_name = EXCLUDED.model_name
        RETURNING id INTO v_model_id;
    END IF;

    RETURN v_model_id;
END;
$BODY$;


-- =============================================================================
-- Helper: Resolve Parent Reference & Check If Parent Was Just Created
-- =============================================================================

CREATE OR REPLACE FUNCTION public.fn_resolve_audit_parent(
    p_table_name TEXT,
    p_row        JSONB
)
RETURNS TABLE(
    parent_entity_type  TEXT,
    parent_record_id    BIGINT,
    parent_just_created BOOLEAN,
    resolved_ind_id      INTEGER
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_parent_entity  TEXT := NULL;
    v_parent_id      BIGINT := NULL;
    v_ind_id          INTEGER := NULL;
    v_parent_created TIMESTAMPTZ := NULL;
BEGIN
    parent_just_created := FALSE;

    IF p_row IS NULL THEN
        RETURN NEXT;
        RETURN;
    END IF;

    BEGIN
        IF p_table_name = 'industry' THEN
            v_ind_id := NULLIF(p_row->>'id', '')::INTEGER;
        ELSE
            v_ind_id := NULLIF(p_row->>'industry_id', '')::INTEGER;
        END IF;
    EXCEPTION WHEN OTHERS THEN NULL;
    END;

    BEGIN
        IF p_table_name = 'subscriptions_line' THEN
            v_parent_entity := 'subscriptions';
            v_parent_id := COALESCE(
                NULLIF(p_row->>'subscription_id', '')::BIGINT,
                NULLIF(p_row->>'subscriptions_id', '')::BIGINT
            );
            IF v_parent_id IS NOT NULL THEN
                SELECT COALESCE(v_ind_id, s.industry_id), s.created_at
                INTO v_ind_id, v_parent_created
                FROM public.subscriptions s WHERE s.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name IN ('account_move_line', 'account_move_split', 'account_move_payment_rel') THEN
            v_parent_entity := 'account_move';
            v_parent_id := COALESCE(
                NULLIF(p_row->>'move_id', '')::BIGINT,
                NULLIF(p_row->>'account_move_id', '')::BIGINT,
                NULLIF(p_row->>'original_move_id', '')::BIGINT
            );
            IF v_parent_id IS NOT NULL THEN
                SELECT COALESCE(v_ind_id, m.industry_id), m.created_at
                INTO v_ind_id, v_parent_created
                FROM public.account_move m WHERE m.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name = 'fuel_shift' THEN
            v_parent_id := COALESCE(
                NULLIF(p_row->>'daily_operation_id', '')::BIGINT,
                NULLIF(p_row->>'operation_id', '')::BIGINT
            );
            IF v_parent_id IS NOT NULL THEN
                v_parent_entity := 'daily_operation';
                SELECT COALESCE(v_ind_id, op.industry_id), op.created_at
                INTO v_ind_id, v_parent_created
                FROM public.daily_operation op WHERE op.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name IN (
            'fuel_shift_nozzle', 'fuel_shift_nozzle_reading', 'fuel_shift_transaction',
            'fuel_shift_product_sale', 'fuel_shift_handover', 'fuel_shift_overview',
            'fuel_shift_customer', 'fuel_shift_payment_history', 'fuel_shift_payment_denomination',
            'fuel_shift_nozzle_settlement', 'fuel_shift_product_sale_payment_history',
            'filler_shift_rel', 'filler_shift_type_rel', 'fuelstation_nonrevenue'
        ) THEN
            v_parent_id := COALESCE(
                NULLIF(p_row->>'fuel_shift_id', '')::BIGINT,
                NULLIF(p_row->>'shift_id', '')::BIGINT
            );
            IF v_parent_id IS NOT NULL THEN
                v_parent_entity := 'fuel_shift';
                SELECT COALESCE(v_ind_id, fs.industry_id), fs.created_at
                INTO v_ind_id, v_parent_created
                FROM public.fuel_shift fs WHERE fs.id = v_parent_id LIMIT 1;
            ELSIF p_table_name = 'fuel_shift_handover' AND NULLIF(p_row->>'browser_id', '') IS NOT NULL THEN
                v_parent_entity := 'fuel_browser';
                v_parent_id := NULLIF(p_row->>'browser_id', '')::BIGINT;
                IF v_parent_id IS NOT NULL THEN
                    SELECT COALESCE(v_ind_id, fb.industry_id), fb.created_at
                    INTO v_ind_id, v_parent_created
                    FROM public.fuel_browser fb WHERE fb.id = v_parent_id LIMIT 1;
                END IF;
            END IF;

        ELSIF p_table_name = 'fuel_browser_loading' THEN
            v_parent_entity := 'fuel_browser';
            v_parent_id := NULLIF(p_row->>'browser_id', '')::BIGINT;
            IF v_parent_id IS NOT NULL THEN
                SELECT COALESCE(v_ind_id, fb.industry_id), fb.created_at
                INTO v_ind_id, v_parent_created
                FROM public.fuel_browser fb WHERE fb.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name IN (
            'fuel_browser_day', 'fuel_browser_sale', 'fuel_browser_sales',
            'fuel_browser_transfer'
        ) THEN
            v_parent_entity := 'fuel_browser';
            v_parent_id := COALESCE(
                NULLIF(p_row->>'fuel_browser_id', '')::BIGINT,
                NULLIF(p_row->>'browser_id', '')::BIGINT
            );
            IF v_parent_id IS NULL AND NULLIF(p_row->>'browser_day_id', '') IS NOT NULL THEN
                SELECT fbd.browser_id
                INTO v_parent_id
                FROM public.fuel_browser_day fbd
                WHERE fbd.id = NULLIF(p_row->>'browser_day_id', '')::BIGINT
                LIMIT 1;
            END IF;
            IF v_parent_id IS NOT NULL THEN
                SELECT COALESCE(v_ind_id, fb.industry_id), fb.created_at
                INTO v_ind_id, v_parent_created
                FROM public.fuel_browser fb WHERE fb.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name = 'fuel_browser_payment_history' THEN
            v_parent_entity := 'fuel_browser';
            SELECT (to_jsonb(fbs)->>'browser_id')::BIGINT
            INTO v_parent_id
            FROM public.fuel_browser_sale fbs
            WHERE fbs.id = NULLIF(p_row->>'browser_sale_id', '')::BIGINT
            LIMIT 1;
            IF v_parent_id IS NULL AND NULLIF(p_row->>'browser_sale_id', '') IS NOT NULL THEN
                SELECT fbd.browser_id
                INTO v_parent_id
                FROM public.fuel_browser_sale fbs
                JOIN public.fuel_browser_day fbd ON fbd.id = fbs.browser_day_id
                WHERE fbs.id = NULLIF(p_row->>'browser_sale_id', '')::BIGINT
                LIMIT 1;
            END IF;
            IF v_parent_id IS NOT NULL THEN
                SELECT COALESCE(v_ind_id, fb.industry_id), fb.created_at
                INTO v_ind_id, v_parent_created
                FROM public.fuel_browser fb WHERE fb.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name IN (
            'fuelstation_daily_price', 'fuelstation_dip_measurement',
            'industry_tank_density', 'fuelstation_nozzle_reading',
            'incoming_truck'
        ) THEN
            v_parent_entity := 'daily_operation';
            v_parent_id := COALESCE(
                NULLIF(p_row->>'operation_id', '')::BIGINT,
                NULLIF(p_row->>'daily_operation_id', '')::BIGINT
            );
            IF v_parent_id IS NOT NULL THEN
                SELECT COALESCE(v_ind_id, op.industry_id), op.created_at
                INTO v_ind_id, v_parent_created
                FROM public.daily_operation op WHERE op.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name = 'mobile_users_industry_rel' THEN
            v_parent_entity := 'mobile_users';
            v_parent_id := NULLIF(p_row->>'mobile_user_id', '')::BIGINT;
            IF v_parent_id IS NOT NULL THEN
                SELECT COALESCE(v_ind_id, mu.industry_id), mu.created_at
                INTO v_ind_id, v_parent_created
                FROM public.mobile_users mu WHERE mu.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name = 'customer_vehicle' THEN
            v_parent_entity := 'mobile_users';
            v_parent_id := NULLIF(p_row->>'customer_id', '')::BIGINT;
            IF v_parent_id IS NOT NULL THEN
                SELECT COALESCE(v_ind_id, mu.industry_id), mu.created_at
                INTO v_ind_id, v_parent_created
                FROM public.mobile_users mu WHERE mu.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name = 'fuel_company_machine' THEN
            v_parent_entity := 'fuel_company';
            v_parent_id := NULLIF(p_row->>'fuel_company_id', '')::BIGINT;
            IF v_parent_id IS NOT NULL THEN
                SELECT fc.created_at
                INTO v_parent_created
                FROM public.fuel_company fc WHERE fc.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name = 'dip_measurement' THEN
            v_parent_entity := 'fuel_tank';
            v_parent_id := NULLIF(p_row->>'fuel_tank_id', '')::BIGINT;
            IF v_parent_id IS NOT NULL THEN
                SELECT ft.created_at
                INTO v_parent_created
                FROM public.fuel_tank ft WHERE ft.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name = 'fuelstation_layout_boxes' THEN
            v_parent_entity := 'fuelstation_layout';
            v_parent_id := COALESCE(
                NULLIF(p_row->>'layout_id', '')::BIGINT,
                NULLIF(p_row->>'fuelstation_layout_id', '')::BIGINT
            );
            IF v_parent_id IS NOT NULL THEN
                SELECT COALESCE(v_ind_id, fl.industry_id), fl.created_at
                INTO v_ind_id, v_parent_created
                FROM public.fuelstation_layout fl WHERE fl.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name = 'machine_nozzle' THEN
            v_parent_entity := 'industry_machine_point';
            v_parent_id := COALESCE(
                NULLIF(p_row->>'industry_machine_point_id', '')::BIGINT,
                NULLIF(p_row->>'machine_point_id', '')::BIGINT
            );
            IF v_parent_id IS NOT NULL THEN
                SELECT COALESCE(v_ind_id, mp.industry_id), mp.created_at
                INTO v_ind_id, v_parent_created
                FROM public.industry_machine_point mp WHERE mp.id = v_parent_id LIMIT 1;
            END IF;

        ELSIF p_table_name = 'industry_shift_type' THEN
            v_parent_entity := 'industry';
            v_parent_id := NULLIF(p_row->>'industry_id', '')::BIGINT;
            IF v_parent_id IS NOT NULL THEN
                SELECT fs.created_at INTO v_parent_created
                FROM public.industry fs WHERE fs.id = v_parent_id LIMIT 1;
            END IF;
        END IF;
    EXCEPTION WHEN OTHERS THEN
        NULL;
    END;

    IF v_parent_id IS NULL THEN
        v_parent_entity := NULL;
    END IF;

    IF v_parent_created IS NOT NULL AND v_parent_created >= (NOW() - INTERVAL '10 seconds') THEN
        parent_just_created := TRUE;
    END IF;

    parent_entity_type := v_parent_entity;
    parent_record_id := v_parent_id;
    resolved_ind_id := v_ind_id;
    RETURN NEXT;
END;
$BODY$;


-- =============================================================================
-- Generic AFTER INSERT OR UPDATE OR DELETE Audit Trigger
-- =============================================================================

CREATE OR REPLACE FUNCTION public.fn_audit_trail_trigger()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_old               JSONB := '{}'::jsonb;
    v_new               JSONB := '{}'::jsonb;
    v_row               JSONB;
    v_changes           JSONB := '{}'::jsonb;
    v_key               TEXT;
    v_old_val           JSONB;
    v_new_val           JSONB;
    v_action            VARCHAR(20);
    v_record_id         BIGINT := 0;
    v_record_label      VARCHAR(255);
    v_parent_info       RECORD;
    v_model_id          INTEGER;
    v_parent_model_id   INTEGER;
    v_actor_id          INTEGER;
    v_actor_name        VARCHAR(255);
    v_actor_email       VARCHAR(255);
    v_panel_type        VARCHAR(20);
    v_ctx_ind_id         INTEGER;
    v_ind_id             INTEGER;
    v_ip                VARCHAR(64);
    v_skip_keys         TEXT[] := ARRAY[
        'updated_at', 'created_at', 'updated_by', 'created_by',
        'password', 'login_token', 'otp', 'cloakroom_api_key',
        'fcm_token', 'device_token'
    ];
BEGIN
    IF LOWER(COALESCE(current_setting('app.audit_skip', true), '')) = 'true' THEN
        IF TG_OP = 'DELETE' THEN
            RETURN OLD;
        END IF;
        RETURN NEW;
    END IF;

    IF TG_OP = 'INSERT' THEN
        v_action := 'CREATE';
        v_new := to_jsonb(NEW);
        v_row := v_new;
    ELSIF TG_OP = 'UPDATE' THEN
        v_action := 'UPDATE';
        v_old := to_jsonb(OLD);
        v_new := to_jsonb(NEW);
        v_row := v_new;
        FOR v_key, v_new_val IN SELECT key, value FROM jsonb_each(v_new)
        LOOP
            IF NOT (v_key = ANY(v_skip_keys)) THEN
                v_old_val := v_old -> v_key;
                IF v_old_val IS DISTINCT FROM v_new_val THEN
                    v_changes := v_changes || jsonb_build_object(
                        v_key,
                        jsonb_build_object('old', v_old_val, 'new', v_new_val)
                    );
                END IF;
            END IF;
        END LOOP;

        IF v_changes = '{}'::jsonb THEN
            RETURN NEW;
        END IF;
    ELSIF TG_OP = 'DELETE' THEN
        v_action := 'DELETE';
        v_old := to_jsonb(OLD);
        v_row := v_old;
    ELSE
        RETURN NULL;
    END IF;

    SELECT * INTO v_parent_info
    FROM public.fn_resolve_audit_parent(TG_TABLE_NAME, v_row);

    -- Skip auto-generated boilerplate setup rows when the parent record was just created,
    -- while always logging explicit user actions (e.g. mobile/web transactions, sales, handovers, trucks).
    IF v_action = 'CREATE'
       AND v_parent_info.parent_entity_type IS NOT NULL
       AND COALESCE(v_parent_info.parent_just_created, FALSE) = TRUE
       AND TG_TABLE_NAME IN (
           'subscriptions_line', 'account_move_line',
           'fuel_shift_nozzle', 'fuel_shift_nozzle_reading', 'fuel_shift_overview',
           'fuelstation_nozzle_reading', 'fuelstation_daily_price', 'fuelstation_dip_measurement',
           'fuelstation_layout_boxes', 'machine_nozzle', 'industry_shift_type',
           'filler_shift_rel', 'filler_shift_type_rel'
       ) THEN
        RETURN NEW;
    END IF;

    v_model_id := public.fn_get_or_create_audit_model_id(TG_TABLE_NAME);
    v_parent_model_id := public.fn_get_or_create_audit_model_id(v_parent_info.parent_entity_type);

    BEGIN
        v_record_id := COALESCE(NULLIF(v_row->>'id', '')::BIGINT, 0);
    EXCEPTION WHEN OTHERS THEN
        v_record_id := 0;
    END;

    v_record_label := LEFT(
        COALESCE(
            NULLIF(TRIM(COALESCE(v_row->>'name', '')), ''),
            NULLIF(TRIM(COALESCE(v_row->>'title', '')), ''),
            NULLIF(TRIM(COALESCE(v_row->>'shift_name', '')), ''),
            NULLIF(TRIM(COALESCE(v_row->>'number', '')), ''),
            NULLIF(TRIM(COALESCE(v_row->>'invoice_number', '')), ''),
            NULLIF(TRIM(COALESCE(v_row->>'vehicle_number', '')), ''),
            NULLIF(TRIM(COALESCE(v_row->>'email', '')), ''),
            NULLIF(TRIM(COALESCE(v_row->>'code', '')), '')
        ),
        255
    );

    -- Resolve descriptive label for child / relational / price / reading tables without a direct name column
    IF v_record_label IS NULL OR v_record_label = '' THEN
        BEGIN
            IF TG_TABLE_NAME IN ('subscriptions_line', 'account_move_line', 'fuelstation_daily_price', 'industry_product_stock', 'fuelstation_product', 'fuel_shift_product_sale')
               AND NULLIF(TRIM(COALESCE(v_row->>'product_id', '')), '') ~ '^[1-9][0-9]*$' THEN
                SELECT LEFT(name, 255) INTO v_record_label
                FROM public.product_product WHERE id = (v_row->>'product_id')::INTEGER LIMIT 1;
            ELSIF TG_TABLE_NAME IN ('fuelstation_dip_measurement', 'industry_tank_density')
               AND NULLIF(TRIM(COALESCE(v_row->>'industry_tank_id', v_row->>'tank_id', '')), '') ~ '^[1-9][0-9]*$' THEN
                SELECT LEFT(name, 255) INTO v_record_label
                FROM public.industry_tank WHERE id = COALESCE(NULLIF(v_row->>'industry_tank_id', ''), NULLIF(v_row->>'tank_id', ''))::INTEGER LIMIT 1;
            ELSIF TG_TABLE_NAME IN ('fuel_shift_nozzle_reading', 'fuel_shift_nozzle', 'fuelstation_nozzle_reading')
               AND NULLIF(TRIM(COALESCE(v_row->>'machine_nozzle_id', v_row->>'nozzle_id', '')), '') ~ '^[1-9][0-9]*$' THEN
                SELECT LEFT(name, 255) INTO v_record_label
                FROM public.machine_nozzle WHERE id = COALESCE(NULLIF(v_row->>'machine_nozzle_id', ''), NULLIF(v_row->>'nozzle_id', ''))::INTEGER LIMIT 1;
            ELSIF TG_TABLE_NAME = 'fuel_shift'
               AND NULLIF(TRIM(COALESCE(v_row->>'shift_type_id', '')), '') ~ '^[1-9][0-9]*$' THEN
                SELECT LEFT(name, 255) INTO v_record_label
                FROM public.fuel_shift_type WHERE id = (v_row->>'shift_type_id')::INTEGER LIMIT 1;
            ELSIF TG_TABLE_NAME = 'filler_shift_rel'
               AND NULLIF(TRIM(COALESCE(v_row->>'mobile_users_id', '')), '') ~ '^[1-9][0-9]*$' THEN
                SELECT LEFT(name, 255) INTO v_record_label
                FROM public.mobile_users WHERE id = (v_row->>'mobile_users_id')::INTEGER LIMIT 1;
            ELSIF TG_TABLE_NAME = 'fuelstation_nonrevenue' THEN
                SELECT LEFT(
                    NULLIF(
                        TRIM(BOTH ' ' FROM COALESCE(mn.name, '') || CASE WHEN mn.name IS NOT NULL AND tm.name IS NOT NULL THEN ' - ' ELSE '' END || COALESCE(tm.name, '')),
                        ''
                    ),
                    255
                ) INTO v_record_label
                FROM (SELECT 1) _dummy
                LEFT JOIN public.machine_nozzle mn ON mn.id = COALESCE(NULLIF(v_row->>'machine_nozzle_id', ''), NULLIF(v_row->>'nozzle_id', ''))::INTEGER
                LEFT JOIN public.fuel_shift_transaction_type_master tm ON tm.id = NULLIF(v_row->>'type_id', '')::INTEGER
                LIMIT 1;
            ELSIF TG_TABLE_NAME = 'fuel_shift_transaction' THEN
                SELECT LEFT(
                    COALESCE(mn.name, mu.name, '') || COALESCE(' (' || pp.name || ')', ''),
                    255
                ) INTO v_record_label
                FROM (SELECT 1) _dummy
                LEFT JOIN public.machine_nozzle mn ON mn.id = NULLIF(v_row->>'nozzle_id', '')::INTEGER
                LEFT JOIN public.product_product pp ON pp.id = NULLIF(v_row->>'fuel_type_id', '')::INTEGER
                LEFT JOIN public.mobile_users mu ON mu.id = NULLIF(v_row->>'filler_id', '')::INTEGER
                LIMIT 1;
            ELSIF TG_TABLE_NAME = 'fuel_shift_handover' THEN
                SELECT LEFT(COALESCE(mu_filler.name, mu_recv.name, ''), 255) INTO v_record_label
                FROM (SELECT 1) _dummy
                LEFT JOIN public.mobile_users mu_filler ON mu_filler.id = NULLIF(v_row->>'filler_id', '')::INTEGER
                LEFT JOIN public.mobile_users mu_recv ON mu_recv.id = NULLIF(v_row->>'mobile_user_id', '')::INTEGER
                LIMIT 1;
            ELSIF TG_TABLE_NAME = 'mobile_users_industry_rel' THEN
                SELECT LEFT(COALESCE(mu.name, '') || COALESCE(' - ' || fs.name, ''), 255) INTO v_record_label
                FROM public.mobile_users mu
                LEFT JOIN public.industry fs ON fs.id = NULLIF(v_row->>'industry_id', '')::INTEGER
                WHERE mu.id = NULLIF(v_row->>'mobile_user_id', '')::INTEGER
                LIMIT 1;
            END IF;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
    END IF;

    BEGIN
        v_actor_id := NULLIF(TRIM(COALESCE(current_setting('app.audit_user_id', true), '')), '')::INTEGER;
    EXCEPTION WHEN OTHERS THEN
        v_actor_id := NULL;
    END;

    v_actor_name  := NULLIF(TRIM(COALESCE(current_setting('app.audit_user_name', true), '')), '');
    v_actor_email := NULLIF(TRIM(COALESCE(current_setting('app.audit_user_email', true), '')), '');
    v_panel_type  := LOWER(NULLIF(TRIM(COALESCE(current_setting('app.audit_panel', true), '')), ''));
    v_ip          := NULLIF(TRIM(COALESCE(current_setting('app.audit_ip', true), '')), '');

    BEGIN
        v_ctx_ind_id := NULLIF(TRIM(COALESCE(current_setting('app.audit_industry_id', true), '')), '')::INTEGER;
    EXCEPTION WHEN OTHERS THEN
        v_ctx_ind_id := NULL;
    END;

    IF v_actor_id IS NOT NULL AND (v_actor_name IS NULL OR v_actor_email IS NULL) THEN
        BEGIN
            SELECT
                COALESCE(v_actor_name, NULLIF(TRIM(mu.name), '')),
                COALESCE(v_actor_email, NULLIF(TRIM(mu.email), ''))
            INTO v_actor_name, v_actor_email
            FROM public.mobile_users mu
            WHERE mu.id = v_actor_id
            LIMIT 1;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
    END IF;

    v_ind_id := COALESCE(v_parent_info.resolved_ind_id, v_ctx_ind_id);

    IF v_panel_type IS NULL OR v_panel_type NOT IN ('admin', 'client') THEN
        IF v_ind_id IS NOT NULL THEN
            v_panel_type := 'client';
        ELSE
            v_panel_type := 'admin';
        END IF;
    END IF;

    INSERT INTO public.audit_logs (
        model_id,
        record_id,
        record_label,
        parent_model_id,
        parent_record_id,
        action,
        panel_type,
        industry_id,
        actor_user_id,
        actor_name,
        actor_email,
        changed_fields,
        ip_address,
        created_at
    ) VALUES (
        v_model_id,
        v_record_id,
        v_record_label,
        v_parent_model_id,
        v_parent_info.parent_record_id,
        v_action,
        v_panel_type,
        v_ind_id,
        v_actor_id,
        v_actor_name,
        v_actor_email,
        v_changes,
        v_ip,
        NOW()
    );

    PERFORM pg_notify('audit_log_changed', COALESCE(v_ind_id::TEXT, 'all'));

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
EXCEPTION WHEN OTHERS THEN
    RAISE WARNING '[AUDIT_TRIGGER_ERROR] table=% op=% err=%', TG_TABLE_NAME, TG_OP, SQLERRM;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$BODY$;


-- =============================================================================
-- Attach Audit Trigger to All Business Tables Idempotently
-- =============================================================================

DO $ATTACH$
DECLARE
    v_tbl TEXT;
    v_excluded TEXT[] := ARRAY[
        'audit_logs',
        'api_logs',
        'login_token',
        'otp_verification',
        'alembic_version',
        'models',
        'industry_product_stock'
    ];
BEGIN
    FOREACH v_tbl IN ARRAY v_excluded
    LOOP
        IF EXISTS (
            SELECT 1 FROM information_schema.tables
            WHERE table_schema = 'public' AND table_name = v_tbl
        ) THEN
            EXECUTE format('DROP TRIGGER IF EXISTS trg_audit_trail ON public.%I;', v_tbl);
        END IF;
    END LOOP;

    FOR v_tbl IN
        SELECT table_name
        FROM information_schema.tables
        WHERE table_schema = 'public'
          AND table_type = 'BASE TABLE'
          AND NOT (table_name = ANY(v_excluded))
        ORDER BY table_name
    LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS trg_audit_trail ON public.%I;', v_tbl);
        EXECUTE format(
            'CREATE TRIGGER trg_audit_trail AFTER INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.fn_audit_trail_trigger();',
            v_tbl
        );
    END LOOP;
END;
$ATTACH$;


-- =============================================================================
-- Stored Procedure: Read Audit Logs (Joined with public.models)
-- =============================================================================

DROP PROCEDURE IF EXISTS public.get_audit_logs(JSON);
DROP PROCEDURE IF EXISTS public.get_audit_logs(JSONB);
CREATE OR REPLACE PROCEDURE public.get_audit_logs(
    INOUT result JSON DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result        JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_panel_type        TEXT := LOWER(NULLIF(TRIM(COALESCE(local_result->>'panel_type', '')), ''));
    v_industry_id   INTEGER := NULLIF(TRIM(COALESCE(local_result->>'industry_id', '')), '')::INTEGER;
    v_record_id         BIGINT := NULLIF(TRIM(COALESCE(local_result->>'record_id', '')), '')::BIGINT;
    v_parent_entity_type TEXT := LOWER(NULLIF(TRIM(COALESCE(local_result->>'parent_entity_type', '')), ''));
    v_parent_model_id   INTEGER := NULL;
    v_parent_record_id  BIGINT := NULLIF(TRIM(COALESCE(local_result->>'parent_record_id', '')), '')::BIGINT;
    v_shift_id          BIGINT := NULLIF(TRIM(COALESCE(local_result->>'shift_id', '')), '')::BIGINT;
    v_include_children  BOOLEAN := COALESCE((local_result->>'include_children')::BOOLEAN, TRUE);
    v_subtype           TEXT := LOWER(NULLIF(TRIM(COALESCE(local_result->>'subtype', '')), ''));
    v_action            TEXT := UPPER(NULLIF(TRIM(COALESCE(local_result->>'action', '')), ''));
    v_search            TEXT := NULLIF(TRIM(COALESCE(local_result->>'search', '')), '');
    v_start_date        DATE := NULLIF(TRIM(COALESCE(local_result->>'start_date', '')), '')::DATE;
    v_end_date          DATE := NULLIF(TRIM(COALESCE(local_result->>'end_date', '')), '')::DATE;
    v_entity_types      TEXT[];
    v_entity_model_ids  INTEGER[];
    v_page              INTEGER := GREATEST(COALESCE(NULLIF(TRIM(COALESCE(local_result->>'page', '')), '')::INTEGER, 1), 1);
    v_limit             INTEGER := LEAST(GREATEST(COALESCE(NULLIF(TRIM(COALESCE(local_result->>'limit', '')), '')::INTEGER, 25), 1), 100);
    v_offset            INTEGER := (v_page - 1) * v_limit;
    v_total_records     BIGINT := 0;
    v_total_pages       INTEGER := 0;
    v_records           JSONB := '[]'::JSONB;
BEGIN
    IF local_result::jsonb ? 'entity_types' AND jsonb_typeof(local_result->'entity_types') = 'array' THEN
        SELECT COALESCE(array_agg(LOWER(TRIM(val))), ARRAY[]::TEXT[])
        INTO v_entity_types
        FROM jsonb_array_elements_text(local_result->'entity_types') AS val
        WHERE TRIM(val) <> '';
    ELSIF NULLIF(TRIM(COALESCE(local_result->>'entity_type', '')), '') IS NOT NULL THEN
        v_entity_types := ARRAY[LOWER(TRIM(local_result->>'entity_type'))];
    END IF;

    IF v_entity_types IS NOT NULL AND array_length(v_entity_types, 1) IS NOT NULL THEN
        SELECT COALESCE(array_agg(id), ARRAY[]::INTEGER[])
        INTO v_entity_model_ids
        FROM public.models
        WHERE LOWER(model_name) = ANY(v_entity_types);
    ELSE
        v_entity_model_ids := NULL;
    END IF;

    IF v_parent_entity_type IS NOT NULL THEN
        SELECT COALESCE(
            (SELECT id FROM public.models WHERE LOWER(model_name) = v_parent_entity_type LIMIT 1),
            -1
        )
        INTO v_parent_model_id;
    END IF;

    SELECT COUNT(*)
    INTO v_total_records
    FROM public.audit_logs al
    JOIN public.models m ON m.id = al.model_id
    LEFT JOIN public.mobile_users mu ON mu.id = al.actor_user_id
    WHERE (v_panel_type IS NULL OR v_panel_type = 'all' OR al.panel_type = v_panel_type)
      AND (v_industry_id IS NULL OR al.industry_id = v_industry_id)
      AND (
          v_entity_model_ids IS NULL
          OR al.model_id = ANY(v_entity_model_ids)
          OR (
              v_record_id IS NOT NULL
              AND v_include_children
              AND al.parent_model_id IS NOT NULL
              AND al.parent_model_id = ANY(v_entity_model_ids)
          )
      )
      AND (
          v_parent_record_id IS NULL OR (
              al.parent_record_id = v_parent_record_id
              AND (v_parent_model_id IS NULL OR al.parent_model_id = v_parent_model_id)
          )
          OR (
              v_parent_entity_type = 'daily_operation'
              AND m.model_name = 'fuel_shift'
              AND EXISTS (
                  SELECT 1 FROM public.fuel_shift fs
                  WHERE fs.id = al.record_id AND fs.daily_operation_id = v_parent_record_id
              )
          )
          OR (
              v_parent_entity_type = 'daily_operation'
              AND m.model_name = 'filler_shift_rel'
              AND EXISTS (
                  SELECT 1 FROM public.fuel_shift fs
                  WHERE fs.id = al.parent_record_id AND fs.daily_operation_id = v_parent_record_id
              )
          )
          OR (
              v_parent_entity_type = 'daily_operation'
              AND m.model_name = 'fuelstation_daily_price'
              AND EXISTS (
                  SELECT 1 FROM public.fuelstation_daily_price fdp
                  WHERE fdp.id = al.record_id AND fdp.operation_id = v_parent_record_id
              )
          )
          OR (
              v_parent_entity_type = 'daily_operation'
              AND m.model_name = 'fuelstation_nozzle_reading'
              AND EXISTS (
                  SELECT 1 FROM public.fuelstation_nozzle_reading fnr
                  WHERE fnr.id = al.record_id AND fnr.operation_id = v_parent_record_id
              )
          )
          OR (
              v_parent_entity_type = 'daily_operation'
              AND m.model_name = 'fuelstation_dip_measurement'
              AND EXISTS (
                  SELECT 1 FROM public.fuelstation_dip_measurement fdm
                  WHERE fdm.id = al.record_id AND fdm.operation_id = v_parent_record_id
              )
          )
          OR (
              v_parent_entity_type = 'daily_operation'
              AND m.model_name = 'industry_tank_density'
              AND EXISTS (
                  SELECT 1 FROM public.industry_tank_density ftd
                  WHERE ftd.id = al.record_id AND ftd.operation_id = v_parent_record_id
              )
          )
          OR (
              v_parent_entity_type = 'daily_operation'
              AND m.model_name = 'incoming_truck'
              AND EXISTS (
                  SELECT 1 FROM public.incoming_truck it
                  WHERE it.id = al.record_id AND it.operation_id = v_parent_record_id
              )
          )
          OR (
              v_parent_entity_type = 'fuel_browser'
              AND m.model_name = 'fuel_browser_day'
              AND EXISTS (
                  SELECT 1 FROM public.fuel_browser_day fbd
                  WHERE fbd.id = al.record_id AND fbd.browser_id = v_parent_record_id
              )
          )
          OR (
              v_parent_entity_type = 'fuel_browser'
              AND m.model_name IN ('fuel_browser_sale', 'fuel_browser_sales')
              AND EXISTS (
                  SELECT 1 FROM public.fuel_browser_sale fbs
                  LEFT JOIN public.fuel_browser_day fbd ON fbd.id = fbs.browser_day_id
                  WHERE fbs.id = al.record_id
                    AND COALESCE(NULLIF(to_jsonb(fbs)->>'browser_id', '')::BIGINT, fbd.browser_id) = v_parent_record_id
              )
          )
          OR (
              v_parent_entity_type = 'fuel_browser'
              AND m.model_name = 'fuel_shift_handover'
              AND EXISTS (
                  SELECT 1 FROM public.fuel_shift_handover fsh
                  WHERE fsh.id = al.record_id
                    AND NULLIF(to_jsonb(fsh)->>'browser_id', '')::BIGINT = v_parent_record_id
              )
          )
      )
      AND (
          v_record_id IS NULL OR (
              al.record_id = v_record_id
              OR (
                  al.parent_record_id = v_record_id
                  AND (v_include_children OR (v_entity_model_ids IS NOT NULL AND al.model_id = ANY(v_entity_model_ids)))
              )
          )
      )
      AND (
          v_shift_id IS NULL OR (
              (m.model_name = 'fuel_browser_loading' AND EXISTS (
                  SELECT 1 FROM public.fuel_browser_loading fbl
                  WHERE fbl.id = al.record_id
                    AND fbl.shift_id = v_shift_id
              ))
              OR (m.model_name LIKE 'fuel_browser%' AND m.model_name <> 'fuel_browser_loading' AND EXISTS (
                  SELECT 1 FROM public.fuel_browser_loading fbl
                  WHERE fbl.browser_id = (CASE WHEN m.model_name = 'fuel_browser' THEN al.record_id ELSE COALESCE(al.parent_record_id, 0) END)
                    AND fbl.shift_id = v_shift_id
              ))
              OR (m.model_name LIKE 'account_move%' AND EXISTS (
                  SELECT 1 FROM public.account_move am
                  WHERE am.id = (CASE WHEN m.model_name = 'account_move' THEN al.record_id ELSE COALESCE(al.parent_record_id, 0) END)
                    AND am.shift_id = v_shift_id
              ))
          )
      )
      AND (
          v_subtype IS NULL OR (
              m.model_name = 'fuelstation_nonrevenue' AND (
                  EXISTS (
                      SELECT 1
                      FROM public.fuelstation_nonrevenue fn
                      JOIN public.fuel_shift_transaction_type_master tm ON tm.id = fn.type_id
                      WHERE fn.id = al.record_id
                        AND LOWER(COALESCE(tm.code, '')) = v_subtype
                  )
                  OR (v_subtype = 'test_fuel' AND COALESCE(al.record_label, '') ILIKE '%test%')
                  OR (v_subtype = 'self_use' AND COALESCE(al.record_label, '') ILIKE '%self%')
              )
          ) OR (
              m.model_name IN ('fuel_browser_sale', 'fuel_browser_sales') AND (
                  EXISTS (
                      SELECT 1 FROM public.fuel_browser_sale fbs
                      WHERE fbs.id = al.record_id
                        AND LOWER(COALESCE(to_jsonb(fbs)->>'sale_type', '')) = v_subtype
                  )
                  OR LOWER(COALESCE(al.changed_fields->'sale_type'->>'new', al.changed_fields->'sale_type'->>'old', '')) = v_subtype
              )
          ) OR (
              m.model_name = 'fuel_browser_payment_history'
          )
      )
      AND (v_action IS NULL OR v_action = 'ALL' OR al.action = v_action)
      AND (v_start_date IS NULL OR al.created_at::DATE >= v_start_date)
      AND (v_end_date IS NULL OR al.created_at::DATE <= v_end_date)
      AND (
          v_search IS NULL OR (
              COALESCE(al.record_label, '') ILIKE '%' || v_search || '%'
              OR COALESCE(m.model_name, '') ILIKE '%' || v_search || '%'
              OR COALESCE(al.actor_name, mu.name, '') ILIKE '%' || v_search || '%'
              OR COALESCE(al.actor_email, mu.email, '') ILIKE '%' || v_search || '%'
              OR al.changed_fields::TEXT ILIKE '%' || v_search || '%'
          )
      );

    IF v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::NUMERIC / v_limit::NUMERIC)::INTEGER;
    END IF;

    SELECT COALESCE(jsonb_agg(row_obj), '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            al.id,
            al.model_id,
            m.model_name AS entity_type,
            m.model_name AS table_name,
            al.record_id,
            al.record_label,
            al.parent_model_id,
            pm.model_name AS parent_entity_type,
            al.parent_record_id,
            al.action,
            al.panel_type,
            al.industry_id,
            fs.name AS industry_name,
            al.actor_user_id,
            COALESCE(NULLIF(TRIM(al.actor_name), ''), mu.name, 'System') AS actor_name,
            COALESCE(NULLIF(TRIM(al.actor_email), ''), mu.email) AS actor_email,
            al.changed_fields,
            al.ip_address,
            al.created_at
        FROM public.audit_logs al
        JOIN public.models m ON m.id = al.model_id
        LEFT JOIN public.models pm ON pm.id = al.parent_model_id
        LEFT JOIN public.mobile_users mu ON mu.id = al.actor_user_id
        LEFT JOIN public.industry fs ON fs.id = al.industry_id
        WHERE (v_panel_type IS NULL OR v_panel_type = 'all' OR al.panel_type = v_panel_type)
          AND (v_industry_id IS NULL OR al.industry_id = v_industry_id)
          AND (
              v_entity_model_ids IS NULL
              OR al.model_id = ANY(v_entity_model_ids)
              OR (
                  v_record_id IS NOT NULL
                  AND v_include_children
                  AND al.parent_model_id IS NOT NULL
                  AND al.parent_model_id = ANY(v_entity_model_ids)
              )
          )
          AND (
              v_parent_record_id IS NULL OR (
                  al.parent_record_id = v_parent_record_id
                  AND (v_parent_model_id IS NULL OR al.parent_model_id = v_parent_model_id)
              )
              OR (
                  v_parent_entity_type = 'daily_operation'
                  AND m.model_name = 'fuel_shift'
                  AND EXISTS (
                      SELECT 1 FROM public.fuel_shift fs
                      WHERE fs.id = al.record_id AND fs.daily_operation_id = v_parent_record_id
                  )
              )
              OR (
                  v_parent_entity_type = 'daily_operation'
                  AND m.model_name = 'filler_shift_rel'
                  AND EXISTS (
                      SELECT 1 FROM public.fuel_shift fs
                      WHERE fs.id = al.parent_record_id AND fs.daily_operation_id = v_parent_record_id
                  )
              )
              OR (
                  v_parent_entity_type = 'daily_operation'
                  AND m.model_name = 'fuelstation_daily_price'
                  AND EXISTS (
                      SELECT 1 FROM public.fuelstation_daily_price fdp
                      WHERE fdp.id = al.record_id AND fdp.operation_id = v_parent_record_id
                  )
              )
              OR (
                  v_parent_entity_type = 'daily_operation'
                  AND m.model_name = 'fuelstation_nozzle_reading'
                  AND EXISTS (
                      SELECT 1 FROM public.fuelstation_nozzle_reading fnr
                      WHERE fnr.id = al.record_id AND fnr.operation_id = v_parent_record_id
                  )
              )
              OR (
                  v_parent_entity_type = 'daily_operation'
                  AND m.model_name = 'fuelstation_dip_measurement'
                  AND EXISTS (
                      SELECT 1 FROM public.fuelstation_dip_measurement fdm
                      WHERE fdm.id = al.record_id AND fdm.operation_id = v_parent_record_id
                  )
              )
              OR (
                  v_parent_entity_type = 'daily_operation'
                  AND m.model_name = 'industry_tank_density'
                  AND EXISTS (
                      SELECT 1 FROM public.industry_tank_density ftd
                      WHERE ftd.id = al.record_id AND ftd.operation_id = v_parent_record_id
                  )
              )
              OR (
                  v_parent_entity_type = 'daily_operation'
                  AND m.model_name = 'incoming_truck'
                  AND EXISTS (
                      SELECT 1 FROM public.incoming_truck it
                      WHERE it.id = al.record_id AND it.operation_id = v_parent_record_id
                  )
              )
              OR (
                  v_parent_entity_type = 'fuel_browser'
                  AND m.model_name = 'fuel_browser_day'
                  AND EXISTS (
                      SELECT 1 FROM public.fuel_browser_day fbd
                      WHERE fbd.id = al.record_id AND fbd.browser_id = v_parent_record_id
                  )
              )
              OR (
                  v_parent_entity_type = 'fuel_browser'
                  AND m.model_name IN ('fuel_browser_sale', 'fuel_browser_sales')
                  AND EXISTS (
                      SELECT 1 FROM public.fuel_browser_sale fbs
                      LEFT JOIN public.fuel_browser_day fbd ON fbd.id = fbs.browser_day_id
                      WHERE fbs.id = al.record_id
                        AND COALESCE(NULLIF(to_jsonb(fbs)->>'browser_id', '')::BIGINT, fbd.browser_id) = v_parent_record_id
                  )
              )
              OR (
                  v_parent_entity_type = 'fuel_browser'
                  AND m.model_name = 'fuel_shift_handover'
                  AND EXISTS (
                      SELECT 1 FROM public.fuel_shift_handover fsh
                      WHERE fsh.id = al.record_id
                        AND NULLIF(to_jsonb(fsh)->>'browser_id', '')::BIGINT = v_parent_record_id
                  )
              )
          )
          AND (
              v_record_id IS NULL OR (
                  al.record_id = v_record_id
                  OR (
                      al.parent_record_id = v_record_id
                      AND (v_include_children OR (v_entity_model_ids IS NOT NULL AND al.model_id = ANY(v_entity_model_ids)))
                  )
              )
          )
          AND (
              v_shift_id IS NULL OR (
                  (m.model_name = 'fuel_browser_loading' AND EXISTS (
                      SELECT 1 FROM public.fuel_browser_loading fbl
                      WHERE fbl.id = al.record_id
                        AND fbl.shift_id = v_shift_id
                  ))
                  OR (m.model_name LIKE 'fuel_browser%' AND m.model_name <> 'fuel_browser_loading' AND EXISTS (
                      SELECT 1 FROM public.fuel_browser_loading fbl
                      WHERE fbl.browser_id = (CASE WHEN m.model_name = 'fuel_browser' THEN al.record_id ELSE COALESCE(al.parent_record_id, 0) END)
                        AND fbl.shift_id = v_shift_id
                  ))
                  OR (m.model_name LIKE 'account_move%' AND EXISTS (
                      SELECT 1 FROM public.account_move am
                      WHERE am.id = (CASE WHEN m.model_name = 'account_move' THEN al.record_id ELSE COALESCE(al.parent_record_id, 0) END)
                        AND am.shift_id = v_shift_id
                  ))
              )
          )
          AND (
              v_subtype IS NULL OR (
                  m.model_name = 'fuelstation_nonrevenue' AND (
                      EXISTS (
                          SELECT 1
                          FROM public.fuelstation_nonrevenue fn
                          JOIN public.fuel_shift_transaction_type_master tm ON tm.id = fn.type_id
                          WHERE fn.id = al.record_id
                            AND LOWER(COALESCE(tm.code, '')) = v_subtype
                      )
                      OR (v_subtype = 'test_fuel' AND COALESCE(al.record_label, '') ILIKE '%test%')
                      OR (v_subtype = 'self_use' AND COALESCE(al.record_label, '') ILIKE '%self%')
                  )
              ) OR (
                  m.model_name IN ('fuel_browser_sale', 'fuel_browser_sales') AND (
                      EXISTS (
                          SELECT 1 FROM public.fuel_browser_sale fbs
                          WHERE fbs.id = al.record_id
                            AND LOWER(COALESCE(to_jsonb(fbs)->>'sale_type', '')) = v_subtype
                      )
                      OR LOWER(COALESCE(al.changed_fields->'sale_type'->>'new', al.changed_fields->'sale_type'->>'old', '')) = v_subtype
                  )
              ) OR (
                  m.model_name = 'fuel_browser_payment_history'
              )
          )
          AND (v_action IS NULL OR v_action = 'ALL' OR al.action = v_action)
          AND (v_start_date IS NULL OR al.created_at::DATE >= v_start_date)
          AND (v_end_date IS NULL OR al.created_at::DATE <= v_end_date)
          AND (
              v_search IS NULL OR (
                  COALESCE(al.record_label, '') ILIKE '%' || v_search || '%'
                  OR COALESCE(m.model_name, '') ILIKE '%' || v_search || '%'
                  OR COALESCE(al.actor_name, mu.name, '') ILIKE '%' || v_search || '%'
                  OR COALESCE(al.actor_email, mu.email, '') ILIKE '%' || v_search || '%'
                  OR al.changed_fields::TEXT ILIKE '%' || v_search || '%'
              )
          )
        ORDER BY al.created_at DESC, al.id DESC
        LIMIT v_limit OFFSET v_offset
    ) row_obj;

    result := jsonb_build_object(
        'code', 0,
        'status', TRUE,
        'message', 'Audit logs fetched successfully.',
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'current_page', v_page,
        'page_size', v_limit,
        'data', v_records
    )::JSON;
END;
$BODY$;
