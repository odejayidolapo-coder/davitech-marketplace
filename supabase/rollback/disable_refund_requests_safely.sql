-- DAVIMART refund-request emergency disable / safe rollback.
-- Intentionally preserves request records, evidence objects, and schema for audit.
-- Do not restore the former auto-approval implementation: it could cancel paid orders
-- without an administrator reviewing the request.
begin;
update public.davimart_refund_feature_flags
set enabled=false,updated_at=now()
where feature_key='buyer_refund_requests';

-- Keep the legacy two-argument RPC present for already-open clients, but fail closed.
create or replace function public.request_immediate_order_cancellation(
  p_order_id uuid,
  p_reason text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
begin
  raise exception 'Buyer cancellation/refund requests are temporarily disabled. Please contact DAVIMART support.';
end;
$function$;
revoke all on function public.request_immediate_order_cancellation(uuid,text) from public,anon;
grant execute on function public.request_immediate_order_cancellation(uuid,text) to authenticated;
commit;

-- The three-argument request RPC remains installed but is blocked by the database
-- feature flag. Admin review and already-submitted request history remain available.
-- Evidence bucket and columns are retained so no uploaded evidence or audit history is lost.
