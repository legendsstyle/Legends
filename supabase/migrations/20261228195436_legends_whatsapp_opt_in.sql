-- Opt-in only, kept in the existing private wallet schema.
create table legends_wallet.marketing_preferences (
  account_id uuid primary key references legends_wallet.accounts(id) on delete cascade,
  status text not null check (status in ('pending','active','revoked')),
  requested_at timestamptz not null default now(),
  verified_at timestamptz,
  revoked_at timestamptz,
  check (status <> 'active' or verified_at is not null),
  check (status <> 'revoked' or revoked_at is not null)
);
alter table legends_wallet.marketing_preferences enable row level security;
revoke all on legends_wallet.marketing_preferences from public, anon, authenticated;

-- Customers use the store's existing expiring wallet session, not a phone supplied by the caller.
create function public.wallet_marketing_preference(p_token text, p_action text default 'get')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_account uuid := legends_wallet.account_for(p_token);
  v_result text;
begin
  if v_account is null then raise exception 'Invalid customer session' using errcode = '42501'; end if;
  if p_action = 'request' then
    insert into legends_wallet.marketing_preferences (account_id,status)
    values (v_account,'pending')
    on conflict (account_id) do update set status='pending', requested_at=now(), verified_at=null, revoked_at=null
    where marketing_preferences.status='revoked';
  elsif p_action = 'unsubscribe' then
    insert into legends_wallet.marketing_preferences(account_id,status,revoked_at)
    values (v_account,'revoked',now())
    on conflict (account_id) do update set status='revoked', revoked_at=now()
    where marketing_preferences.status <> 'revoked';
  elsif p_action is distinct from 'get' then
    raise exception 'Invalid action' using errcode='22023';
  end if;
  select status into v_result from legends_wallet.marketing_preferences where account_id=v_account;
  return jsonb_build_object('status',coalesce(v_result,'not_subscribed'));
end;
$$;
revoke all on function public.wallet_marketing_preference(text,text) from public, anon, authenticated;
grant execute on function public.wallet_marketing_preference(text,text) to anon, authenticated;

-- Only the store administrator can read these limited contact fields.
create function public.wallet_admin_marketing_list()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null or not public.is_admin() then raise exception 'Not authorized' using errcode = '42501'; end if;
  return jsonb_build_object(
    'registered_count',(select count(*) from legends_wallet.accounts),
    'contacts',coalesce((select jsonb_agg(jsonb_build_object(
      'id',a.id,'name',a.name,'phone',a.phone,'status',m.status,
      'requested_at',m.requested_at,'verified_at',m.verified_at,'revoked_at',m.revoked_at
    ) order by m.requested_at desc)
    from legends_wallet.marketing_preferences m join legends_wallet.accounts a on a.id=m.account_id),'[]'::jsonb)
  );
end;
$$;
revoke all on function public.wallet_admin_marketing_list() from public, anon, authenticated;
grant execute on function public.wallet_admin_marketing_list() to authenticated;

-- Confirmation is manual: confirm only after receiving an explicit subscription message
-- in WhatsApp from the exact registered phone. The administrator may also honor opt-outs.
create function public.wallet_admin_marketing_update(p_account_id uuid, p_action text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_status text;
begin
  if auth.uid() is null or not public.is_admin() then raise exception 'Not authorized' using errcode = '42501'; end if;
  if p_action='confirm' then
    update legends_wallet.marketing_preferences set status='active',verified_at=now(), revoked_at=null
      where account_id=p_account_id and status='pending' returning status into v_status;
  elsif p_action='unsubscribe' then
    update legends_wallet.marketing_preferences set status='revoked',revoked_at=now()
      where account_id=p_account_id and status in ('active','pending') returning status into v_status;
  else raise exception 'Invalid action' using errcode='22023';
  end if;
  if v_status is null then raise exception 'No eligible subscription' using errcode='22023'; end if;
  return jsonb_build_object('status',v_status);
end;
$$;
revoke all on function public.wallet_admin_marketing_update(uuid,text) from public, anon, authenticated;
grant execute on function public.wallet_admin_marketing_update(uuid,text) to authenticated;
