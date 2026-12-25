-- Marco Ice Cream: atomic dealer bill + payment + route stock enforcement.
-- Additive schema change; existing sales and financial records are preserved.

ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS request_id uuid;

CREATE UNIQUE INDEX IF NOT EXISTS sales_request_id_uidx
  ON public.sales (request_id)
  WHERE request_id IS NOT NULL;

ALTER TABLE public.sales
  ALTER COLUMN bill_number SET DEFAULT (
    'MC-' ||
    pg_catalog.to_char((pg_catalog.now() AT TIME ZONE 'Asia/Karachi')::date, 'YYYYMMDD') ||
    '-' ||
    pg_catalog.lpad(pg_catalog.nextval('public.sales_bill_number_seq'::regclass)::text, 5, '0')
  );

CREATE OR REPLACE FUNCTION public.create_marco_sale(
  p_request_id uuid,
  p_route_id uuid,
  p_dealer_id uuid,
  p_payment_type text,
  p_paid_amount numeric,
  p_payment_method text,
  p_sold_at timestamptz,
  p_notes text,
  p_items jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $function$
DECLARE
  v_existing_id uuid;
  v_existing_bill text;
  v_route_id uuid;
  v_sale_id uuid;
  v_bill_number text;
  v_total numeric := 0;
  v_paid numeric := COALESCE(p_paid_amount, 0);
  v_loaded numeric;
  v_sold numeric;
  v_returned numeric;
  v_available numeric;
  v_item record;
  v_product public.products%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF p_request_id IS NULL THEN RAISE EXCEPTION 'A bill request ID is required'; END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_request_id::text, 0));

  SELECT s.id, s.bill_number INTO v_existing_id, v_existing_bill
  FROM public.sales s WHERE s.request_id = p_request_id;
  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object('sale_id',v_existing_id,'bill_number',v_existing_bill,'duplicate',true);
  END IF;

  IF p_route_id IS NULL OR p_dealer_id IS NULL THEN RAISE EXCEPTION 'Route and dealer are required'; END IF;
  SELECT r.id INTO v_route_id FROM public.routes r
  WHERE r.id = p_route_id AND r.status = 'open' FOR UPDATE;
  IF v_route_id IS NULL THEN RAISE EXCEPTION 'The selected route is not open'; END IF;

  PERFORM 1 FROM public.dealers d
  WHERE d.id = p_dealer_id AND d.active IS DISTINCT FROM false;
  IF NOT FOUND THEN RAISE EXCEPTION 'The selected dealer is not active'; END IF;

  IF p_items IS NULL OR pg_catalog.jsonb_typeof(p_items) <> 'array'
     OR pg_catalog.jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'At least one bill item is required';
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_to_recordset(p_items)
      AS x(product_id uuid, quantity numeric, sale_rate numeric)
    WHERE x.product_id IS NULL OR x.quantity IS NULL OR x.quantity <= 0
       OR x.sale_rate IS NULL OR x.sale_rate < 0
  ) THEN
    RAISE EXCEPTION 'Each bill item needs a product, positive quantity and non-negative rate';
  END IF;

  SELECT COALESCE(pg_catalog.sum(x.quantity * x.sale_rate), 0) INTO v_total
  FROM pg_catalog.jsonb_to_recordset(p_items)
    AS x(product_id uuid, quantity numeric, sale_rate numeric);
  IF v_total <= 0 THEN RAISE EXCEPTION 'Bill total must be greater than zero'; END IF;

  IF p_payment_type IS NULL OR p_payment_type NOT IN ('cash', 'credit', 'partial') THEN
    RAISE EXCEPTION 'Invalid payment type';
  END IF;
  IF v_paid < 0 OR v_paid > v_total
     OR (p_payment_type = 'cash' AND v_paid <> v_total)
     OR (p_payment_type = 'credit' AND v_paid <> 0)
     OR (p_payment_type = 'partial' AND (v_paid <= 0 OR v_paid >= v_total)) THEN
    RAISE EXCEPTION 'Payment amount does not match the selected payment type';
  END IF;

  FOR v_item IN
    SELECT x.product_id, pg_catalog.sum(x.quantity) AS quantity
    FROM pg_catalog.jsonb_to_recordset(p_items)
      AS x(product_id uuid, quantity numeric, sale_rate numeric)
    GROUP BY x.product_id
  LOOP
    SELECT p.* INTO v_product FROM public.products p
    WHERE p.id = v_item.product_id AND p.active IS DISTINCT FROM false;
    IF NOT FOUND THEN RAISE EXCEPTION 'A selected product is unavailable'; END IF;

    SELECT COALESCE(pg_catalog.sum(l.quantity), 0) INTO v_loaded
    FROM public.route_loads l
    WHERE l.route_id = p_route_id
      AND (l.product_id = v_product.id OR
           (l.product_id IS NULL AND pg_catalog.lower(pg_catalog.btrim(l.product_name)) = pg_catalog.lower(pg_catalog.btrim(v_product.name))));

    SELECT COALESCE(pg_catalog.sum(si.quantity), 0) INTO v_sold
    FROM public.sales s JOIN public.sale_items si ON si.sale_id = s.id
    WHERE s.route_id = p_route_id
      AND (si.product_id = v_product.id OR
           (si.product_id IS NULL AND pg_catalog.lower(pg_catalog.btrim(si.product_name)) = pg_catalog.lower(pg_catalog.btrim(v_product.name))));

    SELECT COALESCE(pg_catalog.sum(rr.quantity), 0) INTO v_returned
    FROM public.route_returns rr
    WHERE rr.route_id = p_route_id
      AND (rr.product_id = v_product.id OR
           (rr.product_id IS NULL AND pg_catalog.lower(pg_catalog.btrim(rr.product_name)) = pg_catalog.lower(pg_catalog.btrim(v_product.name))));

    v_available := v_loaded - v_sold - v_returned;
    IF v_item.quantity > v_available THEN
      RAISE EXCEPTION 'Insufficient stock for %. Available: %, requested: %',
        v_product.name,
        CASE WHEN v_available < 0 THEN 0 ELSE v_available END,
        v_item.quantity;
    END IF;
  END LOOP;

  INSERT INTO public.sales(route_id, dealer_id, payment_type, sold_at, notes, request_id)
  VALUES (
    p_route_id, p_dealer_id, p_payment_type, COALESCE(p_sold_at, pg_catalog.now()),
    NULLIF(pg_catalog.btrim(COALESCE(p_notes, '')), ''), p_request_id
  )
  RETURNING id, bill_number INTO v_sale_id, v_bill_number;

  INSERT INTO public.sale_items(sale_id, product_id, product_name, quantity, purchase_rate, sale_rate)
  SELECT v_sale_id, p.id, p.name, x.quantity, COALESCE(p.factory_rate, 0), x.sale_rate
  FROM pg_catalog.jsonb_to_recordset(p_items)
    AS x(product_id uuid, quantity numeric, sale_rate numeric)
  JOIN public.products p ON p.id = x.product_id;

  IF v_paid > 0 THEN
    INSERT INTO public.dealer_payments(dealer_id, route_id, paid_at, amount, method, notes)
    VALUES (
      p_dealer_id, p_route_id, COALESCE(p_sold_at, pg_catalog.now()), v_paid,
      COALESCE(NULLIF(pg_catalog.btrim(p_payment_method), ''), 'cash'),
      'Bill payment · ' || COALESCE(NULLIF(pg_catalog.btrim(p_notes), ''), v_bill_number)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'sale_id', v_sale_id, 'bill_number', v_bill_number,
    'total', v_total, 'paid', v_paid, 'duplicate', false
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_marco_sale(uuid, uuid, uuid, text, numeric, text, timestamptz, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_marco_sale(uuid, uuid, uuid, text, numeric, text, timestamptz, text, jsonb) TO authenticated;
