-- Complete the safeguarded buyer cancellation and Paystack refund lifecycle.
alter table public.order_cancellation_requests
  add column if not exists auto_approved boolean not null default false;

alter table public.order_refunds
  add column if not exists restore_inventory boolean not null default false,
  add column if not exists inventory_restored_at timestamptz,
  add column if not exists inventory_restore_status text not null default 'not_required',
  add column if not exists submission_attempted_at timestamptz;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.order_refunds'::regclass
      and conname='order_refunds_inventory_restore_status_check'
  ) then
    alter table public.order_refunds
      add constraint order_refunds_inventory_restore_status_check
      check (inventory_restore_status in ('not_required','pending','processing','complete','manual_required'));
  end if;
end $$;

-- Keep refund internals private. Buyers/admins can read only safe status fields.
alter table public.order_refunds enable row level security;
revoke all on public.order_refunds from anon, authenticated;
grant all on public.order_refunds to service_role;
grant select (order_id,status,amount_kobo,refund_reference,provider_message,
              inventory_restore_status,created_at,updated_at)
  on public.order_refunds to authenticated;
drop policy if exists "Buyers and admins can view safe refund status" on public.order_refunds;
create policy "Buyers and admins can view safe refund status"
  on public.order_refunds for select to authenticated
  using (
    exists (
      select 1 from public.orders o
      where o.id=order_refunds.order_id and o.buyer_id=(select auth.uid())
    )
    or (select auth.uid())='4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
  );

-- Retain the existing buyer-only receipt confirmation and unpaid cancellation rules.
-- Add one narrow exception for the secure immediate-cancellation RPC below.
create or replace function private.guard_buyer_order_confirmation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_items integer;
  v_delivered integer;
  v_all_awaiting boolean := false;
  v_valid_unpaid_cancellation boolean := false;
  v_valid_paid_cancellation boolean := false;
begin
  if auth.uid() is not null
     and auth.uid() = old.buyer_id
     and pg_trigger_depth() = 1 then
    select count(*),
           count(*) filter (where seller_fulfillment_status='delivered'),
           count(*) > 0 and bool_and(seller_fulfillment_status='awaiting_acceptance')
      into v_items,v_delivered,v_all_awaiting
      from public.order_items where order_id=old.id;

    v_valid_unpaid_cancellation :=
      old.status = 'pending_payment'
      and old.payment_status in ('pending', 'failed', 'abandoned')
      and coalesce(old.inventory_status, 'pending') = 'pending'
      and old.paystack_transaction_id is null
      and new.status = 'cancelled'
      and new.payment_status = 'abandoned'
      and coalesce(new.inventory_status, 'pending') = 'pending'
      and new.paystack_transaction_id is null
      and new.buyer_confirmed_at is not distinct from old.buyer_confirmed_at
      and (to_jsonb(new) - 'buyer_confirmed_at' - 'status' - 'payment_status' - 'updated_at')
          is not distinct from
          (to_jsonb(old) - 'buyer_confirmed_at' - 'status' - 'payment_status' - 'updated_at');

    v_valid_paid_cancellation :=
      current_setting('davimart.allow_paid_order_cancellation', true) = 'on'
      and old.status = 'paid'
      and old.payment_status = 'success'
      and old.inventory_status = 'deducted'
      and nullif(old.paystack_reference,'') is not null
      and new.status = 'cancelled'
      and new.payment_status = 'success'
      and new.inventory_status = 'refund_required'
      and new.buyer_confirmed_at is not distinct from old.buyer_confirmed_at
      and v_all_awaiting
      and exists (
        select 1 from public.order_cancellation_requests r
        where r.order_id=old.id and r.buyer_id=old.buyer_id
          and r.status='approved' and r.auto_approved=true
      )
      and (to_jsonb(new) - 'buyer_confirmed_at' - 'status' - 'inventory_status' - 'updated_at')
          is not distinct from
          (to_jsonb(old) - 'buyer_confirmed_at' - 'status' - 'inventory_status' - 'updated_at');

    if not v_valid_unpaid_cancellation and not v_valid_paid_cancellation then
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
        if v_items=0 or v_items<>v_delivered then
          raise exception 'All items must be marked delivered before receipt confirmation';
        end if;
      elsif new.status is distinct from old.status then
        raise exception 'Buyers cannot change order status directly';
      end if;
    end if;
  end if;
  return new;
end;
$function$;

create or replace function public.request_immediate_order_cancellation(
  p_order_id uuid,
  p_reason text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_order public.orders%rowtype;
  v_request_id uuid;
  v_count integer;
  v_all_awaiting boolean;
begin
  if auth.uid() is null then raise exception 'Sign in is required'; end if;
  if length(trim(coalesce(p_reason,''))) < 5 then
    raise exception 'Please provide a cancellation reason of at least 5 characters';
  end if;

  select * into v_order
  from public.orders
  where id=p_order_id and buyer_id=auth.uid()
  for update;
  if not found then raise exception 'Order not found for this buyer'; end if;
  if v_order.payment_status<>'success' or v_order.status<>'paid'
     or v_order.inventory_status<>'deducted'
     or nullif(v_order.paystack_reference,'') is null then
    raise exception 'Immediate cancellation is only available for a paid order not yet accepted by the seller';
  end if;

  select count(*),count(*)>0 and bool_and(seller_fulfillment_status='awaiting_acceptance')
    into v_count,v_all_awaiting
    from public.order_items where order_id=v_order.id;
  if v_count=0 or not v_all_awaiting then
    raise exception 'The seller has already accepted or started this order. Please submit a cancellation request for review.';
  end if;

  if exists (
    select 1 from public.order_cancellation_requests
    where order_id=v_order.id and status in ('pending','approved')
  ) or exists (
    select 1 from public.order_refunds where order_id=v_order.id
  ) then
    raise exception 'A cancellation or refund record already exists for this order';
  end if;

  insert into public.order_cancellation_requests(
    order_id,buyer_id,reason,status,admin_note,reviewed_at,auto_approved
  ) values (
    v_order.id,v_order.buyer_id,trim(p_reason),'approved',
    'Automatically approved: payment confirmed and every item was awaiting seller acceptance.',
    now(),true
  ) returning id into v_request_id;

  perform set_config('davimart.allow_paid_order_cancellation','on',true);
  update public.orders
    set status='cancelled',inventory_status='refund_required',updated_at=now()
    where id=v_order.id;

  return jsonb_build_object(
    'ok',true,'request_id',v_request_id,'order_id',v_order.id,
    'message','Order cancelled. The Paystack refund request is being submitted.'
  );
end;
$function$;
revoke all on function public.request_immediate_order_cancellation(uuid,text) from public,anon;
grant execute on function public.request_immediate_order_cancellation(uuid,text) to authenticated;

-- Buyer can prepare only their own automatically approved pre-acceptance cancellation.
-- Admin can prepare a reviewed cancellation, but no shipped/delivered item is eligible.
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
  v_is_admin boolean := (select auth.uid()) = '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid;
  v_all_awaiting boolean;
begin
  select * into v_request
  from public.order_cancellation_requests
  where id=p_request_id for update;
  if not found or v_request.status <> 'approved' then
    raise exception 'Only an approved cancellation can be refunded';
  end if;
  if not v_is_admin and (
    auth.uid() is null or auth.uid()<>v_request.buyer_id or not v_request.auto_approved
  ) then
    raise exception 'Only the buyer of an automatically approved cancellation or an administrator may process this refund';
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

  select count(*)>0 and bool_and(seller_fulfillment_status='awaiting_acceptance')
    into v_all_awaiting
    from public.order_items where order_id=v_order.id;
  if not v_is_admin and not v_all_awaiting then
    raise exception 'Immediate buyer refund is only available before seller acceptance';
  end if;

  v_amount := round(v_order.total * 100)::bigint;
  if v_amount <= 0 then raise exception 'Invalid refund amount'; end if;

  select * into v_refund from public.order_refunds where order_id=v_order.id for update;
  if not found then
    v_ref := 'DVM-REF-' || upper(replace(gen_random_uuid()::text,'-',''));
    insert into public.order_refunds(
      order_id,cancellation_request_id,refund_reference,amount_kobo,status,
      restore_inventory,inventory_restore_status
    ) values (
      v_order.id,v_request.id,v_ref,v_amount,'queued',
      v_request.auto_approved,
      case when v_request.auto_approved then 'pending' else 'manual_required' end
    ) returning * into v_refund;
  elsif v_refund.cancellation_request_id<>v_request.id or v_refund.amount_kobo<>v_amount then
    raise exception 'An existing refund record does not match this cancellation';
  end if;

  return jsonb_build_object(
    'ok',true,'order_id',v_order.id,'order_reference',v_order.paystack_reference,
    'refund_reference',v_refund.refund_reference,'amount_kobo',v_refund.amount_kobo,
    'status',v_refund.status
  );
end;
$function$;
revoke all on function public.prepare_order_refund(uuid) from public,anon;
grant execute on function public.prepare_order_refund(uuid) to authenticated;

-- Paystack refund events are verified by the webhook before this service-role-only RPC.
-- Inventory is restored exactly once only for cancellations made before seller acceptance.
create or replace function public.apply_paystack_refund_event(
  p_transaction_reference text,
  p_status text,
  p_amount_kobo bigint,
  p_currency text,
  p_refund_id bigint,
  p_payload jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_order public.orders%rowtype;
  v_refund public.order_refunds%rowtype;
  v_item record;
  v_listing public.listings%rowtype;
  v_stock integer;
  v_stock_text text;
  v_missing_listing boolean := false;
  v_inventory_complete boolean := false;
  v_code text;
  v_seller record;
  v_message text;
begin
  if coalesce((select auth.jwt()->>'role'),'') <> 'service_role' then
    raise exception 'Service role access required';
  end if;
  if p_status not in ('pending','processing','needs-attention','failed','processed')
     or p_currency<>'NGN' or p_amount_kobo is null or p_amount_kobo<=0 then
    raise exception 'Invalid Paystack refund event';
  end if;

  select * into v_order
  from public.orders where paystack_reference=p_transaction_reference
  for update;
  if not found then return jsonb_build_object('ok',false,'reason','order_not_found'); end if;

  select * into v_refund
  from public.order_refunds where order_id=v_order.id
  for update;
  if not found then return jsonb_build_object('ok',false,'reason','refund_not_tracked'); end if;
  if p_amount_kobo<>v_refund.amount_kobo then
    raise exception 'Paystack refund amount does not match the tracked refund amount';
  end if;
  if v_refund.status='processed' then
    return jsonb_build_object('ok',true,'duplicate',true,'status','processed');
  end if;
  if v_refund.status='failed' and p_status<>'processed' then
    return jsonb_build_object('ok',true,'ignored_stale_event',true,'status','failed');
  end if;
  if v_refund.status='needs-attention' and p_status in ('pending','processing') then
    return jsonb_build_object('ok',true,'ignored_stale_event',true,'status','needs-attention');
  end if;
  if v_refund.status='processing' and p_status='pending' then
    return jsonb_build_object('ok',true,'ignored_stale_event',true,'status','processing');
  end if;

  update public.order_refunds
  set status=p_status,
      paystack_refund_id=coalesce(p_refund_id,paystack_refund_id),
      provider_payload=coalesce(p_payload,'{}'::jsonb),
      provider_message='Paystack refund status: '||p_status,
      updated_at=now()
  where id=v_refund.id;

  v_code:=upper(left(v_order.id::text,8));

  if p_status='processed' then
    if v_refund.restore_inventory and v_refund.inventory_restore_status='pending' then
      update public.order_refunds set inventory_restore_status='processing',updated_at=now()
      where id=v_refund.id;
      for v_item in
        select listing_id,quantity
        from public.order_items
        where order_id=v_order.id and listing_id is not null
        order by listing_id
      loop
        select * into v_listing
        from public.listings where id=v_item.listing_id
        for update;
        if not found then
          v_missing_listing:=true;
        elsif v_listing.listing_type='product' then
          v_stock_text:=coalesce(v_listing.listing_details->>'stock_quantity','1');
          if v_stock_text ~ '^[0-9]+$' then v_stock:=v_stock_text::integer; else v_stock:=1; end if;
          update public.listings
          set listing_details=jsonb_set(
            coalesce(listing_details,'{}'::jsonb),
            '{stock_quantity}',to_jsonb(v_stock+v_item.quantity),true
          )
          where id=v_item.listing_id;
        end if;
      end loop;
      v_inventory_complete:=not v_missing_listing;
      update public.order_refunds
      set inventory_restore_status=case when v_inventory_complete then 'complete' else 'manual_required' end,
          inventory_restored_at=case when v_inventory_complete then now() else null end,
          updated_at=now()
      where id=v_refund.id;
    elsif v_refund.inventory_restore_status='complete' then
      v_inventory_complete:=true;
    else
      -- A previous attempt either did not require restoration or needs manual
      -- stock reconciliation. Never add stock twice on a repeated webhook.
      v_inventory_complete:=false;
    end if;

    update public.orders
    set status='refunded',payment_status='reversed',
        inventory_status=case when v_inventory_complete then 'not_applicable' else 'refund_required' end,
        updated_at=now()
    where id=v_order.id;

    insert into public.notifications(user_id,title,message,notification_type,action_url)
    values(v_order.buyer_id,'Refund processed — #'||v_code,
      'Paystack has marked your DAVIMART refund as processed. Your bank or payment provider may take up to 10 business days to credit the funds. Refund reference: '||v_refund.refund_reference,
      'order_update','account.html');

    for v_seller in
      select distinct seller_id from public.order_items
      where order_id=v_order.id and seller_id is not null
    loop
      insert into public.notifications(user_id,title,message,notification_type,action_url)
      values(v_seller.seller_id,'Order refunded — #'||v_code,
        'Paystack confirmed the refund for this cancelled order. Do not fulfil or dispatch it.',
        'order_update','seller-orders.html');
    end loop;

    if not v_inventory_complete then
      insert into public.notifications(user_id,title,message,notification_type,action_url)
      values('4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid,
        'Inventory follow-up required — #'||v_code,
        'The Paystack refund was processed, but inventory restoration requires manual review. Check the order and refund record before adjusting stock.',
        'order_update','admin.html');
    end if;
    return jsonb_build_object('ok',true,'status','processed','order_id',v_order.id,
      'inventory_restore_status',case when v_inventory_complete then 'complete' else 'manual_required' end);
  end if;

  if p_status='failed' then
    update public.orders
    set payment_status='success',status='cancelled',inventory_status='refund_required',updated_at=now()
    where id=v_order.id;
  end if;

  v_message:=case p_status
    when 'pending' then 'Paystack has received the refund request. The refund is not completed yet.'
    when 'processing' then 'Paystack is processing the refund. The refund is not completed yet.'
    when 'needs-attention' then 'Paystack needs additional information before this refund can proceed. DAVIMART has been alerted.'
    when 'failed' then 'Paystack could not complete this refund. The payment remains successful and DAVIMART must follow up. Do not dispatch this cancelled order.'
    else 'Refund status updated: '||p_status end;

  insert into public.notifications(user_id,title,message,notification_type,action_url)
  values(v_order.buyer_id,'Refund update — #'||v_code,v_message,'order_update','account.html');

  for v_seller in
    select distinct seller_id from public.order_items
    where order_id=v_order.id and seller_id is not null
  loop
    insert into public.notifications(user_id,title,message,notification_type,action_url)
    values(v_seller.seller_id,'Refund update — #'||v_code,
      'The cancellation/refund for order #'||v_code||' is now '||replace(p_status,'-',' ')||
      '. Do not dispatch this cancelled order. Check Seller Orders for details.',
      'order_update','seller-orders.html');
  end loop;

  if p_status in ('needs-attention','failed') then
    insert into public.notifications(user_id,title,message,notification_type,action_url)
    values('4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid,
      'Refund needs admin attention — #'||v_code,v_message,'order_update','admin.html');
  end if;

  return jsonb_build_object('ok',true,'status',p_status,'order_id',v_order.id);
end;
$function$;
revoke all on function public.apply_paystack_refund_event(text,text,bigint,text,bigint,jsonb) from public,anon,authenticated;
grant execute on function public.apply_paystack_refund_event(text,text,bigint,text,bigint,jsonb) to service_role;

create table if not exists public.paystack_refund_webhook_events (
  event_key text primary key,
  refund_reference text,
  event_type text not null,
  received_at timestamptz not null default now()
);
alter table public.paystack_refund_webhook_events enable row level security;
revoke all on public.paystack_refund_webhook_events from public,anon,authenticated;
grant all on public.paystack_refund_webhook_events to service_role;
