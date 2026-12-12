-- DAVIMART order lifecycle notifications.
-- Notify buyers and relevant sellers after verified payment, seller fulfilment
-- changes, cancellation/refund, and buyer receipt confirmation.
-- Notification writes are transactional with the underlying order update.

create or replace function private.notify_order_lifecycle()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order_code text := upper(left(new.id::text, 8));
  v_items text;
  v_seller record;
  v_seller_items text;
begin
  if old.payment_status is distinct from 'success'
     and new.payment_status = 'success' then
    select string_agg(
      '• ' || upper(coalesce(nullif(l.listing_type, ''), 'product')) || ': ' ||
      oi.title || E'\\n' ||
      '  Quantity: ' || oi.quantity ||
      ' · Unit price: ₦' || to_char(oi.unit_price, 'FM999,999,999,990.00') ||
      ' · Item total: ₦' || to_char(oi.line_total, 'FM999,999,999,990.00') ||
      case when l.category is not null then E'\\n  Category: ' || l.category else '' end ||
      case when l.location is not null then E'\\n  Location: ' || l.location else '' end ||
      case when nullif(l.description, '') is not null then E'\\n  Description: ' || l.description else '' end ||
      case when l.listing_details is not null and l.listing_details <> '{}'::jsonb
        then E'\\n  Additional listing details: ' || l.listing_details::text else '' end,
      E'\\n\\n' order by oi.created_at
    )
    into v_items
    from public.order_items oi
    left join public.listings l on l.id = oi.listing_id
    where oi.order_id = new.id;

    insert into public.notifications(user_id, title, message, notification_type, action_url)
    values (
      new.buyer_id,
      'Payment confirmed — order #' || v_order_code,
      'Your DAVIMART payment was successful. Your purchase details:' || E'\\n\\n' ||
      coalesce(v_items, 'Your order has been recorded.') || E'\\n\\n' ||
      'Order total: ₦' || to_char(new.total, 'FM999,999,999,990.00') ||
      E'\\nPayment status: Confirmed' ||
      E'\\nNext step: The seller will accept and prepare your order.',
      'order_payment',
      'orders.html'
    );

    for v_seller in
      select distinct oi.seller_id
      from public.order_items oi
      where oi.order_id = new.id and oi.seller_id is not null
    loop
      select string_agg(
        '• ' || upper(coalesce(nullif(l.listing_type, ''), 'product')) || ': ' ||
        oi.title || E'\\n' ||
        '  Quantity: ' || oi.quantity ||
        ' · Unit price: ₦' || to_char(oi.unit_price, 'FM999,999,999,990.00') ||
        ' · Item total: ₦' || to_char(oi.line_total, 'FM999,999,999,990.00') ||
        case when l.category is not null then E'\\n  Category: ' || l.category else '' end ||
        case when l.location is not null then E'\\n  Location: ' || l.location else '' end ||
        case when nullif(l.description, '') is not null then E'\\n  Description: ' || l.description else '' end ||
        case when l.listing_details is not null and l.listing_details <> '{}'::jsonb
          then E'\\n  Additional listing details: ' || l.listing_details::text else '' end,
        E'\\n\\n' order by oi.created_at
      )
      into v_seller_items
      from public.order_items oi
      left join public.listings l on l.id = oi.listing_id
      where oi.order_id = new.id and oi.seller_id = v_seller.seller_id;

      insert into public.notifications(user_id, title, message, notification_type, action_url)
      values (
        v_seller.seller_id,
        'New paid order — #' || v_order_code,
        'A buyer has paid for item(s) from your DAVIMART listings:' || E'\\n\\n' ||
        coalesce(v_seller_items, 'Open Seller Orders to review this purchase.') || E'\\n\\n' ||
        'Order total for your items: ₦' ||
        to_char((select coalesce(sum(oi.line_total),0) from public.order_items oi
                 where oi.order_id = new.id and oi.seller_id = v_seller.seller_id),
                'FM999,999,999,990.00') ||
        E'\\nPayment status: Confirmed' ||
        E'\\nPlease open Seller Orders to accept and coordinate fulfilment.',
        'order_payment',
        'seller-orders.html'
      );
    end loop;
  end if;

  if new.status is distinct from old.status
     and new.status in ('cancelled', 'refunded') then
    insert into public.notifications(user_id, title, message, notification_type, action_url)
    values (
      new.buyer_id,
      case when new.status = 'cancelled' then 'Order cancelled — #' || v_order_code
           else 'Order refunded — #' || v_order_code end,
      'Order #' || v_order_code || ' status changed to ' || upper(new.status) ||
      '. Review your DAVIMART order details for the latest information.',
      'order_update',
      'orders.html'
    );

    for v_seller in
      select distinct oi.seller_id
      from public.order_items oi
      where oi.order_id = new.id and oi.seller_id is not null
    loop
      insert into public.notifications(user_id, title, message, notification_type, action_url)
      values (
        v_seller.seller_id,
        case when new.status = 'cancelled' then 'Order cancelled — #' || v_order_code
             else 'Order refunded — #' || v_order_code end,
        'Order #' || v_order_code || ' containing your listing(s) changed to ' ||
        upper(new.status) || '. Review Seller Orders for details.',
        'order_update',
        'seller-orders.html'
      );
    end loop;
  end if;

  if old.buyer_confirmed_at is null and new.buyer_confirmed_at is not null then
    for v_seller in
      select distinct oi.seller_id
      from public.order_items oi
      where oi.order_id = new.id and oi.seller_id is not null
    loop
      insert into public.notifications(user_id, title, message, notification_type, action_url)
      values (
        v_seller.seller_id,
        'Buyer confirmed receipt — #' || v_order_code,
        'The buyer has confirmed receipt of the order items from your DAVIMART listing(s). Thank you for completing the order.',
        'order_update',
        'seller-orders.html'
      );
    end loop;
  end if;

  return new;
end;
$$;

create or replace function private.notify_buyer_item_fulfillment()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders%rowtype;
  v_listing public.listings%rowtype;
  v_label text;
  v_code text;
  v_details text;
begin
  if new.seller_fulfillment_status is not distinct from old.seller_fulfillment_status then
    return new;
  end if;

  select * into v_order from public.orders where id = new.order_id;
  if not found or v_order.payment_status <> 'success' then
    return new;
  end if;

  select * into v_listing from public.listings where id = new.listing_id;
  v_code := upper(left(v_order.id::text, 8));
  v_label := case new.seller_fulfillment_status
    when 'accepted' then 'accepted your order'
    when 'processing' then 'started preparing your order'
    when 'shipped' then 'shipped your order'
    when 'delivered' then 'marked your order as delivered'
    else replace(new.seller_fulfillment_status, '_', ' ')
  end;

  v_details := upper(coalesce(nullif(v_listing.listing_type, ''), 'product')) ||
    ': ' || new.title ||
    E'\\nQuantity: ' || new.quantity ||
    ' · Unit price: ₦' || to_char(new.unit_price, 'FM999,999,999,990.00') ||
    ' · Item total: ₦' || to_char(new.line_total, 'FM999,999,999,990.00') ||
    case when v_listing.category is not null then E'\\nCategory: ' || v_listing.category else '' end ||
    case when v_listing.location is not null then E'\\nLocation: ' || v_listing.location else '' end;

  insert into public.notifications(user_id, title, message, notification_type, listing_id, action_url)
  values (
    v_order.buyer_id,
    'Order update — #' || v_code,
    'The seller ' || v_label || '.' || E'\\n\\n' ||
    v_details || E'\\n\\nCurrent fulfilment status: ' ||
    replace(new.seller_fulfillment_status, '_', ' ') ||
    E'\\nTrack your purchase in My Orders.',
    'order_update',
    new.listing_id,
    'orders.html'
  );
  return new;
end;
$$;

revoke all on function private.notify_order_lifecycle() from public, anon, authenticated;
revoke all on function private.notify_buyer_item_fulfillment() from public, anon, authenticated;

drop trigger if exists davimart_notify_order_lifecycle on public.orders;
create trigger davimart_notify_order_lifecycle
after update of payment_status, status, buyer_confirmed_at
on public.orders
for each row execute function private.notify_order_lifecycle();

drop trigger if exists davimart_notify_buyer_item_fulfillment on public.order_items;
create trigger davimart_notify_buyer_item_fulfillment
after update of seller_fulfillment_status
on public.order_items
for each row execute function private.notify_buyer_item_fulfillment();
