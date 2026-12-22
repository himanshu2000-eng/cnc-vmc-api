CREATE OR REPLACE PROCEDURE public.get_admin_dashboard_stats(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_total_industries INT;
    v_active_industries INT;
    v_manufacturing INT;
    v_service INT;
    v_hybrid INT;
    v_total_subscriptions INT;
    v_active_subscriptions INT;
    v_live_subscriptions INT;
    v_expired_subscriptions INT;
    v_draft_subscriptions INT;
    v_cancelled_subscriptions INT;
    v_expiring_soon INT;
    v_total_revenue FLOAT;
    v_completed_payments INT;
    v_total_admin_users INT;
    v_total_plans INT;
    v_recent_payments JSON;
BEGIN
    SELECT
        COUNT(*),
        COUNT(*) FILTER (WHERE COALESCE(is_active, TRUE) = TRUE),
        COUNT(*) FILTER (WHERE LOWER(COALESCE(industry_type, 'manufacturing')) = 'manufacturing'),
        COUNT(*) FILTER (WHERE LOWER(COALESCE(industry_type, '')) = 'service'),
        COUNT(*) FILTER (WHERE LOWER(COALESCE(industry_type, '')) = 'hybrid')
    INTO v_total_industries, v_active_industries, v_manufacturing, v_service, v_hybrid
    FROM industry;

    SELECT
        COUNT(*),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) = 'active'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) = 'live'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) = 'expired'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) = 'draft'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) = 'cancelled'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) IN ('active', 'live') AND sub.end_date BETWEEN CURRENT_DATE AND CURRENT_DATE + INTERVAL '30 days')
    INTO
        v_total_subscriptions, v_active_subscriptions, v_live_subscriptions,
        v_expired_subscriptions, v_draft_subscriptions, v_cancelled_subscriptions, v_expiring_soon
    FROM subscriptions sub
    LEFT JOIN subscriptions_status_master ssm ON ssm.id = sub.status_id;

    SELECT COALESCE(SUM(amount), 0.0), COUNT(*)
    INTO v_total_revenue, v_completed_payments
    FROM subscription_payment
    WHERE status = 'completed';

    SELECT COUNT(*) INTO v_total_admin_users
    FROM mobile_users mu
    JOIN user_type ut ON ut.id = mu.type_id
    WHERE LOWER(TRIM(ut.name)) = 'admin';

    SELECT COUNT(*) INTO v_total_plans
    FROM product_product
    WHERE is_service_product = TRUE;

    SELECT COALESCE(json_agg(row_data), '[]'::json)
    INTO v_recent_payments
    FROM (
        SELECT json_build_object(
            'id', sp.id,
            'subscription_id', sp.subscription_id,
            'industry_id', sp.industry_id,
            'industry_name', ind.name,
            'amount', sp.amount,
            'currency', sp.currency,
            'status', sp.status,
            'payment_date', sp.payment_date,
            'transaction_reference', sp.transaction_reference
        ) AS row_data
        FROM subscription_payment sp
        LEFT JOIN industry ind ON ind.id = sp.industry_id
        ORDER BY sp.id DESC
        LIMIT 10
    ) p;

    result := json_build_object(
        'code', 0,
        'status', TRUE,
        'data', json_build_object(
            'industries', json_build_object(
                'total', COALESCE(v_total_industries, 0),
                'active', COALESCE(v_active_industries, 0),
                'by_type', json_build_object(
                    'manufacturing', COALESCE(v_manufacturing, 0),
                    'service', COALESCE(v_service, 0),
                    'hybrid', COALESCE(v_hybrid, 0)
                )
            ),
            'subscriptions', json_build_object(
                'total', COALESCE(v_total_subscriptions, 0),
                'draft', COALESCE(v_draft_subscriptions, 0),
                'active', COALESCE(v_active_subscriptions, 0),
                'live', COALESCE(v_live_subscriptions, 0),
                'expired', COALESCE(v_expired_subscriptions, 0),
                'cancelled', COALESCE(v_cancelled_subscriptions, 0),
                'expiring_soon', COALESCE(v_expiring_soon, 0)
            ),
            'payments', json_build_object(
                'total_revenue', COALESCE(v_total_revenue, 0.0),
                'completed_count', COALESCE(v_completed_payments, 0),
                'recent', COALESCE(v_recent_payments, '[]'::json)
            ),
            'total_admin_users', COALESCE(v_total_admin_users, 0),
            'total_plans', COALESCE(v_total_plans, 0)
        )
    );
END;
$$;
