-- Admin-reviewed refund requests only. This migration is intended for the refund feature branch
-- and must not be applied to production until isolated tests and rollout review are complete.

-- Private buyer evidence storage. Files are scoped to buyer/order and readable only by
-- the buyer and the DAVIMART administrator. Seller accounts cannot read receipts.
-- Server-side kill switch. The feature stays disabled after migration until explicitly enabled.
create table if not exists public.davimart_refund_feature_flags (
  feature_key text primary key,
  enabled boolean not null default false,
  updated_at timestamptz not null default now()
);
insert into public.davimart_refund_feature_flags(feature_key,enabled)
values('buyer_refund_requests',false)
on conflict(feature_key) do nothing;
alter table public.davimart_refund_feature_flags enable row level security;
revoke all on table public.davimart_refund_feature_flags from public,anon,authenticated;

alter table public.order_cancellation_requests
  add column if not exists evidence_path text;

-- Full bank details are isolated from buyer/seller-facing tables and readable only by the admin.
-- The buyer request RPC writes this row; browser clients cannot insert, update or delete it.
create table if not exists public.order_refund_bank_details (
  request_id uuid primary key references public.order_cancellation_requests(id) on delete cascade,
  buyer_id uuid not null references auth.users(id) on delete restrict,
  bank_name text not null check (char_length(trim(bank_name)) between 2 and 100),
  account_number text not null check (account_number ~ '^[0-9]{10}

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('davimart-refund-evidence','davimart-refund-evidence',false,5242880,
       array['image/jpeg','image/png','image/webp','application/pdf'])
on conflict(id) do update set
  public=false,file_size_limit=5242880,
  allowed_mime_types=array['image/jpeg','image/png','image/webp','application/pdf'];

drop policy if exists "Refund evidence buyer upload" on storage.objects;
create policy "Refund evidence buyer upload" on storage.objects
for insert to authenticated
with check (
  bucket_id='davimart-refund-evidence'
  and (storage.foldername(name))[1]=(select auth.uid())::text
  and exists (
    select 1 from public.orders o
    where o.id=((storage.foldername(name))[2])::uuid
      and o.buyer_id=(select auth.uid())
      and o.payment_status='success'
      and o.status in ('paid','processing')
  )
);

drop policy if exists "Refund evidence buyer and admin read" on storage.objects;
create policy "Refund evidence buyer and admin read" on storage.objects
for select to authenticated
using (
  bucket_id='davimart-refund-evidence'
  and (
    (select auth.uid())='4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
    or (
      (storage.foldername(name))[1]=(select auth.uid())::text
      and exists (
        select 1 from public.orders o
        where o.id=((storage.foldername(name))[2])::uuid
          and o.buyer_id=(select auth.uid())
      )
    )
  )
);

drop policy if exists "Refund evidence buyer cleanup" on storage.objects;
create policy "Refund evidence buyer cleanup" on storage.objects
for delete to authenticated
using (
  bucket_id='davimart-refund-evidence'
  and (storage.foldername(name))[1]=(select auth.uid())::text
  and exists (
    select 1 from public.orders o
    where o.id=((storage.foldername(name))[2])::uuid
      and o.buyer_id=(select auth.uid())
  )
);

alter table public.order_cancellation_requests
  add column if not exists request_count_30d integer not null default 1,
  add column if not exists requires_enhanced_review boolean not null default false;

-- A buyer request creates a pending review record only. It never cancels an order
-- and never calls Paystack. Parent order and item row locks serialize this against seller fulfilment.
drop function if exists public.request_immediate_order_cancellation(uuid,text);
drop function if exists public.request_immediate_order_cancellation(uuid,text,text);
create function public.request_immediate_order_cancellation(
  p_order_id uuid,
  p_reason text,
  p_evidence_path text,
  p_bank_name text,
  p_account_number text,
  p_account_name text,
  p_buyer_confirmed boolean
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_order public.orders%rowtype;
  v_request_id uuid;
  v_item_count integer;
  v_shipped_count integer;
  v_prior_count integer;
  v_request_count integer;
  v_seller record;
  v_code text;
  v_evidence_meta jsonb;
  v_requests_enabled boolean;
begin
  if auth.uid() is null then raise exception 'Sign in is required'; end if;
  select enabled into v_requests_enabled
  from public.davimart_refund_feature_flags
  where feature_key='buyer_refund_requests';
  if coalesce(v_requests_enabled,false) is not true then
    raise exception 'Buyer refund requests are temporarily unavailable. Please contact DAVIMART support.';
  end if;
  if length(trim(coalesce(p_reason,''))) < 5 then
    raise exception 'Please provide a reason of at least 5 characters';
  end if;
  if length(trim(coalesce(p_bank_name,''))) not between 2 and 100
     or coalesce(p_account_number,'') !~ '^[0-9]{10}
  if nullif(trim(coalesce(p_evidence_path,'')),'') is null
     or (storage.foldername(p_evidence_path))[1]<>(select auth.uid())::text then
    raise exception 'A receipt or supporting evidence file is required';
  end if;

  select * into v_order
  from public.orders
  where id=p_order_id and buyer_id=auth.uid()
  for update;
  if not found then raise exception 'Order not found for this buyer'; end if;
  if (storage.foldername(p_evidence_path))[2]<>v_order.id::text then
    raise exception 'Evidence file does not belong to this order';
  end if;
  select metadata into v_evidence_meta from storage.objects
  where bucket_id='davimart-refund-evidence' and name=p_evidence_path;
  if not found
     or coalesce(v_evidence_meta->>'mimetype','') not in ('image/jpeg','image/png','image/webp','application/pdf')
     or coalesce((v_evidence_meta->>'size')::bigint,0)>5242880 then
    raise exception 'Receipt/evidence file is missing or invalid';
  end if;
  if v_order.payment_status <> 'success'
     or v_order.status not in ('paid','processing')
     or v_order.inventory_status <> 'deducted'
     or nullif(v_order.paystack_reference,'') is null then
    raise exception 'Only a successfully paid, not-yet-shipped order can be submitted for review';
  end if;

  perform 1 from public.order_items where order_id=v_order.id for update;
  select count(*),
         count(*) filter (where lower(coalesce(seller_fulfillment_status,'')) in ('shipped','delivered'))
    into v_item_count,v_shipped_count
  from public.order_items where order_id=v_order.id;
  if v_item_count=0 or v_shipped_count>0 then
    raise exception 'A refund request is unavailable after any item has shipped or been delivered';
  end if;

  if exists (
    select 1 from public.order_cancellation_requests
    where order_id=v_order.id and status in ('pending','approved')
  ) or exists (select 1 from public.order_refunds where order_id=v_order.id) then
    raise exception 'A cancellation or refund request already exists for this order';
  end if;

  perform pg_advisory_xact_lock(hashtextextended((select auth.uid())::text,0));
  select count(*)::integer into v_prior_count
  from public.order_cancellation_requests
  where buyer_id=auth.uid() and created_at >= now()-interval '30 days';
  v_request_count:=v_prior_count+1;

  insert into public.order_cancellation_requests(
    order_id,buyer_id,reason,status,auto_approved,request_count_30d,requires_enhanced_review,evidence_path
  ) values (
    v_order.id,auth.uid(),trim(p_reason),'pending',false,v_request_count,v_request_count>=2,p_evidence_path
  ) returning id into v_request_id;

  insert into public.order_refund_bank_details(
    request_id,buyer_id,bank_name,account_number,account_name,buyer_confirmed
  ) values (
    v_request_id,auth.uid(),trim(p_bank_name),trim(p_account_number),trim(p_account_name),true
  );

  v_code:=upper(left(v_order.id::text,8));
  for v_seller in
    select distinct seller_id from public.order_items
    where order_id=v_order.id and seller_id is not null
  loop
    insert into public.notifications(user_id,title,message,notification_type,action_url)
    values(v_seller.seller_id,'Refund request under review — #'||v_code,
      'The buyer has requested cancellation/refund review for this paid order. DAVIMART has temporarily placed fulfilment on hold. Do not accept, process or dispatch this order while the request is pending.',
      'order_update','seller-orders.html');
  end loop;

  insert into public.notifications(user_id,title,message,notification_type,action_url)
  values('4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid,
    'New cancellation/refund request — #'||v_code,
    'A buyer submitted a pre-shipment cancellation/refund request. Rolling 30-day request count: '||v_request_count||
    case when v_request_count>=3 then '. Enhanced evidence and manual investigation required.'
         when v_request_count=2 then '. Flagged for additional review.' else '. Standard review.' end,
    'order_update','admin.html');

  return jsonb_build_object(
    'ok',true,'request_id',v_request_id,'order_id',v_order.id,
    'request_count_30d',v_request_count,
    'requires_enhanced_review',v_request_count>=2,
    'message','Request submitted. The order is on hold pending admin review.'
  );
end;
$function$;
revoke all on function public.request_immediate_order_cancellation(uuid,text,text,text,text,text,boolean) from public,anon;
grant execute on function public.request_immediate_order_cancellation(uuid,text,text,text,text,text,boolean) to authenticated;

-- Only the administrator can prepare a Paystack refund. The amount must match a
-- successful Paystack payment event, not a client-supplied receipt or order total.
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

  select * into v_request from public.order_cancellation_requests
  where id=p_request_id for update;
  if not found or v_request.status <> 'approved' or v_request.auto_approved then
    raise exception 'Only an administrator-approved request can be refunded';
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
    raise exception 'A shipped or delivered item cannot use this pre-shipment refund flow';
  end if;

  select (e.payload->>'amount')::bigint into v_amount
  from public.payment_events e
  where e.reference=v_order.paystack_reference
    and e.event_type in ('charge.success','charge.success.verified')
    and e.payload->>'status'='success'
    and e.payload->>'currency'='NGN'
    and coalesce(e.payload->>'amount','') ~ '^[0-9]+$'
  order by e.created_at desc limit 1;

  if v_amount is null or v_amount<=0
     or v_amount>round(v_order.total*100)::bigint then
    raise exception 'The exact successful Paystack amount could not be verified. Manual reconciliation is required.';
  end if;

  select * into v_refund from public.order_refunds
  where order_id=v_order.id for update;
  if not found then
    v_ref:='DVM-REF-'||upper(replace(gen_random_uuid()::text,'-',''));
    insert into public.order_refunds(
      order_id,cancellation_request_id,refund_reference,amount_kobo,status,
      restore_inventory,inventory_restore_status
    ) values(v_order.id,v_request.id,v_ref,v_amount,'queued',true,'pending')
    returning * into v_refund;
  elsif v_refund.cancellation_request_id<>v_request.id or v_refund.amount_kobo<>v_amount then
    raise exception 'Existing refund record does not match this approved request and verified payment';
  end if;

  return jsonb_build_object('ok',true,'order_id',v_order.id,
    'order_reference',v_order.paystack_reference,'refund_reference',v_refund.refund_reference,
    'amount_kobo',v_refund.amount_kobo,'status',v_refund.status);
end;
$function$;
revoke all on function public.prepare_order_refund(uuid) from public,anon;
grant execute on function public.prepare_order_refund(uuid) to authenticated;

-- Admin decision: rejection releases the seller hold; approval cancels the order
-- and leaves refund submission as a separate admin-only step.
create or replace function public.review_order_cancellation(
  p_request_id uuid,p_decision text,p_note text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_request public.order_cancellation_requests%rowtype;
  v_order public.orders%rowtype;
  v_seller record;
  v_code text;
begin
  if (select auth.uid()) is distinct from '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid then
    raise exception 'Admin access required';
  end if;
  if p_decision not in ('approved','rejected') then
    raise exception 'Decision must be approved or rejected';
  end if;

  select * into v_request from public.order_cancellation_requests
  where id=p_request_id for update;
  if not found or v_request.status<>'pending' then
    raise exception 'This cancellation request is no longer pending';
  end if;
  select * into v_order from public.orders where id=v_request.order_id for update;
  if not found or v_order.buyer_id<>v_request.buyer_id
     or v_order.payment_status<>'success'
     or v_order.status not in ('paid','processing')
     or v_order.inventory_status<>'deducted'
     or nullif(v_order.paystack_reference,'') is null then
    raise exception 'Order is no longer eligible for cancellation';
  end if;
  if exists(select 1 from public.order_items where order_id=v_order.id
    and lower(coalesce(seller_fulfillment_status,'')) in ('shipped','delivered')) then
    raise exception 'Cancellation is unavailable because an item has shipped or been delivered';
  end if;

  update public.order_cancellation_requests
  set status=p_decision,auto_approved=false,
      admin_note=nullif(trim(coalesce(p_note,'')),''),
      reviewed_by=(select auth.uid()),reviewed_at=now(),updated_at=now()
  where id=p_request_id;

  if p_decision='approved' then
    update public.orders set status='cancelled',inventory_status='refund_required',updated_at=now()
    where id=v_order.id;
  end if;

  v_code:=upper(left(v_order.id::text,8));
  for v_seller in
    select distinct seller_id from public.order_items
    where order_id=v_order.id and seller_id is not null
  loop
    insert into public.notifications(user_id,title,message,notification_type,action_url)
    values(v_seller.seller_id,
      case when p_decision='approved' then 'Cancellation approved — #'||v_code else 'Cancellation request declined — #'||v_code end,
      case when p_decision='approved'
        then 'DAVIMART admin approved the buyer request. Do not fulfil or dispatch this cancelled order.'
        else 'DAVIMART admin declined the buyer request. The fulfilment hold has been lifted; continue only if the order remains available in Seller Orders.' end,
      'order_update','seller-orders.html');
  end loop;

  insert into public.notifications(user_id,title,message,notification_type,action_url)
  values(v_order.buyer_id,
    case when p_decision='approved' then 'Cancellation approved — #'||v_code else 'Cancellation request update — #'||v_code end,
    case when p_decision='approved'
      then 'DAVIMART approved your cancellation request. Your refund will be submitted separately and is not complete until Paystack confirms processing.'
      else 'DAVIMART declined your cancellation request.' end,
    'order_update','account.html');

  return jsonb_build_object('ok',true,'decision',p_decision,
    'refund_required',p_decision='approved','request_count_30d',v_request.request_count_30d,
    'requires_enhanced_review',v_request.requires_enhanced_review);
end;
$function$;
revoke all on function public.review_order_cancellation(uuid,text,text) from public,anon;
grant execute on function public.review_order_cancellation(uuid,text,text) to authenticated;

-- Database-enforced seller hold. A pending buyer request blocks acceptance and
-- every later fulfilment transition, regardless of what the seller UI displays.
create or replace function public.seller_update_order_item(p_item_id uuid,p_new_status text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_id uuid:=auth.uid();
  v_order_id uuid;
  v_seller_id uuid;
  v_payment_status text;
  v_inventory_status text;
  v_order_status text;
  v_current_status text;
  v_allowed boolean:=false;
begin
  if v_user_id is null then raise exception 'Sign in is required'; end if;
  if not exists(select 1 from public.profiles p where p.id=v_user_id and p.seller_status='approved') then
    raise exception 'Approved seller access is required';
  end if;

  select oi.order_id,oi.seller_id,o.payment_status,o.inventory_status,o.status,
         oi.seller_fulfillment_status
  into v_order_id,v_seller_id,v_payment_status,v_inventory_status,v_order_status,v_current_status
  from public.order_items oi join public.orders o on o.id=oi.order_id
  where oi.id=p_item_id for update of o,oi;

  if not found or v_seller_id<>v_user_id then
    raise exception 'This order item does not belong to your seller account';
  end if;
  if exists(select 1 from public.order_cancellation_requests r
    where r.order_id=v_order_id and r.status='pending') then
    raise exception 'Fulfilment is temporarily on hold while DAVIMART reviews a buyer cancellation/refund request';
  end if;
  if v_payment_status<>'success' or v_inventory_status='refund_required'
     or v_order_status in ('cancelled','refunded') then
    raise exception 'This payment is not cleared for fulfilment';
  end if;
  if p_new_status=v_current_status then
    return jsonb_build_object('success',true,'status',v_current_status);
  end if;
  v_allowed:=(v_current_status='awaiting_acceptance' and p_new_status='accepted')
    or (v_current_status='accepted' and p_new_status='processing')
    or (v_current_status='processing' and p_new_status='shipped')
    or (v_current_status='shipped' and p_new_status='delivered');
  if not v_allowed then raise exception 'Invalid order status change'; end if;

  update public.order_items set seller_fulfillment_status=p_new_status
  where id=p_item_id and seller_id=v_user_id;
  return jsonb_build_object('success',true,'status',p_new_status);
end;
$function$;
revoke all on function public.seller_update_order_item(uuid,text) from public,anon;
grant execute on function public.seller_update_order_item(uuid,text) to authenticated;
),
  account_name text not null check (char_length(trim(account_name)) between 3 and 120),
  buyer_confirmed boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.order_refund_bank_details enable row level security;
revoke all on table public.order_refund_bank_details from public,anon,authenticated;
grant select on table public.order_refund_bank_details to authenticated;
drop policy if exists "DAVIMART admin reads refund bank details" on public.order_refund_bank_details;
create policy "DAVIMART admin reads refund bank details"
on public.order_refund_bank_details
for select to authenticated
using ((select auth.uid())='4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid);

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('davimart-refund-evidence','davimart-refund-evidence',false,5242880,
       array['image/jpeg','image/png','image/webp','application/pdf'])
on conflict(id) do update set
  public=false,file_size_limit=5242880,
  allowed_mime_types=array['image/jpeg','image/png','image/webp','application/pdf'];

drop policy if exists "Refund evidence buyer upload" on storage.objects;
create policy "Refund evidence buyer upload" on storage.objects
for insert to authenticated
with check (
  bucket_id='davimart-refund-evidence'
  and (storage.foldername(name))[1]=(select auth.uid())::text
  and exists (
    select 1 from public.orders o
    where o.id=((storage.foldername(name))[2])::uuid
      and o.buyer_id=(select auth.uid())
      and o.payment_status='success'
      and o.status in ('paid','processing')
  )
);

drop policy if exists "Refund evidence buyer and admin read" on storage.objects;
create policy "Refund evidence buyer and admin read" on storage.objects
for select to authenticated
using (
  bucket_id='davimart-refund-evidence'
  and (
    (select auth.uid())='4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
    or (
      (storage.foldername(name))[1]=(select auth.uid())::text
      and exists (
        select 1 from public.orders o
        where o.id=((storage.foldername(name))[2])::uuid
          and o.buyer_id=(select auth.uid())
      )
    )
  )
);

drop policy if exists "Refund evidence buyer cleanup" on storage.objects;
create policy "Refund evidence buyer cleanup" on storage.objects
for delete to authenticated
using (
  bucket_id='davimart-refund-evidence'
  and (storage.foldername(name))[1]=(select auth.uid())::text
  and exists (
    select 1 from public.orders o
    where o.id=((storage.foldername(name))[2])::uuid
      and o.buyer_id=(select auth.uid())
  )
);

alter table public.order_cancellation_requests
  add column if not exists request_count_30d integer not null default 1,
  add column if not exists requires_enhanced_review boolean not null default false;

-- A buyer request creates a pending review record only. It never cancels an order
-- and never calls Paystack. Parent order and item row locks serialize this against seller fulfilment.
drop function if exists public.request_immediate_order_cancellation(uuid,text);
create function public.request_immediate_order_cancellation(
  p_order_id uuid,
  p_reason text,
  p_evidence_path text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_order public.orders%rowtype;
  v_request_id uuid;
  v_item_count integer;
  v_shipped_count integer;
  v_prior_count integer;
  v_request_count integer;
  v_seller record;
  v_code text;
  v_evidence_meta jsonb;
  v_requests_enabled boolean;
begin
  if auth.uid() is null then raise exception 'Sign in is required'; end if;
  select enabled into v_requests_enabled
  from public.davimart_refund_feature_flags
  where feature_key='buyer_refund_requests';
  if coalesce(v_requests_enabled,false) is not true then
    raise exception 'Buyer refund requests are temporarily unavailable. Please contact DAVIMART support.';
  end if;
  if length(trim(coalesce(p_reason,''))) < 5 then
    raise exception 'Please provide a reason of at least 5 characters';
  end if;
  if nullif(trim(coalesce(p_evidence_path,'')),'') is null
     or (storage.foldername(p_evidence_path))[1]<>(select auth.uid())::text then
    raise exception 'A receipt or supporting evidence file is required';
  end if;

  select * into v_order
  from public.orders
  where id=p_order_id and buyer_id=auth.uid()
  for update;
  if not found then raise exception 'Order not found for this buyer'; end if;
  if (storage.foldername(p_evidence_path))[2]<>v_order.id::text then
    raise exception 'Evidence file does not belong to this order';
  end if;
  select metadata into v_evidence_meta from storage.objects
  where bucket_id='davimart-refund-evidence' and name=p_evidence_path;
  if not found
     or coalesce(v_evidence_meta->>'mimetype','') not in ('image/jpeg','image/png','image/webp','application/pdf')
     or coalesce((v_evidence_meta->>'size')::bigint,0)>5242880 then
    raise exception 'Receipt/evidence file is missing or invalid';
  end if;
  if v_order.payment_status <> 'success'
     or v_order.status not in ('paid','processing')
     or v_order.inventory_status <> 'deducted'
     or nullif(v_order.paystack_reference,'') is null then
    raise exception 'Only a successfully paid, not-yet-shipped order can be submitted for review';
  end if;

  perform 1 from public.order_items where order_id=v_order.id for update;
  select count(*),
         count(*) filter (where lower(coalesce(seller_fulfillment_status,'')) in ('shipped','delivered'))
    into v_item_count,v_shipped_count
  from public.order_items where order_id=v_order.id;
  if v_item_count=0 or v_shipped_count>0 then
    raise exception 'A refund request is unavailable after any item has shipped or been delivered';
  end if;

  if exists (
    select 1 from public.order_cancellation_requests
    where order_id=v_order.id and status in ('pending','approved')
  ) or exists (select 1 from public.order_refunds where order_id=v_order.id) then
    raise exception 'A cancellation or refund request already exists for this order';
  end if;

  perform pg_advisory_xact_lock(hashtextextended((select auth.uid())::text,0));
  select count(*)::integer into v_prior_count
  from public.order_cancellation_requests
  where buyer_id=auth.uid() and created_at >= now()-interval '30 days';
  v_request_count:=v_prior_count+1;

  insert into public.order_cancellation_requests(
    order_id,buyer_id,reason,status,auto_approved,request_count_30d,requires_enhanced_review,evidence_path
  ) values (
    v_order.id,auth.uid(),trim(p_reason),'pending',false,v_request_count,v_request_count>=2,p_evidence_path
  ) returning id into v_request_id;

  v_code:=upper(left(v_order.id::text,8));
  for v_seller in
    select distinct seller_id from public.order_items
    where order_id=v_order.id and seller_id is not null
  loop
    insert into public.notifications(user_id,title,message,notification_type,action_url)
    values(v_seller.seller_id,'Refund request under review — #'||v_code,
      'The buyer has requested cancellation/refund review for this paid order. DAVIMART has temporarily placed fulfilment on hold. Do not accept, process or dispatch this order while the request is pending.',
      'order_update','seller-orders.html');
  end loop;

  insert into public.notifications(user_id,title,message,notification_type,action_url)
  values('4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid,
    'New cancellation/refund request — #'||v_code,
    'A buyer submitted a pre-shipment cancellation/refund request. Rolling 30-day request count: '||v_request_count||
    case when v_request_count>=3 then '. Enhanced evidence and manual investigation required.'
         when v_request_count=2 then '. Flagged for additional review.' else '. Standard review.' end,
    'order_update','admin.html');

  return jsonb_build_object(
    'ok',true,'request_id',v_request_id,'order_id',v_order.id,
    'request_count_30d',v_request_count,
    'requires_enhanced_review',v_request_count>=2,
    'message','Request submitted. The order is on hold pending admin review.'
  );
end;
$function$;
revoke all on function public.request_immediate_order_cancellation(uuid,text,text) from public,anon;
grant execute on function public.request_immediate_order_cancellation(uuid,text,text) to authenticated;

-- Only the administrator can prepare a Paystack refund. The amount must match a
-- successful Paystack payment event, not a client-supplied receipt or order total.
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

  select * into v_request from public.order_cancellation_requests
  where id=p_request_id for update;
  if not found or v_request.status <> 'approved' or v_request.auto_approved then
    raise exception 'Only an administrator-approved request can be refunded';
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
    raise exception 'A shipped or delivered item cannot use this pre-shipment refund flow';
  end if;

  select (e.payload->>'amount')::bigint into v_amount
  from public.payment_events e
  where e.reference=v_order.paystack_reference
    and e.event_type in ('charge.success','charge.success.verified')
    and e.payload->>'status'='success'
    and e.payload->>'currency'='NGN'
    and coalesce(e.payload->>'amount','') ~ '^[0-9]+$'
  order by e.created_at desc limit 1;

  if v_amount is null or v_amount<=0
     or v_amount>round(v_order.total*100)::bigint then
    raise exception 'The exact successful Paystack amount could not be verified. Manual reconciliation is required.';
  end if;

  select * into v_refund from public.order_refunds
  where order_id=v_order.id for update;
  if not found then
    v_ref:='DVM-REF-'||upper(replace(gen_random_uuid()::text,'-',''));
    insert into public.order_refunds(
      order_id,cancellation_request_id,refund_reference,amount_kobo,status,
      restore_inventory,inventory_restore_status
    ) values(v_order.id,v_request.id,v_ref,v_amount,'queued',true,'pending')
    returning * into v_refund;
  elsif v_refund.cancellation_request_id<>v_request.id or v_refund.amount_kobo<>v_amount then
    raise exception 'Existing refund record does not match this approved request and verified payment';
  end if;

  return jsonb_build_object('ok',true,'order_id',v_order.id,
    'order_reference',v_order.paystack_reference,'refund_reference',v_refund.refund_reference,
    'amount_kobo',v_refund.amount_kobo,'status',v_refund.status);
end;
$function$;
revoke all on function public.prepare_order_refund(uuid) from public,anon;
grant execute on function public.prepare_order_refund(uuid) to authenticated;

-- Admin decision: rejection releases the seller hold; approval cancels the order
-- and leaves refund submission as a separate admin-only step.
create or replace function public.review_order_cancellation(
  p_request_id uuid,p_decision text,p_note text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_request public.order_cancellation_requests%rowtype;
  v_order public.orders%rowtype;
  v_seller record;
  v_code text;
begin
  if (select auth.uid()) is distinct from '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid then
    raise exception 'Admin access required';
  end if;
  if p_decision not in ('approved','rejected') then
    raise exception 'Decision must be approved or rejected';
  end if;

  select * into v_request from public.order_cancellation_requests
  where id=p_request_id for update;
  if not found or v_request.status<>'pending' then
    raise exception 'This cancellation request is no longer pending';
  end if;
  select * into v_order from public.orders where id=v_request.order_id for update;
  if not found or v_order.buyer_id<>v_request.buyer_id
     or v_order.payment_status<>'success'
     or v_order.status not in ('paid','processing')
     or v_order.inventory_status<>'deducted'
     or nullif(v_order.paystack_reference,'') is null then
    raise exception 'Order is no longer eligible for cancellation';
  end if;
  if exists(select 1 from public.order_items where order_id=v_order.id
    and lower(coalesce(seller_fulfillment_status,'')) in ('shipped','delivered')) then
    raise exception 'Cancellation is unavailable because an item has shipped or been delivered';
  end if;

  update public.order_cancellation_requests
  set status=p_decision,auto_approved=false,
      admin_note=nullif(trim(coalesce(p_note,'')),''),
      reviewed_by=(select auth.uid()),reviewed_at=now(),updated_at=now()
  where id=p_request_id;

  if p_decision='approved' then
    update public.orders set status='cancelled',inventory_status='refund_required',updated_at=now()
    where id=v_order.id;
  end if;

  v_code:=upper(left(v_order.id::text,8));
  for v_seller in
    select distinct seller_id from public.order_items
    where order_id=v_order.id and seller_id is not null
  loop
    insert into public.notifications(user_id,title,message,notification_type,action_url)
    values(v_seller.seller_id,
      case when p_decision='approved' then 'Cancellation approved — #'||v_code else 'Cancellation request declined — #'||v_code end,
      case when p_decision='approved'
        then 'DAVIMART admin approved the buyer request. Do not fulfil or dispatch this cancelled order.'
        else 'DAVIMART admin declined the buyer request. The fulfilment hold has been lifted; continue only if the order remains available in Seller Orders.' end,
      'order_update','seller-orders.html');
  end loop;

  insert into public.notifications(user_id,title,message,notification_type,action_url)
  values(v_order.buyer_id,
    case when p_decision='approved' then 'Cancellation approved — #'||v_code else 'Cancellation request update — #'||v_code end,
    case when p_decision='approved'
      then 'DAVIMART approved your cancellation request. Your refund will be submitted separately and is not complete until Paystack confirms processing.'
      else 'DAVIMART declined your cancellation request.' end,
    'order_update','account.html');

  return jsonb_build_object('ok',true,'decision',p_decision,
    'refund_required',p_decision='approved','request_count_30d',v_request.request_count_30d,
    'requires_enhanced_review',v_request.requires_enhanced_review);
end;
$function$;
revoke all on function public.review_order_cancellation(uuid,text,text) from public,anon;
grant execute on function public.review_order_cancellation(uuid,text,text) to authenticated;

-- Database-enforced seller hold. A pending buyer request blocks acceptance and
-- every later fulfilment transition, regardless of what the seller UI displays.
create or replace function public.seller_update_order_item(p_item_id uuid,p_new_status text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_id uuid:=auth.uid();
  v_order_id uuid;
  v_seller_id uuid;
  v_payment_status text;
  v_inventory_status text;
  v_order_status text;
  v_current_status text;
  v_allowed boolean:=false;
begin
  if v_user_id is null then raise exception 'Sign in is required'; end if;
  if not exists(select 1 from public.profiles p where p.id=v_user_id and p.seller_status='approved') then
    raise exception 'Approved seller access is required';
  end if;

  select oi.order_id,oi.seller_id,o.payment_status,o.inventory_status,o.status,
         oi.seller_fulfillment_status
  into v_order_id,v_seller_id,v_payment_status,v_inventory_status,v_order_status,v_current_status
  from public.order_items oi join public.orders o on o.id=oi.order_id
  where oi.id=p_item_id for update of o,oi;

  if not found or v_seller_id<>v_user_id then
    raise exception 'This order item does not belong to your seller account';
  end if;
  if exists(select 1 from public.order_cancellation_requests r
    where r.order_id=v_order_id and r.status='pending') then
    raise exception 'Fulfilment is temporarily on hold while DAVIMART reviews a buyer cancellation/refund request';
  end if;
  if v_payment_status<>'success' or v_inventory_status='refund_required'
     or v_order_status in ('cancelled','refunded') then
    raise exception 'This payment is not cleared for fulfilment';
  end if;
  if p_new_status=v_current_status then
    return jsonb_build_object('success',true,'status',v_current_status);
  end if;
  v_allowed:=(v_current_status='awaiting_acceptance' and p_new_status='accepted')
    or (v_current_status='accepted' and p_new_status='processing')
    or (v_current_status='processing' and p_new_status='shipped')
    or (v_current_status='shipped' and p_new_status='delivered');
  if not v_allowed then raise exception 'Invalid order status change'; end if;

  update public.order_items set seller_fulfillment_status=p_new_status
  where id=p_item_id and seller_id=v_user_id;
  return jsonb_build_object('success',true,'status',p_new_status);
end;
$function$;
revoke all on function public.seller_update_order_item(uuid,text) from public,anon;
grant execute on function public.seller_update_order_item(uuid,text) to authenticated;

     or length(trim(coalesce(p_account_name,''))) not between 3 and 120
     or p_buyer_confirmed is not true then
    raise exception 'Enter valid bank details and confirm that the account belongs to the buyer who placed this order';
  end if;
  if nullif(trim(coalesce(p_evidence_path,'')),'') is null
     or (storage.foldername(p_evidence_path))[1]<>(select auth.uid())::text then
    raise exception 'A receipt or supporting evidence file is required';
  end if;

  select * into v_order
  from public.orders
  where id=p_order_id and buyer_id=auth.uid()
  for update;
  if not found then raise exception 'Order not found for this buyer'; end if;
  if (storage.foldername(p_evidence_path))[2]<>v_order.id::text then
    raise exception 'Evidence file does not belong to this order';
  end if;
  select metadata into v_evidence_meta from storage.objects
  where bucket_id='davimart-refund-evidence' and name=p_evidence_path;
  if not found
     or coalesce(v_evidence_meta->>'mimetype','') not in ('image/jpeg','image/png','image/webp','application/pdf')
     or coalesce((v_evidence_meta->>'size')::bigint,0)>5242880 then
    raise exception 'Receipt/evidence file is missing or invalid';
  end if;
  if v_order.payment_status <> 'success'
     or v_order.status not in ('paid','processing')
     or v_order.inventory_status <> 'deducted'
     or nullif(v_order.paystack_reference,'') is null then
    raise exception 'Only a successfully paid, not-yet-shipped order can be submitted for review';
  end if;

  perform 1 from public.order_items where order_id=v_order.id for update;
  select count(*),
         count(*) filter (where lower(coalesce(seller_fulfillment_status,'')) in ('shipped','delivered'))
    into v_item_count,v_shipped_count
  from public.order_items where order_id=v_order.id;
  if v_item_count=0 or v_shipped_count>0 then
    raise exception 'A refund request is unavailable after any item has shipped or been delivered';
  end if;

  if exists (
    select 1 from public.order_cancellation_requests
    where order_id=v_order.id and status in ('pending','approved')
  ) or exists (select 1 from public.order_refunds where order_id=v_order.id) then
    raise exception 'A cancellation or refund request already exists for this order';
  end if;

  perform pg_advisory_xact_lock(hashtextextended((select auth.uid())::text,0));
  select count(*)::integer into v_prior_count
  from public.order_cancellation_requests
  where buyer_id=auth.uid() and created_at >= now()-interval '30 days';
  v_request_count:=v_prior_count+1;

  insert into public.order_cancellation_requests(
    order_id,buyer_id,reason,status,auto_approved,request_count_30d,requires_enhanced_review,evidence_path
  ) values (
    v_order.id,auth.uid(),trim(p_reason),'pending',false,v_request_count,v_request_count>=2,p_evidence_path
  ) returning id into v_request_id;

  v_code:=upper(left(v_order.id::text,8));
  for v_seller in
    select distinct seller_id from public.order_items
    where order_id=v_order.id and seller_id is not null
  loop
    insert into public.notifications(user_id,title,message,notification_type,action_url)
    values(v_seller.seller_id,'Refund request under review — #'||v_code,
      'The buyer has requested cancellation/refund review for this paid order. DAVIMART has temporarily placed fulfilment on hold. Do not accept, process or dispatch this order while the request is pending.',
      'order_update','seller-orders.html');
  end loop;

  insert into public.notifications(user_id,title,message,notification_type,action_url)
  values('4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid,
    'New cancellation/refund request — #'||v_code,
    'A buyer submitted a pre-shipment cancellation/refund request. Rolling 30-day request count: '||v_request_count||
    case when v_request_count>=3 then '. Enhanced evidence and manual investigation required.'
         when v_request_count=2 then '. Flagged for additional review.' else '. Standard review.' end,
    'order_update','admin.html');

  return jsonb_build_object(
    'ok',true,'request_id',v_request_id,'order_id',v_order.id,
    'request_count_30d',v_request_count,
    'requires_enhanced_review',v_request_count>=2,
    'message','Request submitted. The order is on hold pending admin review.'
  );
end;
$function$;
revoke all on function public.request_immediate_order_cancellation(uuid,text,text) from public,anon;
grant execute on function public.request_immediate_order_cancellation(uuid,text,text) to authenticated;

-- Only the administrator can prepare a Paystack refund. The amount must match a
-- successful Paystack payment event, not a client-supplied receipt or order total.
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

  select * into v_request from public.order_cancellation_requests
  where id=p_request_id for update;
  if not found or v_request.status <> 'approved' or v_request.auto_approved then
    raise exception 'Only an administrator-approved request can be refunded';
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
    raise exception 'A shipped or delivered item cannot use this pre-shipment refund flow';
  end if;

  select (e.payload->>'amount')::bigint into v_amount
  from public.payment_events e
  where e.reference=v_order.paystack_reference
    and e.event_type in ('charge.success','charge.success.verified')
    and e.payload->>'status'='success'
    and e.payload->>'currency'='NGN'
    and coalesce(e.payload->>'amount','') ~ '^[0-9]+$'
  order by e.created_at desc limit 1;

  if v_amount is null or v_amount<=0
     or v_amount>round(v_order.total*100)::bigint then
    raise exception 'The exact successful Paystack amount could not be verified. Manual reconciliation is required.';
  end if;

  select * into v_refund from public.order_refunds
  where order_id=v_order.id for update;
  if not found then
    v_ref:='DVM-REF-'||upper(replace(gen_random_uuid()::text,'-',''));
    insert into public.order_refunds(
      order_id,cancellation_request_id,refund_reference,amount_kobo,status,
      restore_inventory,inventory_restore_status
    ) values(v_order.id,v_request.id,v_ref,v_amount,'queued',true,'pending')
    returning * into v_refund;
  elsif v_refund.cancellation_request_id<>v_request.id or v_refund.amount_kobo<>v_amount then
    raise exception 'Existing refund record does not match this approved request and verified payment';
  end if;

  return jsonb_build_object('ok',true,'order_id',v_order.id,
    'order_reference',v_order.paystack_reference,'refund_reference',v_refund.refund_reference,
    'amount_kobo',v_refund.amount_kobo,'status',v_refund.status);
end;
$function$;
revoke all on function public.prepare_order_refund(uuid) from public,anon;
grant execute on function public.prepare_order_refund(uuid) to authenticated;

-- Admin decision: rejection releases the seller hold; approval cancels the order
-- and leaves refund submission as a separate admin-only step.
create or replace function public.review_order_cancellation(
  p_request_id uuid,p_decision text,p_note text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_request public.order_cancellation_requests%rowtype;
  v_order public.orders%rowtype;
  v_seller record;
  v_code text;
begin
  if (select auth.uid()) is distinct from '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid then
    raise exception 'Admin access required';
  end if;
  if p_decision not in ('approved','rejected') then
    raise exception 'Decision must be approved or rejected';
  end if;

  select * into v_request from public.order_cancellation_requests
  where id=p_request_id for update;
  if not found or v_request.status<>'pending' then
    raise exception 'This cancellation request is no longer pending';
  end if;
  select * into v_order from public.orders where id=v_request.order_id for update;
  if not found or v_order.buyer_id<>v_request.buyer_id
     or v_order.payment_status<>'success'
     or v_order.status not in ('paid','processing')
     or v_order.inventory_status<>'deducted'
     or nullif(v_order.paystack_reference,'') is null then
    raise exception 'Order is no longer eligible for cancellation';
  end if;
  if exists(select 1 from public.order_items where order_id=v_order.id
    and lower(coalesce(seller_fulfillment_status,'')) in ('shipped','delivered')) then
    raise exception 'Cancellation is unavailable because an item has shipped or been delivered';
  end if;

  update public.order_cancellation_requests
  set status=p_decision,auto_approved=false,
      admin_note=nullif(trim(coalesce(p_note,'')),''),
      reviewed_by=(select auth.uid()),reviewed_at=now(),updated_at=now()
  where id=p_request_id;

  if p_decision='approved' then
    update public.orders set status='cancelled',inventory_status='refund_required',updated_at=now()
    where id=v_order.id;
  end if;

  v_code:=upper(left(v_order.id::text,8));
  for v_seller in
    select distinct seller_id from public.order_items
    where order_id=v_order.id and seller_id is not null
  loop
    insert into public.notifications(user_id,title,message,notification_type,action_url)
    values(v_seller.seller_id,
      case when p_decision='approved' then 'Cancellation approved — #'||v_code else 'Cancellation request declined — #'||v_code end,
      case when p_decision='approved'
        then 'DAVIMART admin approved the buyer request. Do not fulfil or dispatch this cancelled order.'
        else 'DAVIMART admin declined the buyer request. The fulfilment hold has been lifted; continue only if the order remains available in Seller Orders.' end,
      'order_update','seller-orders.html');
  end loop;

  insert into public.notifications(user_id,title,message,notification_type,action_url)
  values(v_order.buyer_id,
    case when p_decision='approved' then 'Cancellation approved — #'||v_code else 'Cancellation request update — #'||v_code end,
    case when p_decision='approved'
      then 'DAVIMART approved your cancellation request. Your refund will be submitted separately and is not complete until Paystack confirms processing.'
      else 'DAVIMART declined your cancellation request.' end,
    'order_update','account.html');

  return jsonb_build_object('ok',true,'decision',p_decision,
    'refund_required',p_decision='approved','request_count_30d',v_request.request_count_30d,
    'requires_enhanced_review',v_request.requires_enhanced_review);
end;
$function$;
revoke all on function public.review_order_cancellation(uuid,text,text) from public,anon;
grant execute on function public.review_order_cancellation(uuid,text,text) to authenticated;

-- Database-enforced seller hold. A pending buyer request blocks acceptance and
-- every later fulfilment transition, regardless of what the seller UI displays.
create or replace function public.seller_update_order_item(p_item_id uuid,p_new_status text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_id uuid:=auth.uid();
  v_order_id uuid;
  v_seller_id uuid;
  v_payment_status text;
  v_inventory_status text;
  v_order_status text;
  v_current_status text;
  v_allowed boolean:=false;
begin
  if v_user_id is null then raise exception 'Sign in is required'; end if;
  if not exists(select 1 from public.profiles p where p.id=v_user_id and p.seller_status='approved') then
    raise exception 'Approved seller access is required';
  end if;

  select oi.order_id,oi.seller_id,o.payment_status,o.inventory_status,o.status,
         oi.seller_fulfillment_status
  into v_order_id,v_seller_id,v_payment_status,v_inventory_status,v_order_status,v_current_status
  from public.order_items oi join public.orders o on o.id=oi.order_id
  where oi.id=p_item_id for update of o,oi;

  if not found or v_seller_id<>v_user_id then
    raise exception 'This order item does not belong to your seller account';
  end if;
  if exists(select 1 from public.order_cancellation_requests r
    where r.order_id=v_order_id and r.status='pending') then
    raise exception 'Fulfilment is temporarily on hold while DAVIMART reviews a buyer cancellation/refund request';
  end if;
  if v_payment_status<>'success' or v_inventory_status='refund_required'
     or v_order_status in ('cancelled','refunded') then
    raise exception 'This payment is not cleared for fulfilment';
  end if;
  if p_new_status=v_current_status then
    return jsonb_build_object('success',true,'status',v_current_status);
  end if;
  v_allowed:=(v_current_status='awaiting_acceptance' and p_new_status='accepted')
    or (v_current_status='accepted' and p_new_status='processing')
    or (v_current_status='processing' and p_new_status='shipped')
    or (v_current_status='shipped' and p_new_status='delivered');
  if not v_allowed then raise exception 'Invalid order status change'; end if;

  update public.order_items set seller_fulfillment_status=p_new_status
  where id=p_item_id and seller_id=v_user_id;
  return jsonb_build_object('success',true,'status',p_new_status);
end;
$function$;
revoke all on function public.seller_update_order_item(uuid,text) from public,anon;
grant execute on function public.seller_update_order_item(uuid,text) to authenticated;
),
  account_name text not null check (char_length(trim(account_name)) between 3 and 120),
  buyer_confirmed boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.order_refund_bank_details enable row level security;
revoke all on table public.order_refund_bank_details from public,anon,authenticated;
grant select on table public.order_refund_bank_details to authenticated;
drop policy if exists "DAVIMART admin reads refund bank details" on public.order_refund_bank_details;
create policy "DAVIMART admin reads refund bank details"
on public.order_refund_bank_details
for select to authenticated
using ((select auth.uid())='4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid);

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('davimart-refund-evidence','davimart-refund-evidence',false,5242880,
       array['image/jpeg','image/png','image/webp','application/pdf'])
on conflict(id) do update set
  public=false,file_size_limit=5242880,
  allowed_mime_types=array['image/jpeg','image/png','image/webp','application/pdf'];

drop policy if exists "Refund evidence buyer upload" on storage.objects;
create policy "Refund evidence buyer upload" on storage.objects
for insert to authenticated
with check (
  bucket_id='davimart-refund-evidence'
  and (storage.foldername(name))[1]=(select auth.uid())::text
  and exists (
    select 1 from public.orders o
    where o.id=((storage.foldername(name))[2])::uuid
      and o.buyer_id=(select auth.uid())
      and o.payment_status='success'
      and o.status in ('paid','processing')
  )
);

drop policy if exists "Refund evidence buyer and admin read" on storage.objects;
create policy "Refund evidence buyer and admin read" on storage.objects
for select to authenticated
using (
  bucket_id='davimart-refund-evidence'
  and (
    (select auth.uid())='4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
    or (
      (storage.foldername(name))[1]=(select auth.uid())::text
      and exists (
        select 1 from public.orders o
        where o.id=((storage.foldername(name))[2])::uuid
          and o.buyer_id=(select auth.uid())
      )
    )
  )
);

drop policy if exists "Refund evidence buyer cleanup" on storage.objects;
create policy "Refund evidence buyer cleanup" on storage.objects
for delete to authenticated
using (
  bucket_id='davimart-refund-evidence'
  and (storage.foldername(name))[1]=(select auth.uid())::text
  and exists (
    select 1 from public.orders o
    where o.id=((storage.foldername(name))[2])::uuid
      and o.buyer_id=(select auth.uid())
  )
);

alter table public.order_cancellation_requests
  add column if not exists request_count_30d integer not null default 1,
  add column if not exists requires_enhanced_review boolean not null default false;

-- A buyer request creates a pending review record only. It never cancels an order
-- and never calls Paystack. Parent order and item row locks serialize this against seller fulfilment.
drop function if exists public.request_immediate_order_cancellation(uuid,text);
create function public.request_immediate_order_cancellation(
  p_order_id uuid,
  p_reason text,
  p_evidence_path text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_order public.orders%rowtype;
  v_request_id uuid;
  v_item_count integer;
  v_shipped_count integer;
  v_prior_count integer;
  v_request_count integer;
  v_seller record;
  v_code text;
  v_evidence_meta jsonb;
  v_requests_enabled boolean;
begin
  if auth.uid() is null then raise exception 'Sign in is required'; end if;
  select enabled into v_requests_enabled
  from public.davimart_refund_feature_flags
  where feature_key='buyer_refund_requests';
  if coalesce(v_requests_enabled,false) is not true then
    raise exception 'Buyer refund requests are temporarily unavailable. Please contact DAVIMART support.';
  end if;
  if length(trim(coalesce(p_reason,''))) < 5 then
    raise exception 'Please provide a reason of at least 5 characters';
  end if;
  if nullif(trim(coalesce(p_evidence_path,'')),'') is null
     or (storage.foldername(p_evidence_path))[1]<>(select auth.uid())::text then
    raise exception 'A receipt or supporting evidence file is required';
  end if;

  select * into v_order
  from public.orders
  where id=p_order_id and buyer_id=auth.uid()
  for update;
  if not found then raise exception 'Order not found for this buyer'; end if;
  if (storage.foldername(p_evidence_path))[2]<>v_order.id::text then
    raise exception 'Evidence file does not belong to this order';
  end if;
  select metadata into v_evidence_meta from storage.objects
  where bucket_id='davimart-refund-evidence' and name=p_evidence_path;
  if not found
     or coalesce(v_evidence_meta->>'mimetype','') not in ('image/jpeg','image/png','image/webp','application/pdf')
     or coalesce((v_evidence_meta->>'size')::bigint,0)>5242880 then
    raise exception 'Receipt/evidence file is missing or invalid';
  end if;
  if v_order.payment_status <> 'success'
     or v_order.status not in ('paid','processing')
     or v_order.inventory_status <> 'deducted'
     or nullif(v_order.paystack_reference,'') is null then
    raise exception 'Only a successfully paid, not-yet-shipped order can be submitted for review';
  end if;

  perform 1 from public.order_items where order_id=v_order.id for update;
  select count(*),
         count(*) filter (where lower(coalesce(seller_fulfillment_status,'')) in ('shipped','delivered'))
    into v_item_count,v_shipped_count
  from public.order_items where order_id=v_order.id;
  if v_item_count=0 or v_shipped_count>0 then
    raise exception 'A refund request is unavailable after any item has shipped or been delivered';
  end if;

  if exists (
    select 1 from public.order_cancellation_requests
    where order_id=v_order.id and status in ('pending','approved')
  ) or exists (select 1 from public.order_refunds where order_id=v_order.id) then
    raise exception 'A cancellation or refund request already exists for this order';
  end if;

  perform pg_advisory_xact_lock(hashtextextended((select auth.uid())::text,0));
  select count(*)::integer into v_prior_count
  from public.order_cancellation_requests
  where buyer_id=auth.uid() and created_at >= now()-interval '30 days';
  v_request_count:=v_prior_count+1;

  insert into public.order_cancellation_requests(
    order_id,buyer_id,reason,status,auto_approved,request_count_30d,requires_enhanced_review,evidence_path
  ) values (
    v_order.id,auth.uid(),trim(p_reason),'pending',false,v_request_count,v_request_count>=2,p_evidence_path
  ) returning id into v_request_id;

  v_code:=upper(left(v_order.id::text,8));
  for v_seller in
    select distinct seller_id from public.order_items
    where order_id=v_order.id and seller_id is not null
  loop
    insert into public.notifications(user_id,title,message,notification_type,action_url)
    values(v_seller.seller_id,'Refund request under review — #'||v_code,
      'The buyer has requested cancellation/refund review for this paid order. DAVIMART has temporarily placed fulfilment on hold. Do not accept, process or dispatch this order while the request is pending.',
      'order_update','seller-orders.html');
  end loop;

  insert into public.notifications(user_id,title,message,notification_type,action_url)
  values('4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid,
    'New cancellation/refund request — #'||v_code,
    'A buyer submitted a pre-shipment cancellation/refund request. Rolling 30-day request count: '||v_request_count||
    case when v_request_count>=3 then '. Enhanced evidence and manual investigation required.'
         when v_request_count=2 then '. Flagged for additional review.' else '. Standard review.' end,
    'order_update','admin.html');

  return jsonb_build_object(
    'ok',true,'request_id',v_request_id,'order_id',v_order.id,
    'request_count_30d',v_request_count,
    'requires_enhanced_review',v_request_count>=2,
    'message','Request submitted. The order is on hold pending admin review.'
  );
end;
$function$;
revoke all on function public.request_immediate_order_cancellation(uuid,text,text) from public,anon;
grant execute on function public.request_immediate_order_cancellation(uuid,text,text) to authenticated;

-- Only the administrator can prepare a Paystack refund. The amount must match a
-- successful Paystack payment event, not a client-supplied receipt or order total.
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

  select * into v_request from public.order_cancellation_requests
  where id=p_request_id for update;
  if not found or v_request.status <> 'approved' or v_request.auto_approved then
    raise exception 'Only an administrator-approved request can be refunded';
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
    raise exception 'A shipped or delivered item cannot use this pre-shipment refund flow';
  end if;

  select (e.payload->>'amount')::bigint into v_amount
  from public.payment_events e
  where e.reference=v_order.paystack_reference
    and e.event_type in ('charge.success','charge.success.verified')
    and e.payload->>'status'='success'
    and e.payload->>'currency'='NGN'
    and coalesce(e.payload->>'amount','') ~ '^[0-9]+$'
  order by e.created_at desc limit 1;

  if v_amount is null or v_amount<=0
     or v_amount>round(v_order.total*100)::bigint then
    raise exception 'The exact successful Paystack amount could not be verified. Manual reconciliation is required.';
  end if;

  select * into v_refund from public.order_refunds
  where order_id=v_order.id for update;
  if not found then
    v_ref:='DVM-REF-'||upper(replace(gen_random_uuid()::text,'-',''));
    insert into public.order_refunds(
      order_id,cancellation_request_id,refund_reference,amount_kobo,status,
      restore_inventory,inventory_restore_status
    ) values(v_order.id,v_request.id,v_ref,v_amount,'queued',true,'pending')
    returning * into v_refund;
  elsif v_refund.cancellation_request_id<>v_request.id or v_refund.amount_kobo<>v_amount then
    raise exception 'Existing refund record does not match this approved request and verified payment';
  end if;

  return jsonb_build_object('ok',true,'order_id',v_order.id,
    'order_reference',v_order.paystack_reference,'refund_reference',v_refund.refund_reference,
    'amount_kobo',v_refund.amount_kobo,'status',v_refund.status);
end;
$function$;
revoke all on function public.prepare_order_refund(uuid) from public,anon;
grant execute on function public.prepare_order_refund(uuid) to authenticated;

-- Admin decision: rejection releases the seller hold; approval cancels the order
-- and leaves refund submission as a separate admin-only step.
create or replace function public.review_order_cancellation(
  p_request_id uuid,p_decision text,p_note text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_request public.order_cancellation_requests%rowtype;
  v_order public.orders%rowtype;
  v_seller record;
  v_code text;
begin
  if (select auth.uid()) is distinct from '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid then
    raise exception 'Admin access required';
  end if;
  if p_decision not in ('approved','rejected') then
    raise exception 'Decision must be approved or rejected';
  end if;

  select * into v_request from public.order_cancellation_requests
  where id=p_request_id for update;
  if not found or v_request.status<>'pending' then
    raise exception 'This cancellation request is no longer pending';
  end if;
  select * into v_order from public.orders where id=v_request.order_id for update;
  if not found or v_order.buyer_id<>v_request.buyer_id
     or v_order.payment_status<>'success'
     or v_order.status not in ('paid','processing')
     or v_order.inventory_status<>'deducted'
     or nullif(v_order.paystack_reference,'') is null then
    raise exception 'Order is no longer eligible for cancellation';
  end if;
  if exists(select 1 from public.order_items where order_id=v_order.id
    and lower(coalesce(seller_fulfillment_status,'')) in ('shipped','delivered')) then
    raise exception 'Cancellation is unavailable because an item has shipped or been delivered';
  end if;

  update public.order_cancellation_requests
  set status=p_decision,auto_approved=false,
      admin_note=nullif(trim(coalesce(p_note,'')),''),
      reviewed_by=(select auth.uid()),reviewed_at=now(),updated_at=now()
  where id=p_request_id;

  if p_decision='approved' then
    update public.orders set status='cancelled',inventory_status='refund_required',updated_at=now()
    where id=v_order.id;
  end if;

  v_code:=upper(left(v_order.id::text,8));
  for v_seller in
    select distinct seller_id from public.order_items
    where order_id=v_order.id and seller_id is not null
  loop
    insert into public.notifications(user_id,title,message,notification_type,action_url)
    values(v_seller.seller_id,
      case when p_decision='approved' then 'Cancellation approved — #'||v_code else 'Cancellation request declined — #'||v_code end,
      case when p_decision='approved'
        then 'DAVIMART admin approved the buyer request. Do not fulfil or dispatch this cancelled order.'
        else 'DAVIMART admin declined the buyer request. The fulfilment hold has been lifted; continue only if the order remains available in Seller Orders.' end,
      'order_update','seller-orders.html');
  end loop;

  insert into public.notifications(user_id,title,message,notification_type,action_url)
  values(v_order.buyer_id,
    case when p_decision='approved' then 'Cancellation approved — #'||v_code else 'Cancellation request update — #'||v_code end,
    case when p_decision='approved'
      then 'DAVIMART approved your cancellation request. Your refund will be submitted separately and is not complete until Paystack confirms processing.'
      else 'DAVIMART declined your cancellation request.' end,
    'order_update','account.html');

  return jsonb_build_object('ok',true,'decision',p_decision,
    'refund_required',p_decision='approved','request_count_30d',v_request.request_count_30d,
    'requires_enhanced_review',v_request.requires_enhanced_review);
end;
$function$;
revoke all on function public.review_order_cancellation(uuid,text,text) from public,anon;
grant execute on function public.review_order_cancellation(uuid,text,text) to authenticated;

-- Database-enforced seller hold. A pending buyer request blocks acceptance and
-- every later fulfilment transition, regardless of what the seller UI displays.
create or replace function public.seller_update_order_item(p_item_id uuid,p_new_status text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_id uuid:=auth.uid();
  v_order_id uuid;
  v_seller_id uuid;
  v_payment_status text;
  v_inventory_status text;
  v_order_status text;
  v_current_status text;
  v_allowed boolean:=false;
begin
  if v_user_id is null then raise exception 'Sign in is required'; end if;
  if not exists(select 1 from public.profiles p where p.id=v_user_id and p.seller_status='approved') then
    raise exception 'Approved seller access is required';
  end if;

  select oi.order_id,oi.seller_id,o.payment_status,o.inventory_status,o.status,
         oi.seller_fulfillment_status
  into v_order_id,v_seller_id,v_payment_status,v_inventory_status,v_order_status,v_current_status
  from public.order_items oi join public.orders o on o.id=oi.order_id
  where oi.id=p_item_id for update of o,oi;

  if not found or v_seller_id<>v_user_id then
    raise exception 'This order item does not belong to your seller account';
  end if;
  if exists(select 1 from public.order_cancellation_requests r
    where r.order_id=v_order_id and r.status='pending') then
    raise exception 'Fulfilment is temporarily on hold while DAVIMART reviews a buyer cancellation/refund request';
  end if;
  if v_payment_status<>'success' or v_inventory_status='refund_required'
     or v_order_status in ('cancelled','refunded') then
    raise exception 'This payment is not cleared for fulfilment';
  end if;
  if p_new_status=v_current_status then
    return jsonb_build_object('success',true,'status',v_current_status);
  end if;
  v_allowed:=(v_current_status='awaiting_acceptance' and p_new_status='accepted')
    or (v_current_status='accepted' and p_new_status='processing')
    or (v_current_status='processing' and p_new_status='shipped')
    or (v_current_status='shipped' and p_new_status='delivered');
  if not v_allowed then raise exception 'Invalid order status change'; end if;

  update public.order_items set seller_fulfillment_status=p_new_status
  where id=p_item_id and seller_id=v_user_id;
  return jsonb_build_object('success',true,'status',p_new_status);
end;
$function$;
revoke all on function public.seller_update_order_item(uuid,text) from public,anon;
grant execute on function public.seller_update_order_item(uuid,text) to authenticated;
