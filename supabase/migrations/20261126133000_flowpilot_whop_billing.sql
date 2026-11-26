-- FlowPilot billing schema and verified Whop event processing. Safe to rerun.
alter table public.flowpilot_checkout_sessions
  add column if not exists variant_id text,
  add column if not exists checkout_configuration_id text,
  add column if not exists status text not null default 'pending',
  add column if not exists confirmed_at timestamptz,
  add column if not exists updated_at timestamptz not null default now(),
  add column if not exists failure_code text;
alter table public.flowpilot_checkout_sessions drop constraint if exists flowpilot_checkout_sessions_status_check;
alter table public.flowpilot_checkout_sessions add constraint flowpilot_checkout_sessions_status_check
  check (status in ('pending','created','completed','expired','failed'));
alter table public.flowpilot_checkout_sessions enable row level security;
revoke all on public.flowpilot_checkout_sessions from anon,authenticated;
grant all on public.flowpilot_checkout_sessions to service_role;
alter table public.subscriptions
  add column if not exists cancel_at_period_end boolean not null default false,
  add column if not exists canceled_at timestamptz,
  add column if not exists provider_customer_id text,
  add column if not exists period_started_at timestamptz;
create table if not exists public.flowpilot_billing_payments (
  payment_id text primary key,user_id uuid not null,membership_id text,
  plan text not null check(plan in ('starter','pro')),
  amount numeric(14,2) not null default 0 check(amount>=0),
  refunded_amount numeric(14,2) not null default 0 check(refunded_amount>=0),
  currency text not null default 'usd' check(currency ~ '^[a-z]{3}$'),
  status text not null check(status in ('collected','failed','partially_refunded','refunded')),
  billing_reason text,paid_at timestamptz,event_id text not null,
  created_at timestamptz not null default now(),updated_at timestamptz not null default now()
);
create index if not exists flowpilot_billing_payments_user_created_idx on public.flowpilot_billing_payments(user_id,created_at desc);
create index if not exists flowpilot_billing_payments_status_created_idx on public.flowpilot_billing_payments(status,created_at desc);
create unique index if not exists flowpilot_payment_links_whop_membership_uidx
  on public.flowpilot_payment_links(provider_membership_id) where provider='whop' and provider_membership_id is not null;
alter table public.flowpilot_billing_payments enable row level security;
revoke all on public.flowpilot_billing_payments from anon,authenticated;
grant all on public.flowpilot_billing_payments to service_role;
alter table public.flowpilot_payment_events enable row level security;
revoke all on public.flowpilot_payment_events from anon,authenticated;
grant all on public.flowpilot_payment_events to service_role;
alter table public.whop_webhook_events enable row level security;
revoke all on public.whop_webhook_events from anon,authenticated;
grant all on public.whop_webhook_events to service_role;
create table if not exists public.flowpilot_billing_refunds (
  refund_id text primary key,payment_id text not null references public.flowpilot_billing_payments(payment_id) on delete restrict,
  amount numeric(14,2) not null check(amount>=0),currency text not null default 'usd' check(currency ~ '^[a-z]{3}$'),
  event_id text not null,created_at timestamptz not null default now(),updated_at timestamptz not null default now()
);
create index if not exists flowpilot_billing_refunds_payment_idx on public.flowpilot_billing_refunds(payment_id);
alter table public.flowpilot_billing_refunds enable row level security;
revoke all on public.flowpilot_billing_refunds from anon,authenticated;
grant all on public.flowpilot_billing_refunds to service_role;
CREATE OR REPLACE FUNCTION public.flowpilot_process_whop_event(p_event_id text, p_event_type text, p_payload jsonb, p_session_id text DEFAULT NULL::text, p_payment_id text DEFAULT NULL::text, p_membership_id text DEFAULT NULL::text, p_variant_id text DEFAULT NULL::text, p_payment_status text DEFAULT NULL::text, p_amount numeric DEFAULT NULL::numeric, p_currency text DEFAULT NULL::text, p_billing_reason text DEFAULT NULL::text, p_paid_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_period_end timestamp with time zone DEFAULT NULL::timestamp with time zone, p_cancel_at_period_end boolean DEFAULT NULL::boolean, p_refunded_amount numeric DEFAULT NULL::numeric, p_refund_id text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user uuid;
  v_plan text;
  v_variant text;
  v_amount numeric;
  v_refunded numeric;
  v_processed timestamptz;
begin
  if p_event_id is null or p_event_id='' or p_event_type is null or p_payload is null then
    raise exception 'Invalid event' using errcode='22023';
  end if;
  insert into public.whop_webhook_events(event_id,event_type,payload)
  values(p_event_id,p_event_type,p_payload) on conflict(event_id) do nothing;
  select processed_at into v_processed from public.whop_webhook_events where event_id=p_event_id for update;
  if v_processed is not null then return jsonb_build_object('duplicate',true,'processed',true); end if;

  if p_session_id is not null then
    begin
      select user_id,plan,variant_id into v_user,v_plan,v_variant
      from public.flowpilot_checkout_sessions where id=p_session_id::uuid;
    exception when invalid_text_representation then v_user:=null;
    end;
  end if;
  if v_user is null and p_membership_id is not null then
    select user_id into v_user from public.flowpilot_payment_links
    where provider='whop' and provider_membership_id=p_membership_id limit 1;
    if v_user is not null then select plan into v_plan from public.subscriptions where user_id=v_user; end if;
  end if;
  if v_user is null and p_payment_id is not null then
    select user_id,plan into v_user,v_plan from public.flowpilot_billing_payments where payment_id=p_payment_id;
  end if;

  if p_event_type='payment.succeeded' then
    if v_user is null or p_payment_id is null or p_payment_status<>'paid' then
      return jsonb_build_object('processed',false,'reason','unlinked_or_unpaid_payment');
    end if;
    if p_variant_id is null or p_variant_id not in ('plan_TTyU8iZuuiI5v','plan_8MnL8V9F5scsU') then
      return jsonb_build_object('processed',false,'reason','unknown_variant');
    end if;
    if (v_plan='starter' and p_variant_id<>'plan_TTyU8iZuuiI5v')
       or (v_plan='pro' and p_variant_id<>'plan_8MnL8V9F5scsU') then
      return jsonb_build_object('processed',false,'reason','plan_variant_mismatch');
    end if;
    v_plan:=case p_variant_id when 'plan_TTyU8iZuuiI5v' then 'starter' else 'pro' end;
    insert into public.flowpilot_billing_payments(payment_id,user_id,membership_id,plan,amount,currency,status,billing_reason,paid_at,event_id)
    values(p_payment_id,v_user,p_membership_id,v_plan,coalesce(p_amount,0),lower(coalesce(p_currency,'usd')),'collected',p_billing_reason,coalesce(p_paid_at,now()),p_event_id)
    on conflict(payment_id) do update set
      membership_id=coalesce(excluded.membership_id,public.flowpilot_billing_payments.membership_id),
      amount=greatest(public.flowpilot_billing_payments.amount,excluded.amount),currency=excluded.currency,
      status=case when public.flowpilot_billing_payments.status='refunded' then 'refunded'
                  when public.flowpilot_billing_payments.refunded_amount>0 then 'partially_refunded' else 'collected' end,
      paid_at=coalesce(public.flowpilot_billing_payments.paid_at,excluded.paid_at),updated_at=now();
    if p_membership_id is not null then
      insert into public.flowpilot_payment_links(user_id,provider,provider_membership_id)
      values(v_user,'whop',p_membership_id)
      on conflict(provider_membership_id) where provider='whop' and provider_membership_id is not null
      do update set user_id=excluded.user_id;
    end if;
    if p_session_id is not null then
      update public.flowpilot_checkout_sessions set status='completed',confirmed_at=coalesce(confirmed_at,now()),consumed_at=coalesce(consumed_at,now()),updated_at=now()
      where id=p_session_id::uuid;
    end if;
    insert into public.subscriptions(user_id,plan,status,provider,provider_subscription_id,current_period_end,period_started_at,cancel_at_period_end,updated_at)
    values(v_user,v_plan,'active','whop',p_membership_id,coalesce(p_period_end,coalesce(p_paid_at,now())+interval '1 month'),coalesce(p_paid_at,now()),false,now())
    on conflict(user_id) do update set plan=excluded.plan,status='active',provider='whop',
      provider_subscription_id=coalesce(excluded.provider_subscription_id,public.subscriptions.provider_subscription_id),
      current_period_end=coalesce(p_period_end,coalesce(p_paid_at,now())+interval '1 month'),
      period_started_at=coalesce(p_paid_at,now()),cancel_at_period_end=false,canceled_at=null,updated_at=now();

  elsif p_event_type='payment.failed' then
    v_plan:=coalesce(v_plan,case p_variant_id when 'plan_TTyU8iZuuiI5v' then 'starter' when 'plan_8MnL8V9F5scsU' then 'pro' end);
    if v_user is not null and p_payment_id is not null and v_plan in ('starter','pro') then
      insert into public.flowpilot_billing_payments(payment_id,user_id,membership_id,plan,amount,currency,status,billing_reason,event_id)
      values(p_payment_id,v_user,p_membership_id,v_plan,coalesce(p_amount,0),lower(coalesce(p_currency,'usd')),'failed',p_billing_reason,p_event_id)
      on conflict(payment_id) do update set status=case when public.flowpilot_billing_payments.status in ('collected','partially_refunded','refunded') then public.flowpilot_billing_payments.status else 'failed' end,updated_at=now();
      update public.subscriptions set status='past_due',updated_at=now()
      where user_id=v_user and provider='whop' and plan in ('starter','pro')
        and (p_membership_id is null or provider_subscription_id=p_membership_id);
    end if;

  elsif p_event_type in ('membership.activated','membership.updated','membership.cancel_at_period_end_changed') then
    if v_user is not null and p_membership_id is not null then
      insert into public.flowpilot_payment_links(user_id,provider,provider_membership_id)
      values(v_user,'whop',p_membership_id)
      on conflict(provider_membership_id) where provider='whop' and provider_membership_id is not null
      do update set user_id=excluded.user_id;
      if p_event_type='membership.cancel_at_period_end_changed' then
        update public.subscriptions set cancel_at_period_end=coalesce(p_cancel_at_period_end,false),current_period_end=coalesce(p_period_end,current_period_end),updated_at=now()
        where user_id=v_user and provider='whop' and provider_subscription_id=p_membership_id;
      elsif p_event_type='membership.updated' then
        update public.subscriptions set cancel_at_period_end=coalesce(p_cancel_at_period_end,cancel_at_period_end),
          current_period_end=coalesce(p_period_end,current_period_end),
          status=case when p_payload #>> '{data,status}' in ('active','trialing') then 'active'
                      when p_payload #>> '{data,status}' in ('past_due','unpaid') then 'past_due'
                      when p_payload #>> '{data,status}' in ('canceled','deactivated','expired') then 'canceled' else status end,
          plan=case when p_payload #>> '{data,status}' in ('canceled','deactivated','expired') then 'free' else plan end,
          canceled_at=case when p_payload #>> '{data,status}' in ('canceled','deactivated','expired') then coalesce(canceled_at,now()) else canceled_at end,
          updated_at=now() where user_id=v_user and provider='whop' and provider_subscription_id=p_membership_id;
      else
        update public.subscriptions set current_period_end=coalesce(p_period_end,current_period_end),
          cancel_at_period_end=coalesce(p_cancel_at_period_end,cancel_at_period_end),updated_at=now()
        where user_id=v_user and provider='whop' and provider_subscription_id=p_membership_id;
      end if;
    end if;

  elsif p_event_type='membership.deactivated' then
    if v_user is not null then
      update public.subscriptions set plan='free',status='canceled',cancel_at_period_end=false,canceled_at=coalesce(canceled_at,now()),updated_at=now()
      where user_id=v_user and provider='whop' and (p_membership_id is null or provider_subscription_id=p_membership_id);
    end if;

  elsif p_event_type in ('refund.created','refund.updated') then
    if p_payment_id is null then return jsonb_build_object('processed',false,'reason','missing_payment_reference'); end if;
    select user_id,amount,refunded_amount,membership_id into v_user,v_amount,v_refunded,p_membership_id
    from public.flowpilot_billing_payments where payment_id=p_payment_id for update;
    if v_user is null then return jsonb_build_object('processed',false,'reason','payment_not_yet_recorded'); end if;
    v_refunded:=greatest(coalesce(v_refunded,0),coalesce(p_refunded_amount,0));
    update public.flowpilot_billing_payments set refunded_amount=v_refunded,
      status=case when v_refunded>=amount then 'refunded' when v_refunded>0 then 'partially_refunded' else status end,
      updated_at=now() where payment_id=p_payment_id;
    if v_refunded>=coalesce(v_amount,0) and v_amount>0 then
      update public.subscriptions set plan='free',status='canceled',cancel_at_period_end=false,canceled_at=coalesce(canceled_at,now()),updated_at=now()
      where user_id=v_user and provider='whop' and (p_membership_id is null or provider_subscription_id=p_membership_id);
    end if;
  end if;

  update public.whop_webhook_events set processed_at=now() where event_id=p_event_id;
  return jsonb_build_object('duplicate',false,'processed',true);
end
$function$

revoke all on function public.flowpilot_process_whop_event(text,text,jsonb,text,text,text,text,text,numeric,text,text,timestamptz,timestamptz,boolean,numeric,text) from public,anon,authenticated;
grant execute on function public.flowpilot_process_whop_event(text,text,jsonb,text,text,text,text,text,numeric,text,text,timestamptz,timestamptz,boolean,numeric,text) to service_role;
CREATE OR REPLACE FUNCTION public.flowpilot_record_whop_refund(p_refund_id text, p_payment_id text, p_amount numeric, p_currency text, p_event_id text)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_total numeric;
begin
 if p_refund_id is null or p_payment_id is null or p_amount is null or p_amount<0 then
  raise exception 'Invalid refund' using errcode='22023';
 end if;
 insert into public.flowpilot_billing_refunds(refund_id,payment_id,amount,currency,event_id)
 values(p_refund_id,p_payment_id,p_amount,lower(coalesce(p_currency,'usd')),p_event_id)
 on conflict(refund_id) do update set amount=greatest(public.flowpilot_billing_refunds.amount,excluded.amount),
   updated_at=now(),event_id=excluded.event_id;
 select coalesce(sum(amount),0) into v_total from public.flowpilot_billing_refunds where payment_id=p_payment_id;
 return v_total;
end
$function$

revoke all on function public.flowpilot_record_whop_refund(text,text,numeric,text,text) from public,anon,authenticated;
grant execute on function public.flowpilot_record_whop_refund(text,text,numeric,text,text) to service_role;
