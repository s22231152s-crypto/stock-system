-- =====================================================================
--  نظام المخازن والمبيعات — مخطط قاعدة البيانات (Supabase / PostgreSQL)
--  الإصدار 2: مخازن متعددة، تحويلات، تصنيفات، مصروفات، مستخدمون وصلاحيات، سجل عمليات
--
--  شغّل هذا الملف كاملًا من: Supabase ← SQL Editor ← New query ← Run
--  آمن لإعادة التشغيل: لا يحذف أي بيانات موجودة.
--
--  مبدأ الأمان: التطبيق يقرأ الجداول فقط، وكل كتابة تمر عبر دوال (RPC)
--  تتحقق من الصلاحية وتحفظ العملية كاملة أو لا تحفظها.
-- =====================================================================

create extension if not exists pgcrypto;

-- =====================================================================
-- 1) المستخدمون والصلاحيات
-- =====================================================================
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  email       text not null default '',
  full_name   text not null default '',
  role        text not null default 'staff' check (role in ('admin','staff')),  -- مدير / موظف
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);

create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and active);
$$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and active and role = 'admin');
$$;

create or replace function public.require_staff() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_staff() then raise exception 'لا تملك صلاحية الدخول. اطلب من المدير تفعيل حسابك.' using errcode = '42501'; end if;
end $$;

create or replace function public.require_admin() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'هذه العملية للمدير فقط.' using errcode = '42501'; end if;
end $$;

-- كل مستخدم جديد يُضاف من لوحة Supabase يحصل على ملف؛ أول مستخدم يصبح مديرًا
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles (id, email, full_name, role)
  values (new.id, coalesce(new.email,''),
          coalesce(nullif(new.raw_user_meta_data->>'full_name',''), split_part(coalesce(new.email,''),'@',1)),
          case when exists (select 1 from profiles where role = 'admin') then 'staff' else 'admin' end)
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- مستخدمون أُضيفوا قبل تشغيل هذا الملف
insert into public.profiles (id, email, full_name)
select u.id, coalesce(u.email,''), coalesce(nullif(u.raw_user_meta_data->>'full_name',''), split_part(coalesce(u.email,''),'@',1))
  from auth.users u order by u.created_at
on conflict (id) do nothing;
update public.profiles set role = 'admin'
 where id = (select u.id from auth.users u join public.profiles p on p.id = u.id order by u.created_at limit 1)
   and not exists (select 1 from public.profiles where role = 'admin');

-- يجب أن يبقى مدير فعّال واحد على الأقل
create or replace function public.keep_one_admin() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from profiles) and not exists (select 1 from profiles where role = 'admin' and active) then
    raise exception 'يجب أن يبقى مدير واحد فعّال على الأقل.';
  end if;
  return null;
end $$;
drop trigger if exists profiles_keep_admin on public.profiles;
create trigger profiles_keep_admin after update or delete on public.profiles
  for each statement execute function public.keep_one_admin();

-- =====================================================================
-- 2) الإعدادات (صف واحد)
-- =====================================================================
create table if not exists public.settings (
  id              int primary key default 1 check (id = 1),
  shop_name       text    not null default 'متجري',
  vat_no          text    not null default '',
  address         text    not null default '',
  phone           text    not null default '',
  currency        text    not null default 'أوقية',
  tax_rate        numeric(5,2)  not null default 0 check (tax_rate >= 0),
  min_default     numeric(12,3) not null default 5  check (min_default >= 0),
  allow_negative  boolean not null default false,
  updated_at      timestamptz not null default now()
);
insert into public.settings (id) values (1) on conflict (id) do nothing;

-- =====================================================================
-- 3) المخازن (الفروع / المستودعات)
-- =====================================================================
create table if not exists public.warehouses (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (length(trim(name)) > 0),
  location    text not null default '',
  is_default  boolean not null default false,
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);
create unique index if not exists warehouses_name_uq    on public.warehouses (lower(trim(name)));
create unique index if not exists warehouses_default_uq on public.warehouses (is_default) where is_default;
insert into public.warehouses (name, is_default)
select 'المخزن الرئيسي', true where not exists (select 1 from public.warehouses);

create or replace function public.default_wh() returns uuid
language sql stable security definer set search_path = public as $$
  select id from warehouses where is_default limit 1;
$$;

-- =====================================================================
-- 4) التصنيفات والأصناف
-- =====================================================================
create table if not exists public.categories (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (length(trim(name)) > 0),
  created_at  timestamptz not null default now()
);
create unique index if not exists categories_name_uq on public.categories (lower(trim(name)));

-- الرصيد لا يُخزَّن هنا: يُحسب من الحركات (عرض stock_levels)
create table if not exists public.products (
  id           uuid primary key default gen_random_uuid(),
  name         text not null check (length(trim(name)) > 0),
  sku          text,                                                      -- الباركود
  category_id  uuid references public.categories(id) on delete set null,
  unit         text not null default 'حبة',
  price        numeric(12,2) not null default 0 check (price >= 0),       -- سعر البيع
  last_cost    numeric(12,4) not null default 0 check (last_cost >= 0),   -- آخر تكلفة شراء
  open_qty     numeric(12,3) not null default 0,                          -- الرصيد الافتتاحي (في المخزن الافتراضي)
  open_cost    numeric(12,4) not null default 0 check (open_cost >= 0),
  min_qty      numeric(12,3) check (min_qty >= 0),                        -- حد إعادة الطلب (فارغ = الافتراضي)
  created_at   timestamptz not null default now()
);
create unique index if not exists products_name_uq on public.products (lower(trim(name)));
create unique index if not exists products_sku_uq  on public.products (lower(sku)) where sku is not null and sku <> '';
create index if not exists products_category_idx on public.products (category_id);

-- =====================================================================
-- 5) العملاء والموردون
-- =====================================================================
create table if not exists public.parties (
  id          uuid primary key default gen_random_uuid(),
  kind        text not null check (kind in ('customer','supplier')),
  name        text not null check (length(trim(name)) > 0),
  phone       text not null default '',
  created_at  timestamptz not null default now()
);
create unique index if not exists parties_kind_name_uq on public.parties (kind, lower(trim(name)));

-- =====================================================================
-- 6) الفواتير (بيع وشراء) وبنودها والدفعات
-- =====================================================================
create table if not exists public.invoices (
  id            uuid primary key default gen_random_uuid(),
  kind          text not null check (kind in ('sale','purchase')),
  no            int  not null,
  date          date not null default current_date,
  warehouse_id  uuid not null default public.default_wh() references public.warehouses(id) on delete restrict,
  party_id      uuid references public.parties(id) on delete restrict,
  supplier_ref  text not null default '',
  pay_method    text not null default 'نقدي',
  discount      numeric(12,2) not null default 0 check (discount >= 0),
  tax_rate      numeric(5,2)  not null default 0 check (tax_rate >= 0),
  note          text not null default '',
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  created_by    uuid default auth.uid() references public.profiles(id) on delete set null,
  unique (kind, no)
);
create index if not exists invoices_kind_date_idx on public.invoices (kind, date);
create index if not exists invoices_party_idx     on public.invoices (party_id);
create index if not exists invoices_wh_idx        on public.invoices (warehouse_id);

create table if not exists public.invoice_items (
  id          bigint generated always as identity primary key,
  invoice_id  uuid not null references public.invoices(id) on delete cascade,
  line        int  not null,
  product_id  uuid not null references public.products(id) on delete restrict,
  name        text not null,
  qty         numeric(12,3) not null check (qty > 0),
  price       numeric(12,2) not null check (price >= 0),   -- سعر البيع أو تكلفة الشراء للوحدة
  unit_cost   numeric(12,4) not null default 0,            -- تكلفة الوحدة وقت البيع (متوسط مرجّح)
  unique (invoice_id, line)
);
create index if not exists invoice_items_product_idx on public.invoice_items (product_id);

create table if not exists public.payments (
  id          uuid primary key default gen_random_uuid(),
  invoice_id  uuid not null references public.invoices(id) on delete cascade,
  date        date not null default current_date,
  amount      numeric(12,2) not null check (amount > 0),
  method      text not null default 'نقدي',
  created_at  timestamptz not null default now(),
  created_by  uuid default auth.uid() references public.profiles(id) on delete set null
);
create index if not exists payments_invoice_idx on public.payments (invoice_id);

-- =====================================================================
-- 7) المرتجعات (تعود إلى مخزن الفاتورة الأصلية)
-- =====================================================================
create table if not exists public.returns (
  id          uuid primary key default gen_random_uuid(),
  invoice_id  uuid not null references public.invoices(id) on delete restrict,
  kind        text not null check (kind in ('sale','purchase')),
  no          int  not null,
  date        date not null default current_date,
  refund      numeric(12,2) not null default 0 check (refund >= 0),  -- 0 = خُصم من رصيد الحساب
  method      text not null default 'نقدي',
  note        text not null default '',
  created_at  timestamptz not null default now(),
  created_by  uuid default auth.uid() references public.profiles(id) on delete set null,
  unique (kind, no)
);
create index if not exists returns_invoice_idx on public.returns (invoice_id);

create table if not exists public.return_items (
  id          bigint generated always as identity primary key,
  return_id   uuid not null references public.returns(id) on delete cascade,
  line        int  not null,                                -- رقم البند في الفاتورة الأصلية
  product_id  uuid not null references public.products(id) on delete restrict,
  name        text not null,
  qty         numeric(12,3) not null check (qty > 0),
  price       numeric(12,2) not null check (price >= 0),
  unit_cost   numeric(12,4) not null default 0
);
create index if not exists return_items_product_idx on public.return_items (product_id);
create index if not exists return_items_return_idx  on public.return_items (return_id);

-- =====================================================================
-- 8) تسويات المخزن (جرد، تالف، فقد...)
-- =====================================================================
create table if not exists public.adjustments (
  id            uuid primary key default gen_random_uuid(),
  no            int  not null unique,
  warehouse_id  uuid not null default public.default_wh() references public.warehouses(id) on delete restrict,
  product_id    uuid not null references public.products(id) on delete restrict,
  date          date not null default current_date,
  qty           numeric(12,3) not null check (qty <> 0),   -- موجب = إضافة، سالب = خصم
  reason        text not null default 'جرد دوري',
  note          text not null default '',
  created_at    timestamptz not null default now(),
  created_by    uuid default auth.uid() references public.profiles(id) on delete set null
);
create index if not exists adjustments_product_idx on public.adjustments (product_id);

-- =====================================================================
-- 9) التحويل بين المخازن
-- =====================================================================
create table if not exists public.transfers (
  id          uuid primary key default gen_random_uuid(),
  no          int  not null unique,
  date        date not null default current_date,
  from_wh     uuid not null references public.warehouses(id) on delete restrict,
  to_wh       uuid not null references public.warehouses(id) on delete restrict,
  note        text not null default '',
  created_at  timestamptz not null default now(),
  created_by  uuid default auth.uid() references public.profiles(id) on delete set null,
  check (from_wh <> to_wh)
);

create table if not exists public.transfer_items (
  id           bigint generated always as identity primary key,
  transfer_id  uuid not null references public.transfers(id) on delete cascade,
  line         int  not null,
  product_id   uuid not null references public.products(id) on delete restrict,
  name         text not null,
  qty          numeric(12,3) not null check (qty > 0),
  unique (transfer_id, line)
);
create index if not exists transfer_items_product_idx on public.transfer_items (product_id);

-- =====================================================================
-- 10) المصروفات
-- =====================================================================
create table if not exists public.expense_categories (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (length(trim(name)) > 0),
  created_at  timestamptz not null default now()
);
create unique index if not exists expense_categories_name_uq on public.expense_categories (lower(trim(name)));
insert into public.expense_categories (name)
select x from unnest(array['إيجار','رواتب','كهرباء وماء','نقل وشحن','صيانة','تسويق','أخرى']) x
 where not exists (select 1 from public.expense_categories);

create table if not exists public.expenses (
  id           uuid primary key default gen_random_uuid(),
  no           int  not null unique,
  date         date not null default current_date,
  category_id  uuid not null references public.expense_categories(id) on delete restrict,
  amount       numeric(12,2) not null check (amount > 0),
  method       text not null default 'نقدي',
  note         text not null default '',
  created_at   timestamptz not null default now(),
  created_by   uuid default auth.uid() references public.profiles(id) on delete set null
);
create index if not exists expenses_date_idx on public.expenses (date);

-- =====================================================================
-- 11) سجل العمليات (من أضاف أو عدّل أو حذف، ومتى)
-- =====================================================================
create table if not exists public.audit_log (
  id          bigint generated always as identity primary key,
  at          timestamptz not null default now(),
  actor       uuid references public.profiles(id) on delete set null,
  table_name  text not null,
  op          text not null,          -- INSERT / UPDATE / DELETE
  row_id      text,
  data        jsonb
);
create index if not exists audit_log_at_idx on public.audit_log (at desc);

create or replace function public.audit() returns trigger
language plpgsql security definer set search_path = public as $$
declare r jsonb := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
begin
  insert into audit_log (actor, table_name, op, row_id, data)
  values ((select id from profiles where id = auth.uid()), tg_table_name, tg_op, r->>'id', r);
  return null;
end $$;

do $$
declare t text;
begin
  foreach t in array array['settings','warehouses','categories','products','parties','invoices','payments',
                           'returns','adjustments','transfers','expenses','profiles'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.audit()', t || '_audit', t);
  end loop;
end $$;

-- =====================================================================
-- 12) حركة المخزن والأرصدة (عروض محسوبة)
-- =====================================================================
drop view if exists public.stock_balance;
drop view if exists public.stock_levels;
drop view if exists public.stock_moves;

create view public.stock_moves with (security_invoker = on) as
  select ii.product_id, i.warehouse_id, i.date, i.created_at,
         case when i.kind = 'purchase' then ii.qty else -ii.qty end as qty,
         case when i.kind = 'purchase' then 'شراء' else 'بيع' end   as move_type,
         i.id as doc_id, i.kind as doc_kind, i.no as doc_no
    from public.invoice_items ii join public.invoices i on i.id = ii.invoice_id
  union all
  select ri.product_id, i.warehouse_id, r.date, r.created_at,
         case when r.kind = 'sale' then ri.qty else -ri.qty end,
         case when r.kind = 'sale' then 'مرتجع بيع' else 'مرتجع شراء' end,
         r.id, 'return_' || r.kind, r.no
    from public.return_items ri join public.returns r on r.id = ri.return_id
    join public.invoices i on i.id = r.invoice_id
  union all
  select a.product_id, a.warehouse_id, a.date, a.created_at, a.qty, 'تسوية', a.id, 'adjustment', a.no
    from public.adjustments a
  union all
  select ti.product_id, t.from_wh, t.date, t.created_at, -ti.qty, 'تحويل صادر', t.id, 'transfer', t.no
    from public.transfer_items ti join public.transfers t on t.id = ti.transfer_id
  union all
  select ti.product_id, t.to_wh, t.date, t.created_at, ti.qty, 'تحويل وارد', t.id, 'transfer', t.no
    from public.transfer_items ti join public.transfers t on t.id = ti.transfer_id;

-- رصيد كل صنف في كل مخزن (الرصيد الافتتاحي يُحسب في المخزن الافتراضي)
create view public.stock_levels with (security_invoker = on) as
  select x.product_id, x.warehouse_id, sum(x.qty) as qty
    from (select p.id as product_id, public.default_wh() as warehouse_id, p.open_qty as qty
            from public.products p where p.open_qty <> 0
          union all
          select m.product_id, m.warehouse_id, m.qty from public.stock_moves m) x
   group by x.product_id, x.warehouse_id;

-- الرصيد الإجمالي لكل صنف في كل المخازن
create view public.stock_balance with (security_invoker = on) as
  select p.id as product_id, p.name, coalesce(sum(l.qty), 0) as qty
    from public.products p
    left join public.stock_levels l on l.product_id = p.id
   group by p.id;

-- متوسط التكلفة المرجّح للصنف (الرصيد الافتتاحي + المشتريات − مرتجعات الشراء)
create or replace function public.avg_cost(p_product uuid)
returns numeric language sql stable set search_path = public as $$
  with b as (
    select greatest(p.open_qty, 0) as q, greatest(p.open_qty, 0) * p.open_cost as c, p.last_cost
      from products p where p.id = p_product
  ), pu as (
    select coalesce(sum(ii.qty), 0) as q, coalesce(sum(ii.qty * ii.price), 0) as c
      from invoice_items ii join invoices i on i.id = ii.invoice_id
     where ii.product_id = p_product and i.kind = 'purchase'
  ), pr as (
    select coalesce(sum(ri.qty), 0) as q, coalesce(sum(ri.qty * ri.price), 0) as c
      from return_items ri join returns r on r.id = ri.return_id
     where ri.product_id = p_product and r.kind = 'purchase'
  )
  select case when (b.q + pu.q - pr.q) > 0
              then round((b.c + pu.c - pr.c) / (b.q + pu.q - pr.q), 4)
              else b.last_cost end
    from b, pu, pr;
$$;

-- يمنع أن يصبح رصيد أي صنف سالبًا في أي مخزن (إلا إن سمحت الإعدادات بذلك)
create or replace function public.assert_stock(p_products uuid[])
returns void language plpgsql set search_path = public as $$
declare r record;
begin
  if (select allow_negative from settings where id = 1) then return; end if;
  for r in select p.name, w.name as wname, l.qty
             from stock_levels l join products p on p.id = l.product_id join warehouses w on w.id = l.warehouse_id
            where l.product_id = any(p_products) and l.qty < 0 loop
    raise exception 'الرصيد لا يكفي: الصنف «%» سيصبح رصيده % في «%».', r.name, trim(to_char(r.qty, 'FM999999990.###')), r.wname
      using errcode = 'P0001';
  end loop;
end $$;

-- يبحث عن صنف بالمعرّف أو الاسم أو الباركود
create or replace function public.find_product(p_id text, p_name text)
returns uuid language sql stable set search_path = public as $$
  select coalesce(
    (select id from products where id::text = nullif(p_id,'')),
    (select id from products where lower(trim(name)) = lower(trim(coalesce(p_name,''))) limit 1),
    (select id from products where sku <> '' and lower(sku) = lower(trim(coalesce(p_name,''))) limit 1));
$$;

create or replace function public.check_wh(p_wh uuid) returns uuid
language plpgsql stable set search_path = public as $$
begin
  if p_wh is null or not exists (select 1 from warehouses where id = p_wh) then raise exception 'اختر مخزنًا صحيحًا.'; end if;
  if not (select active from warehouses where id = p_wh) then raise exception 'هذا المخزن موقوف.'; end if;
  return p_wh;
end $$;

-- =====================================================================
-- 13) العمليات (RPC): كل عملية تتم كاملة أو لا تتم
-- =====================================================================

-- حفظ فاتورة بيع أو شراء (جديدة، أو تعديل للمدير)
-- p = {id?, kind, date, warehouse_id, party_name, party_phone, supplier_ref, pay_method,
--      discount, tax_rate, note, paid_now, items:[{product_id?, name, qty, price}]}
create or replace function public.save_invoice(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_id      uuid := nullif(p->>'id','')::uuid;
  v_kind    text := p->>'kind';
  v_wh      uuid;
  v_party   uuid;
  v_no      int;
  v_item    jsonb;
  v_line    int := 0;
  v_pid     uuid;
  v_name    text;
  v_qty     numeric;
  v_price   numeric;
  v_touched uuid[] := '{}';
  v_sub     numeric := 0;
  v_total   numeric;
  v_paid    numeric := coalesce(nullif(p->>'paid_now','')::numeric, 0);
begin
  perform require_staff();
  if v_kind is null or v_kind not in ('sale','purchase') then raise exception 'نوع الفاتورة غير صحيح'; end if;
  if jsonb_array_length(coalesce(p->'items','[]'::jsonb)) = 0 then raise exception 'أضف صنفًا واحدًا على الأقل.'; end if;
  perform pg_advisory_xact_lock(hashtext('stock-system'));
  v_wh := check_wh(coalesce(nullif(p->>'warehouse_id','')::uuid, default_wh()));

  if coalesce(trim(p->>'party_name'),'') <> '' then
    insert into parties (kind, name, phone)
    values (case when v_kind = 'sale' then 'customer' else 'supplier' end, trim(p->>'party_name'), coalesce(trim(p->>'party_phone'),''))
    on conflict (kind, (lower(trim(name)))) do update
      set phone = case when excluded.phone <> '' then excluded.phone else parties.phone end
    returning id into v_party;
  end if;

  if v_id is not null then
    perform require_admin();
    if not exists (select 1 from invoices where id = v_id and kind = v_kind) then raise exception 'الفاتورة غير موجودة.'; end if;
    if exists (select 1 from returns where invoice_id = v_id) then raise exception 'لا يمكن تعديل فاتورة عليها مرتجعات. احذف المرتجعات أولًا.'; end if;
    select coalesce(array_agg(product_id), '{}') into v_touched from invoice_items where invoice_id = v_id;
    delete from invoice_items where invoice_id = v_id;
    update invoices set date = coalesce(nullif(p->>'date','')::date, date), warehouse_id = v_wh, party_id = v_party,
           supplier_ref = coalesce(p->>'supplier_ref',''), pay_method = coalesce(p->>'pay_method','نقدي'),
           discount = coalesce(nullif(p->>'discount','')::numeric,0), tax_rate = coalesce(nullif(p->>'tax_rate','')::numeric,0),
           note = coalesce(p->>'note',''), updated_at = now()
     where id = v_id;
  else
    select coalesce(max(no),0) + 1 into v_no from invoices where kind = v_kind;
    insert into invoices (kind, no, date, warehouse_id, party_id, supplier_ref, pay_method, discount, tax_rate, note)
    values (v_kind, v_no, coalesce(nullif(p->>'date','')::date, current_date), v_wh, v_party,
            coalesce(p->>'supplier_ref',''), coalesce(p->>'pay_method','نقدي'),
            coalesce(nullif(p->>'discount','')::numeric,0), coalesce(nullif(p->>'tax_rate','')::numeric,0),
            coalesce(p->>'note',''))
    returning id into v_id;
  end if;

  for v_item in select * from jsonb_array_elements(p->'items') loop
    v_name  := trim(coalesce(v_item->>'name',''));
    v_qty   := coalesce(nullif(v_item->>'qty','')::numeric, 0);
    v_price := coalesce(nullif(v_item->>'price','')::numeric, 0);
    if v_qty <= 0 then raise exception 'الكمية يجب أن تكون أكبر من صفر في «%».', v_name; end if;
    if v_price < 0 then raise exception 'السعر لا يكون سالبًا في «%».', v_name; end if;
    v_pid := find_product(v_item->>'product_id', v_name);
    if v_pid is null then
      if v_kind = 'sale' then raise exception 'الصنف «%» غير موجود في المخزن.', v_name; end if;
      if v_name = '' then raise exception 'اكتب اسم الصنف.'; end if;
      insert into products (name, price, last_cost) values (v_name, v_price, v_price) returning id into v_pid;
    end if;
    select name into v_name from products where id = v_pid;
    insert into invoice_items (invoice_id, line, product_id, name, qty, price, unit_cost)
    values (v_id, v_line, v_pid, v_name, v_qty, v_price,
            case when v_kind = 'sale' then avg_cost(v_pid) else v_price end);
    if v_kind = 'purchase' then update products set last_cost = v_price where id = v_pid; end if;
    v_touched := v_touched || v_pid;
    v_sub := v_sub + v_qty * v_price;
    v_line := v_line + 1;
  end loop;

  perform assert_stock(v_touched);

  if v_no is not null and v_paid > 0 then
    v_total := round((v_sub - least(coalesce(nullif(p->>'discount','')::numeric,0), v_sub))
                     * (1 + coalesce(nullif(p->>'tax_rate','')::numeric,0) / 100), 2);
    if least(v_paid, v_total) > 0 then
      insert into payments (invoice_id, date, amount, method)
      values (v_id, coalesce(nullif(p->>'date','')::date, current_date), least(v_paid, v_total),
              case when p->>'pay_method' = 'آجل' then 'نقدي' else coalesce(p->>'pay_method','نقدي') end);
    end if;
  end if;
  return v_id;
end $$;

create or replace function public.delete_invoice(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_touched uuid[];
begin
  perform require_admin();
  perform pg_advisory_xact_lock(hashtext('stock-system'));
  if exists (select 1 from returns where invoice_id = p_id) then raise exception 'احذف مرتجعات هذه الفاتورة أولًا.'; end if;
  select array_agg(product_id) into v_touched from invoice_items where invoice_id = p_id;
  delete from invoices where id = p_id;
  perform assert_stock(coalesce(v_touched,'{}'));
end $$;

-- p = {invoice_id, date, amount, method}
create or replace function public.add_payment(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  perform require_staff();
  if coalesce(nullif(p->>'amount','')::numeric,0) <= 0 then raise exception 'اكتب مبلغًا أكبر من صفر.'; end if;
  insert into payments (invoice_id, date, amount, method)
  values ((p->>'invoice_id')::uuid, coalesce(nullif(p->>'date','')::date, current_date), round((p->>'amount')::numeric, 2), coalesce(p->>'method','نقدي'))
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.delete_payment(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  delete from payments where id = p_id;
end $$;

-- حفظ مرتجع: p = {invoice_id, date, mode:'refund'|'credit', method, note, items:[{line, qty}]}
create or replace function public.save_return(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_inv     invoices%rowtype;
  v_id      uuid;
  v_no      int;
  v_item    jsonb;
  v_src     invoice_items%rowtype;
  v_qty     numeric;
  v_done    numeric;
  v_sub     numeric := 0;
  v_isub    numeric;
  v_disc    numeric;
  v_total   numeric;
  v_touched uuid[] := '{}';
begin
  perform require_staff();
  perform pg_advisory_xact_lock(hashtext('stock-system'));
  select * into v_inv from invoices where id = (p->>'invoice_id')::uuid;
  if not found then raise exception 'الفاتورة الأصلية غير موجودة.'; end if;
  select coalesce(max(no),0) + 1 into v_no from returns where kind = v_inv.kind;
  insert into returns (invoice_id, kind, no, date, method, note)
  values (v_inv.id, v_inv.kind, v_no, coalesce(nullif(p->>'date','')::date, current_date),
          coalesce(p->>'method','نقدي'), coalesce(p->>'note',''))
  returning id into v_id;

  for v_item in select * from jsonb_array_elements(coalesce(p->'items','[]'::jsonb)) loop
    v_qty := coalesce(nullif(v_item->>'qty','')::numeric, 0);
    continue when v_qty <= 0;
    select * into v_src from invoice_items where invoice_id = v_inv.id and line = (v_item->>'line')::int;
    if not found then raise exception 'بند غير موجود في الفاتورة.'; end if;
    select coalesce(sum(ri.qty),0) into v_done from return_items ri join returns r on r.id = ri.return_id
     where r.invoice_id = v_inv.id and ri.line = v_src.line;
    if v_qty > v_src.qty - v_done then
      raise exception 'الكمية المرتجعة من «%» أكبر من المتاح (%).', v_src.name, v_src.qty - v_done;
    end if;
    insert into return_items (return_id, line, product_id, name, qty, price, unit_cost)
    values (v_id, v_src.line, v_src.product_id, v_src.name, v_qty, v_src.price, v_src.unit_cost);
    v_sub := v_sub + v_qty * v_src.price;
    v_touched := v_touched || v_src.product_id;
  end loop;
  if cardinality(v_touched) = 0 then raise exception 'اكتب كمية مرتجعة لصنف واحد على الأقل.'; end if;

  select coalesce(sum(qty * price),0) into v_isub from invoice_items where invoice_id = v_inv.id;
  v_disc  := case when v_isub > 0 then least(v_inv.discount, v_isub) * v_sub / v_isub else 0 end;
  v_total := round((v_sub - v_disc) * (1 + v_inv.tax_rate / 100), 2);
  if p->>'mode' = 'refund' then update returns set refund = v_total where id = v_id; end if;

  perform assert_stock(v_touched);
  return v_id;
end $$;

create or replace function public.delete_return(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_touched uuid[];
begin
  perform require_admin();
  perform pg_advisory_xact_lock(hashtext('stock-system'));
  select array_agg(product_id) into v_touched from return_items where return_id = p_id;
  delete from returns where id = p_id;
  perform assert_stock(coalesce(v_touched,'{}'));
end $$;

-- تسوية مخزن: p = {product_id, warehouse_id, date, qty, reason, note}
create or replace function public.save_adjustment(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_pid uuid := (p->>'product_id')::uuid;
begin
  perform require_staff();
  perform pg_advisory_xact_lock(hashtext('stock-system'));
  if coalesce(nullif(p->>'qty','')::numeric,0) = 0 then raise exception 'لا يوجد فرق في الكمية.'; end if;
  insert into adjustments (no, warehouse_id, product_id, date, qty, reason, note)
  values ((select coalesce(max(no),0) + 1 from adjustments),
          check_wh(coalesce(nullif(p->>'warehouse_id','')::uuid, default_wh())), v_pid,
          coalesce(nullif(p->>'date','')::date, current_date), (p->>'qty')::numeric,
          coalesce(p->>'reason','جرد دوري'), coalesce(p->>'note',''))
  returning id into v_id;
  perform assert_stock(array[v_pid]);
  return v_id;
end $$;

create or replace function public.delete_adjustment(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_pid uuid;
begin
  perform require_admin();
  perform pg_advisory_xact_lock(hashtext('stock-system'));
  delete from adjustments where id = p_id returning product_id into v_pid;
  if v_pid is not null then perform assert_stock(array[v_pid]); end if;
end $$;

-- تحويل بين مخزنين: p = {date, from_wh, to_wh, note, items:[{product_id?, name, qty}]}
create or replace function public.save_transfer(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_id uuid; v_from uuid; v_to uuid; v_item jsonb; v_pid uuid; v_qty numeric; v_line int := 0; v_touched uuid[] := '{}';
begin
  perform require_staff();
  perform pg_advisory_xact_lock(hashtext('stock-system'));
  v_from := check_wh(nullif(p->>'from_wh','')::uuid);
  v_to   := check_wh(nullif(p->>'to_wh','')::uuid);
  if v_from = v_to then raise exception 'اختر مخزنين مختلفين.'; end if;
  if jsonb_array_length(coalesce(p->'items','[]'::jsonb)) = 0 then raise exception 'أضف صنفًا واحدًا على الأقل.'; end if;
  insert into transfers (no, date, from_wh, to_wh, note)
  values ((select coalesce(max(no),0) + 1 from transfers), coalesce(nullif(p->>'date','')::date, current_date),
          v_from, v_to, coalesce(p->>'note',''))
  returning id into v_id;
  for v_item in select * from jsonb_array_elements(p->'items') loop
    v_qty := coalesce(nullif(v_item->>'qty','')::numeric, 0);
    if v_qty <= 0 then raise exception 'الكمية يجب أن تكون أكبر من صفر في «%».', v_item->>'name'; end if;
    v_pid := find_product(v_item->>'product_id', v_item->>'name');
    if v_pid is null then raise exception 'الصنف «%» غير موجود.', v_item->>'name'; end if;
    insert into transfer_items (transfer_id, line, product_id, name, qty)
    values (v_id, v_line, v_pid, (select name from products where id = v_pid), v_qty);
    v_touched := v_touched || v_pid;
    v_line := v_line + 1;
  end loop;
  perform assert_stock(v_touched);
  return v_id;
end $$;

create or replace function public.delete_transfer(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_touched uuid[];
begin
  perform require_admin();
  perform pg_advisory_xact_lock(hashtext('stock-system'));
  select array_agg(product_id) into v_touched from transfer_items where transfer_id = p_id;
  delete from transfers where id = p_id;
  perform assert_stock(coalesce(v_touched,'{}'));
end $$;

-- إيجاد تصنيف بالاسم أو إنشاؤه
create or replace function public.category_id(p_name text) returns uuid
language plpgsql set search_path = public as $$
declare v uuid;
begin
  if coalesce(trim(p_name),'') = '' then return null; end if;
  select id into v from categories where lower(trim(name)) = lower(trim(p_name));
  if v is null then insert into categories (name) values (trim(p_name)) returning id into v; end if;
  return v;
end $$;

-- صنف: p = {id?, name, sku, category, unit, price, min_qty, open_qty, open_cost}
create or replace function public.save_product(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid := nullif(p->>'id','')::uuid; v_cat uuid;
begin
  perform require_staff();
  perform pg_advisory_xact_lock(hashtext('stock-system'));
  if coalesce(trim(p->>'name'),'') = '' then raise exception 'اكتب اسم الصنف.'; end if;
  v_cat := category_id(p->>'category');
  if v_id is null then
    insert into products (name, sku, category_id, unit, price, min_qty, open_qty, open_cost, last_cost)
    values (trim(p->>'name'), nullif(trim(coalesce(p->>'sku','')),''), v_cat, coalesce(nullif(trim(p->>'unit'),''),'حبة'),
            coalesce(nullif(p->>'price','')::numeric,0), nullif(p->>'min_qty','')::numeric,
            coalesce(nullif(p->>'open_qty','')::numeric,0), coalesce(nullif(p->>'open_cost','')::numeric,0),
            coalesce(nullif(p->>'open_cost','')::numeric,0))
    returning id into v_id;
  else
    update products set name = trim(p->>'name'), sku = nullif(trim(coalesce(p->>'sku','')),''), category_id = v_cat,
           unit = coalesce(nullif(trim(p->>'unit'),''),'حبة'), price = coalesce(nullif(p->>'price','')::numeric,0),
           min_qty = nullif(p->>'min_qty','')::numeric, open_qty = coalesce(nullif(p->>'open_qty','')::numeric,0),
           open_cost = coalesce(nullif(p->>'open_cost','')::numeric,0)
     where id = v_id;
    if not found then raise exception 'الصنف غير موجود.'; end if;
  end if;
  perform assert_stock(array[v_id]);
  return v_id;
end $$;

create or replace function public.delete_product(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  if exists (select 1 from stock_moves where product_id = p_id) then
    raise exception 'لا يمكن حذف صنف عليه حركات (فواتير أو تسويات أو تحويلات).';
  end if;
  delete from products where id = p_id;
end $$;

-- مصروف: p = {id?, date, category, amount, method, note}
create or replace function public.save_expense(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid := nullif(p->>'id','')::uuid; v_cat uuid; v_name text := trim(coalesce(p->>'category',''));
begin
  perform require_staff();
  if v_name = '' then raise exception 'اختر بند المصروف.'; end if;
  if coalesce(nullif(p->>'amount','')::numeric,0) <= 0 then raise exception 'اكتب مبلغًا أكبر من صفر.'; end if;
  select id into v_cat from expense_categories where lower(trim(name)) = lower(v_name);
  if v_cat is null then insert into expense_categories (name) values (v_name) returning id into v_cat; end if;
  if v_id is null then
    perform pg_advisory_xact_lock(hashtext('stock-system'));
    insert into expenses (no, date, category_id, amount, method, note)
    values ((select coalesce(max(no),0) + 1 from expenses), coalesce(nullif(p->>'date','')::date, current_date),
            v_cat, round((p->>'amount')::numeric,2), coalesce(p->>'method','نقدي'), coalesce(p->>'note',''))
    returning id into v_id;
  else
    perform require_admin();
    update expenses set date = coalesce(nullif(p->>'date','')::date, date), category_id = v_cat,
           amount = round((p->>'amount')::numeric,2), method = coalesce(p->>'method','نقدي'), note = coalesce(p->>'note','')
     where id = v_id;
  end if;
  return v_id;
end $$;

create or replace function public.delete_expense(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  delete from expenses where id = p_id;
end $$;

-- مخزن: p = {id?, name, location, is_default, active}
create or replace function public.save_warehouse(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid := nullif(p->>'id','')::uuid; v_def boolean := coalesce((p->>'is_default')::boolean, false);
        v_active boolean := coalesce((p->>'active')::boolean, true);
begin
  perform require_admin();
  perform pg_advisory_xact_lock(hashtext('stock-system'));
  if coalesce(trim(p->>'name'),'') = '' then raise exception 'اكتب اسم المخزن.'; end if;
  if v_def and not v_active then raise exception 'لا يمكن إيقاف المخزن الافتراضي.'; end if;
  if v_id is not null and not v_def and (select is_default from warehouses where id = v_id) then
    raise exception 'يجب أن يبقى مخزن افتراضي. اجعل مخزنًا آخر افتراضيًا بدلًا منه.';
  end if;
  if v_def then update warehouses set is_default = false where is_default and id is distinct from v_id; end if;
  if v_id is null then
    insert into warehouses (name, location, is_default, active)
    values (trim(p->>'name'), coalesce(p->>'location',''), v_def, v_active) returning id into v_id;
  else
    update warehouses set name = trim(p->>'name'), location = coalesce(p->>'location',''), is_default = v_def, active = v_active
     where id = v_id;
  end if;
  return v_id;
end $$;

create or replace function public.delete_warehouse(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  if (select is_default from warehouses where id = p_id) then raise exception 'لا يمكن حذف المخزن الافتراضي.'; end if;
  if exists (select 1 from stock_moves where warehouse_id = p_id) then
    raise exception 'لا يمكن حذف مخزن عليه حركات. يمكنك إيقافه بدلًا من ذلك.';
  end if;
  delete from warehouses where id = p_id;
end $$;

-- الإعدادات: p = {shop_name, vat_no, address, phone, currency, tax_rate, min_default, allow_negative}
create or replace function public.save_settings(p jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  update settings set shop_name = coalesce(nullif(trim(p->>'shop_name'),''),'متجري'), vat_no = coalesce(p->>'vat_no',''),
         address = coalesce(p->>'address',''), phone = coalesce(p->>'phone',''), currency = coalesce(p->>'currency',''),
         tax_rate = coalesce(nullif(p->>'tax_rate','')::numeric,0), min_default = coalesce(nullif(p->>'min_default','')::numeric,0),
         allow_negative = coalesce((p->>'allow_negative')::boolean,false), updated_at = now()
   where id = 1;
end $$;

-- مستخدم: p = {id, full_name, role, active}
create or replace function public.save_profile(p jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  if coalesce(p->>'role','') not in ('admin','staff') then raise exception 'صلاحية غير صحيحة.'; end if;
  update profiles set full_name = coalesce(trim(p->>'full_name'),''), role = p->>'role',
         active = coalesce((p->>'active')::boolean, true)
   where id = (p->>'id')::uuid;
  if not found then raise exception 'المستخدم غير موجود.'; end if;
end $$;

-- =====================================================================
-- 14) الصلاحيات
--   القراءة: للمستخدمين المفعّلين فقط. الكتابة: عبر الدوال أعلاه فقط.
--   سجل العمليات: يقرؤه المدير فقط.
-- =====================================================================
do $$
declare t text;
begin
  foreach t in array array['profiles','settings','warehouses','categories','products','parties','invoices','invoice_items',
                           'payments','returns','return_items','adjustments','transfers','transfer_items',
                           'expense_categories','expenses','audit_log'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists staff_all on public.%I', t);
    execute format('drop policy if exists staff_read on public.%I', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select on public.%I to authenticated', t);
    if t = 'audit_log' then
      execute format('create policy staff_read on public.%I for select to authenticated using (public.is_admin())', t);
    elsif t = 'profiles' then
      execute format('create policy staff_read on public.%I for select to authenticated using (public.is_staff() or id = auth.uid())', t);
    else
      execute format('create policy staff_read on public.%I for select to authenticated using (public.is_staff())', t);
    end if;
  end loop;
end $$;

revoke all on public.stock_moves, public.stock_levels, public.stock_balance from anon, authenticated;
grant select on public.stock_moves, public.stock_levels, public.stock_balance to authenticated;

do $$
declare f text;
begin
  -- دوال داخلية: لا يستدعيها التطبيق مباشرة
  foreach f in array array['handle_new_user()','keep_one_admin()','audit()','assert_stock(uuid[])','category_id(text)',
                           'check_wh(uuid)','find_product(text,text)','avg_cost(uuid)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
  end loop;
  -- دوال يستدعيها التطبيق
  foreach f in array array['is_staff()','is_admin()','require_staff()','require_admin()','default_wh()',
                           'save_invoice(jsonb)','delete_invoice(uuid)','add_payment(jsonb)','delete_payment(uuid)',
                           'save_return(jsonb)','delete_return(uuid)','save_adjustment(jsonb)','delete_adjustment(uuid)',
                           'save_transfer(jsonb)','delete_transfer(uuid)','save_product(jsonb)','delete_product(uuid)',
                           'save_expense(jsonb)','delete_expense(uuid)','save_warehouse(jsonb)','delete_warehouse(uuid)',
                           'save_settings(jsonb)','save_profile(jsonb)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- =====================================================================
-- 15) التحديث الفوري بين الأجهزة (Realtime)
-- =====================================================================
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['profiles','settings','warehouses','categories','products','parties','invoices','invoice_items',
                             'payments','returns','return_items','adjustments','transfers','transfer_items',
                             'expense_categories','expenses'] loop
      if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;
