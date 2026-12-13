create extension if not exists pgcrypto with schema extensions;
create schema if not exists legends_wallet;
revoke all on schema legends_wallet from public, anon, authenticated;

create table legends_wallet.accounts (
  id uuid primary key default gen_random_uuid(),
  phone text not null unique,
  password_hash text not null,
  name text not null,
  city text not null default '',
  balance numeric(14,3) not null default 0,
  failed_attempts integer not null default 0,
  locked_until timestamptz
);
create table legends_wallet.sessions (
  token_hash bytea primary key,
  account_id uuid not null references legends_wallet.accounts(id) on delete cascade,
  expires_at timestamptz not null default now() + interval '30 days'
);
alter table legends_wallet.accounts enable row level security;
alter table legends_wallet.sessions enable row level security;

create function legends_wallet.normalize_phone(p_phone text) returns text
language sql immutable set search_path = ''
as $$
  select regexp_replace(regexp_replace(translate(coalesce(p_phone,''), '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789'), '[[:space:]-]+', '', 'g'), '^([+]968|00968)', '')
$$;

create function legends_wallet.account_for(p_token text) returns uuid
language sql stable set search_path = ''
as $$
  select account_id from legends_wallet.sessions
  where length(p_token) = 64
    and token_hash = extensions.digest(p_token, 'sha256')
    and expires_at > now()
$$;

create function public.wallet_login(p_phone text, p_password text, p_name text default null) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_phone text := legends_wallet.normalize_phone(p_phone);
  a legends_wallet.accounts;
  v_token text;
begin
  if v_phone !~ '^[79][0-9]{7}$' or coalesce(octet_length(p_password), 0) not between 8 and 72 then
    return jsonb_build_object('error','أدخل رقم عُماني وكلمة مرور من ٨ خانات على الأقل.');
  end if;
  if p_name is not null then
    if trim(p_name) = '' then return jsonb_build_object('error','اكتب اسمك.'); end if;
    if exists (select 1 from legends_wallet.accounts where phone = v_phone) then
      return jsonb_build_object('error','هذا الرقم مسجّل. اختر تسجيل الدخول.');
    end if;
    insert into legends_wallet.accounts(phone, password_hash, name)
    values (v_phone, extensions.crypt(p_password, extensions.gen_salt('bf', 10)), left(trim(p_name), 100))
    on conflict (phone) do nothing returning * into a;
    if not found then return jsonb_build_object('error','هذا الرقم مسجّل. اختر تسجيل الدخول.'); end if;
  else
    select * into a from legends_wallet.accounts where phone = v_phone for update;
    if not found or a.locked_until > now() then
      return jsonb_build_object('error','تأكد من بيانات الدخول أو جرّب بعد شوي.');
    end if;
    if extensions.crypt(p_password, a.password_hash) <> a.password_hash then
      update legends_wallet.accounts set
        failed_attempts = case when a.failed_attempts >= 4 then 0 else a.failed_attempts + 1 end,
        locked_until = case when a.failed_attempts >= 4 then now() + interval '15 minutes' end
      where id = a.id;
      return jsonb_build_object('error','تأكد من بيانات الدخول أو جرّب بعد شوي.');
    end if;
    update legends_wallet.accounts set failed_attempts = 0, locked_until = null where id = a.id;
  end if;
  delete from legends_wallet.sessions where account_id = a.id and expires_at <= now();
  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  insert into legends_wallet.sessions(token_hash, account_id) values (extensions.digest(v_token, 'sha256'), a.id);
  return jsonb_build_object('token',v_token,'name',a.name,'phone',a.phone,'city',a.city,'balance',greatest(a.balance,0));
end;
$$;

create function public.wallet_profile(p_token text) returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('name',name,'phone',phone,'city',city,'balance',greatest(balance,0))
  from legends_wallet.accounts where id = legends_wallet.account_for(p_token)
$$;

create function public.wallet_logout(p_token text) returns void
language sql security definer set search_path = ''
as $$
  delete from legends_wallet.sessions where length(p_token) = 64 and token_hash = extensions.digest(p_token,'sha256')
$$;

create function public.wallet_place_order(p_order jsonb, p_token text, p_use_balance boolean) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  a legends_wallet.accounts;
  o jsonb;
  v_used numeric(14,3);
  v_due numeric(14,3);
begin
  select * into a from legends_wallet.accounts where id = legends_wallet.account_for(p_token) for update;
  if not found then raise exception 'انتهى تسجيل الدخول للمحفظة. سجل دخولك مرة ثانية.'; end if;
  o := public.place_order(p_order || jsonb_build_object('phone',a.phone));
  v_used := case when p_use_balance then least(greatest(a.balance,0),(o->>'total')::numeric) else 0 end;
  v_due := (o->>'total')::numeric - v_used;
  update legends_wallet.accounts set balance = balance - v_used, name = o->>'customerName', city = o->>'city' where id = a.id;
  o := o || jsonb_build_object('walletAccount',a.id,'walletUsed',v_used,'cashback',round(v_due * 0.10,3),'total',v_due);
  update public.orders_v2 set data = o where id = o->>'id';
  return o - 'walletAccount';
end;
$$;

revoke execute on function public.wallet_login(text,text,text), public.wallet_profile(text), public.wallet_logout(text), public.wallet_place_order(jsonb,text,boolean) from public;
grant execute on function public.wallet_login(text,text,text), public.wallet_profile(text), public.wallet_logout(text), public.wallet_place_order(jsonb,text,boolean) to anon, authenticated;

CREATE OR REPLACE FUNCTION public.update_order_status(p_id text, p_status text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare o jsonb; it jsonb; v_restored boolean;
begin
  if not public.is_admin() then raise exception 'Not authorized'; end if;
  if p_status not in ('جديد', 'قيد التجهيز', 'تم التسليم', 'ملغي') then raise exception 'Invalid status'; end if;
  select data into o from public.orders_v2 where id = p_id for update;
  if not found then raise exception 'Order not found'; end if;
  v_restored := coalesce((o->>'stockRestored')::boolean, false);
  if p_status = 'ملغي' and not v_restored then
    for it in select * from jsonb_array_elements(o->'items') loop
      update public.variants set stock = stock + (it->>'qty')::int
       where product_id = it->>'productId' and size = it->>'size'
         and color is not distinct from (it->>'color');
    end loop;
    v_restored := true;
  end if;
  if o ? 'walletAccount' and p_status is distinct from o->>'status' then
    if o->>'status' = 'ملغي' then raise exception 'الطلب الملغي يحتاج طلبًا جديدًا.'; end if;
    update legends_wallet.accounts set balance = balance
      + case when p_status = 'تم التسليم' then (o->>'cashback')::numeric else 0 end
      - case when o->>'status' = 'تم التسليم' then (o->>'cashback')::numeric else 0 end
      + case when p_status = 'ملغي' then (o->>'walletUsed')::numeric else 0 end
    where id = (o->>'walletAccount')::uuid;
  end if;
  o := o || jsonb_build_object('status', p_status, 'stockRestored', v_restored);
  update public.orders_v2 set data = o, status = p_status where id = p_id;
  return o;
end $function$;
