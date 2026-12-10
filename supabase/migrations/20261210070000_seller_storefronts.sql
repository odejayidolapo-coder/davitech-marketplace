-- DAVIMART public seller storefronts.
-- Sellers choose a public shop name and share a stable slug URL.
-- Only currently approved sellers with at least one approved product are visible publicly.

create table public.seller_storefronts (
  seller_id uuid primary key references public.profiles(id) on delete cascade,
  shop_name text not null check (char_length(btrim(shop_name)) between 2 and 80),
  shop_slug text not null unique check (
    char_length(shop_slug) between 3 and 50
    and shop_slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'
  ),
  description text not null default '' check (char_length(description) <= 500),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.seller_storefronts enable row level security;

grant select on public.seller_storefronts to anon, authenticated;
grant insert, update on public.seller_storefronts to authenticated;

create policy "Sellers can view their own storefront"
on public.seller_storefronts
for select
to authenticated
using (seller_id = (select auth.uid()));

create policy "Approved sellers can create their storefront"
on public.seller_storefronts
for insert
to authenticated
with check (
  seller_id = (select auth.uid())
  and exists (
    select 1 from public.profiles p
    where p.id = (select auth.uid())
      and p.seller_status = 'approved'
  )
);

create policy "Approved sellers can update their storefront"
on public.seller_storefronts
for update
to authenticated
using (seller_id = (select auth.uid()))
with check (
  seller_id = (select auth.uid())
  and exists (
    select 1 from public.profiles p
    where p.id = (select auth.uid())
      and p.seller_status = 'approved'
  )
);

create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to anon, authenticated;

create or replace function private.seller_storefront_is_public(p_seller_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.profiles p
    where p.id = p_seller_id
      and p.seller_status = 'approved'
  )
  and exists (
    select 1
    from public.listings l
    where l.seller_id = p_seller_id
      and l.status = 'approved'
      and l.listing_type = 'product'
  );
$$;

revoke all on function private.seller_storefront_is_public(uuid) from public;
grant execute on function private.seller_storefront_is_public(uuid) to anon, authenticated;

create policy "Public can view storefronts with approved listings"
on public.seller_storefronts
for select
to anon, authenticated
using (private.seller_storefront_is_public(seller_id));
