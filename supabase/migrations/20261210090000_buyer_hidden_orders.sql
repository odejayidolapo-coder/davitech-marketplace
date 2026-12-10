create table public.buyer_hidden_orders (
  buyer_id uuid not null references auth.users(id) on delete cascade,
  order_id uuid not null references public.orders(id) on delete cascade,
  hidden_at timestamptz not null default now(),
  primary key (buyer_id, order_id)
);

alter table public.buyer_hidden_orders enable row level security;

revoke all on public.buyer_hidden_orders from anon, authenticated;
grant select, insert on public.buyer_hidden_orders to authenticated;

create policy "Buyers can view their own hidden orders"
on public.buyer_hidden_orders
for select
to authenticated
using ((select auth.uid()) = buyer_id);

create policy "Buyers can hide only their own cancelled unpaid orders"
on public.buyer_hidden_orders
for insert
to authenticated
with check (
  (select auth.uid()) = buyer_id
  and exists (
    select 1
    from public.orders o
    where o.id = order_id
      and o.buyer_id = (select auth.uid())
      and o.status = 'cancelled'
      and o.payment_status = 'abandoned'
      and o.inventory_status = 'pending'
      and o.paystack_transaction_id is null
  )
);