
create table legends_wallet.balance_movements (
  id bigint generated always as identity primary key,
  account_id uuid not null references legends_wallet.accounts(id) on delete cascade,
  recorded_at timestamptz not null default clock_timestamp(),
  kind text not null check (kind in ('opening','change')),
  previous_balance numeric,
  new_balance numeric not null,
  delta numeric
);
alter table legends_wallet.balance_movements enable row level security;
revoke all on legends_wallet.balance_movements from public, anon, authenticated;
create index balance_movements_account_idx on legends_wallet.balance_movements(account_id, recorded_at desc, id desc);
create or replace function legends_wallet.record_balance_movement()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if tg_op='INSERT' then
    insert into legends_wallet.balance_movements(account_id,kind,new_balance) values(new.id,'opening',new.balance);
  elsif new.balance is distinct from old.balance then
    insert into legends_wallet.balance_movements(account_id,kind,previous_balance,new_balance,delta)
    values(new.id,'change',old.balance,new.balance,new.balance-old.balance);
  end if;
  return new;
end $$;
revoke all on function legends_wallet.record_balance_movement() from public, anon, authenticated;
create trigger wallet_balance_movement_log after insert or update of balance on legends_wallet.accounts
for each row execute function legends_wallet.record_balance_movement();
insert into legends_wallet.balance_movements(account_id,kind,new_balance)
select id,'opening',balance from legends_wallet.accounts;

create or replace function legends_wallet.admin_wallet_details(p_phone text default null)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare a record; summary jsonb; history jsonb; movements jsonb; totals jsonb; v_phone text;
begin
  if auth.uid() is null or not public.is_admin() then raise exception 'Not authorized' using errcode='42501'; end if;
  select jsonb_build_object('accounts',count(*),'totalBalance',coalesce(sum(balance),0)) into summary from legends_wallet.accounts;
  if p_phone is null or btrim(p_phone)='' then return jsonb_build_object('summary',summary,'customer',null); end if;
  v_phone:=legends_wallet.normalize_phone(p_phone);
  if v_phone !~ '^[79][0-9]{7}$' then raise exception 'Invalid phone' using errcode='22023'; end if;
  select id,phone,name,balance into a from legends_wallet.accounts where phone=v_phone;
  if not found then return jsonb_build_object('summary',summary,'customer',null); end if;
  select jsonb_build_object('orderCount',count(*),
    'cashbackEarned',coalesce(sum(coalesce((data->>'cashback')::numeric,0)) filter(where data->>'status'='تم التسليم'),0),
    'balanceUsed',coalesce(sum(coalesce((data->>'walletUsed')::numeric,0)) filter(where data->>'status' is distinct from 'ملغي'),0),
    'balanceRefunded',coalesce(sum(coalesce((data->>'walletUsed')::numeric,0)) filter(where data->>'status'='ملغي'),0))
  into totals from public.orders_v2 where data->>'walletAccount'=a.id::text;
  select coalesce(jsonb_agg(e order by created_at desc,id desc),'[]'::jsonb) into history from (
    select id,created_at,jsonb_build_object('id',id,'createdAt',created_at,'status',data->>'status',
    'used',coalesce((data->>'walletUsed')::numeric,0),'cashback',coalesce((data->>'cashback')::numeric,0),
    'total',coalesce((data->>'total')::numeric,0)) e
    from public.orders_v2 where data->>'walletAccount'=a.id::text order by created_at desc,id desc limit 100
  ) h;
  select coalesce(jsonb_agg(e order by recorded_at desc,id desc),'[]'::jsonb) into movements from (
    select id,recorded_at,jsonb_build_object('id',id,'recordedAt',recorded_at,'kind',kind,'previousBalance',previous_balance,'newBalance',new_balance,'delta',delta) e
    from legends_wallet.balance_movements where account_id=a.id order by recorded_at desc,id desc limit 100
  ) m;
  return jsonb_build_object('summary',summary,'customer',jsonb_build_object('phone',a.phone,'name',a.name,'balance',a.balance,'totals',totals,'orders',history,'movements',movements));
end $$;
revoke all on function legends_wallet.admin_wallet_details(text) from public, anon;
grant execute on function legends_wallet.admin_wallet_details(text) to authenticated;
grant usage on schema legends_wallet to authenticated;
create or replace function public.wallet_admin_details(p_phone text default null)
returns jsonb language sql stable security invoker set search_path='' as $$
  select legends_wallet.admin_wallet_details(p_phone)
$$;
revoke all on function public.wallet_admin_details(text) from public, anon;
grant execute on function public.wallet_admin_details(text) to authenticated;
