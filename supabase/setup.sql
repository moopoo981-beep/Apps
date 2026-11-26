-- Fresh Supabase project only. One transaction; collisions abort without replacing data.
begin;
create table public.profiles (
 id uuid primary key references auth.users, username text not null, display_name text,
 role text not null default 'agent' check(role in ('agent','vip','admin')),
 status text not null default 'pending' check(status in ('pending','active','blocked')),
 credit numeric(14,2) not null default 0 check(credit>=0), created_at timestamptz default now()
);
create table public.categories(id uuid primary key default gen_random_uuid(), name text not null,
 image_url text, is_active boolean not null default true, sort_order integer default 0, created_at timestamptz default now());
create table public.products(id uuid primary key default gen_random_uuid(), category_id uuid references public.categories,
 name text not null, description text,image_url text,price numeric(14,2) not null check(price>0),
 product_type text not null default 'stock' check(product_type in ('manual','stock')),api_product_id text,
 is_active boolean not null default true,created_at timestamptz default now());
create table public.stock_items(id uuid primary key default gen_random_uuid(),product_id uuid not null references public.products,
 stock_data text not null,status text not null default 'available' check(status in ('available','sold','disabled')),
 sold_at timestamptz,sold_to uuid references public.profiles,created_at timestamptz default now());
create index on public.stock_items(product_id,status);
create table public.orders(id uuid primary key default gen_random_uuid(),user_id uuid not null references public.profiles,
 request_id uuid not null, product_id uuid not null references public.products,price numeric(14,2) not null,
 status text not null,result_data text,created_at timestamptz default now(),unique(user_id,request_id));
create table public.topups(id uuid primary key default gen_random_uuid(),user_id uuid not null references public.profiles,
 amount numeric(14,2) not null check(amount>0),method text default 'slip',slip_url text not null unique,
 bank_reference text unique,status text not null default 'uploading',slip_status text,note text,created_at timestamptz default now());
create table public.credit_logs(id uuid primary key default gen_random_uuid(),user_id uuid not null references public.profiles,
 amount numeric(14,2) not null,type text,note text,created_at timestamptz default now());

create function public.shop_profile_init() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 insert into profiles(id,username,display_name) values(new.id,coalesce(nullif(new.raw_user_meta_data->>'username',''),'สมาชิก'),new.raw_user_meta_data->>'display_name');
 return new;
end $$;
create trigger shop_profile after insert on auth.users for each row execute function public.shop_profile_init();
create function public.shop_admin() returns boolean language sql stable security definer set search_path=public,pg_temp as $$
 select exists(select from profiles where id=auth.uid() and role='admin' and status='active')
$$;
create function public.shop_require_admin() returns void language plpgsql set search_path=public,pg_temp as $$
begin if not shop_admin() then raise exception 'เฉพาะแอดมิน'; end if; end $$;
do $$ declare t text; begin
 foreach t in array array['profiles','categories','products','stock_items','orders','topups','credit_logs'] loop
 execute format('alter table public.%I enable row level security',t);
 execute format('revoke all on public.%I from public, anon, authenticated',t);
 execute format('grant select on public.%I to authenticated',t);
 end loop;
 foreach t in array array['categories','products','stock_items'] loop
 execute format('grant insert,update,delete on public.%I to authenticated',t);
 execute format('create policy admin_manage on public.%I for all to authenticated using(public.shop_admin()) with check(public.shop_admin())',t);
 end loop;
 foreach t in array array['orders','topups','credit_logs'] loop
 execute format('create policy own_rows on public.%I for select to authenticated using(user_id=auth.uid() or public.shop_admin())',t);
 end loop;
end $$;
create policy profile_read on public.profiles for select to authenticated using(id=auth.uid() or public.shop_admin());
create policy profile_manage on public.profiles for update to authenticated using(public.shop_admin() and id<>auth.uid()) with check(public.shop_admin());
grant update(status,role) on public.profiles to authenticated;
create policy product_read on public.products for select to authenticated using(is_active or exists(select from public.orders where product_id=products.id));
create policy category_read on public.categories for select to authenticated using(is_active);

create function public.get_products() returns table(product_id uuid,category_name text,product_name text,description text,image_url text,price numeric,product_type text,stock_count bigint)
language sql stable security definer set search_path=public,pg_temp as $$
 select p.id,c.name,p.name,p.description,p.image_url,p.price,p.product_type,
 (select count(*) from stock_items s where s.product_id=p.id and s.status='available')
 from products p left join categories c on c.id=p.category_id where p.is_active and coalesce(c.is_active,true) order by c.sort_order,p.name
$$;
create function public.buy_product(p_product_id uuid,p_request_id uuid) returns uuid language plpgsql security definer set search_path=public,pg_temp as $$
declare buyer profiles; item products; unit stock_items; previous orders; new_id uuid;
begin
 select * into strict buyer from profiles where id=auth.uid() and status='active' for update;
 select * into previous from orders where user_id=buyer.id and request_id=p_request_id;
 if found then
   if previous.product_id<>p_product_id then raise exception 'รายการไม่ตรงกัน'; end if;
   return previous.id;
 end if;
 select * into strict item from products where id=p_product_id and is_active for share;
 if exists(select from categories where id=item.category_id and not is_active) then raise exception 'ปิดหมวดสินค้าแล้ว'; end if;
 if buyer.credit<item.price then raise exception 'เครดิตไม่เพียงพอ'; end if;
 if item.product_type='stock' then
   select * into unit from stock_items where product_id=item.id and status='available' order by created_at,id limit 1 for update skip locked;
   if not found then raise exception 'สินค้าหมดหรือกำลังถูกซื้อ'; end if;
   update stock_items set status='sold',sold_to=buyer.id,sold_at=now() where id=unit.id;
 end if;
 insert into orders(user_id,product_id,request_id,price,status,result_data)
 values(buyer.id,item.id,p_request_id,item.price,case when item.product_type='stock' then 'success' else 'pending' end,unit.stock_data) returning id into new_id;
 update profiles set credit=credit-item.price where id=buyer.id;
 insert into credit_logs(user_id,amount,type,note) values(buyer.id,-item.price,'purchase',new_id::text);
 return new_id;
end $$;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
 values('slips','slips',false,5242880,array['image/jpeg','image/png','image/webp']);
create function public.reserve_slip(p_hash text,p_amount numeric) returns public.topups language plpgsql security definer set search_path=public,pg_temp as $$
declare row_data topups; path text;
begin
 if not exists(select from profiles where id=auth.uid() and status='active') then raise exception 'ต้องใช้บัญชีที่เปิดใช้งาน'; end if;
 if p_hash !~ '^[a-f0-9]{64}$' or p_amount<=0 or p_amount<>round(p_amount,2) then raise exception 'ข้อมูลสลิปไม่ถูกต้อง'; end if;
 path:=auth.uid()::text||'/'||p_hash;
 insert into topups(user_id,amount,slip_url) values(auth.uid(),p_amount,path) on conflict(slip_url) do nothing;
 select * into strict row_data from topups where slip_url=path for update;
 if row_data.status='uploading' then update topups set amount=p_amount where id=row_data.id returning * into row_data; end if;
 return row_data;
end $$;
create policy shop_upload on storage.objects for insert to authenticated with check(bucket_id='slips' and exists(select from public.topups t where t.slip_url=name and t.user_id=auth.uid() and t.status='uploading'));
create policy shop_view on storage.objects for select to authenticated using(bucket_id='slips' and ((storage.foldername(name))[1]=auth.uid()::text or public.shop_admin()));
create function public.finish_slip(p_id uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 update topups t set status='pending' where id=p_id and user_id=auth.uid() and status='uploading'
 and exists(select from storage.objects o where o.bucket_id='slips' and o.name=t.slip_url);
 if not found and not exists(select from topups where id=p_id and user_id=auth.uid() and status<>'uploading') then raise exception 'ยังไม่ได้รับรูปสลิป'; end if;
end $$;
create function public.admin_approve_topup(p_topup_id uuid,p_reference text) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare t topups; ref text:=upper(regexp_replace(p_reference,'[[:space:]]','','g'));
begin
 perform shop_require_admin();
 if nullif(ref,'') is null then raise exception 'กรอกเลขอ้างอิงธนาคาร'; end if;
 update topups set status='approved',bank_reference=ref where id=p_topup_id and status='pending' returning * into strict t;
 update profiles set credit=credit+t.amount where id=t.user_id;
 insert into credit_logs(user_id,amount,type,note) values(t.user_id,t.amount,'topup',t.id::text);
end $$;
create function public.shop_reject(p_id uuid,p_note text) returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin perform shop_require_admin(); update topups set status='rejected',note=p_note where id=p_id and status='pending';
 if not found then raise exception 'รายการนี้เปลี่ยนสถานะแล้ว'; end if; end $$;
create function public.admin_adjust_credit(p_user_id uuid,p_amount numeric,p_note text) returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin perform shop_require_admin();
 if p_amount=0 or p_amount<>round(p_amount,2) then raise exception 'ยอดไม่ถูกต้อง'; end if;
 update profiles set credit=credit+p_amount where id=p_user_id;
 insert into credit_logs(user_id,amount,type,note) values(p_user_id,p_amount,'adjust',p_note);
end $$;
create function public.admin_refund_order(p_order_id uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare o orders;
begin perform shop_require_admin();
 update orders set status='refunded' where id=p_order_id and status<>'refunded' returning * into strict o;
 update profiles set credit=credit+o.price where id=o.user_id;
 insert into credit_logs(user_id,amount,type,note) values(o.user_id,o.price,'refund',o.id::text);
end $$;
create function public.admin_update_order_status(p_order_id uuid,p_status text) returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin perform shop_require_admin();
 if p_status not in ('success','problem') then raise exception 'สถานะไม่ถูกต้อง'; end if;
 update orders set status=p_status where id=p_order_id and status<>'refunded';
 if not found then raise exception 'รายการนี้เปลี่ยนสถานะไม่ได้'; end if;
end $$;
create function public.shop_search_orders(p_term text,p_offset integer) returns setof jsonb language sql stable security invoker set search_path=public,pg_temp as $$
 select to_jsonb(o)||jsonb_build_object('profiles',jsonb_build_object('username',u.username),'products',jsonb_build_object('name',p.name))
 from orders o join products p on p.id=o.product_id join profiles u on u.id=o.user_id
 where shop_admin() and strpos(lower(concat_ws(' ',o.id,u.id,u.username,p.name,o.status,o.price,o.result_data,o.created_at)),lower(coalesce(p_term,'')))>0
 order by o.created_at desc,o.id limit 51 offset greatest(0,p_offset)
$$;
do $$ declare fn regprocedure; begin
 for fn in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and
 p.proname in ('shop_profile_init','shop_admin','shop_require_admin','get_products','buy_product','reserve_slip','finish_slip','admin_approve_topup','shop_reject','admin_adjust_credit','admin_refund_order','admin_update_order_status','shop_search_orders')
 loop execute format('revoke all on function %s from public,anon,authenticated',fn);
 execute format('grant execute on function %s to authenticated',fn); end loop;
end $$;
commit;
