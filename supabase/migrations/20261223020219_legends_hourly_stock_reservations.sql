create schema if not exists legends_inventory;
revoke all on schema legends_inventory from public, anon, authenticated;
create extension if not exists pg_cron;
CREATE OR REPLACE FUNCTION public.place_order(p_order jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  it jsonb;
  v_qty int;
  v_price numeric;
  v_pname text;
  v_total numeric := 0;
  v_items jsonb := '[]'::jsonb;
  v_id text;
  v_order jsonb;
  v_name text;
  v_phone text;
  v_city text;
begin
  v_name := left(trim(coalesce(p_order->>'customerName', '')), 100);
  v_city := left(regexp_replace(
    coalesce(p_order->>'city', ''),
    '^[[:space:]]+|[[:space:]]+$', '', 'g'
  ), 100);
  v_phone := regexp_replace(
    translate(coalesce(p_order->>'phone', ''),
      '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789'),
    '[[:space:]-]+', '', 'g'
  );

  if v_name = '' or v_city = ''
     or v_phone !~ '^([+]968|00968)?[79][0-9]{7}$' then
    raise exception 'أدخل الاسم والمدينة أو العنوان ورقم جوال عُماني صحيح.';
  end if;

  if jsonb_typeof(p_order->'items') is distinct from 'array'
     or jsonb_array_length(p_order->'items') not between 1 and 30 then
    raise exception 'Invalid order';
  end if;

  for it in select * from jsonb_array_elements(p_order->'items') loop
    v_qty := (it->>'qty')::int;
    if v_qty is null or v_qty < 1 or v_qty > 20 then
      raise exception 'Invalid quantity';
    end if;

    select price, name into v_price, v_pname
      from public.products_norm
      where id = it->>'productId';
    if not found then raise exception 'Product not found'; end if;

    update public.variants set stock = stock - v_qty
      where product_id = it->>'productId'
        and size = it->>'size'
        and color is not distinct from (it->>'color')
        and stock >= v_qty;
    if not found then raise exception 'Insufficient stock'; end if;

    v_total := v_total + v_price * v_qty;
    v_items := v_items || jsonb_build_array(jsonb_build_object(
      'productId', it->>'productId', 'name', v_pname, 'size', it->>'size',
      'color', it->>'color', 'price', v_price, 'qty', v_qty));
  end loop;

  v_id := 'order_' || (extract(epoch from clock_timestamp()) * 1000)::bigint
          || '_' || floor(random() * 9999)::int;
  v_order := jsonb_build_object(
    'id', v_id, 'customerName', v_name, 'phone', v_phone,
    'city', v_city,
    'notes', left(coalesce(p_order->>'notes', ''), 500),
    'items', v_items, 'total', v_total, 'status', 'جديد',
    'createdAt', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'stockRestored', false, 'reservationExpiresAt', clock_timestamp() + interval '1 hour');
  insert into public.orders_v2 (id, data) values (v_id, v_order);
  return v_order;
end;
$function$;

CREATE OR REPLACE FUNCTION public.wallet_place_order(p_order jsonb, p_token text, p_use_balance boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  if v_due = 0 and v_used > 0 then
    o := o || jsonb_build_object('status','قيد التجهيز','paidAt',clock_timestamp());
  end if;
  update public.orders_v2 set data = o, status = o->>'status' where id = o->>'id';
  return o - 'walletAccount';
end;
$function$;

CREATE OR REPLACE FUNCTION legends_inventory.set_order_status(p_id text, p_status text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o jsonb; it jsonb; v_restored boolean;
begin
  if p_status is null or p_status not in ('جديد', 'قيد التجهيز', 'تم التسليم', 'ملغي') then raise exception 'Invalid status'; end if;
  select data into o from public.orders_v2 where id = p_id for update;
  if not found then raise exception 'Order not found'; end if;
  v_restored := coalesce((o->>'stockRestored')::boolean, false);
  if o->>'status' = 'ملغي' or v_restored then
    if p_status = 'ملغي' then return o; end if;
    raise exception 'الطلب الملغي يحتاج طلبًا جديدًا.';
  end if;
  if p_status = 'جديد' and o ? 'paidAt' then
    raise exception 'لا يمكن إعادة الطلب المدفوع إلى انتظار الدفع.';
  end if;
  if p_status in ('قيد التجهيز','تم التسليم') and o ? 'reservationExpiresAt' and not (o ? 'paidAt') then
    if (o->>'reservationExpiresAt')::timestamptz <= clock_timestamp() then
      raise exception 'انتهت مهلة الحجز. يلزم إنشاء طلب جديد بعد التأكد من توفر القطع.';
    end if;
    o := o || jsonb_build_object('paidAt',clock_timestamp());
  end if;
  if o ? 'walletAccount' and p_status is distinct from o->>'status' then
    perform 1 from legends_wallet.accounts where id=(o->>'walletAccount')::uuid for update;
  end if;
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

revoke all on function legends_inventory.set_order_status(text,text) from public, anon, authenticated;
create or replace function public.update_order_status(p_id text,p_status text)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if not public.is_admin() then raise exception 'Not authorized'; end if;
  return legends_inventory.set_order_status(p_id,p_status);
end $$;
create or replace function legends_inventory.expire_reservations()
returns integer language plpgsql security invoker set search_path='' as $$
declare r record; n integer := 0;
begin
  for r in select id from public.orders_v2
    where status='جديد' and data->>'status'='جديد'
      and data ? 'reservationExpiresAt' and not (data ? 'paidAt')
      and (data->>'reservationExpiresAt')::timestamptz <= clock_timestamp()
      and not coalesce((data->>'stockRestored')::boolean,false)
    order by created_at limit 100 for update skip locked
  loop
    perform legends_inventory.set_order_status(r.id,'ملغي');
    update public.orders_v2 set data=data||jsonb_build_object('cancelReason','reservation_expired','cancelledAt',clock_timestamp()) where id=r.id;
    n:=n+1;
  end loop;
  return n;
end $$;
revoke all on function legends_inventory.expire_reservations() from public, anon, authenticated;
select cron.schedule('legends-expire-reservations','* * * * *','select legends_inventory.expire_reservations()');

do $test$
declare p text:='inventory-test-'||gen_random_uuid()::text; v integer:=-2147483647; o jsonb; o2 jsonb; d jsonb; a uuid; s int; b numeric; blocked boolean:=false;
begin
  begin
    insert into public.products_norm(id,name,category,price) values(p,'INTERNAL INVENTORY TEST','test',5);
    insert into public.variants(id,product_id,size,color,stock) values(v,p,'M','test',3);
    d:=jsonb_build_object('customerName','INTERNAL TEST','phone','90000000','city','TEST','items',jsonb_build_array(jsonb_build_object('productId',p,'size','M','color','test','qty',1)));
    o:=public.place_order(d);
    select stock into s from public.variants where id=v;
    if s<>2 or not (o ? 'reservationExpiresAt') then raise exception 'test reservation failed'; end if;
    o2:=public.place_order(d);
    perform legends_inventory.set_order_status(o2->>'id','قيد التجهيز');
    select stock into s from public.variants where id=v;
    if s<>1 or not (select data ? 'paidAt' from public.orders_v2 where id=o2->>'id') then raise exception 'test payment failed'; end if;
    insert into legends_wallet.accounts(phone,password_hash,name,balance) values('test-'||p,'not-a-login','INTERNAL TEST',0) returning id into a;
    update public.orders_v2 set data=data||jsonb_build_object('reservationExpiresAt',clock_timestamp()-interval '1 minute','walletAccount',a,'walletUsed',2,'cashback',0.3) where id=o->>'id';
    update public.orders_v2 set data=data||jsonb_build_object('reservationExpiresAt',clock_timestamp()-interval '1 minute') where id=o2->>'id';
    perform legends_inventory.expire_reservations();
    perform legends_inventory.expire_reservations();
    select stock into s from public.variants where id=v;
    select balance into b from legends_wallet.accounts where id=a;
    if s<>2 or b<>2 or not (select status='ملغي' and data->>'cancelReason'='reservation_expired' from public.orders_v2 where id=o->>'id') or not (select status='قيد التجهيز' from public.orders_v2 where id=o2->>'id') then raise exception 'test auto expiry/refund failed'; end if;
    begin
      perform legends_inventory.set_order_status(o->>'id','قيد التجهيز');
    exception when raise_exception then blocked:=true;
    end;
    if not blocked then raise exception 'test reactivation guard failed'; end if;
    perform legends_inventory.set_order_status(o2->>'id','ملغي');
    perform legends_inventory.set_order_status(o2->>'id','ملغي');
    select stock into s from public.variants where id=v;
    if s<>3 then raise exception 'test manual cancellation failed'; end if;
    raise exception using errcode='ZX001',message='inventory tests passed; rollback fixtures';
  exception when sqlstate 'ZX001' then
    raise notice 'Inventory reservation tests passed; all test fixtures rolled back';
  end;
end $test$;
