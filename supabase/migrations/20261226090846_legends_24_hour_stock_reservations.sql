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
    'stockRestored', false, 'reservationExpiresAt', clock_timestamp() + interval '24 hours');
  insert into public.orders_v2 (id, data) values (v_id, v_order);
  return v_order;
end;
$function$;

-- Extend only still-active, unpaid reservations created under the old 1-hour rule.
update public.orders_v2
set data = data || jsonb_build_object('reservationExpiresAt',(data->>'reservationExpiresAt')::timestamptz + interval '23 hours')
where status='جديد' and data->>'status'='جديد'
  and data ? 'reservationExpiresAt' and not (data ? 'paidAt')
  and not coalesce((data->>'stockRestored')::boolean,false)
  and (data->>'reservationExpiresAt')::timestamptz > clock_timestamp()
  and (data->>'reservationExpiresAt')::timestamptz <= created_at + interval '2 hours';

-- Transactional integration tests; fixture changes are rolled back.
do $test$
declare p text:='inventory-test-'||gen_random_uuid()::text; v integer:=-2147483647; o jsonb; o2 jsonb; d jsonb; a uuid; s int; b numeric; blocked boolean:=false;
begin
  begin
    insert into public.products_norm(id,name,category,price) values(p,'INTERNAL INVENTORY TEST','test',5);
    insert into public.variants(id,product_id,size,color,stock) values(v,p,'M','test',3);
    d:=jsonb_build_object('customerName','INTERNAL TEST','phone','90000000','city','TEST','items',jsonb_build_array(jsonb_build_object('productId',p,'size','M','color','test','qty',1)));
    o:=public.place_order(d);
    select stock into s from public.variants where id=v;
    if s<>2 or not (o ? 'reservationExpiresAt') or abs(extract(epoch from ((o->>'reservationExpiresAt')::timestamptz - clock_timestamp())) - 86400) > 5 then raise exception 'test reservation failed'; end if;
    perform legends_inventory.expire_reservations();
    if not (select status='جديد' from public.orders_v2 where id=o->>'id') then raise exception '24-hour reservation cancelled early'; end if;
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
