-- Apply once, after setup.sql.
begin;
alter table public.products drop constraint products_product_type_check;
alter table public.products add check(product_type in ('stock','manual','byshop'));
create unique index byshop_external_id on public.products(api_product_id) where product_type='byshop';
create table public.byshop_prices (
 product_id uuid primary key references public.products on delete cascade,
 cost numeric(14,2) not null check(cost>=0), margin numeric(14,2) not null default 0 check(margin>=0),
 quantity integer not null default 0 check(quantity>=0)
);
create table public.byshop_receipts (
 order_id uuid primary key references public.orders,
 vendor_order text unique
);
alter table public.byshop_prices enable row level security;
alter table public.byshop_receipts enable row level security;
revoke all on public.byshop_prices,public.byshop_receipts from public,anon,authenticated;
grant select on public.byshop_prices to authenticated;
create policy prices_admin on public.byshop_prices for select to authenticated using(public.shop_admin());

create function public.byshop_sync(items jsonb) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare r record; pid uuid; m numeric;
begin
 perform pg_advisory_xact_lock(7149231);
 update byshop_prices set quantity=0;
 for r in select * from jsonb_to_recordset(items) as x(id text,name text,description text,image text,cost numeric,quantity integer)
 loop
  select id into pid from products where product_type='byshop' and api_product_id=r.id for update;
  if pid is null then
   insert into products(name,description,image_url,price,product_type,api_product_id,is_active)
   values(r.name,r.description,r.image,greatest(.01,r.cost),'byshop',r.id,false) returning id into pid;
  end if;
  insert into byshop_prices(product_id,cost,quantity) values(pid,r.cost,r.quantity)
  on conflict(product_id) do update set cost=excluded.cost,quantity=excluded.quantity returning margin into m;
  update products set name=r.name,description=r.description,image_url=r.image,price=greatest(.01,r.cost+m),
   is_active=is_active and r.cost+m>0 where id=pid;
 end loop;
end $$;
create function public.byshop_margin(pid uuid, baht numeric) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare sale numeric;
begin
 perform shop_require_admin();
 perform pg_advisory_xact_lock(7149231);
 if baht is null or baht<0 or baht<>round(baht,2) or baht='NaN'::numeric then raise exception 'กำไรไม่ถูกต้อง'; end if;
 update byshop_prices set margin=baht where product_id=pid returning cost+margin into strict sale;
 if sale<=0 then raise exception 'ราคาขายต้องมากกว่า 0'; end if;
 update products set price=sale where id=pid;
end $$;
alter function public.get_products() rename to shop_local_catalog;
create function public.get_products() returns table(product_id uuid,category_name text,product_name text,description text,image_url text,price numeric,product_type text,stock_count bigint)
language sql stable security definer set search_path=public,pg_temp as $$
 select c.product_id,case when b.product_id is not null then 'ByShop' else c.category_name end,c.product_name,c.description,c.image_url,c.price,c.product_type,coalesce(b.quantity::bigint,c.stock_count)
 from shop_local_catalog() c left join byshop_prices b on b.product_id=c.product_id
$$;
alter function public.buy_product(uuid,uuid) rename to shop_buy_local;
revoke all on function public.shop_buy_local(uuid,uuid) from public,authenticated,anon;
create function public.buy_product(p_product_id uuid,p_request_id uuid) returns uuid language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if exists(select from products where id=p_product_id and product_type='byshop') then raise exception 'ใช้ช่องทางซื้อ ByShop'; end if;
 return shop_buy_local(p_product_id,p_request_id);
end $$;

create function public.byshop_claim(buyer uuid,pid uuid,request_key uuid,quote numeric,live_cost numeric)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare p products; b byshop_prices; o orders; balance numeric;
begin
 select credit into strict balance from profiles where id=buyer and status='active' for update;
 select * into o from orders where user_id=buyer and request_id=request_key;
 if found then
  if o.product_id<>pid then raise exception 'รหัสคำขอซ้ำ'; end if;
  return jsonb_build_object('status',o.status,'id',o.id,'send',false);
 end if;
 select * into strict p from products where id=pid and product_type='byshop' and is_active for share;
 select * into strict b from byshop_prices where product_id=pid for update;
 if b.quantity<=0 or live_cost is distinct from b.cost or quote is distinct from b.cost+b.margin or quote<>p.price then raise exception 'ราคา/สต๊อกเปลี่ยน กรุณาให้แอดมินซิงก์แล้วโหลดสินค้าใหม่'; end if;
 if balance<quote then raise exception 'เครดิตไม่เพียงพอ'; end if;
 insert into orders(user_id,product_id,request_id,price,status) values(buyer,pid,request_key,quote,'byshop_pending') returning * into o;
 update profiles set credit=credit-quote where id=buyer;
 update byshop_prices set quantity=quantity-1 where product_id=pid;
 insert into credit_logs(user_id,amount,type,note) values(buyer,-quote,'purchase',o.id::text);
 insert into byshop_receipts(order_id) values(o.id);
 return jsonb_build_object('status',o.status,'id',o.id,'send',true);
end $$;
create function public.byshop_finish(oid uuid,ok boolean,reference text,details text) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare o orders;
begin
 select * into strict o from orders where id=oid for update;
 if o.status<>'byshop_pending' then return; end if;
 perform set_config('shop.settling','yes',true);
 if ok then
  if nullif(trim(reference),'') is null then raise exception 'ไม่มีเลขออเดอร์'; end if;
  update byshop_receipts set vendor_order=reference where order_id=oid;
  update orders set status='success',result_data=details where id=oid;
 else
  update orders set status='refunded' where id=oid;
  update profiles set credit=credit+o.price where id=o.user_id;
  insert into credit_logs(user_id,amount,type,note) values(o.user_id,o.price,'refund',oid::text);
 end if;
end $$;
create function public.byshop_guard() returns trigger language plpgsql as $$
begin
 if old.status='byshop_pending' and current_setting('shop.settling',true) is distinct from 'yes' then raise exception 'ตรวจประวัติ ByShop ก่อนปิดรายการ'; end if;
 return new;
end $$;
create trigger guard_vendor_orders before update on public.orders for each row execute function public.byshop_guard();
revoke all on function public.byshop_claim(uuid,uuid,uuid,numeric,numeric),public.byshop_finish(uuid,boolean,text,text),public.byshop_sync(jsonb) from public,anon,authenticated;
grant execute on function public.byshop_claim(uuid,uuid,uuid,numeric,numeric),public.byshop_finish(uuid,boolean,text,text),public.byshop_sync(jsonb) to service_role;
revoke all on function public.byshop_margin(uuid,numeric),public.buy_product(uuid,uuid),public.get_products() from public,anon;
grant execute on function public.byshop_margin(uuid,numeric),public.buy_product(uuid,uuid),public.get_products() to authenticated;
commit;
