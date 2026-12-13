-- Secure seller controls for existing approved listings.
-- Sellers may update inventory/availability metadata only; approval status,
-- ownership, listing identity, pricing, and order history remain unchanged.
create or replace function public.seller_update_listing_control(p_listing_id uuid, p_control_value text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_listing public.listings%rowtype;
  v_details jsonb;
  v_stock integer;
begin
  if (select auth.uid()) is null then raise exception 'Please sign in to manage this listing'; end if;
  select * into v_listing from public.listings
   where id = p_listing_id and seller_id = (select auth.uid()) for update;
  if not found then raise exception 'Listing not found or you do not own it'; end if;
  if v_listing.status <> 'approved' then raise exception 'You can manage availability after DAVIMART approves the listing'; end if;
  if not exists (select 1 from public.profiles p where p.id = (select auth.uid()) and p.seller_status = 'approved') then
    raise exception 'Your approved seller access is required';
  end if;
  v_details := coalesce(v_listing.listing_details, '{}'::jsonb);
  if v_listing.listing_type = 'product' then
    if p_control_value is null or p_control_value !~ '^(0|[1-9][0-9]{0,6})$' then raise exception 'Enter a whole-number stock quantity from 0 to 9999999'; end if;
    v_stock := p_control_value::integer;
    v_details := jsonb_set(v_details, '{stock_quantity}', to_jsonb(v_stock), true);
  elsif v_listing.listing_type = 'service' then
    if p_control_value is null or p_control_value not in ('available', 'unavailable', 'paused') then raise exception 'Choose a valid service availability status'; end if;
    v_details := jsonb_set(v_details, '{availability_status}', to_jsonb(p_control_value), true);
  elsif v_listing.listing_type = 'property' then
    if p_control_value is null or p_control_value not in ('available', 'reserved', 'sold', 'rented') then raise exception 'Choose a valid property status'; end if;
    v_details := jsonb_set(v_details, '{availability_status}', to_jsonb(p_control_value), true);
  else raise exception 'This listing type cannot be managed here';
  end if;
  update public.listings set listing_details = v_details where id = v_listing.id;
  return v_details;
end;
$$;
revoke all on function public.seller_update_listing_control(uuid, text) from public, anon;
grant execute on function public.seller_update_listing_control(uuid, text) to authenticated;
