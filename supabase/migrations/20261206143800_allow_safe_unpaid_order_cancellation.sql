-- Allow buyers to cancel only their own unpaid, unreserved orders.
-- Keep the receipt-confirmation guard in place for every other buyer update.

create or replace function private.guard_buyer_order_confirmation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_items integer;
  v_delivered integer;
begin
  if auth.uid() is not null and auth.uid() = old.buyer_id then
    -- A buyer may make this one narrowly-scoped transition. All other order
    -- fields must remain identical; paid, reserved, or transaction-backed
    -- orders are deliberately excluded.
    if new.status = 'cancelled'
       and new.payment_status = 'abandoned'
       and old.status = 'pending_payment'
       and old.payment_status in ('pending','failed','abandoned')
       and coalesce(old.inventory_status,'pending') = 'pending'
       and old.paystack_transaction_id is null
       and new.buyer_confirmed_at is not distinct from old.buyer_confirmed_at
       and (to_jsonb(new) - 'status' - 'payment_status' - 'updated_at')
           is not distinct from
           (to_jsonb(old) - 'status' - 'payment_status' - 'updated_at') then
      return new;
    end if;

    -- Outside the safe cancellation transition, buyers can only confirm
    -- receipt. They cannot edit payment, inventory, amount, or other fields.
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

      select count(*), count(*) filter (where seller_fulfillment_status = 'delivered')
        into v_items, v_delivered
        from public.order_items
       where order_id = old.id;

      if v_items = 0 or v_items <> v_delivered then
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
