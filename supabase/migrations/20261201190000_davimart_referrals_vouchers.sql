-- DAVIMART referral tracking, commission-funded rewards, buyer receipt confirmation and voucher wallet.
-- Additive migration: existing authentication, orders and payments remain intact.

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
grant usage on schema private to postgres, service_role;

create table if not exists public.referral_codes (
  user_id uuid primary key references auth.users(id) on delete cascade,
  code text not null unique default upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10)),
  account_type text not null default 'buyer' check (account_type in ('buyer','seller')),
  created_at timestamptz not null default now()
);
alter table public.referral_codes enable row level security;
grant select on public.referral_codes to authenticated;
drop policy if exists "Users view their own referral code" on public.referral_codes;
create policy "Users view their own referral code" on public.referral_codes
 for select to authenticated using (user_id = (select auth.uid()));
drop policy if exists "Users create their own referral code" on public.referral_codes;

create table if not exists public.referral_code_directory (
  code text primary key references public.referral_codes(code) on delete cascade,
  referrer_id uuid not null references auth.users(id) on delete cascade,
  account_type text not null check (account_type in ('buyer','seller')),
  created_at timestamptz not null default now()
);
alter table public.referral_code_directory enable row level security;
grant select on public.referral_code_directory to anon, authenticated;
drop policy if exists "Referral codes are publicly resolvable" on public.referral_code_directory;
create policy "Referral codes are publicly resolvable" on public.referral_code_directory
 for select to anon, authenticated using (true);
revoke select on public.referral_code_directory from anon, authenticated;
grant select (code, account_type) on public.referral_code_directory to anon, authenticated;

create table if not exists public.referral_clicks (
  id uuid primary key default gen_random_uuid(),
  referral_code text not null references public.referral_code_directory(code) on delete cascade,
  visitor_id uuid not null,
  landing_path text not null default '/',
  clicked_at timestamptz not null default now(),
  unique (referral_code, visitor_id)
);
create index if not exists referral_clicks_code_time_idx on public.referral_clicks(referral_code, clicked_at desc);
alter table public.referral_clicks enable row level security;
grant select on public.referral_clicks to authenticated;
drop policy if exists "Anyone can record a referral visit" on public.referral_clicks;
drop policy if exists "Referrers view visits for their own code" on public.referral_clicks;
create policy "Referrers view visits for their own code" on public.referral_clicks
 for select to authenticated
 using (exists (select 1 from public.referral_codes c where c.user_id = (select auth.uid()) and c.code = referral_code));

create table if not exists public.referral_attributions (
  id uuid primary key default gen_random_uuid(),
  referrer_id uuid not null references auth.users(id) on delete restrict,
  referred_user_id uuid not null unique references auth.users(id) on delete cascade,
  referral_code text not null references public.referral_code_directory(code) on delete restrict,
  created_at timestamptz not null default now(),
  constraint referral_no_self_referral check (referrer_id <> referred_user_id)
);
create index if not exists referral_attributions_referrer_idx on public.referral_attributions(referrer_id, created_at);
alter table public.referral_attributions enable row level security;
grant select on public.referral_attributions to authenticated;
drop policy if exists "Users view their referral relationships" on public.referral_attributions;
create policy "Users view their referral relationships" on public.referral_attributions
 for select to authenticated
 using (referrer_id = (select auth.uid()) or referred_user_id = (select auth.uid()));
drop policy if exists "New users apply one referral code to themselves" on public.referral_attributions;

create table if not exists public.referral_orders (
  id uuid primary key default gen_random_uuid(),
  attribution_id uuid not null references public.referral_attributions(id) on delete restrict,
  order_id uuid not null unique references public.orders(id) on delete restrict,
  referred_user_id uuid not null references auth.users(id) on delete restrict,
  qualified_at timestamptz not null default now()
);
create index if not exists referral_orders_attribution_idx on public.referral_orders(attribution_id, qualified_at desc);
alter table public.referral_orders enable row level security;
grant select on public.referral_orders to authenticated;
drop policy if exists "Referral participants view qualifying orders" on public.referral_orders;
create policy "Referral participants view qualifying orders" on public.referral_orders
 for select to authenticated
 using (exists (
   select 1 from public.referral_attributions a
   where a.id = attribution_id
     and (a.referrer_id = (select auth.uid()) or a.referred_user_id = (select auth.uid()))
 ));

create table if not exists public.referral_rewards (
  id uuid primary key default gen_random_uuid(),
  referrer_id uuid not null references auth.users(id) on delete restrict,
  reward_type text not null check (reward_type in ('first_referred_purchase','five_customer_milestone')),
  amount numeric(12,2) not null check (amount > 0),
  referred_user_id uuid references auth.users(id) on delete restrict,
  milestone_count integer,
  status text not null default 'pending' check (status in ('pending','issued','redeemed','cancelled')),
  created_at timestamptz not null default now(),
  issued_at timestamptz
);
create unique index if not exists referral_reward_first_purchase_once
 on public.referral_rewards(referrer_id, referred_user_id)
 where reward_type = 'first_referred_purchase';
create unique index if not exists referral_reward_five_customer_once
 on public.referral_rewards(referrer_id)
 where reward_type = 'five_customer_milestone';
alter table public.referral_rewards enable row level security;
grant select on public.referral_rewards to authenticated;
drop policy if exists "Referrers view their reward history" on public.referral_rewards;
create policy "Referrers view their reward history" on public.referral_rewards
 for select to authenticated using (referrer_id = (select auth.uid()));

create table if not exists public.referral_vouchers (
  id uuid primary key default gen_random_uuid(),
  reward_id uuid not null unique references public.referral_rewards(id) on delete restrict,
  owner_id uuid not null references auth.users(id) on delete restrict,
  code text not null unique default ('DVM-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12))),
  amount numeric(12,2) not null check (amount > 0),
  status text not null default 'available' check (status in ('available','reserved','redeemed','void')),
  reserved_order_id uuid references public.orders(id) on delete restrict,
  created_at timestamptz not null default now(),
  redeemed_at timestamptz
);
create index if not exists referral_vouchers_owner_status_idx on public.referral_vouchers(owner_id, status, created_at desc);
alter table public.referral_vouchers enable row level security;
grant select on public.referral_vouchers to authenticated;
drop policy if exists "Users view their own vouchers" on public.referral_vouchers;
create policy "Users view their own vouchers" on public.referral_vouchers
 for select to authenticated using (owner_id = (select auth.uid()));

create table if not exists public.davimart_commission_ledger (
  id uuid primary key default gen_random_uuid(),
  entry_type text not null check (entry_type in ('commission_credit','referral_reward_debit')),
  amount numeric(12,2) not null check (amount > 0),
  source_payout_id uuid unique references public.seller_payouts(id) on delete restrict,
  referral_reward_id uuid unique references public.referral_rewards(id) on delete restrict,
  created_at timestamptz not null default now(),
  note text
);
alter table public.davimart_commission_ledger enable row level security;
revoke all on public.davimart_commission_ledger from anon, authenticated;

create table if not exists public.referral_funding_lock (
  singleton boolean primary key default true check (singleton),
  created_at timestamptz not null default now()
);
insert into public.referral_funding_lock(singleton) values (true) on conflict do nothing;
alter table public.referral_funding_lock enable row level security;
revoke all on public.referral_funding_lock from anon, authenticated;

alter table public.orders
  add column if not exists buyer_confirmed_at timestamptz,
  add column if not exists voucher_discount numeric(12,2) not null default 0 check (voucher_discount >= 0),
  add column if not exists referral_voucher_id uuid references public.referral_vouchers(id) on delete restrict;

-- Only allow buyers to change their receipt-confirmation fields, never payment/order totals.
create or replace function private.guard_buyer_order_confirmation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare v_items integer; v_delivered integer;
begin
  if auth.uid() is not null and auth.uid() = old.buyer_id then
    if (to_jsonb(new) - 'buyer_confirmed_at' - 'status' - 'updated_at')
       is distinct from
       (to_jsonb(old) - 'buyer_confirmed_at' - 'status' - 'updated_at') then
      raise exception 'Buyers may only confirm receipt of their own order';
    end if;
    if new.buyer_confirmed_at is distinct from old.buyer_confirmed_at then
      if old.buyer_confirmed_at is not null or new.buyer_confirmed_at is null
         or new.status <> 'delivered' or old.payment_status <> 'success'
         or coalesce(old.inventory_status,'') <> 'deducted'
         or old.status in ('cancelled','refunded') then
        raise exception 'This order cannot be confirmed';
      end if;
      select count(*), count(*) filter (where seller_fulfillment_status='delivered')
        into v_items,v_delivered from public.order_items where order_id=old.id;
      if v_items=0 or v_items<>v_delivered then
        raise exception 'All items must be marked delivered before receipt confirmation';
      end if;
    elsif new.status is distinct from old.status then
      raise exception 'Buyers cannot change order status directly';
    end if;
  end if;
  return new;
end;
$$;
revoke all on function private.guard_buyer_order_confirmation() from public, anon, authenticated;
drop trigger if exists guard_buyer_order_confirmation on public.orders;
create trigger guard_buyer_order_confirmation
before update on public.orders
for each row execute function private.guard_buyer_order_confirmation();

drop policy if exists "Buyers confirm receipt on their own orders" on public.orders;
create policy "Buyers confirm receipt on their own orders" on public.orders
 for update to authenticated
 using (buyer_id = (select auth.uid()))
 with check (buyer_id = (select auth.uid()));

create or replace function public.confirm_order_receipt(p_order_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_order public.orders%rowtype;
  v_item_count integer;
  v_delivered_count integer;
  v_product_count integer;
begin
  if (select auth.uid()) is null then raise exception 'Sign in required'; end if;
  select * into v_order from public.orders
   where id = p_order_id and buyer_id = (select auth.uid()) for update;
  if not found then raise exception 'Order not found'; end if;
  if v_order.buyer_confirmed_at is not null then
    return jsonb_build_object('ok', true, 'already_confirmed', true);
  end if;
  if v_order.payment_status <> 'success'
     or coalesce(v_order.inventory_status, '') <> 'deducted'
     or v_order.status in ('cancelled','refunded') then
    raise exception 'Only successfully paid orders can be confirmed';
  end if;
  select count(*),
         count(*) filter (where oi.seller_fulfillment_status = 'delivered'),
         count(*) filter (where l.listing_type = 'product')
    into v_item_count, v_delivered_count, v_product_count
  from public.order_items oi
  left join public.listings l on l.id = oi.listing_id
  where oi.order_id = p_order_id;
  if v_item_count = 0 or v_item_count <> v_delivered_count then
    raise exception 'All items must be marked delivered before you confirm receipt';
  end if;
  update public.orders
    set buyer_confirmed_at = now(), status = 'delivered', updated_at = now()
    where id = p_order_id;
  return jsonb_build_object('ok', true, 'confirmed', true, 'eligible_for_referral_reward', v_product_count = v_item_count);
end;
$$;
revoke all on function public.confirm_order_receipt(uuid) from public, anon;
grant execute on function public.confirm_order_receipt(uuid) to authenticated;

create or replace function public.ensure_my_referral_code()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := (select auth.uid());
  v_type text := 'buyer';
  v_code public.referral_codes%rowtype;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  select case when p.role = 'seller' and p.seller_status = 'approved' then 'seller' else 'buyer' end
    into v_type from public.profiles p where p.id = v_user;
  insert into public.referral_codes(user_id, account_type)
    values (v_user, coalesce(v_type,'buyer'))
    on conflict (user_id) do nothing;
  select * into v_code from public.referral_codes where user_id = v_user;
  return jsonb_build_object('code',v_code.code,'account_type',v_code.account_type);
end;
$$;
revoke all on function public.ensure_my_referral_code() from public, anon;
grant execute on function public.ensure_my_referral_code() to authenticated;


create or replace function public.record_referral_visit(p_code text, p_visitor_id uuid, p_landing_path text default '/')
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare v_code text := upper(trim(coalesce(p_code,'')));
begin
 if p_visitor_id is null or length(coalesce(p_landing_path,'')) > 500 then
   raise exception 'Invalid referral visit';
 end if;
 if not exists(select 1 from public.referral_code_directory d where d.code=v_code) then
   return jsonb_build_object('recorded',false);
 end if;
 insert into public.referral_clicks(referral_code,visitor_id,landing_path)
 values(v_code,p_visitor_id,left(coalesce(p_landing_path,'/'),500))
 on conflict(referral_code,visitor_id) do nothing;
 return jsonb_build_object('recorded',true);
end;
$$;
revoke all on function public.record_referral_visit(text,uuid,text) from public;
grant execute on function public.record_referral_visit(text,uuid,text) to anon, authenticated;

create or replace function public.apply_my_referral_code(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := (select auth.uid());
  v_referrer uuid;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  select d.referrer_id into v_referrer
    from public.referral_code_directory d
   where d.code = upper(trim(coalesce(p_code,'')));
  if v_referrer is null then return jsonb_build_object('applied',false,'reason','invalid_code'); end if;
  if v_referrer = v_user then return jsonb_build_object('applied',false,'reason','self_referral'); end if;
  insert into public.referral_attributions(referrer_id,referred_user_id,referral_code)
    values (v_referrer,v_user,upper(trim(p_code)))
    on conflict (referred_user_id) do nothing;
  if not found then return jsonb_build_object('applied',false,'reason','already_attributed'); end if;
  return jsonb_build_object('applied',true);
end;
$$;
revoke all on function public.apply_my_referral_code(text) from public, anon;
revoke all on function public.apply_my_referral_code(text) from public, anon;
grant execute on function public.apply_my_referral_code(text) to authenticated;
revoke all on function public.ensure_my_referral_code() from public, anon;
grant execute on function public.ensure_my_referral_code() to authenticated;

create or replace function public.get_my_referral_summary()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := (select auth.uid());
  v_code public.referral_codes%rowtype;
  v_result jsonb;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  select * into v_code from public.referral_codes where user_id = v_user;
  if not found then
    return jsonb_build_object('code',null,'account_type',null,'visits',0,'registrations',0,
      'qualified_customers',0,'customers','[]'::jsonb,'rewards','[]'::jsonb,'vouchers','[]'::jsonb);
  end if;
  select jsonb_build_object(
    'code',v_code.code,
    'account_type',v_code.account_type,
    'visits',(select count(*) from public.referral_clicks c where c.referral_code=v_code.code),
    'registrations',(select count(*) from public.referral_attributions a where a.referrer_id=v_user),
    'qualified_customers',(select count(*) from (
      select ro.referred_user_id
        from public.referral_orders ro
        join public.referral_attributions a on a.id=ro.attribution_id
        join public.orders o on o.id=ro.order_id
       where a.referrer_id=v_user
         and o.payment_status='success' and o.status='delivered'
         and o.buyer_confirmed_at is not null
       group by ro.referred_user_id
      having sum(greatest(o.subtotal-coalesce(o.voucher_discount,0),0))>=50000
    ) q),
    'customers',coalesce((
      select jsonb_agg(jsonb_build_object(
        'label','Referral '||c.customer_number,
        'spend',c.spend,
        'remaining',greatest(50000-c.spend,0),
        'eligible',c.spend>=50000,
        'confirmed_orders',c.confirmed_orders
      ) order by c.customer_number)
      from (
        select row_number() over(order by a.created_at,a.id) as customer_number,
          coalesce(sum(greatest(o.subtotal-coalesce(o.voucher_discount,0),0)),0) as spend,
          count(o.id) as confirmed_orders
        from public.referral_attributions a
        left join public.referral_orders ro on ro.attribution_id=a.id
        left join public.orders o on o.id=ro.order_id
          and o.payment_status='success' and o.status='delivered'
          and o.buyer_confirmed_at is not null
        where a.referrer_id=v_user
        group by a.id,a.created_at
      ) c
    ),'[]'::jsonb),
    'rewards',coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'type',r.reward_type,'amount',r.amount,'status',r.status,'created_at',r.created_at) order by r.created_at desc)
      from public.referral_rewards r where r.referrer_id=v_user),'[]'::jsonb),
    'vouchers',coalesce((
      select jsonb_agg(jsonb_build_object(
        'id',v.id,'code',v.code,'amount',v.amount,'status',v.status,'reward_type',r.reward_type,'created_at',v.created_at,
        'referred_spend',coalesce(sp.spend,0),
        'eligible',case when r.reward_type='five_customer_milestone'
          then coalesce(sp.milestone_customers,0)>=5 else coalesce(sp.spend,0)>=50000 end,
        'remaining',case when r.reward_type='five_customer_milestone'
          then greatest(5-coalesce(sp.milestone_customers,0),0)*50000
          else greatest(50000-coalesce(sp.spend,0),0) end,
        'qualified_customers',coalesce(sp.milestone_customers,0),
        'redemption_min',50000,'redemption_max',100000
      ) order by v.created_at desc)
      from public.referral_vouchers v
      join public.referral_rewards r on r.id=v.reward_id
      left join lateral (
        select
          coalesce(sum(greatest(o.subtotal-coalesce(o.voucher_discount,0),0))
            filter(where ro.referred_user_id=r.referred_user_id),0) as spend,
          (select count(*) from (
            select ro2.referred_user_id
              from public.referral_orders ro2
              join public.referral_attributions a2 on a2.id=ro2.attribution_id
              join public.orders o2 on o2.id=ro2.order_id
             where a2.referrer_id=v.owner_id
               and o2.payment_status='success' and o2.status='delivered'
               and o2.buyer_confirmed_at is not null
             group by ro2.referred_user_id
            having sum(greatest(o2.subtotal-coalesce(o2.voucher_discount,0),0))>=50000
          ) q) as milestone_customers
        from public.referral_orders ro
        join public.orders o on o.id=ro.order_id
        where ro.referred_user_id=r.referred_user_id
          and o.payment_status='success' and o.status='delivered'
          and o.buyer_confirmed_at is not null
      ) sp on true
      where v.owner_id=v_user
    ),'[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$$;
revoke all on function public.get_my_referral_summary() from public, anon;
grant execute on function public.get_my_referral_summary() to authenticated;

create or replace function private.sync_referral_code_directory()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.referral_code_directory(code,referrer_id,account_type)
  values (new.code,new.user_id,new.account_type)
  on conflict (code) do update set account_type=excluded.account_type;
  return new;
end;
$$;
revoke all on function private.sync_referral_code_directory() from public, anon, authenticated;
drop trigger if exists sync_referral_code_directory on public.referral_codes;
create trigger sync_referral_code_directory after insert or update of account_type,code
on public.referral_codes for each row execute function private.sync_referral_code_directory();

create or replace function private.sync_referral_owner_type()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare v_type text;
begin
  select case when p.role='seller' and p.seller_status='approved' then 'seller' else 'buyer' end
    into v_type from public.profiles p where p.id=new.id;
  update public.referral_codes set account_type=coalesce(v_type,'buyer') where user_id=new.id;
  return new;
end;
$$;
revoke all on function private.sync_referral_owner_type() from public, anon, authenticated;
drop trigger if exists sync_referral_owner_type on public.profiles;
create trigger sync_referral_owner_type after update of role,seller_status
on public.profiles for each row execute function private.sync_referral_owner_type();

create or replace function private.apply_signup_referral()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare v_code text;
declare v_referrer uuid;
begin
  v_code := upper(trim(coalesce(new.raw_user_meta_data->>'referral_code','')));
  if v_code = '' then return new; end if;
  select d.referrer_id into v_referrer from public.referral_code_directory d where d.code=v_code;
  if v_referrer is not null and v_referrer <> new.id then
    insert into public.referral_attributions(referrer_id,referred_user_id,referral_code)
    values (v_referrer,new.id,v_code)
    on conflict (referred_user_id) do nothing;
  end if;
  return new;
end;
$$;
revoke all on function private.apply_signup_referral() from public, anon, authenticated;
drop trigger if exists apply_signup_referral on auth.users;
create trigger apply_signup_referral after insert on auth.users
for each row execute function private.apply_signup_referral();

create or replace function private.process_pending_referral_rewards()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_reward record;
  v_balance numeric(12,2);
begin
  perform 1 from public.referral_funding_lock where singleton=true for update;
  for v_reward in
    select * from public.referral_rewards
     where status='pending'
     order by created_at,id
     for update
  loop
    select coalesce(sum(case when entry_type='commission_credit' then amount else -amount end),0)
      into v_balance from public.davimart_commission_ledger;
    if v_balance >= v_reward.amount then
      insert into public.davimart_commission_ledger(entry_type,amount,referral_reward_id,note)
      values ('referral_reward_debit',v_reward.amount,v_reward.id,'Funded referral voucher from retained DAVIMART commission');
      insert into public.referral_vouchers(reward_id,owner_id,amount)
      values (v_reward.id,v_reward.referrer_id,v_reward.amount);
      update public.referral_rewards set status='issued',issued_at=now() where id=v_reward.id;
    end if;
  end loop;
end;
$$;
revoke all on function private.process_pending_referral_rewards() from public, anon, authenticated;

create or replace function private.credit_retained_commission_from_payout()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status='paid' and new.paid_at is not null and new.commission_amount > 0
     and exists (
       select 1 from public.orders o
       where o.id=new.order_id and o.payment_status='success'
         and o.status='delivered' and o.buyer_confirmed_at is not null
     )
     and (tg_op = 'INSERT' or old.status is distinct from new.status
          or old.commission_amount is distinct from new.commission_amount
          or old.paid_at is distinct from new.paid_at) then
    insert into public.davimart_commission_ledger(entry_type,amount,source_payout_id,note)
    values ('commission_credit',new.commission_amount,new.id,'Commission retained from paid seller payout after buyer-confirmed delivery')
    on conflict (source_payout_id) do nothing;
    perform private.process_pending_referral_rewards();
  end if;
  return new;
end;
$$;
revoke all on function private.credit_retained_commission_from_payout() from public, anon, authenticated;
drop trigger if exists credit_retained_commission_from_payout on public.seller_payouts;
create trigger credit_retained_commission_from_payout after insert or update on public.seller_payouts
for each row execute function private.credit_retained_commission_from_payout();

create or replace function private.qualify_confirmed_referral_order()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attribution public.referral_attributions%rowtype;
  v_items integer;
  v_delivered integer;
  v_products integer;
  v_customers integer;
begin
  if old.buyer_confirmed_at is not null or new.buyer_confirmed_at is null then return new; end if;
  if new.payment_status <> 'success' or new.inventory_status <> 'deducted'
     or new.status <> 'delivered' then return new; end if;
  select count(*),
         count(*) filter (where oi.seller_fulfillment_status='delivered'),
         count(*) filter (where l.listing_type='product')
    into v_items,v_delivered,v_products
  from public.order_items oi
  left join public.listings l on l.id=oi.listing_id
  where oi.order_id=new.id;
  if v_items=0 or v_items<>v_delivered or v_items<>v_products then return new; end if;
  select * into v_attribution from public.referral_attributions
   where referred_user_id=new.buyer_id;
  if not found then return new; end if;
  insert into public.referral_orders(attribution_id,order_id,referred_user_id)
  values (v_attribution.id,new.id,new.buyer_id)
  on conflict (order_id) do nothing;
  if not found then return new; end if;
  insert into public.referral_rewards(referrer_id,reward_type,amount,referred_user_id)
  values (v_attribution.referrer_id,'first_referred_purchase',500,new.buyer_id)
  on conflict do nothing;
  select count(*) into v_customers
    from (
      select a.referred_user_id
        from public.referral_attributions a
        join public.referral_orders ro on ro.attribution_id=a.id
        join public.orders o on o.id=ro.order_id
       where a.referrer_id=v_attribution.referrer_id
         and o.payment_status='success' and o.status='delivered'
         and o.buyer_confirmed_at is not null
       group by a.referred_user_id
      having sum(greatest(o.subtotal-coalesce(o.voucher_discount,0),0)) >= 50000
    ) qualified;
  if v_customers >= 5 then
    insert into public.referral_rewards(referrer_id,reward_type,amount,referred_user_id,milestone_count)
    values (v_attribution.referrer_id,'five_customer_milestone',2500,new.buyer_id,5)
    on conflict do nothing;
  end if;
  perform private.process_pending_referral_rewards();
  return new;
end;
$$;
revoke all on function private.qualify_confirmed_referral_order() from public, anon, authenticated;
drop trigger if exists qualify_confirmed_referral_order on public.orders;
create trigger qualify_confirmed_referral_order
after update of buyer_confirmed_at on public.orders
for each row execute function private.qualify_confirmed_referral_order();

comment on table public.referral_codes is 'One stable share code per DAVIMART account; seller type is assigned only from the trusted profile.';
comment on table public.referral_attributions is 'One immutable first-referrer attribution per newly registered account.';
comment on table public.referral_orders is 'Only paid, fully delivered, buyer-confirmed product orders qualify.';
comment on table public.davimart_commission_ledger is 'Auditable retained-commission credits and referral-reward debits; never seller funds or product principal.';
comment on table public.referral_vouchers is 'Vouchers issued only after the retained DAVIMART commission ledger can fully fund them.';


-- Voucher reservation is performed only by the trusted checkout Edge Function.
-- The referred customer's qualifying spend is cumulative, net of voucher discounts.
create or replace function public.reserve_referral_voucher(
  p_order_id uuid, p_buyer_id uuid, p_voucher_code text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders%rowtype;
  v_voucher public.referral_vouchers%rowtype;
  v_reward public.referral_rewards%rowtype;
  v_spend numeric(12,2);
  v_qualified_customers integer;
  v_discount numeric(12,2);
  v_payable numeric(12,2);
begin
  if p_order_id is null or p_buyer_id is null or nullif(trim(p_voucher_code),'') is null then
    raise exception 'A valid order, buyer and voucher code are required';
  end if;
  select * into v_order from public.orders
   where id=p_order_id and buyer_id=p_buyer_id for update;
  if not found or v_order.status<>'pending_payment' or v_order.payment_status<>'pending' then
    raise exception 'Checkout order is not eligible for a voucher';
  end if;
  if v_order.referral_voucher_id is not null or coalesce(v_order.voucher_discount,0)>0 then
    raise exception 'Only one voucher can be used per order';
  end if;
  if v_order.subtotal < 50000 or v_order.subtotal > 100000 then
    raise exception 'Voucher redemption requires a product subtotal between ₦50,000 and ₦100,000';
  end if;
  select * into v_voucher from public.referral_vouchers
   where code=upper(trim(p_voucher_code)) and owner_id=p_buyer_id for update;
  if not found or v_voucher.status<>'available' then
    raise exception 'Voucher not found or no longer available';
  end if;
  select * into v_reward from public.referral_rewards
   where id=v_voucher.reward_id and status='issued' for update;
  if not found or v_reward.referred_user_id is null then
    raise exception 'This voucher is not eligible for redemption';
  end if;
  select coalesce(sum(greatest(o.subtotal-coalesce(o.voucher_discount,0),0)),0)
    into v_spend
    from public.referral_orders ro
    join public.orders o on o.id=ro.order_id
   where ro.referred_user_id=v_reward.referred_user_id
     and o.payment_status='success' and o.status='delivered'
     and o.buyer_confirmed_at is not null;
  if v_reward.reward_type='five_customer_milestone' then
    select count(*) into v_qualified_customers
      from (
        select ro.referred_user_id
          from public.referral_orders ro
          join public.referral_attributions a on a.id=ro.attribution_id
          join public.orders o on o.id=ro.order_id
         where a.referrer_id=v_voucher.owner_id
           and o.payment_status='success' and o.status='delivered'
           and o.buyer_confirmed_at is not null
         group by ro.referred_user_id
        having sum(greatest(o.subtotal-coalesce(o.voucher_discount,0),0)) >= 50000
      ) eligible_customers;
    if v_qualified_customers < 5 then
      raise exception 'All five referred customers must each complete ₦50,000 in confirmed purchases before the milestone voucher can be used';
    end if;
  elsif v_spend < 50000 then
    raise exception 'The referred customer must first complete ₦50,000 in confirmed purchases';
  end if;
  v_discount := least(v_voucher.amount,v_order.subtotal);
  v_payable := round(v_order.subtotal + coalesce(v_order.delivery_fee,0) - v_discount,2);
  if v_payable < 100 then raise exception 'The remaining Paystack payment is below ₦100'; end if;
  update public.referral_vouchers
     set status='reserved',reserved_order_id=p_order_id
   where id=v_voucher.id;
  update public.orders
     set referral_voucher_id=v_voucher.id,voucher_discount=v_discount,total=v_payable,updated_at=now()
   where id=p_order_id;
  return jsonb_build_object('ok',true,'voucher_id',v_voucher.id,
    'discount',v_discount,'payable_total',v_payable,'referred_spend',v_spend);
end;
$$;
revoke all on function public.reserve_referral_voucher(uuid,uuid,text) from public, anon, authenticated;
grant execute on function public.reserve_referral_voucher(uuid,uuid,text) to service_role;

create or replace function public.release_referral_voucher(p_order_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare v_order public.orders%rowtype; v_voucher public.referral_vouchers%rowtype;
begin
  select * into v_order from public.orders where id=p_order_id for update;
  if not found then return jsonb_build_object('released',false,'reason','order_not_found'); end if;
  if v_order.payment_status='success' then
    return jsonb_build_object('released',false,'reason','payment_already_successful');
  end if;
  if v_order.referral_voucher_id is null then return jsonb_build_object('released',false,'reason','no_voucher'); end if;
  select * into v_voucher from public.referral_vouchers
   where id=v_order.referral_voucher_id for update;
  if found and v_voucher.status='reserved' and v_voucher.reserved_order_id=p_order_id then
    update public.referral_vouchers set status='available',reserved_order_id=null where id=v_voucher.id;
    update public.orders set referral_voucher_id=null,voucher_discount=0,
      total=subtotal+coalesce(delivery_fee,0),updated_at=now() where id=p_order_id;
    return jsonb_build_object('released',true);
  end if;
  return jsonb_build_object('released',false,'reason','voucher_not_reserved');
end;
$$;
revoke all on function public.release_referral_voucher(uuid) from public, anon, authenticated;
grant execute on function public.release_referral_voucher(uuid) to service_role;

create or replace function private.sync_referral_voucher_order_state()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare v_voucher public.referral_vouchers%rowtype;
begin
  if new.referral_voucher_id is null then return new; end if;
  select * into v_voucher from public.referral_vouchers where id=new.referral_voucher_id for update;
  if not found then return new; end if;
  if new.payment_status='success' and old.payment_status is distinct from new.payment_status
     and v_voucher.status='reserved' and v_voucher.reserved_order_id=new.id then
    update public.referral_vouchers set status='redeemed',redeemed_at=now() where id=v_voucher.id;
    update public.referral_rewards set status='redeemed' where id=v_voucher.reward_id;
  elsif (new.status='cancelled' and old.status is distinct from new.status)
     and new.payment_status<>'success'
     and v_voucher.status='reserved' and v_voucher.reserved_order_id=new.id then
    -- Keep the cancelled order's discount snapshot for audit; only release the voucher.
    update public.referral_vouchers set status='available',reserved_order_id=null where id=v_voucher.id;
  elsif (new.status='refunded' or new.payment_status='reversed')
     and (old.status is distinct from new.status or old.payment_status is distinct from new.payment_status)
     and v_voucher.status='redeemed' then
    update public.referral_vouchers set status='void' where id=v_voucher.id;
    update public.referral_rewards set status='cancelled' where id=v_voucher.reward_id;
  end if;
  return new;
end;
$$;
revoke all on function private.sync_referral_voucher_order_state() from public, anon, authenticated;
drop trigger if exists sync_referral_voucher_order_state on public.orders;
create trigger sync_referral_voucher_order_state
after update of payment_status,status on public.orders
for each row execute function private.sync_referral_voucher_order_state();

comment on function public.reserve_referral_voucher(uuid,uuid,text) is 'Service-role-only checkout validation: verifies referred customer cumulative spend and reserves one voucher against a ₦50,000–₦100,000 product order.';


-- Commission credits are posted only when BOTH the seller payout is marked paid
-- and the related order is paid, delivered and buyer-confirmed, regardless of event order.
create or replace function private.credit_all_eligible_retained_commission()
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.davimart_commission_ledger(entry_type,amount,source_payout_id,note)
  select 'commission_credit',sp.commission_amount,sp.id,
         'Commission retained from paid seller payout after buyer-confirmed delivery'
    from public.seller_payouts sp
    join public.orders o on o.id=sp.order_id
   where sp.status='paid' and sp.paid_at is not null and sp.commission_amount>0
     and o.payment_status='success' and o.status='delivered'
     and o.buyer_confirmed_at is not null
  on conflict (source_payout_id) do nothing;
  perform private.process_pending_referral_rewards();
end;
$$;
revoke all on function private.credit_all_eligible_retained_commission() from public, anon, authenticated;

create or replace function private.credit_retained_commission_from_payout()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.credit_all_eligible_retained_commission();
  return new;
end;
$$;
revoke all on function private.credit_retained_commission_from_payout() from public, anon, authenticated;

create or replace function private.credit_retained_commission_after_buyer_confirmation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.buyer_confirmed_at is not null and old.buyer_confirmed_at is null then
    perform private.credit_all_eligible_retained_commission();
  end if;
  return new;
end;
$$;
revoke all on function private.credit_retained_commission_after_buyer_confirmation() from public, anon, authenticated;
drop trigger if exists credit_retained_commission_after_buyer_confirmation on public.orders;
create trigger credit_retained_commission_after_buyer_confirmation
after update of buyer_confirmed_at on public.orders
for each row execute function private.credit_retained_commission_after_buyer_confirmation();


-- Move an order to delivered only after every seller-managed line is delivered.
-- The buyer must then explicitly confirm receipt before referral qualification.
create or replace function private.sync_order_status_from_item_fulfillment()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_total integer;
  v_delivered integer;
  v_shipped integer;
  v_processing integer;
begin
  select count(*),
         count(*) filter(where seller_fulfillment_status='delivered'),
         count(*) filter(where seller_fulfillment_status='shipped'),
         count(*) filter(where seller_fulfillment_status in ('accepted','processing'))
    into v_total,v_delivered,v_shipped,v_processing
    from public.order_items where order_id=new.order_id;
  if v_total>0 and v_delivered=v_total then
    update public.orders set status='delivered',updated_at=now()
     where id=new.order_id and payment_status='success'
       and status not in ('cancelled','refunded','delivered');
  elsif v_shipped>0 then
    update public.orders set status='shipped',updated_at=now()
     where id=new.order_id and payment_status='success'
       and status not in ('cancelled','refunded','delivered');
  elsif v_processing>0 then
    update public.orders set status='processing',updated_at=now()
     where id=new.order_id and payment_status='success'
       and status not in ('cancelled','refunded','delivered');
  end if;
  return new;
end;
$$;
revoke all on function private.sync_order_status_from_item_fulfillment() from public, anon, authenticated;
drop trigger if exists sync_order_status_from_item_fulfillment on public.order_items;
create trigger sync_order_status_from_item_fulfillment
after update of seller_fulfillment_status on public.order_items
for each row execute function private.sync_order_status_from_item_fulfillment();

