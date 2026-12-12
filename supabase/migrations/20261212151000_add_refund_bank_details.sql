-- Collect buyer-owned refund destination details in an admin-only table.
-- This migration belongs to the refund feature branch; do not apply to production before isolated testing.

create table if not exists public.order_refund_bank_details (
  request_id uuid primary key references public.order_cancellation_requests(id) on delete cascade,
  buyer_id uuid not null references auth.users(id) on delete restrict,
  bank_name text not null check (char_length(trim(bank_name)) between 2 and 100),
  account_number text not null check (account_number ~ '^[0-9]{10}$'),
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
  if length(trim(coalesce(p_bank_name,'')) ) not between 2 and 100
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
