-- ==============================================================================
-- Phase 1: Critical Security Remediation Migration
-- ==============================================================================
-- 1. Fix NULL NOT IN (...) authorization bypass in public.admin_update_user_role
-- 2. Fix NULL NOT IN (...) authorization bypass in public.get_admin_dashboard_metrics
-- 3. Harden public.contact_submissions RLS by revoking direct anon/authenticated INSERT
--    (all contact submissions go through server-side submitContactForm via service_role)
-- ==============================================================================

-- 1. Harden public.admin_update_user_role
CREATE OR REPLACE FUNCTION public.admin_update_user_role(
    p_admin_id UUID,
    p_target_user_id UUID,
    p_new_role TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_caller_role TEXT;
    v_old_role TEXT;
BEGIN
    -- Caller authentication validation
    IF current_user <> 'service_role' AND (auth.role() IS NULL OR auth.role() <> 'service_role') THEN
        IF auth.uid() IS NULL THEN
            RAISE EXCEPTION 'Authentication required: Anonymous callers cannot modify roles.';
        END IF;
        IF auth.uid() <> p_admin_id THEN
            RAISE EXCEPTION 'Security violation: Caller identity must match administrative credentials.';
        END IF;
    END IF;

    -- Caller role check: Must be active (non-blocked, non-deleted) super_admin or admin
    SELECT role INTO v_caller_role
    FROM public.profiles
    WHERE id = p_admin_id AND is_blocked = FALSE AND is_deleted = FALSE;

    -- Explicitly reject NULL caller roles (e.g., blocked, soft-deleted, or profile-less callers)
    IF v_caller_role IS NULL OR v_caller_role NOT IN ('super_admin', 'admin') THEN
        RAISE EXCEPTION 'Unauthorized: Administrative role required to assign roles.';
    END IF;

    -- Super Admin assignment can only be performed by an active super_admin
    IF p_new_role = 'super_admin' AND v_caller_role IS DISTINCT FROM 'super_admin' THEN
        RAISE EXCEPTION 'Unauthorized: Only a Super Admin can promote a user to Super Admin.';
    END IF;

    -- Self-lockout / self-demotion prevention
    IF p_admin_id = p_target_user_id THEN
        RAISE EXCEPTION 'Safety invariant: Administrators cannot modify their own active role.';
    END IF;

    -- Validate new role
    IF p_new_role IS NULL OR p_new_role NOT IN ('user', 'super_admin', 'admin', 'order_manager', 'warehouse_staff', 'support_staff') THEN
        RAISE EXCEPTION 'Invalid role: %. Allowed roles are: user, super_admin, admin, order_manager, warehouse_staff, support_staff.', p_new_role;
    END IF;

    SELECT role INTO v_old_role
    FROM public.profiles
    WHERE id = p_target_user_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Target user % not found.', p_target_user_id;
    END IF;

    -- Only super_admin can modify an existing super_admin
    IF v_old_role = 'super_admin' AND v_caller_role IS DISTINCT FROM 'super_admin' THEN
        RAISE EXCEPTION 'Unauthorized: Only a Super Admin can alter another Super Admin account.';
    END IF;

    UPDATE public.profiles
    SET role = p_new_role,
        updated_at = NOW()
    WHERE id = p_target_user_id;

    INSERT INTO public.audit_logs (
        user_id,
        action,
        model_name,
        model_id,
        old_values,
        new_values,
        changes,
        created_at
    ) VALUES (
        p_admin_id,
        'UPDATE_ROLE',
        'profiles',
        p_target_user_id::text,
        jsonb_build_object('role', v_old_role),
        jsonb_build_object('role', p_new_role),
        jsonb_build_object('role', p_new_role, 'assigned_by', p_admin_id::text),
        NOW()
    );

    RETURN TRUE;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_update_user_role(UUID, UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_user_role(UUID, UUID, TEXT) TO authenticated, service_role;


-- 2. Harden public.get_admin_dashboard_metrics
CREATE OR REPLACE FUNCTION public.get_admin_dashboard_metrics(
    p_date_from TIMESTAMPTZ DEFAULT NULL,
    p_date_to TIMESTAMPTZ DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_caller_role TEXT;
    v_total_revenue NUMERIC(12, 2) := 0.00;
    v_gross_order_value NUMERIC(12, 2) := 0.00;
    v_total_orders INT := 0;
    v_pending_orders INT := 0;
    v_delivered_orders INT := 0;
    v_cancelled_orders INT := 0;
    v_paid_orders INT := 0;
    v_unpaid_orders INT := 0;
    v_total_books INT := 0;
    v_low_stock_count INT := 0;
    v_out_of_stock_count INT := 0;
    v_inactive_books INT := 0;
    v_total_customers INT := 0;
    v_active_discounts INT := 0;
    v_orders_by_status JSONB := '{}'::jsonb;
    v_orders_by_payment JSONB := '{}'::jsonb;
    v_recent_orders JSONB := '[]'::jsonb;
BEGIN
    -- Authorization check: reject NULL/unauthenticated, blocked, deleted, or profile-less callers
    IF current_user <> 'service_role' AND (auth.role() IS NULL OR auth.role() <> 'service_role') THEN
        IF auth.uid() IS NULL THEN
            RAISE EXCEPTION 'Unauthorized: Authentication required to access dashboard analytics.';
        END IF;

        SELECT role INTO v_caller_role
        FROM public.profiles
        WHERE id = auth.uid() AND is_blocked = FALSE AND is_deleted = FALSE;

        IF v_caller_role IS NULL OR v_caller_role NOT IN ('super_admin', 'admin', 'order_manager', 'warehouse_staff', 'support_staff') THEN
            RAISE EXCEPTION 'Unauthorized: Administrative role required to access dashboard analytics.';
        END IF;
    END IF;

    -- Aggregate Orders (bounded by optional date filters)
    SELECT
        COALESCE(SUM(CASE WHEN payment_status = 'Paid' THEN total_amount ELSE 0 END), 0.00),
        COALESCE(SUM(total_amount), 0.00),
        COUNT(*),
        COUNT(*) FILTER (WHERE order_status = 'Pending'),
        COUNT(*) FILTER (WHERE order_status = 'Delivered'),
        COUNT(*) FILTER (WHERE order_status = 'Cancelled'),
        COUNT(*) FILTER (WHERE payment_status = 'Paid'),
        COUNT(*) FILTER (WHERE payment_status <> 'Paid')
    INTO
        v_total_revenue,
        v_gross_order_value,
        v_total_orders,
        v_pending_orders,
        v_delivered_orders,
        v_cancelled_orders,
        v_paid_orders,
        v_unpaid_orders
    FROM public.orders
    WHERE (p_date_from IS NULL OR created_at >= p_date_from)
      AND (p_date_to IS NULL OR created_at <= p_date_to);

    -- Status Distributions
    SELECT jsonb_object_agg(order_status, count)
    INTO v_orders_by_status
    FROM (
        SELECT order_status, COUNT(*) as count
        FROM public.orders
        WHERE (p_date_from IS NULL OR created_at >= p_date_from)
          AND (p_date_to IS NULL OR created_at <= p_date_to)
        GROUP BY order_status
    ) s;

    SELECT jsonb_object_agg(payment_status, count)
    INTO v_orders_by_payment
    FROM (
        SELECT payment_status, COUNT(*) as count
        FROM public.orders
        WHERE (p_date_from IS NULL OR created_at >= p_date_from)
          AND (p_date_to IS NULL OR created_at <= p_date_to)
        GROUP BY payment_status
    ) p;

    -- Books & Inventory aggregations
    SELECT
        COUNT(*),
        COUNT(*) FILTER (WHERE stock <= 5 AND stock > 0),
        COUNT(*) FILTER (WHERE stock = 0),
        COUNT(*) FILTER (WHERE is_active = FALSE)
    INTO
        v_total_books,
        v_low_stock_count,
        v_out_of_stock_count,
        v_inactive_books
    FROM public.books;

    -- Profiles & Discounts aggregations
    SELECT COUNT(*) INTO v_total_customers FROM public.profiles WHERE role = 'user' AND is_deleted = FALSE;
    SELECT COUNT(*) INTO v_active_discounts FROM public.discounts WHERE is_active = TRUE AND (valid_until IS NULL OR valid_until >= NOW());

    -- Recent 5 Orders (lightweight join)
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', o.id,
            'order_number', o.order_number,
            'customer_name', COALESCE(p.name, o.address_snapshot->>'full_name', 'Customer'),
            'customer_email', COALESCE(p.email, ''),
            'created_at', o.created_at,
            'total_amount', o.total_amount,
            'order_status', o.order_status,
            'payment_status', o.payment_status,
            'payment_method', o.payment_method
        )
    ), '[]'::jsonb)
    INTO v_recent_orders
    FROM (
        SELECT id, order_number, user_id, address_snapshot, created_at, total_amount, order_status, payment_status, payment_method
        FROM public.orders
        ORDER BY created_at DESC
        LIMIT 5
    ) o
    LEFT JOIN public.profiles p ON p.id = o.user_id;

    RETURN jsonb_build_object(
        'success', true,
        'metrics', jsonb_build_object(
            'total_revenue', v_total_revenue,
            'gross_order_value', v_gross_order_value,
            'total_orders', v_total_orders,
            'pending_orders', v_pending_orders,
            'delivered_orders', v_delivered_orders,
            'cancelled_orders', v_cancelled_orders,
            'paid_orders', v_paid_orders,
            'unpaid_orders', v_unpaid_orders,
            'total_books', v_total_books,
            'low_stock_count', v_low_stock_count,
            'out_of_stock_count', v_out_of_stock_count,
            'inactive_books_count', v_inactive_books,
            'total_customers', v_total_customers,
            'active_discounts_count', v_active_discounts,
            'orders_by_status', COALESCE(v_orders_by_status, '{}'::jsonb),
            'orders_by_payment_status', COALESCE(v_orders_by_payment, '{}'::jsonb),
            'recent_orders', v_recent_orders
        )
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_admin_dashboard_metrics(TIMESTAMPTZ, TIMESTAMPTZ) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_dashboard_metrics(TIMESTAMPTZ, TIMESTAMPTZ) TO authenticated, service_role;


-- 3. Harden public.contact_submissions RLS
-- Prevent direct PostgREST inserts by anon/authenticated (which allowed spoofing user_id, status, admin_notes, etc.).
-- Server-side submitContactForm() inserts via service_role (createAdminClient) after validation & rate-limiting.
DROP POLICY IF EXISTS contact_submissions_insert_policy ON public.contact_submissions;
REVOKE INSERT ON public.contact_submissions FROM PUBLIC, anon, authenticated;
GRANT INSERT ON public.contact_submissions TO service_role;
