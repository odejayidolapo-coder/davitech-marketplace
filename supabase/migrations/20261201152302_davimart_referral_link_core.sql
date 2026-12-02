-- Minimal, safe referral-link foundation. Reward funding and voucher redemption remain disabled
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
grant usage on schema private to postgres, service_role;

-- until the separate finance/payment workflow is audited and activated.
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

create table if not exists public.referral_code_directory (
  code text primary key references public.referral_codes(code) on delete cascade,
  referrer_id uuid not null references auth.users(id) on delete cascade,
  account_type text not null check (account_type in ('buyer','seller')),
  created_at timestamptz not null default now()
);
alter table public.referral_code_directory enable row level security;
revoke all on public.referral_code_directory from anon, authenticated;
grant select (code, account_type) on public.referral_code_directory to anon, authenticated;
drop policy if exists "Referral codes are publicly resolvable" on public.referral_code_directory;
create policy "Referral codes are publicly resolvable" on public.referral_code_directory
  for select to anon, authenticated using (true);

create table if not exists public.referral_clicks (
  id uuid primary key default gen_random_uuid(),
  referral_code text not null references public.referral_code_directory(code) on delete cascade,
  visitor_id uuid not null,
  landing_path text not null default '/',
  clicked_at timestamptz not null default now(),
  unique (referral_code, visitor_id)
);
create index if not exists referral_clicks_code_time_idx
  on public.referral_clicks(referral_code, clicked_at desc);
alter table public.referral_clicks enable row level security;
grant select on public.referral_clicks to authenticated;
drop policy if exists "Referrers view visits for their own code" on public.referral_clicks;
create policy "Referrers view visits for their own code" on public.referral_clicks
  for select to authenticated
  using (exists (
    select 1 from public.referral_codes c
    where c.user_id = (select auth.uid()) and c.code = referral_code
  ));

create table if not exists public.referral_attributions (
  id uuid primary key default gen_random_uuid(),
  referrer_id uuid not null references auth.users(id) on delete restrict,
  referred_user_id uuid not null unique references auth.users(id) on delete cascade,
  referral_code text not null references public.referral_code_directory(code) on delete restrict,
  created_at timestamptz not null default now(),
  constraint referral_no_self_referral check (referrer_id <> referred_user_id)
);
create index if not exists referral_attributions_referrer_idx
  on public.referral_attributions(referrer_id, created_at);
alter table public.referral_attributions enable row level security;
grant select on public.referral_attributions to authenticated;
drop policy if exists "Referrers view their own attributions" on public.referral_attributions;
create policy "Referrers view their own attributions" on public.referral_attributions
  for select to authenticated using (referrer_id = (select auth.uid()));

create or replace function private.sync_referral_code_directory()
returns trigger language plpgsql security definer set search_path = ''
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
create trigger sync_referral_code_directory
  after insert or update of account_type,code on public.referral_codes
  for each row execute function private.sync_referral_code_directory();

create or replace function public.ensure_my_referral_code()
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_user uuid := (select auth.uid());
  v_type text := 'buyer';
  v_code public.referral_codes%rowtype;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  select case when p.role = 'seller' and p.seller_status = 'approved'
    then 'seller' else 'buyer' end into v_type
    from public.profiles p where p.id = v_user;
  insert into public.referral_codes(user_id, account_type)
    values (v_user, coalesce(v_type,'buyer'))
    on conflict (user_id) do update set account_type=excluded.account_type;
  select * into v_code from public.referral_codes where user_id = v_user;
  return jsonb_build_object('code',v_code.code,'account_type',v_code.account_type);
end;
$$;
revoke all on function public.ensure_my_referral_code() from public, anon;
grant execute on function public.ensure_my_referral_code() to authenticated;

create or replace function public.record_referral_visit(
  p_code text, p_visitor_id uuid, p_landing_path text default '/'
)
returns jsonb language plpgsql security definer set search_path = ''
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

create or replace function private.apply_signup_referral()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare v_code text; v_referrer uuid;
begin
  v_code := upper(trim(coalesce(new.raw_user_meta_data->>'referral_code','')));
  if v_code = '' then return new; end if;
  select d.referrer_id into v_referrer
    from public.referral_code_directory d where d.code=v_code;
  if v_referrer is not null and v_referrer <> new.id then
    insert into public.referral_attributions(referrer_id,referred_user_id,referral_code)
      values(v_referrer,new.id,v_code)
      on conflict(referred_user_id) do nothing;
  end if;
  return new;
end;
$$;
revoke all on function private.apply_signup_referral() from public, anon, authenticated;
drop trigger if exists apply_signup_referral on auth.users;
create trigger apply_signup_referral after insert on auth.users
  for each row execute function private.apply_signup_referral();
