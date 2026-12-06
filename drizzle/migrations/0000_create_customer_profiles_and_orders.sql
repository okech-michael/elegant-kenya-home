CREATE TABLE public.profiles (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  display_name text NOT NULL DEFAULT 'Customer',
  phone text,
  avatar_url text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, UPDATE ON public.profiles TO authenticated;
GRANT ALL ON public.profiles TO service_role;
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Users can read their own profile" ON public.profiles FOR SELECT TO authenticated USING ((select auth.uid()) = id);
CREATE POLICY "Users can update their own profile" ON public.profiles FOR UPDATE TO authenticated USING ((select auth.uid()) = id) WITH CHECK ((select auth.uid()) = id);

CREATE TABLE public.user_roles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role text NOT NULL CHECK (role IN ('admin', 'moderator', 'user')),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, role)
);
GRANT SELECT ON public.user_roles TO authenticated;
GRANT ALL ON public.user_roles TO service_role;
ALTER TABLE public.user_roles ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Users can read their own roles" ON public.user_roles FOR SELECT TO authenticated USING ((select auth.uid()) = user_id);
CREATE INDEX user_roles_user_id_idx ON public.user_roles (user_id);

CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = _user_id AND role = _role
  );
$$;
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_policies
    WHERE roles && ARRAY['public', 'anon']::name[]
      AND concat(qual, ' ', with_check) ~ '(^|[^A-Za-z0-9_.]|public\.)has_role\('
  ) THEN
    RAISE EXCEPTION 'A policy that calls has_role still applies to anon';
  END IF;
END $$;
REVOKE EXECUTE ON FUNCTION public.has_role(uuid, text) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.has_role(uuid, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.handle_new_user_profile()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.profiles (id, display_name)
  VALUES (
    NEW.id,
    COALESCE(
      NULLIF(trim(NEW.raw_user_meta_data ->> 'display_name'), ''),
      NULLIF(trim(NEW.raw_user_meta_data ->> 'full_name'), ''),
      NULLIF(split_part(COALESCE(NEW.email, ''), '@', 1), ''),
      'Customer'
    )
  )
  ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.handle_new_user_profile() FROM public, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.handle_new_user_profile() TO service_role;
CREATE TRIGGER on_auth_user_created_profile
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user_profile();

CREATE TABLE public.orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reference text NOT NULL UNIQUE CHECK (reference ~ '^SF-[A-F0-9]{8}$'),
  customer_id uuid,
  customer_name text NOT NULL CHECK (length(trim(customer_name)) BETWEEN 1 AND 120),
  email text NOT NULL CHECK (length(trim(email)) <= 254),
  phone text NOT NULL CHECK (length(trim(phone)) BETWEEN 7 AND 32),
  county text NOT NULL CHECK (length(trim(county)) BETWEEN 1 AND 80),
  town text NOT NULL CHECK (length(trim(town)) BETWEEN 1 AND 120),
  estate text,
  street text,
  landmark text,
  building text,
  unit_number text,
  delivery_notes text,
  items jsonb NOT NULL CHECK (jsonb_typeof(items) = 'array' AND jsonb_array_length(items) > 0),
  subtotal numeric(12, 2) NOT NULL CHECK (subtotal >= 0),
  delivery_fee numeric(12, 2) NOT NULL CHECK (delivery_fee >= 0),
  total_amount numeric(12, 2) NOT NULL CHECK (total_amount = subtotal + delivery_fee),
  payment_method text NOT NULL CHECK (payment_method IN ('mpesa', 'card', 'bank', 'cod')),
  payment_mode text NOT NULL DEFAULT 'demo' CHECK (payment_mode IN ('demo', 'live')),
  payment_status text NOT NULL DEFAULT 'pending' CHECK (payment_status IN ('pending', 'paid', 'failed', 'refunded')),
  fulfillment_status text NOT NULL DEFAULT 'order_received' CHECK (fulfillment_status IN ('order_received', 'preparing', 'packed', 'in_transit', 'delivered', 'cancelled')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (customer_id IS NULL OR customer_id IS NOT NULL)
);
GRANT INSERT ON public.orders TO anon;
GRANT SELECT, INSERT ON public.orders TO authenticated;
GRANT ALL ON public.orders TO service_role;
ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Guests can create pending demo orders" ON public.orders FOR INSERT TO anon WITH CHECK (
  customer_id IS NULL AND payment_mode = 'demo' AND payment_status = 'pending' AND fulfillment_status = 'order_received'
);
CREATE POLICY "Customers can create their own pending demo orders" ON public.orders FOR INSERT TO authenticated WITH CHECK (
  customer_id = (select auth.uid()) AND payment_mode = 'demo' AND payment_status = 'pending' AND fulfillment_status = 'order_received'
);
CREATE POLICY "Customers and administrators can read allowed orders" ON public.orders FOR SELECT TO authenticated USING (
  customer_id = (select auth.uid()) OR (select public.has_role((select auth.uid()), 'admin'))
);
CREATE INDEX orders_customer_created_idx ON public.orders (customer_id, created_at DESC);
CREATE INDEX orders_created_at_idx ON public.orders (created_at DESC);
CREATE INDEX orders_fulfillment_status_idx ON public.orders (fulfillment_status, created_at DESC);

CREATE OR REPLACE FUNCTION public.get_order_tracking(_reference text, _phone text)
RETURNS TABLE (
  reference text,
  created_at timestamptz,
  items jsonb,
  subtotal numeric,
  delivery_fee numeric,
  total_amount numeric,
  payment_status text,
  payment_mode text,
  fulfillment_status text,
  county text,
  town text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT o.reference, o.created_at, o.items, o.subtotal, o.delivery_fee, o.total_amount,
         o.payment_status, o.payment_mode, o.fulfillment_status, o.county, o.town
  FROM public.orders AS o
  WHERE o.reference = upper(trim(_reference))
    AND length(regexp_replace(COALESCE(_phone, ''), '\\D', '', 'g')) BETWEEN 7 AND 15
    AND regexp_replace(o.phone, '\\D', '', 'g') = regexp_replace(_phone, '\\D', '', 'g')
  LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.get_order_tracking(text, text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_order_tracking(text, text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.get_admin_order_summary()
RETURNS TABLE (total_orders bigint, paid_sales numeric, awaiting_payment bigint, to_fulfil bigint)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin') THEN
    RAISE EXCEPTION 'Forbidden';
  END IF;
  RETURN QUERY
    SELECT count(*)::bigint,
           COALESCE(sum(o.total_amount) FILTER (WHERE o.payment_status = 'paid'), 0)::numeric,
           count(*) FILTER (WHERE o.payment_status = 'pending')::bigint,
           count(*) FILTER (WHERE o.fulfillment_status NOT IN ('delivered', 'cancelled'))::bigint
    FROM public.orders AS o;
END;
$$;
REVOKE ALL ON FUNCTION public.get_admin_order_summary() FROM public, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_order_summary() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.set_order_fulfillment_status(_order_id uuid, _status text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin') THEN
    RAISE EXCEPTION 'Forbidden';
  END IF;
  IF _status NOT IN ('order_received', 'preparing', 'packed', 'in_transit', 'delivered', 'cancelled') THEN
    RAISE EXCEPTION 'Invalid fulfillment status';
  END IF;
  UPDATE public.orders SET fulfillment_status = _status, updated_at = now() WHERE id = _order_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order not found';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.set_order_fulfillment_status(uuid, text) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.set_order_fulfillment_status(uuid, text) TO authenticated, service_role;