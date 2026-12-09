-- ==============================================================================
-- Phase 2 Fix: Remove non-existent order_items.variant_id reference in create_return_request_atomic
-- ==============================================================================

CREATE OR REPLACE FUNCTION public.create_return_request_atomic(
    p_order_id UUID,
    p_user_id UUID,
    p_reason TEXT,
    p_description TEXT DEFAULT NULL,
    p_items JSONB DEFAULT '[]'::jsonb,
    p_evidence_urls TEXT[] DEFAULT '{}',
    p_pickup_address JSONB DEFAULT NULL,
    p_idempotency_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_order RECORD;
    v_existing RECORD;
    v_clean_reason TEXT;
    v_clean_idem TEXT;
    v_days_since INTEGER := 0;
    v_item JSONB;
    v_order_item_id UUID;
    v_req_qty INTEGER;
    v_order_item RECORD;
    v_already_returned INTEGER;
    v_returnable INTEGER;
    v_seen_item_ids UUID[] := '{}';
    v_subtotal_items NUMERIC(12, 2) := 0;
    v_gross_order_items NUMERIC(12, 2) := 0;
    v_estimated_refund NUMERIC(12, 2) := 0;
    v_discount_amt NUMERIC(12, 2) := 0;
    v_return_number TEXT;
    v_return_id UUID;
    v_final_pickup JSONB;
BEGIN
    v_clean_reason := trim(COALESCE(p_reason, ''));
    IF v_clean_reason = '' THEN
        RETURN jsonb_build_object('success', false, 'error', 'Return reason is required.');
    END IF;

    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'At least one item must be selected for return.');
    END IF;

    -- Lock parent order row to serialize concurrent return requests for the same order
    SELECT *
    INTO v_order
    FROM public.orders
    WHERE id = p_order_id
    FOR UPDATE;

    IF NOT FOUND OR v_order.user_id <> p_user_id THEN
        RETURN jsonb_build_object('success', false, 'error', 'Return request rejected: Order not found or unauthorized.');
    END IF;

    -- Idempotency check under order lock
    v_clean_idem := NULLIF(trim(COALESCE(p_idempotency_key, '')), '');
    IF v_clean_idem IS NOT NULL THEN
        SELECT id, return_number
        INTO v_existing
        FROM public.return_requests
        WHERE customer_id = p_user_id
          AND order_id = p_order_id
          AND idempotency_key = v_clean_idem
        LIMIT 1;

        IF FOUND THEN
            RETURN jsonb_build_object(
                'success', true,
                'idempotent', true,
                'return_request_id', v_existing.id,
                'return_number', v_existing.return_number
            );
        END IF;
    END IF;

    -- Eligibility: Delivered orders within 7 days
    IF v_order.order_status <> 'Delivered' THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', format('Return request rejected: Returns are permitted only for Delivered orders (current status: %s).', v_order.order_status)
        );
    END IF;

    IF v_order.delivered_at IS NOT NULL THEN
        v_days_since := FLOOR(EXTRACT(EPOCH FROM (NOW() - v_order.delivered_at)) / 86400)::INTEGER;
        IF v_days_since > 7 THEN
            RETURN jsonb_build_object(
                'success', false,
                'error', format('Return request rejected: Return window expired: Delivered %s days ago (policy limit: 7 days).', v_days_since)
            );
        END IF;
    END IF;

    -- Validate each requested item against authoritative order_items and existing non-cancelled/non-rejected returns
    FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
    LOOP
        BEGIN
            v_order_item_id := (v_item->>'order_item_id')::UUID;
        EXCEPTION WHEN OTHERS THEN
            RETURN jsonb_build_object('success', false, 'error', 'Invalid order item ID format.');
        END;

        IF v_order_item_id IS NULL THEN
            RETURN jsonb_build_object('success', false, 'error', 'Missing order item ID.');
        END IF;

        IF v_order_item_id = ANY(v_seen_item_ids) THEN
            RETURN jsonb_build_object('success', false, 'error', format('Duplicate item selected: %s', v_order_item_id));
        END IF;
        v_seen_item_ids := array_append(v_seen_item_ids, v_order_item_id);

        BEGIN
            v_req_qty := (v_item->>'quantity')::INTEGER;
        EXCEPTION WHEN OTHERS THEN
            RETURN jsonb_build_object('success', false, 'error', 'Return quantity must be a valid integer.');
        END;

        IF v_req_qty IS NULL OR v_req_qty <= 0 THEN
            RETURN jsonb_build_object('success', false, 'error', 'Return quantity must be a positive integer.');
        END IF;

        SELECT id, book_id, title, quantity, price
        INTO v_order_item
        FROM public.order_items
        WHERE id = v_order_item_id AND order_id = p_order_id;

        IF NOT FOUND THEN
            RETURN jsonb_build_object('success', false, 'error', format('Invalid item selected: %s', v_order_item_id));
        END IF;

        SELECT COALESCE(SUM(rri.quantity), 0)::INTEGER
        INTO v_already_returned
        FROM public.return_request_items rri
        JOIN public.return_requests rr ON rr.id = rri.return_request_id
        WHERE rr.order_id = p_order_id
          AND rr.status NOT IN ('rejected', 'cancelled')
          AND rri.order_item_id = v_order_item_id;

        v_returnable := GREATEST(0, v_order_item.quantity - v_already_returned);

        IF v_req_qty > v_returnable THEN
            RETURN jsonb_build_object(
                'success', false,
                'error', format('Requested quantity (%s) exceeds returnable limit (%s) for %s.', v_req_qty, v_returnable, v_order_item.title)
            );
        END IF;

        v_subtotal_items := v_subtotal_items + ROUND((v_order_item.price * v_req_qty)::NUMERIC, 2);
    END LOOP;

    -- Pro-rate order-level discount if applicable, and cap at order.total_amount
    SELECT COALESCE(SUM(price * quantity), 0)
    INTO v_gross_order_items
    FROM public.order_items
    WHERE order_id = p_order_id;

    v_discount_amt := COALESCE(v_order.discount_amount, 0);
    IF v_discount_amt > 0 AND v_gross_order_items > 0 THEN
        v_estimated_refund := ROUND(GREATEST(0, v_subtotal_items - (v_discount_amt * (v_subtotal_items / v_gross_order_items)))::NUMERIC, 2);
    ELSE
        v_estimated_refund := ROUND(v_subtotal_items, 2);
    END IF;
    v_estimated_refund := LEAST(v_estimated_refund, COALESCE(v_order.total_amount, v_estimated_refund));

    v_final_pickup := COALESCE(p_pickup_address, v_order.address_snapshot, '{}'::jsonb);
    v_return_number := 'RET-' || to_char(NOW() AT TIME ZONE 'UTC', 'YYYYMM') || '-' || LPAD((FLOOR(RANDOM() * 90000 + 10000))::TEXT, 5, '0');

    INSERT INTO public.return_requests (
        return_number,
        order_id,
        customer_id,
        request_type,
        reason,
        description,
        status,
        evidence_urls,
        pickup_address,
        refund_amount,
        idempotency_key
    ) VALUES (
        v_return_number,
        p_order_id,
        p_user_id,
        'return_refund',
        v_clean_reason,
        NULLIF(trim(COALESCE(p_description, '')), ''),
        'submitted',
        COALESCE(p_evidence_urls, '{}'),
        v_final_pickup,
        v_estimated_refund,
        v_clean_idem
    )
    RETURNING id INTO v_return_id;

    -- Insert item rows using strictly server-derived book_id and unit_price
    FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
    LOOP
        v_order_item_id := (v_item->>'order_item_id')::UUID;
        v_req_qty := (v_item->>'quantity')::INTEGER;

        SELECT id, book_id, price
        INTO v_order_item
        FROM public.order_items
        WHERE id = v_order_item_id AND order_id = p_order_id;

        INSERT INTO public.return_request_items (
            return_request_id,
            order_item_id,
            book_id,
            variant_id,
            quantity,
            unit_price,
            reason
        ) VALUES (
            v_return_id,
            v_order_item.id,
            v_order_item.book_id,
            NULL,
            v_req_qty,
            v_order_item.price,
            COALESCE(NULLIF(trim(COALESCE(v_item->>'reason', '')), ''), v_clean_reason)
        );
    END LOOP;

    INSERT INTO public.audit_logs (
        action,
        model_name,
        model_id,
        user_id,
        new_values
    ) VALUES (
        'CUSTOMER_RETURN_REQUEST_CREATED',
        'return_requests',
        v_return_id::text,
        p_user_id,
        jsonb_build_object(
            'return_number', v_return_number,
            'order_id', p_order_id,
            'type', 'return_refund',
            'estimated_refund', v_estimated_refund
        )
    );

    RETURN jsonb_build_object(
        'success', true,
        'idempotent', false,
        'return_request_id', v_return_id,
        'return_number', v_return_number,
        'refund_amount', v_estimated_refund
    );
END;
$$;

REVOKE ALL ON FUNCTION public.create_return_request_atomic(UUID, UUID, TEXT, TEXT, JSONB, TEXT[], JSONB, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_return_request_atomic(UUID, UUID, TEXT, TEXT, JSONB, TEXT[], JSONB, TEXT) TO service_role;
