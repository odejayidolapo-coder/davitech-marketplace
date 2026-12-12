-- Track Paystack refunds independently from order cancellation.
create table if not exists public.order_refunds (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references public.orders(id) on delete restrict,
  cancellation_request_id uuid not null unique references public.order_cancellation_requests(id) on delete restrict,
  refund_reference text not null unique,
  amount_kobo bigint not null check (amount_kobo > 0),
  status text not null default 'queued' check (status in ('queued','pending','processing','needs-attention','failed','processed')),
  paystack_refund_id bigint,
  provider_message text,
  provider_payload jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.order_refunds enable row level security;
revoke all on public.order_refunds from anon, authenticated;
grant all on public.order_refunds to service_role;

create or replace function public.prepare_order_refund(p_request_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_request public.order_cancellation_requests%rowtype;
  v_order public.orders%rowtype;
  v_refund public.order_refunds%rowtype;
  v_ref text;
  v_amount bigint;
begin
  if (select auth.uid()) is distinct from '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid then
    raise exception 'Admin access required';
  end if;
  select * into v_request from public.order_cancellation_requests where id=p_request_id for update;
  if not found or v_request.status <> 'approved' then
    raise exception 'Only an approved cancellation can be refunded';
  end if;
  select * into v_order from public.orders where id=v_request.order_id for update;
  if not found or v_order.buyer_id<>v_request.buyer_id
     or v_order.payment_status<>'success'
     or v_order.status<>'cancelled'
     or v_order.inventory_status<>'refund_required'
     or nullif(v_order.paystack_reference,'') is null then
    raise exception 'Order is not eligible for a Paystack refund';
  end if;
  if exists (
    select 1 from public.order_items
    where order_id=v_order.id
      and lower(coalesce(seller_fulfillment_status,'')) in ('shipped','delivered')
  ) then
    raise exception 'A shipped or delivered item cannot use automatic cancellation refund';
  end if;
  v_amount := round(v_order.total * 100)::bigint;
  if v_amount <= 0 then raise exception 'Invalid refund amount'; end if;
  select * into v_refund from public.order_refunds where order_id=v_order.id for update;
  if not found then
    v_ref := 'DVM-REF-' || upper(replace(gen_random_uuid()::text,'-',''));
    insert into public.order_refunds(order_id,cancellation_request_id,refund_reference,amount_kobo,status)
    values(v_order.id,v_request.id,v_ref,v_amount,'queued')
    returning * into v_refund;
  end if;
  return jsonb_build_object('ok',true,'order_id',v_order.id,'order_reference',v_order.paystack_reference,
    'refund_reference',v_refund.refund_reference,'amount_kobo',v_refund.amount_kobo,'status',v_refund.status);
end;
$function$;
revoke all on function public.prepare_order_refund(uuid) from public, anon;
grant execute on function public.prepare_order_refund(uuid) to authenticated;

create or replace function public.review_order_cancellation(p_request_id uuid, p_decision text, p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_request public.order_cancellation_requests%rowtype;
  v_order public.orders%rowtype;
begin
  if (select auth.uid()) is distinct from '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid then
    raise exception 'Admin access required';
  end if;
  if p_decision not in ('approved','rejected') then raise exception 'Decision must be approved or rejected'; end if;
  select * into v_request from public.order_cancellation_requests where id=p_request_id for update;
  if not found or v_request.status <> 'pending' then raise exception 'This cancellation request is no longer pending'; end if;
  if p_decision='approved' then
    select * into v_order from public.orders where id=v_request.order_id for update;
    if not found or v_order.buyer_id<>v_request.buyer_id or v_order.payment_status<>'success'
       or v_order.status not in ('paid','processing') or v_order.inventory_status<>'deducted'
       or nullif(v_order.paystack_reference,'') is null then
      raise exception 'Order is no longer eligible for cancellation';
    end if;
    if exists (select 1 from public.order_items where order_id=v_order.id
       and lower(coalesce(seller_fulfillment_status,'')) in ('shipped','delivered')) then
      raise exception 'Cancellation is unavailable because an item has shipped or been delivered';
    end if;
    update public.orders set status='cancelled',inventory_status='refund_required',updated_at=now() where id=v_order.id;
  end if;
  update public.order_cancellation_requests set status=p_decision,
    admin_note=nullif(trim(coalesce(p_note,'')), ''),reviewed_by=(select auth.uid()),
    reviewed_at=now(),updated_at=now() where id=p_request_id;
  return jsonb_build_object('ok',true,'decision',p_decision,'refund_required',p_decision='approved');
end;
$function$;
revoke all on function public.review_order_cancellation(uuid,text,text) from public, anon;
grant execute on function public.review_order_cancellation(uuid,text,text) to authenticated;
