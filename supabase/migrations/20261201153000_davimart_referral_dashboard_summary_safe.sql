create or replace function public.get_my_referral_summary()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := (select auth.uid());
  v_code text;
  v_visits bigint := 0;
  v_registrations bigint := 0;
begin
  if v_user is null then raise exception 'Sign in required'; end if;
  select c.code into v_code from public.referral_codes c where c.user_id=v_user;
  if v_code is null then
    return jsonb_build_object('visits',0,'registrations',0,'qualified_customers',0,
      'rewards','[]'::jsonb,'customers','[]'::jsonb,'vouchers','[]'::jsonb);
  end if;
  select count(*) into v_visits from public.referral_clicks c where c.referral_code=v_code;
  select count(*) into v_registrations from public.referral_attributions a where a.referrer_id=v_user;
  return jsonb_build_object('visits',v_visits,'registrations',v_registrations,
    'qualified_customers',0,'rewards','[]'::jsonb,'customers','[]'::jsonb,'vouchers','[]'::jsonb);
end;
$$;
revoke all on function public.get_my_referral_summary() from public, anon;
grant execute on function public.get_my_referral_summary() to authenticated;
