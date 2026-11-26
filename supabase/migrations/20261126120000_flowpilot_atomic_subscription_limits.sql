-- Close two API-level subscription limit bypasses without changing existing customer rows.
-- Serialize inserts per customer and resource so concurrent requests cannot exceed record caps.
CREATE OR REPLACE FUNCTION public.flowpilot_limit_insert()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO ''
AS $function$
DECLARE
  v_plan text;
  v_cap integer;
  v_count bigint;
  v_org_owner uuid;
BEGIN
  IF auth.uid() IS NULL OR NEW.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized' USING errcode = '42501';
  END IF;

  -- A transaction-scoped lock makes the following count-and-insert atomic for this user/table.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(NEW.owner_id::text || ':' || TG_TABLE_NAME, 0)
  );

  v_plan := public.flowpilot_effective_plan(NEW.owner_id);

  IF TG_TABLE_NAME = 'organizations' THEN
    v_cap := CASE v_plan WHEN 'pro' THEN 3 ELSE 1 END;
    SELECT count(*) INTO v_count
      FROM public.organizations
      WHERE owner_id = NEW.owner_id;
  ELSE
    SELECT owner_id INTO v_org_owner
      FROM public.organizations
      WHERE id = NEW.organization_id;
    IF v_org_owner IS DISTINCT FROM NEW.owner_id THEN
      RAISE EXCEPTION 'Invalid workspace ownership' USING errcode = '42501';
    END IF;

    v_cap := CASE TG_TABLE_NAME
      WHEN 'contacts' THEN CASE v_plan WHEN 'free' THEN 25 WHEN 'starter' THEN 500 END
      WHEN 'jobs' THEN CASE v_plan WHEN 'free' THEN 10 WHEN 'starter' THEN 200 END
      WHEN 'leads' THEN CASE v_plan WHEN 'free' THEN 10 WHEN 'starter' THEN 200 END
      WHEN 'products' THEN CASE v_plan WHEN 'free' THEN 10 WHEN 'starter' THEN 200 END
      WHEN 'invoices' THEN CASE v_plan WHEN 'free' THEN 5 WHEN 'starter' THEN 100 END
      ELSE NULL
    END;

    IF TG_TABLE_NAME = 'invoices' THEN
      -- Ignore caller-supplied timestamps so invoices cannot be backdated to evade monthly limits.
      NEW.created_at := pg_catalog.transaction_timestamp();
      SELECT count(*) INTO v_count
        FROM public.invoices
        WHERE owner_id = NEW.owner_id
          AND created_at >= pg_catalog.date_trunc('month', pg_catalog.now())
          AND created_at < pg_catalog.date_trunc('month', pg_catalog.now()) + interval '1 month';
    ELSE
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM public.%I WHERE owner_id = $1',
        TG_TABLE_NAME
      ) INTO v_count USING NEW.owner_id;
    END IF;
  END IF;

  IF v_cap IS NOT NULL AND v_count >= v_cap THEN
    RAISE EXCEPTION 'Plan limit reached for %. Upgrade your FlowPilot plan.', TG_TABLE_NAME
      USING errcode = 'P0001';
  END IF;

  RETURN NEW;
END
$function$;

-- Invoice period is part of quota accounting; do not allow API clients to rewrite it later.
CREATE OR REPLACE FUNCTION public.flowpilot_protect_invoice_period()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO ''
AS $function$
BEGIN
  IF NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'Invoice creation date cannot be changed' USING errcode = '42501';
  END IF;
  RETURN NEW;
END
$function$;

DROP TRIGGER IF EXISTS flowpilot_invoice_period_immutable ON public.invoices;
CREATE TRIGGER flowpilot_invoice_period_immutable
BEFORE UPDATE OF created_at ON public.invoices
FOR EACH ROW EXECUTE FUNCTION public.flowpilot_protect_invoice_period();

-- Let a user inspect only their own allowlist row; no write policy is granted.
DROP POLICY IF EXISTS platform_admins_read_self ON public.platform_admins;
CREATE POLICY platform_admins_read_self
ON public.platform_admins
FOR SELECT TO authenticated
USING (user_id = (SELECT auth.uid()));

-- Limit the sensitive aggregate RPC to authenticated sessions. Its body still verifies
-- platform_admins membership before exposing any platform-wide metrics.
REVOKE ALL ON FUNCTION public.flowpilot_owner_stats() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.flowpilot_owner_stats() TO authenticated;
