-- Harden the live refund flow: exact paid amount, idempotent events, and one-time stock restoration.
alter table public.order_refunds
  drop constraint if exists order_refunds_inventory_restore_status_check;
alter table public.order_refunds
  add constraint order_refunds_inventory_restore_status_check
  check (inventory_restore_status in ('not_required','pending','processing','complete','manual_required'));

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

  -- Refund only the amount Paystack actually confirmed, not the pre-discount order total.
  select (e.payload->>'amount')::bigint
    into v_amount
  from public.payment_events e
  where e.reference=v_order.paystack_reference
    and e.event_type='charge.success'
    and e.payload->>'status'='success'
    and e.payload->>'currency'='NGN'
    and coalesce(e.payload->>'amount','') ~ '^[0-9]+$'
  order by e.created_at desc
  limit 1;

  if v_amount is null or v_amount<=0
     or v_amount>round(v_order.total*100)::bigint then
    raise exception 'The exact successful Paystack payment amount could not be verified. Manual reconciliation is required.';
  end if;

  select * into v_refund
  from public.order_refunds
  where order_id=v_order.id
  for update;

  if not found then
    v_ref := 'DVM-REF-' || upper(replace(gen_random_uuid()::text,'-',''));
    insert into public.order_refunds(
      order_id,cancellation_request_id,refund_reference,amount_kobo,status,
      restore_inventory,inventory_restore_status
    ) values (
      v_order.id,v_request.id,v_ref,v_amount,'queued',true,'pending'
    ) returning * into v_refund;
  elsif v_refund.cancellation_request_id<>v_request.id
     or v_refund.amount_kobo<>v_amount then
    raise exception 'An existing refund record does not match this cancellation or the confirmed payment amount';
  elsif v_refund.status in ('queued','pending','processing','needs-attention')
     and (not v_refund.restore_inventory or v_refund.inventory_restore_status='not_required') then
    update public.order_refunds
    set restore_inventory=true,inventory_restore_status='pending',updated_at=now()
    where id=v_refund.id
    returning * into v_refund;
  end if;

  return jsonb_build_object(
    'ok',true,'order_id',v_order.id,'order_reference',v_order.paystack_reference,
    'refund_reference',v_refund.refund_reference,'amount_kobo',v_refund.amount_kobo,
    'status',v_refund.status
  );
end;
$function$;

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
  v_item_count integer := 0;
  v_problem_count integer := 0;
  v_inventory_complete boolean := false;
  v_code text;
  v_seller record;
  v_message text;
  v_provider_reference text;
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
  if not found then
    return jsonb_build_object('ok',false,'reason','order_not_found');
  end if;

  select * into v_refund
  from public.order_refunds where order_id=v_order.id
  for update;
  if not found then
    return jsonb_build_object('ok',false,'reason','refund_not_tracked');
  end if;

  v_provider_reference:=nullif(coalesce(p_payload,'{}'::jsonb)->>'refund_reference','');
  if v_provider_reference is not null and v_provider_reference<>v_refund.refund_reference then
    return jsonb_build_object('ok',false,'reason','refund_reference_mismatch');
  end if;

  if p_amount_kobo<>v_refund.amount_kobo then
    raise exception 'Paystack refund amount does not match the tracked refund amount';
  end if;
  if v_order.status not in ('cancelled','refunded')
     or v_order.inventory_status not in ('refund_required','not_applicable') then
    raise exception 'Order is not in a cancelled refund state';
  end if;

  -- Duplicate and out-of-order deliveries must never create repeat notifications or stock credits.
  if v_refund.status='processed' then
    return jsonb_build_object('ok',true,'duplicate',true,'status','processed');
  end if;
  if v_refund.status=p_status then
    return jsonb_build_object('ok',true,'duplicate',true,'status',p_status);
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
      -- Preflight all order lines before adding any stock. The update and status
      -- transition share one DB transaction, so an error rolls everything back.
      v_item_count:=0;
      v_problem_count:=0;
      for v_item in
        select oi.listing_id,oi.quantity
        from public.order_items oi
        where oi.order_id=v_order.id
        order by oi.listing_id,oi.id
      loop
        v_item_count:=v_item_count+1;
        if v_item.listing_id is null then
          v_problem_count:=v_problem_count+1;
        else
          select * into v_listing from public.listings
          where id=v_item.listing_id for update;
          if not found or v_listing.listing_type<>'product' then
            v_problem_count:=v_problem_count+1;
          else
            v_stock_text:=coalesce(nullif(v_listing.listing_details->>'stock_quantity',''),'1');
            if v_stock_text !~ '^[0-9]+$' then
              v_problem_count:=v_problem_count+1;
            elsif v_stock_text::numeric+v_item.quantity>2147483647 then
              v_problem_count:=v_problem_count+1;
            end if;
          end if;
        end if;
      end loop;

      if v_item_count=0 or v_problem_count>0 then
        update public.order_refunds
        set inventory_restore_status='manual_required',inventory_restored_at=null,updated_at=now()
        where id=v_refund.id;
      else
        update public.order_refunds
        set inventory_restore_status='processing',updated_at=now()
        where id=v_refund.id;

        for v_item in
          select oi.listing_id,oi.quantity
          from public.order_items oi
          where oi.order_id=v_order.id
          order by oi.listing_id,oi.id
        loop
          select * into v_listing
          from public.listings
          where id=v_item.listing_id
          for update;

          v_stock_text:=coalesce(nullif(v_listing.listing_details->>'stock_quantity',''),'1');
          v_stock:=v_stock_text::integer;

          update public.listings
          set listing_details=jsonb_set(
            coalesce(listing_details,'{}'::jsonb),
            '{stock_quantity}',to_jsonb(v_stock+v_item.quantity),true
          )
          where id=v_item.listing_id;
        end loop;

        v_inventory_complete:=true;
        update public.order_refunds
        set inventory_restore_status='complete',inventory_restored_at=now(),updated_at=now()
        where id=v_refund.id;
      end if;
    elsif v_refund.inventory_restore_status='complete' then
      v_inventory_complete:=true;
    else
      update public.order_refunds
      set inventory_restore_status='manual_required',inventory_restored_at=null,updated_at=now()
      where id=v_refund.id;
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

                       then coalesce(nullif(l.listing_details->>'stock_quantity',''),'1')::numeric + oi.quantity > 2147483647
                       else true
                     end
             )
        into v_item_count,v_problem_count
      from public.order_items oi
      left join public.listings l on l.id=oi.listing_id
      where oi.order_id=v_order.id;

      if v_item_count=0 or v_problem_count>0 then
        update public.order_refunds
        set inventory_restore_status='manual_required',inventory_restored_at=null,updated_at=now()
        where id=v_refund.id;
      else
        update public.order_refunds
        set inventory_restore_status='processing',updated_at=now()
        where id=v_refund.id;

        for v_item in
          select oi.listing_id,oi.quantity
          from public.order_items oi
          where oi.order_id=v_order.id
          order by oi.listing_id,oi.id
        loop
          select * into v_listing
          from public.listings
          where id=v_item.listing_id
          for update;

          v_stock_text:=coalesce(nullif(v_listing.listing_details->>'stock_quantity',''),'1');
          v_stock:=v_stock_text::integer;

          update public.listings
          set listing_details=jsonb_set(
            coalesce(listing_details,'{}'::jsonb),
            '{stock_quantity}',to_jsonb(v_stock+v_item.quantity),true
          )
          where id=v_item.listing_id;
        end loop;

        v_inventory_complete:=true;
        update public.order_refunds
        set inventory_restore_status='complete',inventory_restored_at=now(),updated_at=now()
        where id=v_refund.id;
      end if;
    elsif v_refund.inventory_restore_status='complete' then
      v_inventory_complete:=true;
    else
      update public.order_refunds
      set inventory_restore_status='manual_required',inventory_restored_at=null,updated_at=now()
      where id=v_refund.id;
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

-- The buyer/admin status query needs the order key as well as safe display fields.
grant select (order_id) on public.order_refunds to authenticated;
