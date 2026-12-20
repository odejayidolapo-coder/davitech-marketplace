-- DAVIMART MFA enforcement
-- Apply only after reviewing and testing this migration. It is intentionally not applied here.
-- Buyers remain eligible for AAL1 access. Seller and administrator operations require AAL2.

create or replace function public.davimart_has_aal2()
returns boolean
language sql
stable
security invoker
set search_path = ''
as $$
  select coalesce(auth.jwt() ->> 'aal' = 'aal2', false);
$$;

revoke all on function public.davimart_has_aal2() from public;
grant execute on function public.davimart_has_aal2() to authenticated;

-- Rebuild administrator-only policies with the same roles, command and predicates,
-- adding the AAL2 condition to both USING and WITH CHECK where applicable.
do $$
declare
  p record;
  v_roles text;
  v_sql text;
  v_qual text;
  v_check text;
begin
  for p in
    select * from pg_policies
    where schemaname = 'public'
      and policyname not in ('Anyone can read published DAVIMART knowledge', 'Buyers and admins can view safe refund status', 'Users can read their own notifications', 'Users can update their own notifications')
      and (coalesce(qual, '') || ' ' || coalesce(with_check, ''))
          ilike '%4aa054c0-97c2-45c3-8c3a-9bf87f2c365c%'
  loop
    select string_agg(quote_ident(role_name), ', ')
      into v_roles
    from unnest(p.roles) as x(role_name);

    v_qual := case when p.qual is null then null
      else '(' || p.qual || ') and public.davimart_has_aal2()' end;
    v_check := case when p.with_check is null then null
      else '(' || p.with_check || ') and public.davimart_has_aal2()' end;

    execute format('drop policy %I on %I.%I', p.policyname, p.schemaname, p.tablename);
    v_sql := format('create policy %I on %I.%I as %s for %s to %s',
      p.policyname, p.schemaname, p.tablename, p.permissive, p.cmd, v_roles);
    if v_qual is not null then
      v_sql := v_sql || format(' using (%s)', v_qual);
    end if;
    if v_check is not null then
      v_sql := v_sql || format(' with check (%s)', v_check);
    end if;
    execute v_sql;
  end loop;
end;
$$;

-- Preserve buyer/public access on mixed public-or-admin policies while
-- requiring AAL2 only for the administrator-only branch.
drop policy if exists "Anyone can read published DAVIMART knowledge" on public.davimart_public_knowledge;
create policy "Anyone can read published DAVIMART knowledge"
on public.davimart_public_knowledge for select to authenticated, anon
using (
  is_published = true
  or (auth.uid() = '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
      and public.davimart_has_aal2())
);

drop policy if exists "Buyers and admins can view safe refund status" on public.order_refunds;
create policy "Buyers and admins can view safe refund status"
on public.order_refunds for select to authenticated
using (
  exists (
    select 1 from public.orders o
    where o.id = order_refunds.order_id and o.buyer_id = auth.uid()
  )
  or (auth.uid() = '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
      and public.davimart_has_aal2())
);

-- Seller-owned private and write policies. Buyer-facing policies are not changed.
do $$
declare
  p record;
  v_roles text;
  v_sql text;
  v_qual text;
  v_check text;
begin
  for p in
    select * from pg_policies
    where schemaname = 'public'
      and policyname in (
        'Approved sellers can create listings',
        'Sellers can edit own pending listings',
        'Sellers can delete own pending listings',
        'Sellers can view own listings',
        'Sellers can view items in their own sales',
        'Sellers manage their own payout account',
        'Sellers view their own payout history',
        'Approved sellers can create their storefront',
        'Approved sellers can update their storefront',
        'Sellers can view their own storefront',
        'Approved sellers can accept current agreement',
        'Sellers can view their own agreement acceptances',
        'Sellers can view own agreement acceptances',
        'Applicants can submit their own verification',
        'Applicants can view their own verification'
      )
  loop
    select string_agg(quote_ident(role_name), ', ')
      into v_roles
    from unnest(p.roles) as x(role_name);

    v_qual := case when p.qual is null then null
      else '(' || p.qual || ') and public.davimart_has_aal2()' end;
    v_check := case when p.with_check is null then null
      else '(' || p.with_check || ') and public.davimart_has_aal2()' end;

    execute format('drop policy %I on %I.%I', p.policyname, p.schemaname, p.tablename);
    v_sql := format('create policy %I on %I.%I as %s for %s to %s',
      p.policyname, p.schemaname, p.tablename, p.permissive, p.cmd, v_roles);
    if v_qual is not null then
      v_sql := v_sql || format(' using (%s)', v_qual);
    end if;
    if v_check is not null then
      v_sql := v_sql || format(' with check (%s)', v_check);
    end if;
    execute v_sql;
  end loop;
end;
$$;

-- Seller notification records can include order/customer details. Buyer access stays unchanged.
drop policy if exists "Users can read their own notifications" on public.notifications;
create policy "Users can read their own notifications"
on public.notifications for select to authenticated
using (
  user_id = auth.uid()
  and (
    not exists (
      select 1 from public.profiles p
      where p.id = auth.uid()
        and (p.role = 'seller' or p.seller_status in ('pending','approved'))
    )
    or public.davimart_has_aal2()
  )
);

drop policy if exists "Users can update their own notifications" on public.notifications;
create policy "Users can update their own notifications"
on public.notifications for update to authenticated
using (
  user_id = auth.uid()
  and (
    not exists (
      select 1 from public.profiles p
      where p.id = auth.uid()
        and (p.role = 'seller' or p.seller_status in ('pending','approved'))
    )
    or public.davimart_has_aal2()
  )
)
with check (
  user_id = auth.uid()
  and (
    not exists (
      select 1 from public.profiles p
      where p.id = auth.uid()
        and (p.role = 'seller' or p.seller_status in ('pending','approved'))
    )
    or public.davimart_has_aal2()
  )
);

-- Role-based administrator read policy for seller agreement records.
drop policy if exists "DAVIMART admins can view all seller agreements" on public.seller_agreements;
create policy "DAVIMART admins can view all seller agreements"
on public.seller_agreements for select to authenticated
using (
  (seller_id = auth.uid() and public.davimart_has_aal2())
  or (
    exists (
      select 1 from public.profiles p
      where p.id = auth.uid() and p.role = 'admin'
    ) and public.davimart_has_aal2()
  )
);

-- Conversation participant policies retain buyer/seller access but require AAL2
-- whenever the administrator account is the participant.
drop policy if exists "Admin can start seller conversations" on public.davimart_conversations;
create policy "Admin can start seller conversations"
on public.davimart_conversations for insert to authenticated
with check (
  conversation_type = 'admin_seller'
  and admin_id = auth.uid()
  and buyer_id is null
  and auth.uid() = '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
  and public.davimart_has_aal2()
  and exists (
    select 1 from public.profiles p
    where p.id = davimart_conversations.seller_id and p.seller_status = 'approved'
  )
);

drop policy if exists "Participants can view DAVIMART conversations" on public.davimart_conversations;
create policy "Participants can view DAVIMART conversations"
on public.davimart_conversations for select to authenticated
using (
  (auth.uid() = buyer_id
   or (auth.uid() = seller_id and public.davimart_has_aal2())
   or (auth.uid() = admin_id and public.davimart_has_aal2()))
);

drop policy if exists "Participants can read DAVIMART messages" on public.davimart_messages;
create policy "Participants can read DAVIMART messages"
on public.davimart_messages for select to authenticated
using (
  exists (
    select 1 from public.davimart_conversations c
    where c.id = davimart_messages.conversation_id
      and (
        auth.uid() = c.buyer_id
        or (auth.uid() = c.seller_id and public.davimart_has_aal2())
        or (auth.uid() = c.admin_id and public.davimart_has_aal2())
      )
  )
);

drop policy if exists "Participants can send DAVIMART messages" on public.davimart_messages;
create policy "Participants can send DAVIMART messages"
on public.davimart_messages for insert to authenticated
with check (
  sender_id = auth.uid()
  and exists (
    select 1 from public.davimart_conversations c
    where c.id = davimart_messages.conversation_id
      and (
        auth.uid() = c.buyer_id
        or (auth.uid() = c.seller_id and public.davimart_has_aal2())
        or (auth.uid() = c.admin_id and public.davimart_has_aal2())
      )
  )
);

-- Storage policies protect admin documents and seller listing uploads/deletes.
drop policy if exists "Applicants can upload own verification documents" on storage.objects;
create policy "Applicants can upload own verification documents"
on storage.objects for insert to authenticated
with check (
  bucket_id = 'seller-verification-docs'
  and (storage.foldername(name))[1] = auth.uid()::text
  and public.davimart_has_aal2()
);


drop policy if exists "Applicants and admin can view verification documents" on storage.objects;
create policy "Applicants and admin can view verification documents"
on storage.objects for select to authenticated
using (
  bucket_id = 'seller-verification-docs'
  and (
    ((storage.foldername(name))[1] = auth.uid()::text
     and public.davimart_has_aal2())
    or (auth.uid() = '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
        and public.davimart_has_aal2())
  )
);

drop policy if exists "Approved sellers and admin upload listing images" on storage.objects;
create policy "Approved sellers and admin upload listing images"
on storage.objects for insert to authenticated
with check (
  bucket_id = 'listing-images'
  and (storage.foldername(name))[1] = auth.uid()::text
  and public.davimart_has_aal2()
  and (
    auth.uid() = '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
    or exists (
      select 1 from public.profiles p
      where p.id = auth.uid() and p.seller_status = 'approved'
    )
  )
);

drop policy if exists "DAVIMART owner can delete homepage banner" on storage.objects;
create policy "DAVIMART owner can delete homepage banner"
on storage.objects for delete to authenticated
using (
  bucket_id = 'homepage-banners'
  and auth.uid() = '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
  and public.davimart_has_aal2()
);

drop policy if exists "DAVIMART owner can update homepage banner" on storage.objects;
create policy "DAVIMART owner can update homepage banner"
on storage.objects for update to authenticated
using (
  bucket_id = 'homepage-banners'
  and auth.uid() = '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
  and public.davimart_has_aal2()
)
with check (
  bucket_id = 'homepage-banners'
  and auth.uid() = '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
  and public.davimart_has_aal2()
);

drop policy if exists "DAVIMART owner can upload homepage banner" on storage.objects;
create policy "DAVIMART owner can upload homepage banner"
on storage.objects for insert to authenticated
with check (
  bucket_id = 'homepage-banners'
  and auth.uid() = '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
  and public.davimart_has_aal2()
);

drop policy if exists "Owners and admin delete listing images" on storage.objects;
create policy "Owners and admin delete listing images"
on storage.objects for delete to authenticated
using (
  bucket_id = 'listing-images'
  and (
    ((storage.foldername(name))[1] = auth.uid()::text
     and public.davimart_has_aal2())
    or (auth.uid() = '4aa054c0-97c2-45c3-8c3a-9bf87f2c365c'::uuid
        and public.davimart_has_aal2())
  )
);

-- Add server-side AAL2 checks to every public SECURITY DEFINER PL/pgSQL
-- function containing the DAVIMART administrator UUID, except the refund
-- function whose buyer branch intentionally remains available at AAL1.
do $$
declare
  f record;
  v_def text;
begin
  for f in
    select p.oid, p.proname
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    join pg_language l on l.oid = p.prolang
    where n.nspname = 'public'
      and l.lanname = 'plpgsql'
      and p.prosecdef
      and p.proname not in ('prepare_order_refund', 'apply_paystack_refund_event')
      and pg_get_functiondef(p.oid) ilike '%4aa054c0-97c2-45c3-8c3a-9bf87f2c365c%'
  loop
    v_def := pg_get_functiondef(f.oid);
    v_def := regexp_replace(
      v_def,
      E'(?i)\\mBEGIN\\M',
      E'BEGIN\\n  IF NOT public.davimart_has_aal2() THEN\\n    RAISE EXCEPTION ''A verified authenticator is required'' USING ERRCODE = ''42501'';\\n  END IF;\\n',
      'i'
    );
    execute v_def;
  end loop;
end;
$$;

-- Seller-only SECURITY DEFINER functions may not contain the administrator UUID.
do $$
declare
  f record;
  v_def text;
begin
  for f in
    select p.oid
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    join pg_language l on l.oid = p.prolang
    where n.nspname = 'public'
      and l.lanname = 'plpgsql'
      and p.prosecdef
      and p.proname in (
        'seller_order_feed',
        'seller_update_listing_control',
        'seller_update_order_item',
        'schedule_listing_flash_sale',
        'apply_to_become_seller'
      )
  loop
    v_def := pg_get_functiondef(f.oid);
    v_def := regexp_replace(
      v_def,
      E'(?i)\\mBEGIN\\M',
      E'BEGIN\\n  IF NOT public.davimart_has_aal2() THEN\\n    RAISE EXCEPTION ''A verified authenticator is required'' USING ERRCODE = ''42501'';\\n  END IF;\\n',
      'i'
    );
    execute v_def;
  end loop;
end;
$$;

-- Admin branch of refund preparation requires AAL2; buyer self-service remains unchanged.
do $$
declare
  f record;
  v_def text;
begin
  for f in
    select p.oid
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'prepare_order_refund'
  loop
    v_def := pg_get_functiondef(f.oid);
    v_def := replace(
      v_def,
      'begin' || E'\n  select * into v_request',
      'begin' || E'\n  if v_is_admin and not public.davimart_has_aal2() then' ||
      E'\n    raise exception ''A verified authenticator is required'' using errcode = ''42501'';' ||
      E'\n  end if;' ||
      E'\n  select * into v_request'
    );
    execute v_def;
  end loop;
end;
$$;

-- Confirm that the security predicate exists and is callable.
do $$
begin
  if to_regprocedure('public.davimart_has_aal2()') is null then
    raise exception 'DAVIMART MFA helper was not created';
  end if;
end;
$$;
