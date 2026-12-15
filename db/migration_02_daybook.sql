-- =====================================================================
--  تحديث 02 — اليومية، تسليم واستلام الوردية، طريقة الدفع والخصم،
--  طلب الزبون المختلط، العملاء الآجل، المصاريف الثابتة، أنواع الغنم،
--  وربط كل موظف بملحمته.
--  طريقة التشغيل: انسخ الملف كله والصقه في SQL Editor في Supabase ثم Run.
--  (لازم يكون تحديث 01 اتشغّل قبله). آمن لو اتشغّل مرتين.
-- =====================================================================
set check_function_bodies = off;

-- ---------------------------------------------------------------------
-- 1) ربط الموظف بملحمة
-- ---------------------------------------------------------------------
alter table public.profiles add column if not exists branch_id smallint references public.branches(id);

create or replace function public.my_branch() returns smallint
language sql stable security definer set search_path = public as $$
  select branch_id from profiles where id = auth.uid() and active;
$$;

create or replace function public.can_branch(p smallint) returns boolean
language sql stable security definer set search_path = public as $$
  select is_manager() or (is_active_user() and p is not null and p = my_branch());
$$;

drop function if exists public.admin_update_user(uuid, text, text, boolean, boolean);
create or replace function public.admin_update_user(p_id uuid, p_full_name text, p_role text,
                                                    p_active boolean, p_can_enter_cost boolean,
                                                    p_branch smallint default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if p_id = auth.uid() and (p_role <> 'manager' or not p_active) then
    raise exception 'لا يمكنك إلغاء صلاحية المدير عن نفسك';
  end if;
  if p_role = 'employee' and p_active and p_branch is null then
    raise exception 'اختار ملحمة الموظف';
  end if;
  update profiles set full_name = coalesce(nullif(btrim(p_full_name), ''), full_name),
                      role = p_role, active = p_active, can_enter_cost = p_can_enter_cost,
                      branch_id = p_branch
   where id = p_id;
end $$;

-- ---------------------------------------------------------------------
-- 2) أنواع الذبائح (تيس، سواكني، حري ...)
-- ---------------------------------------------------------------------
create table if not exists public.breeds (
  id      serial primary key,
  kind    text not null check (kind in ('calf','sheep')),
  name    text not null,
  active  boolean not null default true,
  sort    int not null default 0,
  unique (kind, name)
);
insert into public.breeds (kind, name, sort) values
  ('sheep','تيس',1), ('sheep','سواكني',2), ('sheep','حري',3)
on conflict (kind, name) do nothing;

alter table public.carcasses add column if not exists breed_id int references public.breeds(id);

create or replace function public.trg_carcasses_before() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_bk text;
begin
  if tg_op = 'INSERT' then
    if not is_internal() then raise exception 'إضافة الذبائح تتم من شاشة إضافة ذبيحة'; end if;
    new.code := nullif(btrim(coalesce(new.code, '')), '');
    if new.code is null or new.code = 'tmp' then
      new.code := case new.kind when 'calf' then 'ع-' else 'خ-' end
                  || lpad(nextval(case new.kind when 'calf' then 'calf_code_seq' else 'sheep_code_seq' end)::text, 4, '0');
    end if;
    if length(new.code) > 30 then raise exception 'اسم الذبيحة طويل — 30 حرف بحد أقصى'; end if;
    if exists (select 1 from carcasses where code = new.code) then
      raise exception 'الاسم "%" مستخدم لذبيحة تانية — اختار اسم مختلف', new.code;
    end if;
    new.origin_branch_id := new.branch_id;
    new.status := 'active';
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now();
  else
    if new.kind <> old.kind then raise exception 'لا يمكن تغيير نوع الذبيحة'; end if;
    new.code := btrim(new.code);
    if new.code <> old.code then
      if not is_manager() then raise exception 'تغيير اسم الذبيحة للمدير فقط'; end if;
      if new.code = '' or length(new.code) > 30 then raise exception 'اسم الذبيحة غير صحيح'; end if;
      if exists (select 1 from carcasses where code = new.code and id <> old.id) then
        raise exception 'الاسم "%" مستخدم لذبيحة تانية', new.code;
      end if;
    end if;
    if not is_internal() then
      if new.branch_id <> old.branch_id then raise exception 'نقل الذبيحة يتم عن طريق التحويلات فقط'; end if;
      if new.status <> old.status then raise exception 'اعتماد الانتهاء يتم من زر اعتماد الانتهاء'; end if;
    end if;
    new.created_by := old.created_by; new.created_at := old.created_at; new.origin_branch_id := old.origin_branch_id;
  end if;
  if new.breed_id is not null then
    select kind into v_bk from breeds where id = new.breed_id;
    if v_bk is distinct from new.kind then raise exception 'النوع المختار لا يتبع % ', case new.kind when 'calf' then 'العجول' else 'الأغنام' end; end if;
  end if;
  return new;
end $$;

-- ---------------------------------------------------------------------
-- 3) العملاء (الآجل)
-- ---------------------------------------------------------------------
create table if not exists public.customers (
  id               bigserial primary key,
  name             text not null,
  phone            text,
  opening_balance  numeric(12,2) not null default 0,
  active           boolean not null default true,
  note             text,
  created_by       uuid references public.profiles(id),
  created_at       timestamptz not null default now()
);
create unique index if not exists customers_name_uq on public.customers (btrim(name));

create or replace function public.trg_customers_before() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.name := btrim(coalesce(new.name, ''));
  if new.name = '' then raise exception 'اكتب اسم العميل'; end if;
  if length(new.name) > 60 then raise exception 'اسم العميل طويل'; end if;
  new.phone := nullif(btrim(coalesce(new.phone, '')), '');
  if exists (select 1 from customers where btrim(name) = new.name and id <> coalesce(new.id, -1)) then
    raise exception 'العميل "%" موجود بالفعل', new.name;
  end if;
  if tg_op = 'INSERT' then
    if not is_manager() then new.opening_balance := 0; end if;
    new.created_by := auth.uid(); new.created_at := now(); new.active := true;
  else
    new.created_by := old.created_by; new.created_at := old.created_at;
  end if;
  return new;
end $$;
drop trigger if exists customers_before on public.customers;
create trigger customers_before before insert or update on public.customers
  for each row execute function public.trg_customers_before();

-- ---------------------------------------------------------------------
-- 4) الشيفتات: التسليم والاستلام والصندوق
-- ---------------------------------------------------------------------
alter table public.shifts
  add column if not exists prev_shift_id       bigint references public.shifts(id),
  add column if not exists open_cash_expected  numeric(12,2),   -- اللي سلّمه الشيفت اللي قبله
  add column if not exists opening_cash        numeric(12,2) not null default 0, -- رصيد أول الوردية المعتمد
  add column if not exists received_by         uuid references public.profiles(id),
  add column if not exists received_at         timestamptz,
  add column if not exists receipt_cash        numeric(12,2),   -- المعدود وقت الاستلام
  add column if not exists receipt_cash_diff   numeric(12,2),
  add column if not exists receipt_note        text,
  add column if not exists close_cash_expected numeric(12,2),
  add column if not exists close_cash_counted  numeric(12,2),
  add column if not exists card_expected       numeric(12,2),
  add column if not exists card_machine        numeric(12,2),
  add column if not exists summary             jsonb;

alter table public.shift_counts add column if not exists stage text not null default 'close';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'shift_counts_stage_chk') then
    alter table public.shift_counts add constraint shift_counts_stage_chk check (stage in ('open','close'));
  end if;
end $$;
alter table public.shift_counts drop constraint if exists shift_counts_shift_id_carcass_id_key;
create unique index if not exists shift_counts_uq on public.shift_counts (shift_id, carcass_id, stage);

create or replace function public.open_shift_for(p_branch smallint) returns bigint
language plpgsql security definer set search_path = public as $$
declare v bigint; p shifts;
begin
  select id into v from shifts where branch_id = p_branch and status = 'open';
  if v is null then
    select * into p from shifts where branch_id = p_branch and status = 'closed'
     order by closed_at desc nulls last, id desc limit 1;
    insert into shifts (branch_id, opened_by, prev_shift_id, open_cash_expected, opening_cash)
    values (p_branch, auth.uid(), p.id, p.close_cash_counted, coalesce(p.close_cash_counted, 0))
      on conflict (branch_id) where status = 'open' do nothing
      returning id into v;
    if v is null then
      select id into v from shifts where branch_id = p_branch and status = 'open';
    end if;
  end if;
  return v;
end $$;

-- ---------------------------------------------------------------------
-- 5) البيع: طريقة الدفع، الخصم، الطلب، التقدير
-- ---------------------------------------------------------------------
create sequence if not exists public.order_no_seq;
alter table public.movements
  add column if not exists pay_method  text not null default 'cash',
  add column if not exists discount    numeric(12,2) not null default 0,
  add column if not exists customer_id bigint references public.customers(id),
  add column if not exists order_no    bigint,
  add column if not exists estimated   boolean not null default false;
alter table public.movements add column if not exists net_amount numeric(12,2) generated always as (amount - discount) stored;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'mv_pay_method_chk') then
    alter table public.movements add constraint mv_pay_method_chk check (pay_method in ('cash','card','credit'));
    alter table public.movements add constraint mv_discount_chk  check (discount >= 0 and discount <= amount);
    alter table public.movements add constraint mv_credit_chk    check (pay_method <> 'credit' or customer_id is not null);
  end if;
end $$;
create index if not exists movements_shift_idx    on public.movements (shift_id);
create index if not exists movements_customer_idx on public.movements (customer_id) where customer_id is not null;
create index if not exists movements_order_idx    on public.movements (order_no) where order_no is not null;

create or replace function public.trg_movements_before() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  c        carcasses;
  v_mgr    boolean := is_manager();
  v_int    boolean := is_internal();
  v_rem    numeric;
  v_sh     text;
  v_cat    text;
begin
  if not v_int and not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;

  select * into c from carcasses where id = new.carcass_id for update;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;

  if not v_int and not v_mgr and c.branch_id is distinct from my_branch() then
    if my_branch() is null then raise exception 'حسابك مش مربوط بملحمة — كلّم المدير'; end if;
    raise exception 'الذبيحة % مش في ملحمتك', c.code;
  end if;

  if tg_op = 'INSERT' then
    if new.kind in ('count_adj','closing_adj') and not v_int then
      raise exception 'فروقات الجرد تتسجل من تسليم واستلام الوردية فقط';
    end if;
    if c.status = 'closed' and not v_int then
      raise exception 'الذبيحة % منتهية ومعتمدة — لا يمكن التسجيل عليها', c.code;
    end if;
    new.branch_id  := c.branch_id;
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now();
    new.status     := 'active';
    new.void_reason := null;
    new.updated_by := null; new.updated_at := null;
    new.shift_id   := open_shift_for(c.branch_id);
  else
    if not v_int and not v_mgr then
      if old.created_by is distinct from auth.uid() then raise exception 'لا يمكنك تعديل عملية موظف آخر'; end if;
      select status into v_sh from shifts where id = old.shift_id;
      if v_sh = 'closed' then raise exception 'الوردية اتقفلت — التعديل للمدير فقط'; end if;
      if old.status = 'void' then raise exception 'العملية ملغاة بالفعل'; end if;
      if new.carcass_id <> old.carcass_id then raise exception 'تغيير الذبيحة للمدير فقط'; end if;
    end if;
    if old.kind in ('count_adj','closing_adj') and not v_int then
      raise exception 'فروقات الجرد لا تُعدّل يدوياً';
    end if;
    if new.kind <> old.kind then raise exception 'لا يمكن تغيير نوع العملية — ألغها وسجل عملية جديدة'; end if;
    if old.status = 'void' and new.status = 'active' and not v_mgr then raise exception 'استرجاع عملية ملغاة للمدير فقط'; end if;
    if new.status = 'void' and old.status = 'active' and coalesce(btrim(new.void_reason), '') = '' and not v_int then
      raise exception 'اكتب سبب الإلغاء';
    end if;
    if c.status = 'closed' and not v_int then
      raise exception 'الذبيحة % منتهية — أعد فتحها أولاً', c.code;
    end if;
    new.created_by := old.created_by; new.created_at := old.created_at; new.shift_id := old.shift_id;
    new.order_no   := old.order_no;
    new.branch_id  := case when new.carcass_id <> old.carcass_id then c.branch_id else old.branch_id end;
    new.updated_by := auth.uid(); new.updated_at := now();
  end if;

  -- التسعير
  if new.kind = 'meat_sale' then
    if new.unit_price is null then raise exception 'اكتب سعر الكيلو'; end if;
    new.is_free := false; new.product_type_id := null;
    new.amount := round(new.weight * new.unit_price, 2);
  elsif new.kind in ('sweets','offcut') then
    select category into v_cat from product_types where id = new.product_type_id;
    if v_cat is distinct from new.kind then raise exception 'نوع المنتج لا يتبع هذا القسم'; end if;
    if new.is_free then
      new.amount := 0; new.unit_price := null;
    elsif new.unit_price is not null then
      new.amount := round(new.weight * new.unit_price, 2);
    end if;
  else
    new.amount := 0; new.unit_price := null; new.is_free := false; new.product_type_id := null;
  end if;

  -- طريقة الدفع والخصم
  if new.kind in ('meat_sale','sweets','offcut') then
    new.pay_method := coalesce(new.pay_method, 'cash');
    if new.pay_method = 'credit' then
      if new.customer_id is null then raise exception 'اختار العميل للبيع الآجل'; end if;
      if (tg_op = 'INSERT' or new.customer_id is distinct from old.customer_id)
         and not exists (select 1 from customers where id = new.customer_id and active) then
        raise exception 'العميل موقوف أو غير موجود';
      end if;
    else
      new.customer_id := null;
    end if;
    new.discount := coalesce(new.discount, 0);
    if new.is_free then new.discount := 0; end if;
    if new.discount < 0 then raise exception 'الخصم غير صحيح'; end if;
    if new.discount > new.amount then
      raise exception 'الخصم (%) أكبر من مبلغ العملية (%)', new.discount, new.amount;
    end if;
    new.estimated := coalesce(new.estimated, false);
  else
    new.pay_method := 'cash'; new.customer_id := null; new.discount := 0; new.estimated := false;
  end if;

  -- التجاوز: لا يمنع البيع، فقط يعلّم العملية
  new.over_limit := false;
  if new.status = 'active' and new.kind in ('meat_sale','sweets','offcut') then
    select c.original_weight - coalesce(sum(m.weight), 0) into v_rem
      from movements m
     where m.carcass_id = new.carcass_id and m.status = 'active'
       and (tg_op = 'INSERT' or m.id <> new.id);
    new.over_limit := (v_rem - new.weight) < 0;
  end if;
  return new;
end $$;

-- ---------------------------------------------------------------------
-- 6) حركات الصندوق (اليومية): صرف، تحصيل، وارد
-- ---------------------------------------------------------------------
create table if not exists public.cash_entries (
  id           bigserial primary key,
  branch_id    smallint not null references public.branches(id),
  shift_id     bigint references public.shifts(id),
  kind         text not null check (kind in ('expense','livestock','allowance','advance','withdrawal','cash_in','collection')),
  amount       numeric(12,2) not null check (amount > 0),
  pay_method   text not null default 'cash' check (pay_method in ('cash','card')),
  description  text,
  customer_id  bigint references public.customers(id),
  status       text not null default 'active' check (status in ('active','void')),
  void_reason  text,
  created_by   uuid references public.profiles(id),
  created_at   timestamptz not null default now(),
  updated_by   uuid references public.profiles(id),
  updated_at   timestamptz,
  constraint ce_collection_customer check (kind <> 'collection' or customer_id is not null)
);
create index if not exists cash_entries_shift_idx on public.cash_entries (shift_id);
create index if not exists cash_entries_branch_idx on public.cash_entries (branch_id, created_at);
create index if not exists cash_entries_customer_idx on public.cash_entries (customer_id) where customer_id is not null;

create or replace function public.trg_cash_entries_before() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_mgr boolean := is_manager(); v_sh text;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if tg_op = 'INSERT' then
    if not v_mgr then
      if my_branch() is null then raise exception 'حسابك مش مربوط بملحمة — كلّم المدير'; end if;
      new.branch_id := my_branch();
    elsif new.branch_id is null then
      raise exception 'اختار الملحمة';
    end if;
    new.created_by := auth.uid(); new.created_at := now();
    new.status := 'active'; new.void_reason := null; new.updated_by := null; new.updated_at := null;
    new.shift_id := open_shift_for(new.branch_id);
  else
    if not v_mgr then
      if old.created_by is distinct from auth.uid() then raise exception 'لا يمكنك تعديل عملية موظف آخر'; end if;
      select status into v_sh from shifts where id = old.shift_id;
      if v_sh = 'closed' then raise exception 'الوردية اتقفلت — التعديل للمدير فقط'; end if;
      if old.status = 'void' then raise exception 'العملية ملغاة بالفعل'; end if;
    end if;
    if old.status = 'void' and new.status = 'active' and not v_mgr then raise exception 'استرجاع عملية ملغاة للمدير فقط'; end if;
    if new.status = 'void' and old.status = 'active' and coalesce(btrim(new.void_reason), '') = '' then
      raise exception 'اكتب سبب الإلغاء';
    end if;
    if new.kind <> old.kind then raise exception 'لا يمكن تغيير نوع العملية — ألغها وسجل عملية جديدة'; end if;
    new.branch_id := old.branch_id; new.shift_id := old.shift_id;
    new.created_by := old.created_by; new.created_at := old.created_at;
    new.updated_by := auth.uid(); new.updated_at := now();
  end if;
  new.description := nullif(btrim(coalesce(new.description, '')), '');
  if new.kind = 'collection' then
    if new.customer_id is null then raise exception 'اختار العميل'; end if;
    if tg_op = 'INSERT' and not exists (select 1 from customers where id = new.customer_id) then
      raise exception 'العميل غير موجود';
    end if;
  else
    new.customer_id := null; new.pay_method := 'cash';
    if new.kind in ('expense','advance') and new.description is null then
      raise exception 'اكتب البيان';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists cash_entries_before on public.cash_entries;
create trigger cash_entries_before before insert or update on public.cash_entries
  for each row execute function public.trg_cash_entries_before();

-- ---------------------------------------------------------------------
-- 7) المصاريف الثابتة (المدير فقط)
-- ---------------------------------------------------------------------
create table if not exists public.fixed_costs (
  id          serial primary key,
  name        text not null,
  amount      numeric(12,2) not null check (amount >= 0),
  period      text not null check (period in ('daily','monthly','yearly')),
  branch_id   smallint references public.branches(id),   -- فاضي = مشترك بين الملحمتين
  start_date  date not null default ((now() at time zone 'Asia/Riyadh')::date),
  end_date    date,
  active      boolean not null default true,
  note        text,
  created_by  uuid references public.profiles(id) default auth.uid(),
  created_at  timestamptz not null default now(),
  check (end_date is null or end_date >= start_date - 1)
);

-- ---------------------------------------------------------------------
-- 8) إضافة ذبيحة (مع النوع)
-- ---------------------------------------------------------------------
drop function if exists public.add_carcasses(text, numeric, smallint, numeric, int, timestamptz, text, text, text);
create or replace function public.add_carcasses(
  p_kind text, p_weight numeric, p_branch smallint,
  p_purchase_cost numeric default null, p_count int default 1,
  p_received_at timestamptz default null, p_source text default 'purchase', p_note text default null,
  p_code text default null, p_breed int default null)
returns table (id bigint, code text)
language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_code text; v_name text; i int; n int := coalesce(p_count, 1);
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if not can_branch(p_branch) then raise exception 'تقدر تضيف ذبائح لملحمتك بس'; end if;
  if p_purchase_cost is not null and not can_enter_cost() then
    raise exception 'ليس لديك صلاحية إدخال سعر الشراء';
  end if;
  if n < 1 or n > 50 then raise exception 'العدد غير صحيح'; end if;
  if p_breed is null and exists (select 1 from breeds b where b.kind = p_kind and b.active) then
    raise exception 'اختار نوع %', case p_kind when 'calf' then 'العجل' else 'الخروف' end;
  end if;
  v_name := nullif(btrim(coalesce(p_code, '')), '');
  perform set_config('app.internal', 'on', true);
  for i in 1..n loop
    insert into carcasses (code, kind, original_weight, branch_id, origin_branch_id, source, received_at, note, created_by, breed_id)
    values (case when v_name is null then null when n = 1 then v_name else v_name || ' - ' || i end,
            p_kind, p_weight, p_branch, p_branch, coalesce(p_source, 'purchase'),
            coalesce(p_received_at, now()), p_note, auth.uid(), p_breed)
    returning carcasses.id, carcasses.code into v_id, v_code;
    if p_purchase_cost is not null then
      insert into carcass_costs (carcass_id, kind, description, amount, created_by)
      values (v_id, 'purchase', 'سعر الشراء', p_purchase_cost, auth.uid());
    end if;
    id := v_id; code := v_code; return next;
  end loop;
  perform set_config('app.internal', 'off', true);
end $$;

-- ---------------------------------------------------------------------
-- 9) التحويلات: الموظف يحوّل من ملحمته، والمستلم يعتمد
-- ---------------------------------------------------------------------
create or replace function public.request_transfer(p_carcass bigint, p_to smallint, p_note text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare c carcasses; v_id bigint; v_rem numeric;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  select * into c from carcasses where id = p_carcass for update;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
  if not can_branch(c.branch_id) then raise exception 'الذبيحة دي مش في ملحمتك'; end if;
  if c.status <> 'active' then raise exception 'الذبيحة منتهية'; end if;
  if c.branch_id = p_to then raise exception 'الذبيحة موجودة بالفعل في الملحمة دي'; end if;
  if exists (select 1 from transfers where carcass_id = p_carcass and status = 'pending') then
    raise exception 'فيه طلب تحويل معلق للذبيحة % بالفعل', c.code;
  end if;
  v_rem := carcass_remaining(p_carcass);
  insert into transfers (carcass_id, from_branch, to_branch, weight_at_request, note, requested_by)
  values (p_carcass, c.branch_id, p_to, v_rem, p_note, auth.uid()) returning id into v_id;
  perform notify('info', 'transfer_requested', c.branch_id, c.id,
                 'طلب تحويل ' || c.code,
                 format('من %s إلى %s | %s كجم',
                        (select name from branches where id = c.branch_id),
                        (select name from branches where id = p_to), v_rem),
                 jsonb_build_object('transfer_id', v_id));
  return v_id;
end $$;

create or replace function public.decide_transfer(p_id bigint, p_approve boolean, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare t transfers; c carcasses; v_rem numeric;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  select * into t from transfers where id = p_id for update;
  if not found then raise exception 'طلب التحويل غير موجود'; end if;
  if t.status <> 'pending' then raise exception 'الطلب اتعامل معاه قبل كده'; end if;
  if p_approve and not can_branch(t.to_branch) then
    raise exception 'الاعتماد من الملحمة المستلمة أو المدير';
  end if;
  if not p_approve and not (can_branch(t.to_branch) or can_branch(t.from_branch)) then
    raise exception 'ليس لديك صلاحية على هذا التحويل';
  end if;
  select * into c from carcasses where id = t.carcass_id for update;

  if not p_approve then
    update transfers set status = 'rejected', decided_by = auth.uid(), decided_at = now(), decision_note = p_note
     where id = p_id;
    return;
  end if;

  if c.branch_id <> t.from_branch then raise exception 'الذبيحة لم تعد في الملحمة المرسلة'; end if;
  if c.status <> 'active' then raise exception 'الذبيحة منتهية'; end if;
  v_rem := carcass_remaining(c.id);

  perform set_config('app.internal', 'on', true);
  update carcasses set branch_id = t.to_branch where id = c.id;
  perform set_config('app.internal', 'off', true);

  update transfers set status = 'approved', weight_at_transfer = v_rem,
         decided_by = auth.uid(), decided_at = now(), decision_note = p_note
   where id = p_id;

  perform notify('info', 'transfer_approved', t.to_branch, c.id,
                 'تم تحويل ' || c.code,
                 format('من %s إلى %s | %s كجم',
                        (select name from branches where id = t.from_branch),
                        (select name from branches where id = t.to_branch), v_rem),
                 jsonb_build_object('transfer_id', p_id, 'weight', v_rem));
end $$;

-- ---------------------------------------------------------------------
-- 10) العروض (Views)
-- ---------------------------------------------------------------------
create or replace function public.carcass_visible(p_id bigint, p_branch smallint, p_origin smallint) returns boolean
language sql stable security definer set search_path = public as $$
  select is_manager() or (is_active_user() and (
           p_branch = my_branch() or p_origin = my_branch()
           or exists (select 1 from transfers t where t.carcass_id = p_id
                       and my_branch() in (t.from_branch, t.to_branch))));
$$;

drop view if exists public.v_carcass_profit;
drop view if exists public.v_carcass_stock;
drop view if exists public.v_movements;
drop view if exists public.v_shift_totals;
drop view if exists public.v_cash_entries;
drop view if exists public.v_customer_balances;

-- ملاحظة: الإيراد هنا = الصافي بعد الخصم
create view public.v_carcass_stock as
select c.id, c.code, c.kind, c.branch_id, b.name as branch_name, c.origin_branch_id,
       c.status, c.source, c.original_weight, c.received_at, c.closed_at, c.created_by, c.note,
       coalesce(s.meat_kg, 0)        as meat_kg,
       coalesce(s.meat_rev, 0)       as meat_rev,
       coalesce(s.sweets_kg, 0)      as sweets_kg,
       coalesce(s.sweets_rev, 0)     as sweets_rev,
       coalesce(s.sweets_free_kg, 0) as sweets_free_kg,
       coalesce(s.offcut_kg, 0)      as offcut_kg,
       coalesce(s.offcut_rev, 0)     as offcut_rev,
       coalesce(s.count_adj_kg, 0)   as count_adj_kg,
       coalesce(s.closing_adj_kg, 0) as closing_adj_kg,
       coalesce(s.meat_rev, 0) + coalesce(s.sweets_rev, 0) + coalesce(s.offcut_rev, 0) as revenue,
       c.original_weight - coalesce(s.total_kg, 0) as remaining_kg,
       round(100 * (coalesce(s.sweets_kg, 0) + coalesce(s.offcut_kg, 0)) / c.original_weight, 2) as byproduct_pct,
       round(100 * coalesce(s.sweets_kg, 0) / c.original_weight, 2) as sweets_pct,
       round(100 * coalesce(s.offcut_kg, 0) / c.original_weight, 2) as offcut_pct,
       (c.status = 'active' and c.original_weight - coalesce(s.total_kg, 0) < 0)  as overrun,
       (c.status = 'active' and c.original_weight - coalesce(s.total_kg, 0) <= 0) as at_zero,
       coalesce(s.ops, 0) as ops_count,
       s.last_at,
       exists (select 1 from public.transfers t where t.carcass_id = c.id and t.status = 'pending') as transfer_pending,
       c.breed_id, br.name as breed_name,
       coalesce(s.discount, 0) as discount
  from public.carcasses c
  join public.branches b on b.id = c.branch_id
  left join public.breeds br on br.id = c.breed_id
  left join lateral (
    select sum(m.weight) as total_kg,
           sum(m.weight)     filter (where m.kind = 'meat_sale') as meat_kg,
           sum(m.net_amount) filter (where m.kind = 'meat_sale') as meat_rev,
           sum(m.weight)     filter (where m.kind = 'sweets')    as sweets_kg,
           sum(m.net_amount) filter (where m.kind = 'sweets')    as sweets_rev,
           sum(m.weight)     filter (where m.kind = 'sweets' and m.is_free) as sweets_free_kg,
           sum(m.weight)     filter (where m.kind = 'offcut')    as offcut_kg,
           sum(m.net_amount) filter (where m.kind = 'offcut')    as offcut_rev,
           sum(m.weight)     filter (where m.kind = 'count_adj')   as count_adj_kg,
           sum(m.weight)     filter (where m.kind = 'closing_adj') as closing_adj_kg,
           sum(m.discount) as discount,
           count(*) filter (where m.kind in ('meat_sale','sweets','offcut')) as ops,
           max(m.created_at) as last_at
      from public.movements m
     where m.carcass_id = c.id and m.status = 'active'
  ) s on true
 where public.carcass_visible(c.id, c.branch_id, c.origin_branch_id);

create view public.v_carcass_profit as
select s.*,
       k.purchase_cost, k.extra_cost, k.total_cost,
       round(k.total_cost / s.original_weight, 4) as cost_per_kg,
       round((s.original_weight - s.remaining_kg) * k.total_cost / s.original_weight, 2) as cogs_to_date,
       round(s.remaining_kg * k.total_cost / s.original_weight, 2) as inventory_value,
       round(s.revenue - (s.original_weight - s.remaining_kg) * k.total_cost / s.original_weight, 2) as profit_to_date,
       case when s.status = 'closed' then s.revenue - k.total_cost end as final_profit,
       case when s.status = 'closed' and k.total_cost > 0
            then round(100 * (s.revenue - k.total_cost) / k.total_cost, 2) end as roi_pct,
       case when s.status = 'closed' and s.revenue > 0
            then round(100 * (s.revenue - k.total_cost) / s.revenue, 2) end as margin_pct,
       ((coalesce(s.closed_at, now()) at time zone 'Asia/Riyadh')::date
        - (s.received_at at time zone 'Asia/Riyadh')::date) + 1 as days_on_sale
  from public.v_carcass_stock s
  left join public.v_carcass_cost k on k.carcass_id = s.id
 where public.is_manager();

-- amount هنا = الصافي بعد الخصم، و gross_amount = قبل الخصم
create view public.v_movements with (security_invoker = true) as
select m.id, m.carcass_id, c.code as carcass_code, c.kind as carcass_kind,
       m.branch_id, m.shift_id, m.kind, m.product_type_id, pt.name as product_name,
       m.weight, m.unit_price, m.net_amount as amount, m.is_free, m.over_limit, m.note,
       m.status, m.void_reason, m.created_by, m.created_at, m.updated_by, m.updated_at,
       (m.created_at at time zone 'Asia/Riyadh')::date as day,
       round(k.total_cost / c.original_weight, 4) as cost_per_kg,
       round(m.weight * k.total_cost / c.original_weight, 2) as cogs,
       m.amount as gross_amount, m.discount, m.pay_method, m.customer_id, cu.name as customer_name,
       m.order_no, m.estimated, c.breed_id, br.name as breed_name
  from public.movements m
  join public.carcasses c on c.id = m.carcass_id
  left join public.product_types pt on pt.id = m.product_type_id
  left join public.v_carcass_cost k on k.carcass_id = m.carcass_id
  left join public.customers cu on cu.id = m.customer_id
  left join public.breeds br on br.id = c.breed_id;

create view public.v_cash_entries with (security_invoker = true) as
select e.*, (e.created_at at time zone 'Asia/Riyadh')::date as day, cu.name as customer_name
  from public.cash_entries e
  left join public.customers cu on cu.id = e.customer_id;

-- مجاميع كل وردية: مبيعات حسب طريقة الدفع + حركات الدرج
create view public.v_shift_totals with (security_invoker = true) as
select s.id as shift_id, s.branch_id,
       coalesce(m.gross, 0)    as gross_sales,
       coalesce(m.disc, 0)     as discounts,
       coalesce(m.net, 0)      as net_sales,
       coalesce(m.cash, 0)     as cash_sales,
       coalesce(m.card, 0)     as card_sales,
       coalesce(m.credit, 0)   as credit_sales,
       coalesce(m.orders, 0)   as orders_count,
       coalesce(m.est, 0)      as estimated_count,
       coalesce(e.coll_cash, 0)  as collections_cash,
       coalesce(e.coll_card, 0)  as collections_card,
       coalesce(e.cash_in, 0)    as cash_in,
       coalesce(e.expense, 0)    as expense,
       coalesce(e.livestock, 0)  as livestock,
       coalesce(e.allowance, 0)  as allowance,
       coalesce(e.advance, 0)    as advance,
       coalesce(e.withdrawal, 0) as withdrawal,
       coalesce(m.cash, 0) + coalesce(e.coll_cash, 0) + coalesce(e.cash_in, 0)
         - coalesce(e.expense, 0) - coalesce(e.livestock, 0) - coalesce(e.allowance, 0)
         - coalesce(e.advance, 0) - coalesce(e.withdrawal, 0) as cash_flow,
       coalesce(m.card, 0) + coalesce(e.coll_card, 0) as card_total
  from public.shifts s
  left join lateral (
    select sum(x.amount) gross, sum(x.discount) disc, sum(x.net_amount) net,
           sum(x.net_amount) filter (where x.pay_method = 'cash')   cash,
           sum(x.net_amount) filter (where x.pay_method = 'card')   card,
           sum(x.net_amount) filter (where x.pay_method = 'credit') credit,
           count(distinct coalesce(x.order_no, -x.id)) orders,
           count(*) filter (where x.estimated) est
      from public.movements x
     where x.shift_id = s.id and x.status = 'active' and x.kind in ('meat_sale','sweets','offcut')
  ) m on true
  left join lateral (
    select sum(y.amount) filter (where y.kind = 'collection' and y.pay_method = 'cash') coll_cash,
           sum(y.amount) filter (where y.kind = 'collection' and y.pay_method = 'card') coll_card,
           sum(y.amount) filter (where y.kind = 'cash_in')    cash_in,
           sum(y.amount) filter (where y.kind = 'expense')    expense,
           sum(y.amount) filter (where y.kind = 'livestock')  livestock,
           sum(y.amount) filter (where y.kind = 'allowance')  allowance,
           sum(y.amount) filter (where y.kind = 'advance')    advance,
           sum(y.amount) filter (where y.kind = 'withdrawal') withdrawal
      from public.cash_entries y
     where y.shift_id = s.id and y.status = 'active'
  ) e on true;

create view public.v_customer_balances as
select c.id, c.name, c.phone, c.opening_balance, c.active, c.note, c.created_at,
       coalesce(s.sales, 0) as credit_sales,
       coalesce(p.paid, 0)  as collections,
       c.opening_balance + coalesce(s.sales, 0) - coalesce(p.paid, 0) as balance,
       greatest(s.last_at, p.last_at) as last_at
  from public.customers c
  left join lateral (select sum(m.net_amount) sales, max(m.created_at) last_at from public.movements m
                      where m.customer_id = c.id and m.status = 'active' and m.pay_method = 'credit') s on true
  left join lateral (select sum(e.amount) paid, max(e.created_at) last_at from public.cash_entries e
                      where e.customer_id = c.id and e.status = 'active' and e.kind = 'collection') p on true
 where public.is_manager();

-- رصيد عميل واحد (الكاشير يشوف رصيد العميل اللي بيتعامل معاه بس)
create or replace function public.customer_balance(p_id bigint) returns numeric
language sql stable security definer set search_path = public as $$
  select c.opening_balance
         + coalesce((select sum(m.net_amount) from movements m
                      where m.customer_id = c.id and m.status = 'active' and m.pay_method = 'credit'), 0)
         - coalesce((select sum(e.amount) from cash_entries e
                      where e.customer_id = c.id and e.status = 'active' and e.kind = 'collection'), 0)
    from customers c where c.id = p_id and is_active_user();
$$;

-- ---------------------------------------------------------------------
-- 11) تسجيل بيعة كاملة (سطر أو أكتر) مرة واحدة
--  p_lines = [{"carcass_id":1,"kind":"meat_sale","weight":2,"unit_price":60}, ...]
--  p_paid  = المدفوع فعلاً (لو أقل من الإجمالي، الفرق خصم يتوزع على الأسطر)
-- ---------------------------------------------------------------------
create or replace function public.record_sale(p_lines jsonb, p_pay_method text default 'cash',
                                              p_customer bigint default null, p_paid numeric default null,
                                              p_note text default null)
returns setof public.movements
language plpgsql security definer set search_path = public as $$
declare
  e jsonb; v_n int; i int; v_branch smallint; v_cb smallint;
  v_amts numeric[] := '{}'; v_amt numeric; v_tot numeric := 0; v_disc numeric := 0; v_left numeric;
  v_big int := 0; v_d numeric; v_order bigint; r movements; v_w numeric;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'الطلب فاضي';
  end if;
  v_n := jsonb_array_length(p_lines);
  if v_n > 40 then raise exception 'الطلب فيه أسطر كتير'; end if;
  if coalesce(p_pay_method, '') not in ('cash','card','credit') then raise exception 'طريقة الدفع غير صحيحة'; end if;
  if p_pay_method = 'credit' and p_customer is null then raise exception 'اختار العميل للبيع الآجل'; end if;

  for i in 0..v_n - 1 loop
    e := p_lines -> i;
    select branch_id into v_cb from carcasses where carcasses.id = (e->>'carcass_id')::bigint;
    if v_cb is null then raise exception 'الذبيحة غير موجودة'; end if;
    if v_branch is null then v_branch := v_cb;
    elsif v_branch <> v_cb then raise exception 'كل أصناف الطلب لازم تكون من نفس الملحمة'; end if;
    v_w := (e->>'weight')::numeric;
    if v_w is null or v_w <= 0 then raise exception 'الوزن غير صحيح في السطر %', i + 1; end if;
    if coalesce(e->>'kind', '') not in ('meat_sale','sweets','offcut') then raise exception 'نوع السطر غير صحيح'; end if;
    if e->>'kind' = 'meat_sale' and e->>'unit_price' is null then raise exception 'اكتب سعر الكيلو'; end if;
    if coalesce((e->>'is_free')::boolean, false) then v_amt := 0;
    elsif e->>'unit_price' is not null then v_amt := round(v_w * (e->>'unit_price')::numeric, 2);
    else v_amt := coalesce((e->>'amount')::numeric, 0);
    end if;
    if v_amt < 0 then raise exception 'المبلغ غير صحيح'; end if;
    v_amts := v_amts || v_amt;
    v_tot := v_tot + v_amt;
    if v_big = 0 or v_amt > v_amts[v_big] then v_big := i + 1; end if;
  end loop;

  if p_paid is not null then
    if p_paid < 0 then raise exception 'المبلغ المدفوع غير صحيح'; end if;
    if p_paid > v_tot then raise exception 'المدفوع (%) أكبر من إجمالي الطلب (%)', p_paid, v_tot; end if;
    v_disc := round(v_tot - p_paid, 2);
  end if;
  v_left := v_disc;
  v_order := nextval('order_no_seq');

  for i in 1..v_n loop
    e := p_lines -> (i - 1);
    if v_disc = 0 or v_amts[i] = 0 or i = v_big then v_d := 0;
    else v_d := least(round(v_disc * v_amts[i] / v_tot, 2), v_amts[i]); end if;
    v_left := v_left - v_d;
    v_amts[i] := v_d;   -- نحتفظ بالخصم المحسوب مكان المبلغ
  end loop;
  v_amts[v_big] := v_left;   -- الباقي على أكبر سطر

  for i in 1..v_n loop
    e := p_lines -> (i - 1);
    insert into movements (carcass_id, kind, product_type_id, weight, unit_price, amount, is_free,
                           pay_method, customer_id, discount, order_no, estimated, note)
    values ((e->>'carcass_id')::bigint, e->>'kind', (e->>'product_type_id')::int, (e->>'weight')::numeric,
            (e->>'unit_price')::numeric, coalesce((e->>'amount')::numeric, 0), coalesce((e->>'is_free')::boolean, false),
            p_pay_method, case when p_pay_method = 'credit' then p_customer end, v_amts[i], v_order,
            coalesce((e->>'estimated')::boolean, false),
            coalesce(nullif(btrim(e->>'note'), ''), nullif(btrim(p_note), '')))
    returning * into r;
    return next r;
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 12) استلام الوردية (عدّ أعمى للصندوق والوزن)
--  p_counts = [{"carcass_id":1,"actual":55,"note":"..."}, ...]
-- ---------------------------------------------------------------------
create or replace function public.receive_shift(p_branch smallint, p_cash numeric, p_counts jsonb, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_shift bigint; s shifts; r record; v_actual numeric; v_note text; v_exp numeric;
  v_all jsonb := '[]'::jsonb; v_diffs jsonb := '[]'::jsonb; v_n int := 0; v_tot numeric := 0;
  t record; v_open numeric; v_exp_cash numeric; v_cash_diff numeric;
begin
  if not can_branch(p_branch) then raise exception 'ليس لديك صلاحية على هذه الملحمة'; end if;
  if p_cash is null or p_cash < 0 then raise exception 'اكتب النقدي اللي عدّيته في الدرج'; end if;
  perform set_config('app.internal', 'on', true);
  v_shift := open_shift_for(p_branch);
  select * into s from shifts where id = v_shift for update;
  if s.received_at is not null then
    raise exception 'الوردية دي اتستلمت قبل كده (%)', (select full_name from profiles where id = s.received_by);
  end if;

  for r in select id, code from carcasses where branch_id = p_branch and status = 'active' order by id loop
    select (x->>'actual')::numeric, nullif(btrim(x->>'note'), '') into v_actual, v_note
      from jsonb_array_elements(coalesce(p_counts, '[]'::jsonb)) x
     where (x->>'carcass_id')::bigint = r.id;
    if v_actual is null or v_actual < 0 then raise exception 'لازم تدخل الوزن الفعلي للذبيحة %', r.code; end if;
    v_exp := carcass_remaining(r.id);
    insert into shift_counts (shift_id, carcass_id, expected_weight, actual_weight, note, created_by, stage)
    values (v_shift, r.id, v_exp, v_actual, v_note, auth.uid(), 'open');
    v_all := v_all || jsonb_build_object('code', r.code, 'expected', v_exp, 'actual', v_actual, 'diff', v_actual - v_exp);
    if v_actual <> v_exp then
      insert into movements (carcass_id, kind, weight, note, created_by)
      values (r.id, 'count_adj', v_exp - v_actual, 'فرق استلام وردية #' || v_shift || coalesce(' — ' || v_note, ''), auth.uid());
      v_n := v_n + 1; v_tot := v_tot + (v_actual - v_exp);
      v_diffs := v_diffs || jsonb_build_object('code', r.code, 'expected', v_exp, 'actual', v_actual,
                                               'diff', v_actual - v_exp, 'note', v_note);
    end if;
  end loop;

  select * into t from v_shift_totals where shift_id = v_shift;
  v_open := p_cash - t.cash_flow;                                   -- رصيد أول الوردية الفعلي
  v_exp_cash := case when s.open_cash_expected is null then null else s.open_cash_expected + t.cash_flow end;
  v_cash_diff := case when v_exp_cash is null then null else p_cash - v_exp_cash end;
  update shifts set received_by = auth.uid(), received_at = now(), receipt_cash = p_cash,
                    opening_cash = v_open, receipt_cash_diff = v_cash_diff, receipt_note = nullif(btrim(p_note), '')
   where id = v_shift;

  if coalesce(v_cash_diff, 0) <> 0 or v_n > 0 then
    perform notify('warning', 'receipt_diff', p_branch, null,
      'فرق في استلام الوردية — ' || (select name from branches where id = p_branch),
      format('وردية #%s | استلمها %s | فرق الصندوق %s | فروقات وزن %s ذبيحة (صافي %s كجم)',
             v_shift, coalesce((select full_name from profiles where id = auth.uid()), ''),
             coalesce(round(v_cash_diff, 2)::text, '—'), v_n, round(v_tot, 3)),
      jsonb_build_object('shift_id', v_shift, 'cash_diff', v_cash_diff, 'items', v_diffs));
  end if;
  perform set_config('app.internal', 'off', true);
  return jsonb_build_object('shift_id', v_shift, 'prev_shift_id', s.prev_shift_id,
                            'cash_expected', v_exp_cash, 'cash_counted', p_cash, 'cash_diff', v_cash_diff,
                            'opening_cash', v_open, 'counts', v_all, 'diff_count', v_n);
end $$;

-- ---------------------------------------------------------------------
-- 13) تسليم الوردية (إغلاق): عدّ الصندوق + ماكينة الشبكة + الوزن
-- ---------------------------------------------------------------------
drop function if exists public.close_shift(smallint, jsonb, text);
create or replace function public.close_shift(p_branch smallint, p_counts jsonb, p_cash numeric,
                                              p_card numeric, p_note text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare
  v_shift bigint; s shifts; r record; v_actual numeric; v_note text; v_exp numeric;
  v_diffs jsonb := '[]'::jsonb; v_n int := 0; v_tot numeric := 0;
  t record; v_cash_exp numeric; v_cash_diff numeric; v_card_diff numeric; v_bn text;
begin
  if not can_branch(p_branch) then raise exception 'ليس لديك صلاحية على هذه الملحمة'; end if;
  if p_cash is null or p_cash < 0 then raise exception 'اكتب النقدي المعدود في الدرج'; end if;
  if p_card is null or p_card < 0 then raise exception 'اكتب إجمالي ماكينة الشبكة (اكتب 0 لو مفيش)'; end if;
  perform set_config('app.internal', 'on', true);
  v_shift := open_shift_for(p_branch);
  select name into v_bn from branches where id = p_branch;

  for r in select id, code from carcasses where branch_id = p_branch and status = 'active' order by id loop
    select (x->>'actual')::numeric, nullif(btrim(x->>'note'), '') into v_actual, v_note
      from jsonb_array_elements(coalesce(p_counts, '[]'::jsonb)) x
     where (x->>'carcass_id')::bigint = r.id;
    if v_actual is null or v_actual < 0 then raise exception 'لازم تدخل الوزن الفعلي للذبيحة %', r.code; end if;
    v_exp := carcass_remaining(r.id);
    insert into shift_counts (shift_id, carcass_id, expected_weight, actual_weight, note, created_by, stage)
    values (v_shift, r.id, v_exp, v_actual, v_note, auth.uid(), 'close');
    if v_actual <> v_exp then
      insert into movements (carcass_id, kind, weight, note, created_by)
      values (r.id, 'count_adj', v_exp - v_actual, 'فرق جرد وردية #' || v_shift || coalesce(' — ' || v_note, ''), auth.uid());
      v_n := v_n + 1; v_tot := v_tot + (v_actual - v_exp);
      v_diffs := v_diffs || jsonb_build_object('code', r.code, 'expected', v_exp, 'actual', v_actual,
                                               'diff', v_actual - v_exp, 'note', v_note);
    end if;
  end loop;

  select * into s from shifts where id = v_shift;
  select * into t from v_shift_totals where shift_id = v_shift;
  v_cash_exp  := coalesce(s.opening_cash, 0) + t.cash_flow;
  v_cash_diff := p_cash - v_cash_exp;
  v_card_diff := p_card - t.card_total;

  update shifts set status = 'closed', closed_by = auth.uid(), closed_at = now(), note = nullif(btrim(p_note), ''),
                    close_cash_expected = v_cash_exp, close_cash_counted = p_cash,
                    card_expected = t.card_total, card_machine = p_card, summary = to_jsonb(t)
   where id = v_shift;

  perform notify('info', 'shift_closed', p_branch, null,
                 'تسليم وردية — ' || v_bn,
                 format('وردية #%s | %s | مبيعات %s (نقدي %s · شبكة %s · آجل %s) | خصومات %s | صرف %s | الصندوق %s',
                        v_shift, coalesce((select full_name from profiles where id = auth.uid()), ''),
                        round(t.net_sales, 2), round(t.cash_sales, 2), round(t.card_sales, 2), round(t.credit_sales, 2),
                        round(t.discounts, 2),
                        round(t.expense + t.livestock + t.allowance + t.advance + t.withdrawal, 2), round(p_cash, 2)),
                 jsonb_build_object('shift_id', v_shift));
  if v_cash_diff <> 0 or v_card_diff <> 0 then
    perform notify('warning', 'cash_diff', p_branch, null,
                   'فرق في الصندوق — ' || v_bn,
                   format('وردية #%s | المتوقع %s · المعدود %s · الفرق %s | الشبكة: البرنامج %s · الماكينة %s · الفرق %s',
                          v_shift, round(v_cash_exp, 2), round(p_cash, 2), round(v_cash_diff, 2),
                          round(t.card_total, 2), round(p_card, 2), round(v_card_diff, 2)),
                   jsonb_build_object('shift_id', v_shift, 'cash_diff', v_cash_diff, 'card_diff', v_card_diff));
  end if;
  if v_n > 0 then
    perform notify('warning', 'count_diff', p_branch, null,
                   format('فروقات وزن في %s ذبيحة — صافي %s كجم', v_n, v_tot),
                   format('وردية #%s', v_shift), jsonb_build_object('shift_id', v_shift, 'items', v_diffs));
  end if;
  perform set_config('app.internal', 'off', true);
  return v_shift;
end $$;

-- اعتماد الانتهاء: الإيراد بالصافي بعد الخصم
create or replace function public.close_carcass(p_id bigint, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare c carcasses; v_rem numeric; v_cost numeric; v_rev numeric;
begin
  if not is_manager() then raise exception 'اعتماد الانتهاء للمدير فقط'; end if;
  select * into c from carcasses where id = p_id for update;
  if c.status = 'closed' then raise exception 'الذبيحة معتمدة بالفعل'; end if;
  select sum(amount) into v_cost from carcass_costs
   where carcass_id = p_id and kind = 'purchase' and status = 'active';
  if v_cost is null then raise exception 'أدخل سعر شراء الذبيحة % قبل الاعتماد', c.code; end if;

  perform set_config('app.internal', 'on', true);
  update transfers set status = 'rejected', decided_by = auth.uid(), decided_at = now(),
         decision_note = 'إلغاء تلقائي — الذبيحة انتهت'
   where carcass_id = p_id and status = 'pending';
  v_rem := carcass_remaining(p_id);
  if v_rem <> 0 then
    insert into movements (carcass_id, kind, weight, note, created_by)
    values (p_id, 'closing_adj', v_rem, coalesce('تسوية إقفال — ' || p_note, 'تسوية إقفال'), auth.uid());
  end if;
  update carcasses set status = 'closed', closed_at = now(), closed_by = auth.uid(),
         note = coalesce(p_note, note)
   where id = p_id;
  perform set_config('app.internal', 'off', true);

  select coalesce(sum(net_amount), 0) into v_rev from movements where carcass_id = p_id and status = 'active';
  select coalesce(sum(amount), 0) into v_cost from carcass_costs where carcass_id = p_id and status = 'active';
  perform notify('info', 'carcass_closed', c.branch_id, p_id,
                 'انتهاء واعتماد ' || c.code || ' — تقرير ربحية جديد',
                 format('الإيرادات %s | التكلفة %s | صافي الربح %s | تسوية الإقفال %s كجم',
                        v_rev, v_cost, v_rev - v_cost, v_rem),
                 jsonb_build_object('revenue', v_rev, 'cost', v_cost, 'profit', v_rev - v_cost, 'closing_adj', v_rem));
end $$;

-- ---------------------------------------------------------------------
-- 14) الصلاحيات (RLS): كل موظف يشوف ملحمته بس
-- ---------------------------------------------------------------------
alter table public.breeds       enable row level security;
alter table public.customers    enable row level security;
alter table public.cash_entries enable row level security;
alter table public.fixed_costs  enable row level security;

drop policy if exists carc_read on public.carcasses;
create policy carc_read on public.carcasses for select to authenticated
  using (public.carcass_visible(id, branch_id, origin_branch_id));

drop policy if exists shifts_read on public.shifts;
create policy shifts_read on public.shifts for select to authenticated
  using (public.is_manager() or branch_id = (select public.my_branch()));

drop policy if exists mv_read on public.movements;
create policy mv_read on public.movements for select to authenticated
  using (public.is_manager() or branch_id = (select public.my_branch()));

drop policy if exists sc_read on public.shift_counts;
create policy sc_read on public.shift_counts for select to authenticated
  using (public.is_manager() or exists (select 1 from public.shifts s where s.id = shift_id and s.branch_id = (select public.my_branch())));

drop policy if exists tr_read on public.transfers;
create policy tr_read on public.transfers for select to authenticated
  using (public.is_manager() or (select public.my_branch()) in (from_branch, to_branch));

drop policy if exists br_read on public.breeds;
drop policy if exists br_ins  on public.breeds;
drop policy if exists br_upd  on public.breeds;
create policy br_read on public.breeds for select to authenticated using (public.is_active_user());
create policy br_ins  on public.breeds for insert to authenticated with check (public.is_manager());
create policy br_upd  on public.breeds for update to authenticated using (public.is_manager()) with check (public.is_manager());

drop policy if exists cu_read on public.customers;
drop policy if exists cu_ins  on public.customers;
drop policy if exists cu_upd  on public.customers;
create policy cu_read on public.customers for select to authenticated using (public.is_active_user());
create policy cu_ins  on public.customers for insert to authenticated with check (public.is_active_user());
create policy cu_upd  on public.customers for update to authenticated using (public.is_manager()) with check (public.is_manager());

drop policy if exists ce_read on public.cash_entries;
drop policy if exists ce_ins  on public.cash_entries;
drop policy if exists ce_upd  on public.cash_entries;
create policy ce_read on public.cash_entries for select to authenticated
  using (public.is_manager() or branch_id = (select public.my_branch()));
create policy ce_ins  on public.cash_entries for insert to authenticated with check (public.is_active_user());
create policy ce_upd  on public.cash_entries for update to authenticated
  using (public.is_manager() or created_by = auth.uid())
  with check (public.is_manager() or created_by = auth.uid());

drop policy if exists fc_all on public.fixed_costs;
create policy fc_all on public.fixed_costs for all to authenticated
  using (public.is_manager()) with check (public.is_manager());

-- سجل التعديلات للجداول الجديدة
drop trigger if exists audit_cash_entries on public.cash_entries;
drop trigger if exists audit_customers    on public.customers;
drop trigger if exists audit_fixed_costs  on public.fixed_costs;
drop trigger if exists audit_breeds       on public.breeds;
drop trigger if exists audit_shifts       on public.shifts;
create trigger audit_cash_entries after insert or update or delete on public.cash_entries for each row execute function public.trg_audit();
create trigger audit_customers    after insert or update or delete on public.customers    for each row execute function public.trg_audit();
create trigger audit_fixed_costs  after insert or update or delete on public.fixed_costs  for each row execute function public.trg_audit();
create trigger audit_breeds       after insert or update or delete on public.breeds       for each row execute function public.trg_audit();
create trigger audit_shifts       after update on public.shifts                           for each row execute function public.trg_audit();

-- صلاحيات الجداول: لا حذف لأي أحد
revoke all on all tables    in schema public from anon;
revoke all on all sequences in schema public from anon;
revoke insert, update, delete, truncate on all tables in schema public from authenticated;
grant select on all tables in schema public to authenticated;
grant insert, update on public.movements, public.product_types, public.cash_entries,
                        public.customers, public.breeds, public.fixed_costs to authenticated;
grant update (read_at, read_by) on public.notifications to authenticated;
grant update (original_weight, received_at, note, code, breed_id) on public.carcasses to authenticated;
grant usage, select on all sequences in schema public to authenticated;

revoke execute on all functions in schema public from public, anon;
revoke execute on function public.notify(text, text, smallint, bigint, text, text, jsonb),
                          public.open_shift_for(smallint), public.handle_new_user()
  from authenticated;
grant execute on function
  public.is_manager(), public.is_active_user(), public.can_enter_cost(), public.carcass_remaining(bigint),
  public.my_branch(), public.can_branch(smallint), public.carcass_visible(bigint, smallint, smallint),
  public.close_shift(smallint, jsonb, numeric, numeric, text),
  public.receive_shift(smallint, numeric, jsonb, text),
  public.record_sale(jsonb, text, bigint, numeric, text),
  public.customer_balance(bigint),
  public.request_transfer(bigint, smallint, text), public.decide_transfer(bigint, boolean, text),
  public.add_carcasses(text, numeric, smallint, numeric, int, timestamptz, text, text, text, int),
  public.set_purchase_cost(bigint, numeric), public.add_extra_cost(bigint, text, numeric), public.void_cost(bigint),
  public.close_carcass(bigint, text), public.reopen_carcass(bigint),
  public.admin_update_user(uuid, text, text, boolean, boolean, smallint)
to authenticated;

-- التحديث اللحظي للجداول الجديدة
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'cash_entries') then
    alter publication supabase_realtime add table public.cash_entries;
  end if;
end $$;

notify pgrst, 'reload schema';
