-- =====================================================================
--  نظام إدارة الملاحم — ملحمة ذياب / ملحمة القمة
--  قاعدة البيانات (Supabase / PostgreSQL 15+)
--  طريقة التشغيل: انسخ الملف كله والصقه في SQL Editor في Supabase ثم Run.
--  آمن لإعادة التشغيل على قاعدة فاضية فقط.
-- =====================================================================
--  المبدأ المحاسبي:
--   * كل كيلو يخرج من الذبيحة يُسجَّل مرة واحدة فقط في جدول movements
--     وله نوع واحد: بيع لحم / حلويات / خوارج / فرق جرد / تسوية إقفال.
--   * المتبقي = الوزن الأصلي − مجموع أوزان الحركات الفعّالة.
--   * التحويل يغيّر مكان الذبيحة فقط ولا يُنشئ حركة وزن.
--   * تكلفة الكيلو = (سعر الشراء + التكاليف الإضافية) ÷ الوزن الأصلي.
--   * تكلفة أي حركة = وزنها × تكلفة الكيلو (حتى الخارج بدون مقابل).
--   * الأسعار كلها بدون ضريبة القيمة المضافة.
-- =====================================================================

set check_function_bodies = off;

-- ---------------------------------------------------------------------
-- 1) الملاحم
-- ---------------------------------------------------------------------
create table public.branches (
  id    smallint primary key,
  name  text not null unique
);
insert into public.branches (id, name) values (1, 'ملحمة ذياب'), (2, 'ملحمة القمة');

-- ---------------------------------------------------------------------
-- 2) المستخدمين
-- ---------------------------------------------------------------------
create table public.profiles (
  id              uuid primary key references auth.users(id) on delete cascade,
  username        text unique,
  full_name       text not null default '',
  role            text not null default 'employee' check (role in ('manager','employee')),
  can_enter_cost  boolean not null default false,
  active          boolean not null default false,
  created_at      timestamptz not null default now()
);

create or replace function public.is_manager() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and role = 'manager' and active);
$$;

create or replace function public.is_active_user() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and active);
$$;

create or replace function public.can_enter_cost() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and active and (role = 'manager' or can_enter_cost));
$$;

create or replace function public.is_internal() returns boolean
language sql stable as $$
  select coalesce(current_setting('app.internal', true), '') = 'on';
$$;

-- أي حساب جديد يتعمل يتسجل له ملف. أول حساب = المدير ومفعّل، الباقي غير مفعّل لحد ما المدير يفعّله.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_first boolean;
begin
  select not exists (select 1 from profiles) into v_first;
  insert into profiles (id, username, full_name, role, active)
  values (new.id,
          split_part(new.email, '@', 1),
          coalesce(nullif(new.raw_user_meta_data->>'full_name', ''), split_part(new.email, '@', 1)),
          case when v_first then 'manager' else 'employee' end,
          v_first);
  return new;
end $$;

create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------
-- 3) أنواع المنتجات (حلويات / خوارج) — المدير يضيف ويعدّل
-- ---------------------------------------------------------------------
create table public.product_types (
  id          serial primary key,
  name        text not null,
  category    text not null check (category in ('sweets','offcut')),
  applies_to  text not null default 'both' check (applies_to in ('calf','sheep','both')),
  active      boolean not null default true,
  sort        int not null default 0,
  unique (name, category)
);
insert into public.product_types (name, category, applies_to, sort) values
  ('رأس','sweets','both',1), ('كبدة','sweets','both',2), ('فشة','sweets','both',3),
  ('عظام','sweets','both',4), ('كوارع','sweets','both',5), ('لسان','sweets','both',6),
  ('قلب','sweets','both',7), ('كلاوي','sweets','both',8), ('مخ','sweets','both',9),
  ('شحم','offcut','both',1), ('تشفية ودهون','offcut','both',2), ('هالك تقطيع','offcut','both',3),
  ('أخرى','offcut','both',9);

-- ---------------------------------------------------------------------
-- 4) الذبائح
-- ---------------------------------------------------------------------
create sequence public.calf_code_seq;
create sequence public.sheep_code_seq;

create table public.carcasses (
  id                bigserial primary key,
  code              text not null unique,
  kind              text not null check (kind in ('calf','sheep')),
  original_weight   numeric(10,3) not null check (original_weight > 0),
  source            text not null default 'purchase' check (source in ('purchase','opening')),
  received_at       timestamptz not null default now(),
  branch_id         smallint not null references public.branches(id),
  origin_branch_id  smallint not null references public.branches(id),
  status            text not null default 'active' check (status in ('active','closed')),
  closed_at         timestamptz,
  closed_by         uuid references public.profiles(id),
  note              text,
  created_by        uuid references public.profiles(id),
  created_at        timestamptz not null default now()
);
create index on public.carcasses (branch_id, status);

create or replace function public.trg_carcasses_before() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if not is_internal() then raise exception 'إضافة الذبائح تتم من شاشة إضافة ذبيحة'; end if;
    new.code := case new.kind when 'calf' then 'ع-' else 'خ-' end
                || lpad(nextval(case new.kind when 'calf' then 'calf_code_seq' else 'sheep_code_seq' end)::text, 4, '0');
    new.origin_branch_id := new.branch_id;
    new.status := 'active';
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now();
  else
    if new.code <> old.code or new.kind <> old.kind then
      raise exception 'لا يمكن تغيير رقم أو نوع الذبيحة';
    end if;
    if not is_internal() then
      if new.branch_id <> old.branch_id then raise exception 'نقل الذبيحة يتم عن طريق التحويلات فقط'; end if;
      if new.status <> old.status then raise exception 'اعتماد الانتهاء يتم من زر اعتماد الانتهاء'; end if;
    end if;
    new.created_by := old.created_by; new.created_at := old.created_at; new.origin_branch_id := old.origin_branch_id;
  end if;
  return new;
end $$;
create trigger carcasses_before before insert or update on public.carcasses
  for each row execute function public.trg_carcasses_before();

-- ---------------------------------------------------------------------
-- 5) تكاليف الذبيحة (مخفية عن الموظفين)
-- ---------------------------------------------------------------------
create table public.carcass_costs (
  id          bigserial primary key,
  carcass_id  bigint not null references public.carcasses(id),
  kind        text not null check (kind in ('purchase','extra')),
  description text,
  amount      numeric(12,2) not null check (amount >= 0),
  status      text not null default 'active' check (status in ('active','void')),
  created_by  uuid references public.profiles(id) default auth.uid(),
  created_at  timestamptz not null default now()
);
create unique index carcass_one_purchase on public.carcass_costs (carcass_id)
  where kind = 'purchase' and status = 'active';

-- ---------------------------------------------------------------------
-- 6) الشيفتات
-- ---------------------------------------------------------------------
create table public.shifts (
  id         bigserial primary key,
  branch_id  smallint not null references public.branches(id),
  status     text not null default 'open' check (status in ('open','closed')),
  opened_by  uuid references public.profiles(id),
  opened_at  timestamptz not null default now(),
  closed_by  uuid references public.profiles(id),
  closed_at  timestamptz,
  note       text
);
create unique index shifts_one_open on public.shifts (branch_id) where status = 'open';

create or replace function public.open_shift_for(p_branch smallint) returns bigint
language plpgsql security definer set search_path = public as $$
declare v bigint;
begin
  select id into v from shifts where branch_id = p_branch and status = 'open';
  if v is null then
    insert into shifts (branch_id, opened_by) values (p_branch, auth.uid())
      on conflict (branch_id) where status = 'open' do nothing
      returning id into v;
    if v is null then
      select id into v from shifts where branch_id = p_branch and status = 'open';
    end if;
  end if;
  return v;
end $$;

-- ---------------------------------------------------------------------
-- 7) الحركات — قلب النظام
-- ---------------------------------------------------------------------
create table public.movements (
  id               bigserial primary key,
  carcass_id       bigint not null references public.carcasses(id),
  branch_id        smallint not null references public.branches(id),
  shift_id         bigint references public.shifts(id),
  kind             text not null check (kind in ('meat_sale','sweets','offcut','count_adj','closing_adj')),
  product_type_id  int references public.product_types(id),
  weight           numeric(10,3) not null,
  unit_price       numeric(10,2) check (unit_price >= 0),
  amount           numeric(12,2) not null default 0 check (amount >= 0),
  is_free          boolean not null default false,
  over_limit       boolean not null default false,
  note             text,
  status           text not null default 'active' check (status in ('active','void')),
  void_reason      text,
  created_by       uuid references public.profiles(id),
  created_at       timestamptz not null default now(),
  updated_by       uuid references public.profiles(id),
  updated_at       timestamptz,
  constraint mv_weight_positive check (kind in ('count_adj','closing_adj') or weight > 0),
  constraint mv_meat_price      check (kind <> 'meat_sale' or unit_price is not null),
  constraint mv_product_needed  check (kind not in ('sweets','offcut') or product_type_id is not null),
  constraint mv_free_no_amount  check (not is_free or amount = 0)
);
create index on public.movements (carcass_id) where status = 'active';
create index on public.movements (created_at);
create index on public.movements (branch_id, created_at);

create or replace function public.carcass_remaining(p_id bigint) returns numeric
language sql stable security definer set search_path = public as $$
  select c.original_weight - coalesce((select sum(m.weight) from movements m
                                        where m.carcass_id = c.id and m.status = 'active'), 0)
  from carcasses c where c.id = p_id;
$$;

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

  -- قفل الذبيحة لمنع تداخل عمليتين في نفس اللحظة
  select * into c from carcasses where id = new.carcass_id for update;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;

  if tg_op = 'INSERT' then
    if new.kind in ('count_adj','closing_adj') and not v_int then
      raise exception 'فروقات الجرد تتسجل من إغلاق الشيفت فقط';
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
      if v_sh = 'closed' then raise exception 'الشيفت اتقفل — التعديل للمدير فقط'; end if;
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
    new.branch_id  := case when new.carcass_id <> old.carcass_id then c.branch_id else old.branch_id end;
    new.updated_by := auth.uid(); new.updated_at := now();
  end if;

  -- التسعير
  if new.kind = 'meat_sale' then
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
create trigger movements_before before insert or update on public.movements
  for each row execute function public.trg_movements_before();

-- ---------------------------------------------------------------------
-- 8) الإشعارات
-- ---------------------------------------------------------------------
create table public.notifications (
  id          bigserial primary key,
  created_at  timestamptz not null default now(),
  level       text not null check (level in ('info','warning','critical')),
  kind        text not null,
  branch_id   smallint references public.branches(id),
  carcass_id  bigint references public.carcasses(id),
  title       text not null,
  body        text,
  data        jsonb,
  read_at     timestamptz,
  read_by     uuid references public.profiles(id)
);
create index on public.notifications (read_at, created_at desc);

create or replace function public.notify(p_level text, p_kind text, p_branch smallint, p_carcass bigint,
                                         p_title text, p_body text, p_data jsonb default null) returns void
language sql security definer set search_path = public as $$
  insert into notifications (level, kind, branch_id, carcass_id, title, body, data)
  values (p_level, p_kind, p_branch, p_carcass, p_title, p_body, p_data);
$$;

create or replace function public.trg_movements_after() returns trigger
language plpgsql security definer set search_path = public as $$
declare c carcasses; v_rem numeric; v_s record;
begin
  if new.status <> 'active' or new.kind not in ('meat_sale','sweets','offcut') then return new; end if;
  if tg_op = 'UPDATE' and old.status = 'active' and old.weight = new.weight and old.carcass_id = new.carcass_id then
    return new;
  end if;
  select * into c from carcasses where id = new.carcass_id;
  v_rem := carcass_remaining(c.id);
  if v_rem <= 0 then
    select coalesce(sum(weight) filter (where kind = 'meat_sale'), 0) meat,
           coalesce(sum(weight) filter (where kind in ('sweets','offcut')), 0) other
      into v_s from movements where carcass_id = c.id and status = 'active';
    perform notify(
      case when v_rem < 0 then 'critical' else 'warning' end,
      case when v_rem < 0 then 'overrun' else 'zero' end,
      c.branch_id, c.id,
      case when v_rem < 0 then 'تجاوز وزن — ' || c.code else 'وصلت للصفر — ' || c.code end,
      format('%s | %s | الأصلي %s كجم | مبيعات اللحم %s كجم | الخوارج والحلويات %s كجم | المتبقي المحسوب %s كجم',
             case c.kind when 'calf' then 'عجل' else 'خروف' end,
             (select name from branches where id = c.branch_id),
             c.original_weight, v_s.meat, v_s.other, v_rem),
      jsonb_build_object('movement_id', new.id, 'remaining', v_rem, 'original', c.original_weight,
                         'meat_kg', v_s.meat, 'other_kg', v_s.other));
  end if;
  return new;
end $$;
create trigger movements_after after insert or update on public.movements
  for each row execute function public.trg_movements_after();

-- ---------------------------------------------------------------------
-- 9) جرد إغلاق الشيفت
-- ---------------------------------------------------------------------
create table public.shift_counts (
  id               bigserial primary key,
  shift_id         bigint not null references public.shifts(id),
  carcass_id       bigint not null references public.carcasses(id),
  expected_weight  numeric(10,3) not null,
  actual_weight    numeric(10,3) not null check (actual_weight >= 0),
  diff             numeric(10,3) generated always as (actual_weight - expected_weight) stored,
  note             text,
  created_by       uuid references public.profiles(id),
  created_at       timestamptz not null default now(),
  unique (shift_id, carcass_id)
);

-- p_counts = [{"carcass_id":1,"actual":55,"note":"..."}, ...]
create or replace function public.close_shift(p_branch smallint, p_counts jsonb, p_note text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare
  v_shift bigint; r record; v_actual numeric; v_note text; v_exp numeric;
  v_diffs jsonb := '[]'::jsonb; v_n int := 0; v_tot numeric := 0;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  perform set_config('app.internal', 'on', true);
  v_shift := open_shift_for(p_branch);

  for r in select id, code from carcasses where branch_id = p_branch and status = 'active' order by id loop
    select (e->>'actual')::numeric, nullif(btrim(e->>'note'), '')
      into v_actual, v_note
      from jsonb_array_elements(coalesce(p_counts, '[]'::jsonb)) e
     where (e->>'carcass_id')::bigint = r.id;
    if v_actual is null then
      perform set_config('app.internal', 'off', true);
      raise exception 'لازم تدخل الوزن الفعلي للذبيحة %', r.code;
    end if;
    v_exp := carcass_remaining(r.id);
    insert into shift_counts (shift_id, carcass_id, expected_weight, actual_weight, note, created_by)
    values (v_shift, r.id, v_exp, v_actual, v_note, auth.uid());
    if v_actual <> v_exp then
      insert into movements (carcass_id, kind, weight, note, created_by)
      values (r.id, 'count_adj', v_exp - v_actual,
              'فرق جرد شيفت #' || v_shift || coalesce(' — ' || v_note, ''), auth.uid());
      v_n := v_n + 1; v_tot := v_tot + (v_actual - v_exp);
      v_diffs := v_diffs || jsonb_build_object('code', r.code, 'expected', v_exp, 'actual', v_actual,
                                               'diff', v_actual - v_exp, 'note', v_note);
    end if;
  end loop;

  update shifts set status = 'closed', closed_by = auth.uid(), closed_at = now(), note = p_note
   where id = v_shift;

  perform notify('info', 'shift_closed', p_branch, null,
                 'إغلاق شيفت — ' || (select name from branches where id = p_branch),
                 format('شيفت #%s | %s', v_shift, coalesce((select full_name from profiles where id = auth.uid()), '')),
                 jsonb_build_object('shift_id', v_shift));
  if v_n > 0 then
    perform notify('warning', 'count_diff', p_branch, null,
                   format('فروقات وزن في %s ذبيحة — صافي %s كجم', v_n, v_tot),
                   format('شيفت #%s', v_shift), jsonb_build_object('shift_id', v_shift, 'items', v_diffs));
  end if;
  perform set_config('app.internal', 'off', true);
  return v_shift;
end $$;

-- ---------------------------------------------------------------------
-- 10) التحويلات بين الملحمتين
-- ---------------------------------------------------------------------
create table public.transfers (
  id                  bigserial primary key,
  carcass_id          bigint not null references public.carcasses(id),
  from_branch         smallint not null references public.branches(id),
  to_branch           smallint not null references public.branches(id),
  weight_at_request   numeric(10,3),
  weight_at_transfer  numeric(10,3),
  status              text not null default 'pending' check (status in ('pending','approved','rejected')),
  note                text,
  requested_by        uuid references public.profiles(id),
  requested_at        timestamptz not null default now(),
  decided_by          uuid references public.profiles(id),
  decided_at          timestamptz,
  decision_note       text,
  check (from_branch <> to_branch)
);
create unique index transfers_one_pending on public.transfers (carcass_id) where status = 'pending';

create or replace function public.request_transfer(p_carcass bigint, p_to smallint, p_note text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare c carcasses; v_id bigint; v_rem numeric;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  select * into c from carcasses where id = p_carcass for update;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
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
-- 11) إضافة ذبيحة + التكاليف
-- ---------------------------------------------------------------------
create or replace function public.add_carcasses(
  p_kind text, p_weight numeric, p_branch smallint,
  p_purchase_cost numeric default null, p_count int default 1,
  p_received_at timestamptz default null, p_source text default 'purchase', p_note text default null)
returns table (id bigint, code text)
language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_code text; i int;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if p_purchase_cost is not null and not can_enter_cost() then
    raise exception 'ليس لديك صلاحية إدخال سعر الشراء';
  end if;
  if coalesce(p_count, 1) < 1 or coalesce(p_count, 1) > 50 then raise exception 'العدد غير صحيح'; end if;
  perform set_config('app.internal', 'on', true);
  for i in 1..coalesce(p_count, 1) loop
    insert into carcasses (code, kind, original_weight, branch_id, origin_branch_id, source, received_at, note, created_by)
    values ('tmp', p_kind, p_weight, p_branch, p_branch, coalesce(p_source, 'purchase'),
            coalesce(p_received_at, now()), p_note, auth.uid())
    returning carcasses.id, carcasses.code into v_id, v_code;
    if p_purchase_cost is not null then
      insert into carcass_costs (carcass_id, kind, description, amount, created_by)
      values (v_id, 'purchase', 'سعر الشراء', p_purchase_cost, auth.uid());
    end if;
    id := v_id; code := v_code; return next;
  end loop;
  perform set_config('app.internal', 'off', true);
end $$;

create or replace function public.set_purchase_cost(p_carcass bigint, p_amount numeric)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not can_enter_cost() then raise exception 'ليس لديك صلاحية إدخال سعر الشراء'; end if;
  update carcass_costs set status = 'void' where carcass_id = p_carcass and kind = 'purchase' and status = 'active';
  insert into carcass_costs (carcass_id, kind, description, amount, created_by)
  values (p_carcass, 'purchase', 'سعر الشراء', p_amount, auth.uid());
end $$;

create or replace function public.add_extra_cost(p_carcass bigint, p_description text, p_amount numeric)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not can_enter_cost() then raise exception 'ليس لديك صلاحية إدخال التكاليف'; end if;
  insert into carcass_costs (carcass_id, kind, description, amount, created_by)
  values (p_carcass, 'extra', coalesce(nullif(btrim(p_description), ''), 'تكلفة إضافية'), p_amount, auth.uid());
end $$;

create or replace function public.void_cost(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  update carcass_costs set status = 'void' where id = p_id;
end $$;

-- ---------------------------------------------------------------------
-- 12) اعتماد انتهاء الذبيحة / إعادة فتحها (المدير)
-- ---------------------------------------------------------------------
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

  select coalesce(sum(amount), 0) into v_rev from movements where carcass_id = p_id and status = 'active';
  select coalesce(sum(amount), 0) into v_cost from carcass_costs where carcass_id = p_id and status = 'active';
  perform notify('info', 'carcass_closed', c.branch_id, p_id,
                 'انتهاء واعتماد ' || c.code || ' — تقرير ربحية جديد',
                 format('الإيرادات %s | التكلفة %s | صافي الربح %s | تسوية الإقفال %s كجم',
                        v_rev, v_cost, v_rev - v_cost, v_rem),
                 jsonb_build_object('revenue', v_rev, 'cost', v_cost, 'profit', v_rev - v_cost, 'closing_adj', v_rem));
end $$;

create or replace function public.reopen_carcass(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  perform set_config('app.internal', 'on', true);
  update movements set status = 'void', void_reason = 'إعادة فتح الذبيحة'
   where carcass_id = p_id and kind = 'closing_adj' and status = 'active';
  update carcasses set status = 'active', closed_at = null, closed_by = null where id = p_id;
  perform set_config('app.internal', 'off', true);
end $$;

-- ---------------------------------------------------------------------
-- 13) إدارة المستخدمين (المدير)
-- ---------------------------------------------------------------------
create or replace function public.admin_update_user(p_id uuid, p_full_name text, p_role text,
                                                    p_active boolean, p_can_enter_cost boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if p_id = auth.uid() and (p_role <> 'manager' or not p_active) then
    raise exception 'لا يمكنك إلغاء صلاحية المدير عن نفسك';
  end if;
  update profiles set full_name = coalesce(nullif(btrim(p_full_name), ''), full_name),
                      role = p_role, active = p_active, can_enter_cost = p_can_enter_cost
   where id = p_id;
end $$;

-- ---------------------------------------------------------------------
-- 14) سجل التعديلات (لا يُحذف)
-- ---------------------------------------------------------------------
create table public.audit_log (
  id          bigserial primary key,
  table_name  text not null,
  record_id   text,
  action      text not null,
  old_data    jsonb,
  new_data    jsonb,
  changed_by  uuid,
  changed_at  timestamptz not null default now()
);
create index on public.audit_log (table_name, record_id);
create index on public.audit_log (changed_at desc);

create or replace function public.trg_audit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and to_jsonb(old) = to_jsonb(new) then return new; end if;
  insert into audit_log (table_name, record_id, action, old_data, new_data, changed_by)
  values (tg_table_name,
          coalesce(case when tg_op = 'DELETE' then to_jsonb(old)->>'id' else to_jsonb(new)->>'id' end, ''),
          tg_op,
          case when tg_op in ('UPDATE','DELETE') then to_jsonb(old) end,
          case when tg_op in ('INSERT','UPDATE') then to_jsonb(new) end,
          auth.uid());
  return coalesce(new, old);
end $$;

create trigger audit_carcasses     after insert or update or delete on public.carcasses     for each row execute function public.trg_audit();
create trigger audit_carcass_costs after insert or update or delete on public.carcass_costs for each row execute function public.trg_audit();
create trigger audit_movements     after insert or update or delete on public.movements     for each row execute function public.trg_audit();
create trigger audit_transfers     after insert or update or delete on public.transfers     for each row execute function public.trg_audit();
create trigger audit_shift_counts  after insert or update or delete on public.shift_counts  for each row execute function public.trg_audit();
create trigger audit_product_types after insert or update or delete on public.product_types for each row execute function public.trg_audit();
create trigger audit_profiles      after update on public.profiles                          for each row execute function public.trg_audit();

-- ---------------------------------------------------------------------
-- 15) العروض (Views) — تحترم الصلاحيات
-- ---------------------------------------------------------------------
create view public.v_carcass_cost with (security_invoker = true) as
select carcass_id,
       sum(amount) filter (where kind = 'purchase') as purchase_cost,
       coalesce(sum(amount) filter (where kind = 'extra'), 0) as extra_cost,
       sum(amount) as total_cost
  from public.carcass_costs where status = 'active'
 group by carcass_id;

create view public.v_carcass_stock with (security_invoker = true) as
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
       exists (select 1 from public.transfers t where t.carcass_id = c.id and t.status = 'pending') as transfer_pending
  from public.carcasses c
  join public.branches b on b.id = c.branch_id
  left join lateral (
    select sum(m.weight) as total_kg,
           sum(m.weight) filter (where m.kind = 'meat_sale') as meat_kg,
           sum(m.amount) filter (where m.kind = 'meat_sale') as meat_rev,
           sum(m.weight) filter (where m.kind = 'sweets')    as sweets_kg,
           sum(m.amount) filter (where m.kind = 'sweets')    as sweets_rev,
           sum(m.weight) filter (where m.kind = 'sweets' and m.is_free) as sweets_free_kg,
           sum(m.weight) filter (where m.kind = 'offcut')    as offcut_kg,
           sum(m.amount) filter (where m.kind = 'offcut')    as offcut_rev,
           sum(m.weight) filter (where m.kind = 'count_adj')   as count_adj_kg,
           sum(m.weight) filter (where m.kind = 'closing_adj') as closing_adj_kg,
           count(*) filter (where m.kind in ('meat_sale','sweets','offcut')) as ops,
           max(m.created_at) as last_at
      from public.movements m
     where m.carcass_id = c.id and m.status = 'active'
  ) s on true;

create view public.v_carcass_profit with (security_invoker = true) as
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

create view public.v_movements with (security_invoker = true) as
select m.id, m.carcass_id, c.code as carcass_code, c.kind as carcass_kind,
       m.branch_id, m.shift_id, m.kind, m.product_type_id, pt.name as product_name,
       m.weight, m.unit_price, m.amount, m.is_free, m.over_limit, m.note,
       m.status, m.void_reason, m.created_by, m.created_at, m.updated_by, m.updated_at,
       (m.created_at at time zone 'Asia/Riyadh')::date as day,
       round(k.total_cost / c.original_weight, 4) as cost_per_kg,
       round(m.weight * k.total_cost / c.original_weight, 2) as cogs
  from public.movements m
  join public.carcasses c on c.id = m.carcass_id
  left join public.product_types pt on pt.id = m.product_type_id
  left join public.v_carcass_cost k on k.carcass_id = m.carcass_id;

-- ---------------------------------------------------------------------
-- 16) الصلاحيات (Row Level Security)
-- ---------------------------------------------------------------------
alter table public.branches      enable row level security;
alter table public.profiles      enable row level security;
alter table public.product_types enable row level security;
alter table public.carcasses     enable row level security;
alter table public.carcass_costs enable row level security;
alter table public.shifts        enable row level security;
alter table public.movements     enable row level security;
alter table public.shift_counts  enable row level security;
alter table public.transfers     enable row level security;
alter table public.notifications enable row level security;
alter table public.audit_log     enable row level security;

create policy branches_read on public.branches for select to authenticated using (true);

create policy profiles_read on public.profiles for select to authenticated
  using (public.is_active_user() or id = auth.uid());

create policy pt_read  on public.product_types for select to authenticated using (public.is_active_user());
create policy pt_ins   on public.product_types for insert to authenticated with check (public.is_manager());
create policy pt_upd   on public.product_types for update to authenticated using (public.is_manager()) with check (public.is_manager());

create policy carc_read on public.carcasses for select to authenticated using (public.is_active_user());
create policy carc_upd  on public.carcasses for update to authenticated using (public.is_manager()) with check (public.is_manager());

create policy cost_read on public.carcass_costs for select to authenticated using (public.is_manager());

create policy shifts_read on public.shifts for select to authenticated using (public.is_active_user());

create policy mv_read on public.movements for select to authenticated using (public.is_active_user());
create policy mv_ins  on public.movements for insert to authenticated with check (public.is_active_user());
create policy mv_upd  on public.movements for update to authenticated
  using (public.is_manager() or created_by = auth.uid())
  with check (public.is_manager() or created_by = auth.uid());

create policy sc_read on public.shift_counts for select to authenticated using (public.is_active_user());
create policy tr_read on public.transfers    for select to authenticated using (public.is_active_user());

create policy nt_read on public.notifications for select to authenticated using (public.is_manager());
create policy nt_upd  on public.notifications for update to authenticated using (public.is_manager()) with check (public.is_manager());

create policy audit_read on public.audit_log for select to authenticated using (public.is_manager());

-- صلاحيات الجداول: لا حذف لأي أحد، ولا شيء للزوار غير المسجلين
revoke all on all tables    in schema public from anon;
revoke all on all sequences in schema public from anon;
revoke insert, update, delete, truncate on all tables in schema public from authenticated;
grant select on all tables in schema public to authenticated;
grant insert, update on public.movements, public.product_types to authenticated;
grant update (read_at, read_by) on public.notifications to authenticated;
grant update (original_weight, received_at, note) on public.carcasses to authenticated;
grant usage, select on all sequences in schema public to authenticated;

revoke execute on all functions in schema public from public, anon;
-- دوال داخلية: لا تُستدعى مباشرة من التطبيق
revoke execute on function public.notify(text, text, smallint, bigint, text, text, jsonb),
                          public.open_shift_for(smallint), public.handle_new_user()
  from authenticated;
grant execute on function
  public.is_manager(), public.is_active_user(), public.can_enter_cost(), public.carcass_remaining(bigint),
  public.close_shift(smallint, jsonb, text),
  public.request_transfer(bigint, smallint, text), public.decide_transfer(bigint, boolean, text),
  public.add_carcasses(text, numeric, smallint, numeric, int, timestamptz, text, text),
  public.set_purchase_cost(bigint, numeric), public.add_extra_cost(bigint, text, numeric), public.void_cost(bigint),
  public.close_carcass(bigint, text), public.reopen_carcass(bigint),
  public.admin_update_user(uuid, text, text, boolean, boolean)
to authenticated;

-- ---------------------------------------------------------------------
-- 17) التحديث اللحظي (Realtime)
-- ---------------------------------------------------------------------
alter publication supabase_realtime add table
  public.movements, public.carcasses, public.transfers, public.notifications, public.shifts;


-- ---------------------------------------------------------------------
-- 18) تحديثات لاحقة
-- ---------------------------------------------------------------------

create or replace function public.trg_carcasses_before() returns trigger
language plpgsql security definer set search_path = public as $$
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
  return new;
end $$;

drop function if exists public.add_carcasses(text, numeric, smallint, numeric, int, timestamptz, text, text);

create or replace function public.add_carcasses(
  p_kind text, p_weight numeric, p_branch smallint,
  p_purchase_cost numeric default null, p_count int default 1,
  p_received_at timestamptz default null, p_source text default 'purchase', p_note text default null,
  p_code text default null)
returns table (id bigint, code text)
language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_code text; v_name text; i int; n int := coalesce(p_count, 1);
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if p_purchase_cost is not null and not can_enter_cost() then
    raise exception 'ليس لديك صلاحية إدخال سعر الشراء';
  end if;
  if n < 1 or n > 50 then raise exception 'العدد غير صحيح'; end if;
  v_name := nullif(btrim(coalesce(p_code, '')), '');
  perform set_config('app.internal', 'on', true);
  for i in 1..n loop
    insert into carcasses (code, kind, original_weight, branch_id, origin_branch_id, source, received_at, note, created_by)
    values (case when v_name is null then null when n = 1 then v_name else v_name || ' - ' || i end,
            p_kind, p_weight, p_branch, p_branch, coalesce(p_source, 'purchase'),
            coalesce(p_received_at, now()), p_note, auth.uid())
    returning carcasses.id, carcasses.code into v_id, v_code;
    if p_purchase_cost is not null then
      insert into carcass_costs (carcass_id, kind, description, amount, created_by)
      values (v_id, 'purchase', 'سعر الشراء', p_purchase_cost, auth.uid());
    end if;
    id := v_id; code := v_code; return next;
  end loop;
  perform set_config('app.internal', 'off', true);
end $$;

revoke execute on function public.add_carcasses(text, numeric, smallint, numeric, int, timestamptz, text, text, text) from public, anon;
grant execute on function public.add_carcasses(text, numeric, smallint, numeric, int, timestamptz, text, text, text) to authenticated;
grant update (code) on public.carcasses to authenticated;


-- =====================================================================
-- 19) تحديث 02 — اليومية والتسليم والآجل (نفس محتوى migration_02_daybook.sql)
-- =====================================================================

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


-- =====================================================================
-- 20) تحديث 03 — أصناف برّه وزن الذبيحة (نفس محتوى migration_03_outside_weight.sql)
-- =====================================================================

-- 1) إعداد لكل صنف + علامة على كل عملية
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'product_types' and column_name = 'in_carcass_weight') then
    alter table public.product_types add column in_carcass_weight boolean not null default true;
    -- الافتراضي: الأعضاء الداخلية بتيجي منفصلة عن وزن العجل
    update public.product_types set in_carcass_weight = false
     where category = 'sweets' and name in ('كبدة', 'كلاوي', 'قلب', 'فشة', 'طحال', 'كوارع');
  end if;
end $$;
alter table public.movements add column if not exists in_weight boolean not null default true;

-- 2) المتبقي = الأصلي − اللي خرج من جوه الوزن بس
create or replace function public.carcass_remaining(p_id bigint) returns numeric
language sql stable security definer set search_path = public as $$
  select c.original_weight - coalesce((select sum(m.weight) from movements m
                                        where m.carcass_id = c.id and m.status = 'active' and m.in_weight), 0)
  from carcasses c where c.id = p_id;
$$;

-- 3) قواعد العمليات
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
    if c.status = 'closed' and not v_int and new.kind not in ('sweets','offcut') then
      raise exception 'الذبيحة % منتهية — تقدر تبيع منها حلويات وخوارج بس', c.code;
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
    if c.status = 'closed' and not v_int and (old.in_weight or new.kind not in ('sweets','offcut')) then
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

  -- هل الصنف جوه وزن الذبيحة؟ (الكبدة والكلاوي مثلاً برّه الوزن — ما بتنقصش المتبقي)
  if new.kind in ('sweets','offcut') then
    if c.status = 'closed' then
      if tg_op = 'INSERT' or not v_int then new.in_weight := false; end if;   -- بعد الانتهاء: إيراد بس
    elsif tg_op = 'INSERT' or new.product_type_id is distinct from old.product_type_id or new.carcass_id <> old.carcass_id then
      select coalesce(pt.in_carcass_weight, true) into new.in_weight from product_types pt where pt.id = new.product_type_id;
    else
      new.in_weight := old.in_weight;
    end if;
  else
    new.in_weight := true;
  end if;

  -- التجاوز: لا يمنع البيع، فقط يعلّم العملية
  new.over_limit := false;
  if new.status = 'active' and new.in_weight and new.kind in ('meat_sale','sweets','offcut') then
    select c.original_weight - coalesce(sum(m.weight), 0) into v_rem
      from movements m
     where m.carcass_id = new.carcass_id and m.status = 'active' and m.in_weight
       and (tg_op = 'INSERT' or m.id <> new.id);
    new.over_limit := (v_rem - new.weight) < 0;
  end if;
  return new;
end $$;

-- 4) العروض
drop view if exists public.v_carcass_profit;
drop view if exists public.v_carcass_stock;
drop view if exists public.v_movements;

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
       coalesce(s.discount, 0) as discount,
       coalesce(s.out_kg, 0) as out_weight_kg
  from public.carcasses c
  join public.branches b on b.id = c.branch_id
  left join public.breeds br on br.id = c.breed_id
  left join lateral (
    select sum(m.weight) filter (where m.in_weight) as total_kg,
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
           sum(m.weight) filter (where not m.in_weight) as out_kg,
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

create view public.v_movements with (security_invoker = true) as
select m.id, m.carcass_id, c.code as carcass_code, c.kind as carcass_kind,
       m.branch_id, m.shift_id, m.kind, m.product_type_id, pt.name as product_name,
       m.weight, m.unit_price, m.net_amount as amount, m.is_free, m.over_limit, m.note,
       m.status, m.void_reason, m.created_by, m.created_at, m.updated_by, m.updated_at,
       (m.created_at at time zone 'Asia/Riyadh')::date as day,
       round(k.total_cost / c.original_weight, 4) as cost_per_kg,
       case when m.in_weight then round(m.weight * k.total_cost / c.original_weight, 2) else 0 end as cogs,
       m.amount as gross_amount, m.discount, m.pay_method, m.customer_id, cu.name as customer_name,
       m.order_no, m.estimated, c.breed_id, br.name as breed_name, m.in_weight
  from public.movements m
  join public.carcasses c on c.id = m.carcass_id
  left join public.product_types pt on pt.id = m.product_type_id
  left join public.v_carcass_cost k on k.carcass_id = m.carcass_id
  left join public.customers cu on cu.id = m.customer_id
  left join public.breeds br on br.id = c.breed_id;

-- صلاحيات العروض (نفس القواعد: قراءة بس)
revoke all on public.v_carcass_stock, public.v_carcass_profit, public.v_movements from anon;
revoke insert, update, delete, truncate on public.v_carcass_stock, public.v_carcass_profit, public.v_movements from authenticated;
grant select on public.v_carcass_stock, public.v_carcass_profit, public.v_movements to authenticated;

notify pgrst, 'reload schema';

-- =====================================================================
-- 21) تحديث 04 (v7) — قايمة الخوارج، المرتجع، دفترة، الأسعار الجاهزة (نفس محتوى migration_04_v7.sql)
-- =====================================================================
set check_function_bodies = off;

-- ---------------------------------------------------------------------
-- 1) الأعمدة الجديدة
-- ---------------------------------------------------------------------
alter table public.carcasses     add column if not exists with_head boolean not null default true;
alter table public.product_types add column if not exists is_head   boolean not null default false;
alter table public.movements
  add column if not exists offcut_state     text,
  add column if not exists source_offcut_id bigint references public.movements(id),
  add column if not exists return_of        bigint references public.movements(id);
alter table public.movements alter column carcass_id drop not null;
alter table public.customers
  add column if not exists daftra_code text,
  add column if not exists daftra_name text;

create index if not exists movements_source_offcut_idx on public.movements (source_offcut_id) where source_offcut_id is not null;
create index if not exists movements_return_of_idx     on public.movements (return_of) where return_of is not null;
create index if not exists movements_offcut_pending_idx on public.movements (branch_id) where kind = 'offcut' and offcut_state = 'pending';

-- القيود: المرتجع بالسالب، وخوارج برّه الوزن ممكن من غير وزن
do $$
declare r record;
begin
  for r in select conname from pg_constraint
            where conrelid = 'public.movements'::regclass and contype = 'c'
              and pg_get_constraintdef(oid) ilike '%amount >= %' and conname not in ('mv_amount_chk') loop
    execute format('alter table public.movements drop constraint %I', r.conname);
  end loop;
end $$;
alter table public.movements drop constraint if exists mv_amount_chk;
alter table public.movements add constraint mv_amount_chk check (amount >= 0 or return_of is not null);
alter table public.movements drop constraint if exists mv_discount_chk;
alter table public.movements add constraint mv_discount_chk check (
  (return_of is null and discount >= 0 and discount <= amount) or
  (return_of is not null and discount <= 0 and discount >= amount));
alter table public.movements drop constraint if exists mv_weight_positive;
alter table public.movements add constraint mv_weight_positive check (
  kind in ('count_adj','closing_adj') or weight > 0
  or (return_of is not null and weight < 0)
  or (kind = 'offcut' and not in_weight and weight = 0));
alter table public.movements drop constraint if exists mv_offcut_state_chk;
alter table public.movements add constraint mv_offcut_state_chk check (offcut_state is null or offcut_state in ('pending','done','written_off'));
alter table public.movements drop constraint if exists mv_carcass_needed;
alter table public.movements add constraint mv_carcass_needed check (carcass_id is not null or kind = 'sweets');

-- ---------------------------------------------------------------------
-- 2) أصناف الحلويات: رأس، كبدة وقلب، كوارع، عظم
-- ---------------------------------------------------------------------
do $$ begin
  if not exists (select 1 from public.product_types where name = 'عظم' and category = 'sweets') then
    update public.product_types set name = 'عظم' where name = 'عظام' and category = 'sweets';
  end if;
  if not exists (select 1 from public.product_types where name = 'عظم' and category = 'sweets') then
    insert into public.product_types (name, category, applies_to, sort) values ('عظم', 'sweets', 'both', 4);
  end if;
  if not exists (select 1 from public.product_types where name = 'كبدة وقلب' and category = 'sweets') then
    insert into public.product_types (name, category, applies_to, sort, in_carcass_weight) values ('كبدة وقلب', 'sweets', 'both', 2, false);
  end if;
  if not exists (select 1 from public.product_types where name = 'رأس' and category = 'sweets') then
    insert into public.product_types (name, category, applies_to, sort) values ('رأس', 'sweets', 'both', 1);
  end if;
  if not exists (select 1 from public.product_types where name = 'كوارع' and category = 'sweets') then
    insert into public.product_types (name, category, applies_to, sort, in_carcass_weight) values ('كوارع', 'sweets', 'both', 3, false);
  end if;
end $$;
update public.product_types set is_head = (name = 'رأس') where category = 'sweets';
update public.product_types set active = true, sort = 1, in_carcass_weight = true  where category = 'sweets' and name = 'رأس';
update public.product_types set active = true, sort = 2, in_carcass_weight = false where category = 'sweets' and name = 'كبدة وقلب';
update public.product_types set active = true, sort = 3, in_carcass_weight = false where category = 'sweets' and name = 'كوارع';
update public.product_types set active = true, sort = 4, in_carcass_weight = true  where category = 'sweets' and name = 'عظم';
update public.product_types set active = false where category = 'sweets' and name not in ('رأس','كبدة وقلب','كوارع','عظم');
-- الشحم والدهون ما بقتش بتتسجل (وزنها بيطلع في تسوية الإقفال)
update public.product_types set active = false where category = 'offcut';

-- ---------------------------------------------------------------------
-- 3) إضافة ذبيحة: بالرأس ولا من غير
-- ---------------------------------------------------------------------
drop function if exists public.add_carcasses(text, numeric, smallint, numeric, int, timestamptz, text, text, text, int);
create or replace function public.add_carcasses(
  p_kind text, p_weight numeric, p_branch smallint,
  p_purchase_cost numeric default null, p_count int default 1,
  p_received_at timestamptz default null, p_source text default 'purchase', p_note text default null,
  p_code text default null, p_breed int default null, p_with_head boolean default true)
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
    insert into carcasses (code, kind, original_weight, branch_id, origin_branch_id, source, received_at, note, created_by, breed_id, with_head)
    values (case when v_name is null then null when n = 1 then v_name else v_name || ' - ' || i end,
            p_kind, p_weight, p_branch, p_branch, coalesce(p_source, 'purchase'),
            coalesce(p_received_at, now()), nullif(btrim(coalesce(p_note, '')), ''), auth.uid(), p_breed, coalesce(p_with_head, true))
    returning carcasses.id, carcasses.code into v_id, v_code;
    if p_purchase_cost is not null then
      insert into carcass_costs (carcass_id, kind, description, amount, created_by)
      values (v_id, 'purchase', 'سعر الشراء', p_purchase_cost, auth.uid());
    end if;
    id := v_id; code := v_code; return next;
  end loop;
  perform set_config('app.internal', 'off', true);
end $$;

-- الموظف يقدر يعدّل "بالرأس" في ذبيحة ملحمته
grant update (with_head) on public.carcasses to authenticated;

-- ---------------------------------------------------------------------
-- 4) قواعد العمليات
-- ---------------------------------------------------------------------
create or replace function public.trg_movements_before() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  c        carcasses;
  o        movements;
  v_mgr    boolean := is_manager();
  v_int    boolean := is_internal();
  v_rem    numeric;
  v_sh     text;
  v_cat    text;
  v_head   boolean;
  v_st     text;
  v_br     smallint;
begin
  -- تغيير حالة صنف في قايمة الخوارج بس (من جوه البرنامج)
  if tg_op = 'UPDATE' and coalesce(current_setting('app.state_only', true), '') = 'on' then
    v_st := new.offcut_state; new := old; new.offcut_state := v_st; return new;
  end if;

  if not v_int and not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;

  -- المرتجع: بيتسجل من زرار المرتجع بس، وقيمه محسوبة هناك
  if tg_op = 'INSERT' and new.return_of is not null then
    if not v_int then raise exception 'المرتجع بيتسجل من زرار المرتجع'; end if;
    if new.carcass_id is not null then perform 1 from carcasses where id = new.carcass_id for update; end if;
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now(); new.status := 'active'; new.void_reason := null;
    new.updated_by := null; new.updated_at := null; new.over_limit := false; new.offcut_state := null;
    new.shift_id := open_shift_for(new.branch_id);
    return new;
  end if;
  if tg_op = 'UPDATE' and old.return_of is not null then
    if not v_int and not v_mgr then
      if old.created_by is distinct from auth.uid() then raise exception 'لا يمكنك تعديل عملية موظف آخر'; end if;
      select status into v_sh from shifts where id = old.shift_id;
      if v_sh = 'closed' then raise exception 'الوردية اتقفلت — التعديل للمدير فقط'; end if;
    end if;
    if old.status = 'void' and new.status = 'active' and not v_mgr then raise exception 'استرجاع عملية ملغاة للمدير فقط'; end if;
    if new.status = 'void' and old.status = 'active' and coalesce(btrim(new.void_reason), '') = '' and not v_int then
      raise exception 'اكتب سبب الإلغاء';
    end if;
    v_st := new.status; v_sh := new.void_reason;
    new := old; new.status := v_st; new.void_reason := v_sh;
    new.updated_by := auth.uid(); new.updated_at := now();
    return new;
  end if;

  -- بيع من قايمة الخوارج: الذبيحة والصنف من القايمة
  if tg_op = 'INSERT' and new.source_offcut_id is not null then
    select * into o from movements where id = new.source_offcut_id for update;
    if not found or o.kind <> 'offcut' or o.status <> 'active' then raise exception 'الصنف مش في قايمة الخوارج'; end if;
    if o.offcut_state is distinct from 'pending' then raise exception 'الصنف ده اتباع أو اتشطب من القايمة'; end if;
    if new.kind <> 'sweets' then raise exception 'البيع من قايمة الخوارج بيتسجل حلويات'; end if;
    new.carcass_id := o.carcass_id; new.product_type_id := o.product_type_id;
  end if;

  if new.carcass_id is not null then
    select * into c from carcasses where id = new.carcass_id for update;
    if not found then raise exception 'الذبيحة غير موجودة'; end if;
  elsif new.kind <> 'sweets' then
    raise exception 'اختار الذبيحة';
  end if;

  -- الملحمة
  v_br := case when o.id is not null then o.branch_id
               when c.id is not null then c.branch_id
               when tg_op = 'UPDATE' then old.branch_id
               when v_mgr or v_int then new.branch_id
               else my_branch() end;
  if v_br is null then raise exception 'اختار الملحمة'; end if;
  if not v_int and not v_mgr and v_br is distinct from my_branch() then
    if my_branch() is null then raise exception 'حسابك مش مربوط بملحمة — كلّم المدير'; end if;
    raise exception 'الذبيحة % مش في ملحمتك', coalesce(c.code, '');
  end if;

  if tg_op = 'INSERT' then
    if new.kind in ('count_adj','closing_adj') and not v_int then
      raise exception 'فروقات الجرد تتسجل من تسليم واستلام الوردية فقط';
    end if;
    if c.status = 'closed' and not v_int and new.kind not in ('sweets','offcut') then
      raise exception 'الذبيحة % منتهية — تقدر تبيع منها حلويات بس', c.code;
    end if;
    new.branch_id  := v_br;
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now();
    new.status     := 'active';
    new.void_reason := null;
    new.updated_by := null; new.updated_at := null;
    new.shift_id   := open_shift_for(v_br);
    new.offcut_state := case when new.kind = 'offcut' then 'pending' end;
  else
    if not v_int and not v_mgr then
      if old.created_by is distinct from auth.uid() then raise exception 'لا يمكنك تعديل عملية موظف آخر'; end if;
      select status into v_sh from shifts where id = old.shift_id;
      if v_sh = 'closed' then raise exception 'الوردية اتقفلت — التعديل للمدير فقط'; end if;
      if old.status = 'void' then raise exception 'العملية ملغاة بالفعل'; end if;
      if new.carcass_id is distinct from old.carcass_id then raise exception 'تغيير الذبيحة للمدير فقط'; end if;
    end if;
    if old.kind in ('count_adj','closing_adj') and not v_int then
      raise exception 'فروقات الجرد لا تُعدّل يدوياً';
    end if;
    if new.kind <> old.kind then raise exception 'لا يمكن تغيير نوع العملية — ألغها وسجل عملية جديدة'; end if;
    if old.status = 'void' and new.status = 'active' and not v_mgr then raise exception 'استرجاع عملية ملغاة للمدير فقط'; end if;
    if new.status = 'void' and old.status = 'active' and coalesce(btrim(new.void_reason), '') = '' and not v_int then
      raise exception 'اكتب سبب الإلغاء';
    end if;
    if c.status = 'closed' and not v_int and (old.in_weight or new.kind not in ('sweets','offcut')) then
      raise exception 'الذبيحة % منتهية — أعد فتحها أولاً', c.code;
    end if;
    if new.status = 'void' and old.status = 'active' and old.kind = 'offcut'
       and exists (select 1 from movements x where x.source_offcut_id = old.id and x.status = 'active') then
      raise exception 'الصنف ده اتباع منه — ألغي البيعة الأول';
    end if;
    new.created_by := old.created_by; new.created_at := old.created_at; new.shift_id := old.shift_id;
    new.order_no   := old.order_no; new.source_offcut_id := old.source_offcut_id; new.return_of := old.return_of;
    new.offcut_state := old.offcut_state;
    new.branch_id  := case when new.carcass_id is distinct from old.carcass_id and c.id is not null then c.branch_id else old.branch_id end;
    new.updated_by := auth.uid(); new.updated_at := now();
  end if;

  -- الصنف
  if new.kind in ('sweets','offcut') then
    select category, is_head into v_cat, v_head from product_types where id = new.product_type_id;
    if v_cat is null then raise exception 'اختار الصنف'; end if;
    if not (v_cat = new.kind or (new.kind = 'offcut' and v_cat = 'sweets')) then raise exception 'نوع المنتج لا يتبع هذا القسم'; end if;
    if v_head and c.id is not null and not c.with_head
       and (tg_op = 'INSERT' or new.product_type_id is distinct from old.product_type_id or new.carcass_id is distinct from old.carcass_id) then
      raise exception '% اتوزن من غير رأس — مفيش رأس تتباع منه', c.code;
    end if;
    if tg_op = 'INSERT' and new.kind = 'sweets' and new.source_offcut_id is null and c.id is not null
       and exists (select 1 from movements x where x.carcass_id = c.id and x.kind = 'offcut' and x.status = 'active'
                    and x.offcut_state = 'pending' and x.product_type_id = new.product_type_id) then
      raise exception 'الصنف ده من % في قايمة الخوارج — بيعه من القايمة', c.code;
    end if;
  end if;

  -- التسعير
  if new.kind = 'meat_sale' then
    if new.unit_price is null then raise exception 'اكتب سعر الكيلو'; end if;
    new.is_free := false; new.product_type_id := null;
    new.amount := round(new.weight * new.unit_price, 2);
  elsif new.kind = 'offcut' then
    -- الخوارج: بتطلع من العجل لقايمة الخوارج من غير فلوس
    new.is_free := true; new.amount := 0; new.unit_price := null;
  elsif new.kind = 'sweets' then
    if new.is_free then
      new.amount := 0; new.unit_price := null;
    elsif new.unit_price is not null then
      new.amount := round(new.weight * new.unit_price, 2);
    end if;
  else
    new.amount := 0; new.unit_price := null; new.is_free := false; new.product_type_id := null;
  end if;

  -- طريقة الدفع والخصم
  if new.kind in ('meat_sale','sweets') then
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

  -- جوه وزن الذبيحة ولا برّه؟
  if new.kind in ('sweets','offcut') then
    if new.source_offcut_id is not null or c.id is null then
      new.in_weight := false;                       -- من القايمة (اتخصمت قبل كده) أو من غير ذبيحة
    elsif c.status = 'closed' then
      if tg_op = 'INSERT' or not v_int then new.in_weight := false; end if;
    elsif tg_op = 'INSERT' or new.product_type_id is distinct from old.product_type_id or new.carcass_id is distinct from old.carcass_id then
      select coalesce(pt.in_carcass_weight, true) into new.in_weight from product_types pt where pt.id = new.product_type_id;
    else
      new.in_weight := old.in_weight;
    end if;
    if c.id is null and exists (select 1 from product_types pt where pt.id = new.product_type_id and pt.in_carcass_weight) then
      raise exception 'الصنف ده جوه وزن العجل — اختار العجل اللي اتباع منه';
    end if;
  else
    new.in_weight := true;
  end if;

  -- التجاوز: لا يمنع البيع، فقط يعلّم العملية
  new.over_limit := false;
  if new.status = 'active' and new.in_weight and c.id is not null and new.kind in ('meat_sale','sweets','offcut') then
    select c.original_weight - coalesce(sum(m.weight), 0) into v_rem
      from movements m
     where m.carcass_id = new.carcass_id and m.status = 'active' and m.in_weight
       and (tg_op = 'INSERT' or m.id <> new.id);
    new.over_limit := (v_rem - new.weight) < 0;
  end if;
  return new;
end $$;

create or replace function public.trg_movements_after() returns trigger
language plpgsql security definer set search_path = public as $$
declare c carcasses; v_rem numeric; v_s record;
begin
  if new.carcass_id is null or new.status <> 'active' or not new.in_weight
     or new.kind not in ('meat_sale','sweets','offcut') or new.weight <= 0 then return new; end if;
  if tg_op = 'UPDATE' and old.status = 'active' and old.weight = new.weight and old.carcass_id = new.carcass_id then
    return new;
  end if;
  select * into c from carcasses where id = new.carcass_id;
  v_rem := carcass_remaining(c.id);
  if v_rem <= 0 then
    select coalesce(sum(weight) filter (where kind = 'meat_sale'), 0) meat,
           coalesce(sum(weight) filter (where kind in ('sweets','offcut')), 0) other
      into v_s from movements where carcass_id = c.id and status = 'active' and in_weight;
    perform notify(
      case when v_rem < 0 then 'critical' else 'warning' end,
      case when v_rem < 0 then 'overrun' else 'zero' end,
      c.branch_id, c.id,
      case when v_rem < 0 then 'تجاوز وزن — ' || c.code else 'وصلت للصفر — ' || c.code end,
      format('%s | %s | الأصلي %s كجم | مبيعات اللحم %s كجم | الخوارج والحلويات %s كجم | المتبقي المحسوب %s كجم',
             case c.kind when 'calf' then 'عجل' else 'خروف' end,
             (select name from branches where id = c.branch_id),
             c.original_weight, v_s.meat, v_s.other, v_rem),
      jsonb_build_object('movement_id', new.id, 'remaining', v_rem, 'original', c.original_weight,
                         'meat_kg', v_s.meat, 'other_kg', v_s.other));
  end if;
  return new;
end $$;

-- تغيير حالة صنف في القايمة (داخلي)
create or replace function public.set_offcut_state(p_id bigint, p_state text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform set_config('app.state_only', 'on', true);
  update movements set offcut_state = p_state where id = p_id and kind = 'offcut';
  perform set_config('app.state_only', 'off', true);
end $$;

-- ---------------------------------------------------------------------
-- 5) تسجيل بيعة (مع البيع من قايمة الخوارج و"معرفش")
-- ---------------------------------------------------------------------
drop function if exists public.record_sale(jsonb, text, bigint, numeric, text);
create or replace function public.record_sale(p_lines jsonb, p_pay_method text default 'cash',
                                              p_customer bigint default null, p_paid numeric default null,
                                              p_note text default null, p_branch smallint default null)
returns setof public.movements
language plpgsql security definer set search_path = public as $$
declare
  e jsonb; v_n int; i int; v_branch smallint; v_cb smallint; v_src bigint;
  v_amts numeric[] := '{}'; v_amt numeric; v_tot numeric := 0; v_disc numeric := 0; v_left numeric;
  v_big int := 0; v_d numeric; v_order bigint; r movements; v_w numeric; v_left_kg numeric;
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
    v_src := nullif(e->>'source_offcut_id', '')::bigint;
    if v_src is not null then
      select branch_id into v_cb from movements where id = v_src and kind = 'offcut';
      if v_cb is null then raise exception 'الصنف مش في قايمة الخوارج'; end if;
    elsif nullif(e->>'carcass_id', '') is not null then
      select branch_id into v_cb from carcasses where carcasses.id = (e->>'carcass_id')::bigint;
      if v_cb is null then raise exception 'الذبيحة غير موجودة'; end if;
    else
      v_cb := case when is_manager() then p_branch else my_branch() end;
      if v_cb is null then raise exception 'اختار الملحمة'; end if;
    end if;
    if v_branch is null then v_branch := v_cb;
    elsif v_branch <> v_cb then raise exception 'كل أصناف الطلب لازم تكون من نفس الملحمة'; end if;
    v_w := (e->>'weight')::numeric;
    if v_w is null or v_w <= 0 then raise exception 'الوزن غير صحيح في السطر %', i + 1; end if;
    if coalesce(e->>'kind', '') not in ('meat_sale','sweets') then raise exception 'نوع السطر غير صحيح'; end if;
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
    if v_disc = 0 or v_amts[i] = 0 or i = v_big then v_d := 0;
    else v_d := least(round(v_disc * v_amts[i] / v_tot, 2), v_amts[i]); end if;
    v_left := v_left - v_d;
    v_amts[i] := v_d;
  end loop;
  v_amts[v_big] := v_left;

  for i in 1..v_n loop
    e := p_lines -> (i - 1);
    v_src := nullif(e->>'source_offcut_id', '')::bigint;
    insert into movements (carcass_id, branch_id, kind, product_type_id, weight, unit_price, amount, is_free,
                           pay_method, customer_id, discount, order_no, estimated, note, source_offcut_id)
    values (case when v_src is null then nullif(e->>'carcass_id', '')::bigint end, v_branch,
            e->>'kind', (e->>'product_type_id')::int, (e->>'weight')::numeric,
            (e->>'unit_price')::numeric, coalesce((e->>'amount')::numeric, 0), coalesce((e->>'is_free')::boolean, false),
            p_pay_method, case when p_pay_method = 'credit' then p_customer end, v_amts[i], v_order,
            coalesce((e->>'estimated')::boolean, false),
            coalesce(nullif(btrim(e->>'note'), ''), nullif(btrim(p_note), '')), v_src)
    returning * into r;
    if v_src is not null then
      select o.weight - coalesce((select sum(x.weight) from movements x where x.source_offcut_id = o.id and x.status = 'active'), 0)
        into v_left_kg from movements o where o.id = v_src;
      if coalesce((e->>'offcut_done')::boolean, true) or (v_left_kg is not null and v_left_kg <= 0.0005
                                                          and (select weight from movements where id = v_src) > 0) then
        perform set_offcut_state(v_src, 'done');
      end if;
    end if;
    return next r;
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 6) قايمة الخوارج: طلّع من العجل / شطب
-- ---------------------------------------------------------------------
create or replace function public.extract_offcut(p_carcass bigint, p_product int, p_weight numeric default null, p_note text default null)
returns public.movements
language plpgsql security definer set search_path = public as $$
declare c carcasses; pt product_types; r movements; v_in boolean;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  select * into c from carcasses where id = p_carcass;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
  select * into pt from product_types where id = p_product;
  if not found or pt.category <> 'sweets' or not pt.active then raise exception 'الصنف غير صحيح'; end if;
  v_in := pt.in_carcass_weight and c.status = 'active';
  if v_in and coalesce(p_weight, 0) <= 0 then raise exception 'اكتب وزن %', pt.name; end if;
  if coalesce(p_weight, 0) < 0 then raise exception 'الوزن غير صحيح'; end if;
  if pt.is_head and exists (select 1 from movements m join product_types x on x.id = m.product_type_id
                             where m.carcass_id = c.id and m.status = 'active' and m.return_of is null and x.is_head
                               and m.kind in ('offcut','sweets') and m.source_offcut_id is null) then
    raise exception 'رأس % اتسجلت قبل كده', c.code;
  end if;
  insert into movements (carcass_id, kind, product_type_id, weight, is_free, amount, note)
  values (p_carcass, 'offcut', p_product, coalesce(p_weight, 0), true, 0, nullif(btrim(coalesce(p_note, '')), ''))
  returning * into r;
  return r;
end $$;

create or replace function public.write_off_offcut(p_id bigint, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare o movements; v_code text; v_name text;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  select * into o from movements where id = p_id and kind = 'offcut' for update;
  if not found or o.status <> 'active' then raise exception 'الصنف مش في القايمة'; end if;
  if o.offcut_state <> 'pending' then raise exception 'الصنف ده اتقفل قبل كده'; end if;
  if not can_branch(o.branch_id) then raise exception 'الصنف ده مش في ملحمتك'; end if;
  perform set_offcut_state(p_id, 'written_off');
  perform set_config('app.internal', 'on', true);
  update movements set note = coalesce(note || ' — ', '') || 'شطب: ' || btrim(p_reason) where id = p_id;
  perform set_config('app.internal', 'off', true);
  select code into v_code from carcasses where id = o.carcass_id;
  select name into v_name from product_types where id = o.product_type_id;
  perform notify('info', 'offcut_written_off', o.branch_id, o.carcass_id,
                 'شطب من قايمة الخوارج — ' || v_name || ' ' || coalesce(v_code, ''),
                 btrim(p_reason), jsonb_build_object('movement_id', p_id));
end $$;

-- ---------------------------------------------------------------------
-- 7) مرتجع المبيعات
--  p_items = [{"id": رقم سطر البيع, "weight": الكمية الراجعة}]
--  p_restock: اللحمة رجعت للعجل (تتضاف لوزنه) ولا تالفة
-- ---------------------------------------------------------------------
create or replace function public.record_return(p_items jsonb, p_restock boolean default true, p_note text default null)
returns setof public.movements
language plpgsql security definer set search_path = public as $$
declare
  e jsonb; o movements; r movements; v_kg numeric; v_done numeric; v_left numeric; v_ratio numeric;
  v_amt numeric; v_disc numeric; v_ramt numeric; v_rdisc numeric; v_restock boolean; v_cst text;
  v_total numeric := 0; v_order bigint; v_branch smallint; v_mgr boolean := is_manager(); v_codes text := '';
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'اختار اللي راجع';
  end if;
  for e in select * from jsonb_array_elements(p_items) loop
    select * into o from movements where id = (e->>'id')::bigint for update;
    if not found or o.status <> 'active' or o.return_of is not null or o.kind not in ('meat_sale','sweets') then
      raise exception 'سطر البيع غير صحيح';
    end if;
    if o.is_free then raise exception 'السطر ده من غير فلوس — مفيش مرتجع'; end if;
    if v_branch is null then v_branch := o.branch_id; v_order := o.order_no;
    elsif v_branch <> o.branch_id then raise exception 'المرتجع لازم يكون من فاتورة واحدة'; end if;
    if not v_mgr then
      if o.branch_id is distinct from my_branch() then raise exception 'الفاتورة دي مش من ملحمتك'; end if;
      if o.created_at < now() - interval '7 days' then raise exception 'مرتجع فاتورة أقدم من 7 أيام للمدير بس'; end if;
    end if;
    v_kg := (e->>'weight')::numeric;
    select coalesce(-sum(weight), 0), coalesce(-sum(amount), 0), coalesce(-sum(discount), 0)
      into v_done, v_ramt, v_rdisc
      from movements where return_of = o.id and status = 'active';
    v_left := o.weight - v_done;
    if v_kg is null or v_kg <= 0 then raise exception 'اكتب الكمية الراجعة'; end if;
    if v_kg > v_left + 0.0005 then raise exception 'الراجع (%) أكبر من اللي اتباع (%)', v_kg, v_left; end if;
    if v_kg >= v_left - 0.0005 then
      v_kg := v_left; v_amt := -(o.amount - v_ramt); v_disc := -(o.discount - v_rdisc);
    else
      v_ratio := v_kg / o.weight;
      v_amt  := -round(case when o.unit_price is not null then v_kg * o.unit_price else o.amount * v_ratio end, 2);
      v_disc := -round(o.discount * v_ratio, 2);
      if v_disc < v_amt then v_disc := v_amt; end if;
    end if;
    select status into v_cst from carcasses where id = o.carcass_id;
    v_restock := coalesce(p_restock, true) and o.in_weight and v_cst = 'active';
    perform set_config('app.internal', 'on', true);
    insert into movements (carcass_id, branch_id, kind, product_type_id, weight, unit_price, amount, is_free,
                           pay_method, customer_id, discount, order_no, estimated, note, return_of, in_weight, source_offcut_id)
    values (o.carcass_id, o.branch_id, o.kind, o.product_type_id, -v_kg, o.unit_price, v_amt, false,
            o.pay_method, o.customer_id, v_disc, o.order_no, false,
            'مرتجع' || case when coalesce(p_restock, true) then '' else ' (تالف)' end
              || coalesce(' — ' || nullif(btrim(p_note), ''), ''),
            o.id, v_restock, o.source_offcut_id)
    returning * into r;
    perform set_config('app.internal', 'off', true);
    if o.source_offcut_id is not null and coalesce(p_restock, true) then
      perform set_offcut_state(o.source_offcut_id, 'pending');
    end if;
    v_total := v_total + (v_amt - v_disc);
    v_codes := v_codes || case when v_codes = '' then '' else '، ' end
               || coalesce((select code from carcasses where id = o.carcass_id), (select name from product_types where id = o.product_type_id), '')
               || ': ' || trim(to_char(v_kg, 'FM999990.000')) || ' كجم';
    return next r;
  end loop;
  perform notify('info', 'sale_return', v_branch, null,
                 'مرتجع ' || trim(to_char(-v_total, 'FM999999990.00')) || ' ر.س — فاتورة #' || coalesce(v_order::text, '-'),
                 v_codes || case when coalesce(p_restock, true) then ' — رجعت للعجل' else ' — تالفة' end
                   || coalesce(' | ' || nullif(btrim(p_note), ''), ''),
                 jsonb_build_object('order_no', v_order, 'amount', -v_total));
end $$;

-- ---------------------------------------------------------------------
-- 8) التحويل: قيمته بتظهر للمدير
-- ---------------------------------------------------------------------
create or replace function public.decide_transfer(p_id bigint, p_approve boolean, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare t transfers; c carcasses; v_rem numeric; v_cost numeric; v_val numeric;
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

  select sum(amount) into v_cost from carcass_costs where carcass_id = c.id and status = 'active';
  v_val := case when v_cost is not null then round(v_rem * v_cost / c.original_weight, 2) end;

  perform notify('info', 'transfer_approved', t.to_branch, c.id,
                 'تم تحويل ' || c.code,
                 format('من %s إلى %s | %s كجم', (select name from branches where id = t.from_branch),
                        (select name from branches where id = t.to_branch), v_rem)
                 || case when v_val is not null then format(' × %s = %s ر.س | تكلفة %s ↓ %s وتكلفة %s ↑ %s',
                        round(v_cost / c.original_weight, 2), v_val,
                        (select name from branches where id = t.from_branch), v_val,
                        (select name from branches where id = t.to_branch), v_val)
                         else ' | سعر الشراء مش متسجل — القيمة هتتحسب لما يتسجل' end,
                 jsonb_build_object('transfer_id', p_id, 'weight', v_rem, 'value', v_val));
end $$;

-- ---------------------------------------------------------------------
-- 9) الإعدادات العامة (أسعار جاهزة، مسح التجربة)
-- ---------------------------------------------------------------------
create table if not exists public.app_settings (
  key        text primary key,
  value      jsonb not null,
  updated_by uuid references public.profiles(id),
  updated_at timestamptz not null default now()
);
insert into public.app_settings (key, value) values
  ('price_calf',  '[55, 60, 65, 70]'::jsonb),
  ('price_sheep', '[55, 60, 65, 70]'::jsonb),
  ('allow_reset', 'true'::jsonb),
  ('offcut_alert_days', '7'::jsonb)
on conflict (key) do nothing;

-- ---------------------------------------------------------------------
-- 10) دفترة: الحسابات والقواعد والتصنيف (للمدير بس)
-- ---------------------------------------------------------------------
create table if not exists public.daftra_accounts (
  id        serial primary key,
  branch_id smallint references public.branches(id),      -- فاضي = للملحمتين
  code      text not null,
  name      text not null,
  active    boolean not null default true
);
create unique index if not exists daftra_accounts_uq on public.daftra_accounts (coalesce(branch_id, 0), code);

create table if not exists public.daftra_defaults (
  branch_id smallint not null references public.branches(id),
  key       text not null,
  code      text,
  name      text,
  primary key (branch_id, key)
);

create table if not exists public.daftra_rules (
  id         serial primary key,
  branch_id  smallint not null references public.branches(id),
  pattern    text not null,
  code       text not null,
  name       text not null,
  created_by uuid references public.profiles(id) default auth.uid(),
  created_at timestamptz not null default now()
);
create unique index if not exists daftra_rules_uq on public.daftra_rules (branch_id, btrim(pattern));

create table if not exists public.cash_entry_daftra (
  entry_id      bigint primary key references public.cash_entries(id) on delete cascade,
  code          text,
  name          text,
  classified_by uuid references public.profiles(id) default auth.uid(),
  classified_at timestamptz not null default now()
);

create table if not exists public.daftra_exports (
  branch_id   smallint not null references public.branches(id),
  day         date not null,
  exported_by uuid references public.profiles(id) default auth.uid(),
  exported_at timestamptz not null default now(),
  primary key (branch_id, day)
);

-- الحسابات من دليل حسابات دفترة (ملحمة ذياب = 1، ملحمة القمة = 2)
insert into public.daftra_accounts (branch_id, code, name) values
  (1, '55001', 'مصروفات مذبح ومسلخ ( الملحمة)'), (1, '55002', 'مصروف أدوات ومستلزمات ( الملحمة)'),
  (1, '55003', 'مصروف اعاشة الموظفين ( الملحمة )'), (1, '55004', 'مصروف ضيافة ( الملحمة)'),
  (1, '55005', 'مصروف تأمين وكارت صحي ( الملحمة)'), (1, '55006', 'مصروف كهرباء ( الملحمة)'),
  (1, '55007', 'مصروف رواتب ( الملحمة)'), (1, '55008', 'مصروف إيجار ( الملحمة )'),
  (1, '55009', 'مصروف مخالفات ( الملحمة )'), (1, '55010', 'مصروف هدايا وإكراميات ( الملحمة )'),
  (1, '55011', 'مصروف صيانة ( الملحمة )'), (1, '55012', 'مصروف هاتف وإنترنت ( الملحمة )'),
  (1, '55013', 'مصروف نظافة ( الملحمة )'), (1, '55014', 'مصروف وقود ومواصلات ( الملحمة )'),
  (2, '56001', 'مسلخ ( القمة )'), (2, '56002', 'وقود ومواصلات ( القمة )'), (2, '56003', 'رواتب ( القمة )'),
  (2, '56004', 'ضيافة ( القمة )'), (2, '56005', 'مستلزمات الملحمة ( القمة )'), (2, '56006', 'اعاشة العمال ( القمة )'),
  (2, '56007', 'صيانة ( القمة )'), (2, '56008', 'إيجار ( القمة )'), (2, '56009', 'مصروف تأمين وكرت صحي ( القمة )'),
  (2, '56010', 'نظافة ( القمة )'),
  (null, '2211017', 'حلقة ذياب الشهري'), (null, '1211', 'مسحوبات المالك'),
  (null, '1208', 'عجز وزيادة الصندوق'), (null, '12041021', 'عميل نقدي')
on conflict do nothing;

insert into public.daftra_defaults (branch_id, key, code, name) values
  (1, 'sales', '413', 'مبيعات ( الملحمة )'),   (2, 'sales', '414', 'مبيعات ( القمة )'),
  (1, 'cash', '1214001', 'صندوق الملحمة'),      (2, 'cash', '1220001', 'صندوق فرع القمة'),
  (1, 'card', '12041020', 'شبكة ذياب'),         (2, 'card', '1214002', 'البنك الراجحي ( الملحمة )'),
  (1, 'diff', '1208', 'عجز وزيادة الصندوق'),   (2, 'diff', '1208', 'عجز وزيادة الصندوق'),
  (1, 'livestock', '2211017', 'حلقة ذياب الشهري'), (2, 'livestock', '2211017', 'حلقة ذياب الشهري'),
  (1, 'allowance', '55007', 'مصروف رواتب ( الملحمة)'), (2, 'allowance', '56003', 'رواتب ( القمة )'),
  (1, 'withdrawal', '1211', 'مسحوبات المالك'),  (2, 'withdrawal', '1211', 'مسحوبات المالك')
on conflict do nothing;

insert into public.daftra_rules (branch_id, pattern, code, name, created_by) values
  (1, 'وجبات', '55003', 'مصروف اعاشة الموظفين ( الملحمة )', null), (1, 'اعاشة', '55003', 'مصروف اعاشة الموظفين ( الملحمة )', null),
  (1, 'مسلخ', '55001', 'مصروفات مذبح ومسلخ ( الملحمة)', null),     (1, 'مذبح', '55001', 'مصروفات مذبح ومسلخ ( الملحمة)', null),
  (1, 'مستلزمات', '55002', 'مصروف أدوات ومستلزمات ( الملحمة)', null), (1, 'أكياس', '55002', 'مصروف أدوات ومستلزمات ( الملحمة)', null),
  (1, 'ضيافة', '55004', 'مصروف ضيافة ( الملحمة)', null),           (1, 'نظافة', '55013', 'مصروف نظافة ( الملحمة )', null),
  (1, 'رواتب', '55007', 'مصروف رواتب ( الملحمة)', null),            (1, 'راتب', '55007', 'مصروف رواتب ( الملحمة)', null),
  (1, 'صيانة', '55011', 'مصروف صيانة ( الملحمة )', null),           (1, 'كهرباء', '55006', 'مصروف كهرباء ( الملحمة)', null),
  (1, 'بنزين', '55014', 'مصروف وقود ومواصلات ( الملحمة )', null),   (1, 'مواصلات', '55014', 'مصروف وقود ومواصلات ( الملحمة )', null),
  (2, 'وجبات', '56006', 'اعاشة العمال ( القمة )', null),            (2, 'اعاشة', '56006', 'اعاشة العمال ( القمة )', null),
  (2, 'مسلخ', '56001', 'مسلخ ( القمة )', null),                     (2, 'مذبح', '56001', 'مسلخ ( القمة )', null),
  (2, 'مستلزمات', '56005', 'مستلزمات الملحمة ( القمة )', null),     (2, 'أكياس', '56005', 'مستلزمات الملحمة ( القمة )', null),
  (2, 'ضيافة', '56004', 'ضيافة ( القمة )', null),                   (2, 'نظافة', '56010', 'نظافة ( القمة )', null),
  (2, 'رواتب', '56003', 'رواتب ( القمة )', null),                   (2, 'راتب', '56003', 'رواتب ( القمة )', null),
  (2, 'صيانة', '56007', 'صيانة ( القمة )', null),
  (2, 'بنزين', '56002', 'وقود ومواصلات ( القمة )', null),           (2, 'مواصلات', '56002', 'وقود ومواصلات ( القمة )', null)
on conflict do nothing;

-- ---------------------------------------------------------------------
-- 11) مسح بيانات التجربة من الإعدادات (المدير + باسورد دخوله)
-- ---------------------------------------------------------------------
drop function if exists public.reset_trial_data(text, text);
create or replace function public.reset_trial_data(p_password text, p_confirm text, p_dry boolean default false)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare v_hash text;
begin
  if not is_manager() then raise exception 'المسح للمدير بس'; end if;
  if coalesce((select value from app_settings where key = 'allow_reset'), 'false'::jsonb) <> 'true'::jsonb then
    raise exception 'مسح البيانات مقفول من الإعدادات';
  end if;
  if btrim(coalesce(p_confirm, '')) <> 'مسح' then raise exception 'اكتب كلمة "مسح" للتأكيد'; end if;
  select encrypted_password into v_hash from auth.users where id = auth.uid();
  if v_hash is null or coalesce(p_password, '') = '' or crypt(p_password, v_hash) <> v_hash then
    raise exception 'الباسورد غلط';
  end if;
  if coalesce(p_dry, false) then return; end if;   -- تأكيد بس (قبل تنزيل النسخة الاحتياطية)
  truncate table public.notifications, public.audit_log, public.transfers, public.shift_counts,
                 public.cash_entry_daftra, public.daftra_exports, public.cash_entries, public.movements,
                 public.carcass_costs, public.carcasses, public.shifts, public.customers
    restart identity cascade;
  perform setval('public.calf_code_seq', 1, false);
  perform setval('public.sheep_code_seq', 1, false);
  perform setval('public.order_no_seq', 1, false);
end $$;

-- ---------------------------------------------------------------------
-- 12) العروض
-- ---------------------------------------------------------------------
drop view if exists public.v_carcass_profit;
drop view if exists public.v_carcass_stock;
drop view if exists public.v_movements;
drop view if exists public.v_shift_totals;
drop view if exists public.v_offcut_list;
drop view if exists public.v_transfer_values;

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
       coalesce(s.discount, 0) as discount,
       coalesce(s.out_kg, 0) as out_weight_kg,
       c.with_head,
       coalesce(s.pending_offcuts, 0) as pending_offcuts,
       coalesce(s.returns, 0) as returns_amount
  from public.carcasses c
  join public.branches b on b.id = c.branch_id
  left join public.breeds br on br.id = c.breed_id
  left join lateral (
    select sum(m.weight) filter (where m.in_weight) as total_kg,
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
           sum(m.weight) filter (where not m.in_weight) as out_kg,
           count(*) filter (where m.kind in ('meat_sale','sweets','offcut') and m.return_of is null) as ops,
           count(*) filter (where m.kind = 'offcut' and m.offcut_state = 'pending') as pending_offcuts,
           -sum(m.net_amount) filter (where m.return_of is not null) as returns,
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

create view public.v_movements with (security_invoker = true) as
select m.id, m.carcass_id, c.code as carcass_code, c.kind as carcass_kind,
       m.branch_id, m.shift_id, m.kind, m.product_type_id, pt.name as product_name,
       m.weight, m.unit_price, m.net_amount as amount, m.is_free, m.over_limit, m.note,
       m.status, m.void_reason, m.created_by, m.created_at, m.updated_by, m.updated_at,
       (m.created_at at time zone 'Asia/Riyadh')::date as day,
       round(k.total_cost / c.original_weight, 4) as cost_per_kg,
       case when m.in_weight and c.id is not null then round(m.weight * k.total_cost / c.original_weight, 2) else 0 end as cogs,
       m.amount as gross_amount, m.discount, m.pay_method, m.customer_id, cu.name as customer_name,
       m.order_no, m.estimated, c.breed_id, br.name as breed_name, m.in_weight,
       m.return_of, m.source_offcut_id, m.offcut_state, (m.return_of is not null) as is_return, pt.is_head
  from public.movements m
  left join public.carcasses c on c.id = m.carcass_id
  left join public.product_types pt on pt.id = m.product_type_id
  left join public.v_carcass_cost k on k.carcass_id = m.carcass_id
  left join public.customers cu on cu.id = m.customer_id
  left join public.breeds br on br.id = c.breed_id;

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
       coalesce(m.card, 0) + coalesce(e.coll_card, 0) as card_total,
       coalesce(m.ret, 0)      as returns_total,
       coalesce(m.ret_cash, 0) as returns_cash
  from public.shifts s
  left join lateral (
    select sum(x.amount) filter (where x.return_of is null) gross,
           sum(x.discount) filter (where x.return_of is null) disc,
           sum(x.net_amount) net,
           sum(x.net_amount) filter (where x.pay_method = 'cash')   cash,
           sum(x.net_amount) filter (where x.pay_method = 'card')   card,
           sum(x.net_amount) filter (where x.pay_method = 'credit') credit,
           -sum(x.net_amount) filter (where x.return_of is not null) ret,
           -sum(x.net_amount) filter (where x.return_of is not null and x.pay_method = 'cash') ret_cash,
           count(distinct coalesce(x.order_no, -x.id)) filter (where x.return_of is null and (x.kind <> 'offcut' or x.amount > 0)) orders,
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

-- قايمة الخوارج (كل صنف اتطلع من عجل، والمتباع منه)
create view public.v_offcut_list with (security_invoker = true) as
select o.id, o.branch_id, o.carcass_id, c.code as carcass_code, c.kind as carcass_kind,
       o.product_type_id, pt.name as product_name, pt.is_head, o.weight, o.in_weight,
       coalesce(s.sold_kg, 0) as sold_kg, coalesce(s.sold_amount, 0) as sold_amount, coalesce(s.sales, 0) as sales_count,
       case when o.weight > 0 then greatest(o.weight - coalesce(s.sold_kg, 0), 0) end as remaining_kg,
       o.offcut_state, o.note, o.created_by, o.created_at, o.shift_id,
       ((now() at time zone 'Asia/Riyadh')::date - (o.created_at at time zone 'Asia/Riyadh')::date) as age_days
  from public.movements o
  left join public.carcasses c on c.id = o.carcass_id
  left join public.product_types pt on pt.id = o.product_type_id
  left join lateral (
    select sum(x.weight) sold_kg, sum(x.net_amount) sold_amount, count(*) filter (where x.return_of is null) sales
      from public.movements x where x.source_offcut_id = o.id and x.status = 'active'
  ) s on true
 where o.kind = 'offcut' and o.status = 'active' and o.offcut_state is not null;

-- قيمة التحويلات (للمدير)
create view public.v_transfer_values as
select t.id, t.carcass_id, c.code as carcass_code, c.kind as carcass_kind, t.from_branch, t.to_branch,
       t.weight_at_transfer, t.decided_at, t.status,
       round(k.total_cost / c.original_weight, 4) as cost_per_kg,
       round(t.weight_at_transfer * k.total_cost / c.original_weight, 2) as value
  from public.transfers t
  join public.carcasses c on c.id = t.carcass_id
  left join public.v_carcass_cost k on k.carcass_id = t.carcass_id
 where public.is_manager() and t.status = 'approved';

-- ---------------------------------------------------------------------
-- 13) الصلاحيات
-- ---------------------------------------------------------------------
alter table public.app_settings      enable row level security;
alter table public.daftra_accounts   enable row level security;
alter table public.daftra_defaults   enable row level security;
alter table public.daftra_rules      enable row level security;
alter table public.cash_entry_daftra enable row level security;
alter table public.daftra_exports    enable row level security;

drop policy if exists as_read on public.app_settings;
drop policy if exists as_all  on public.app_settings;
create policy as_read on public.app_settings for select to authenticated using (public.is_active_user());
create policy as_all  on public.app_settings for all to authenticated using (public.is_manager()) with check (public.is_manager());

drop policy if exists da_all on public.daftra_accounts;
drop policy if exists dd_all on public.daftra_defaults;
drop policy if exists dr_all on public.daftra_rules;
drop policy if exists cd_all on public.cash_entry_daftra;
drop policy if exists de_all on public.daftra_exports;
create policy da_all on public.daftra_accounts   for all to authenticated using (public.is_manager()) with check (public.is_manager());
create policy dd_all on public.daftra_defaults   for all to authenticated using (public.is_manager()) with check (public.is_manager());
create policy dr_all on public.daftra_rules      for all to authenticated using (public.is_manager()) with check (public.is_manager());
create policy cd_all on public.cash_entry_daftra for all to authenticated using (public.is_manager()) with check (public.is_manager());
create policy de_all on public.daftra_exports    for all to authenticated using (public.is_manager()) with check (public.is_manager());

revoke all on public.app_settings, public.daftra_accounts, public.daftra_defaults, public.daftra_rules,
              public.cash_entry_daftra, public.daftra_exports from anon;
grant select, insert, update, delete on public.app_settings, public.daftra_accounts, public.daftra_defaults,
      public.daftra_rules, public.cash_entry_daftra, public.daftra_exports to authenticated;
grant usage, select on all sequences in schema public to authenticated;

revoke all on public.v_carcass_stock, public.v_carcass_profit, public.v_movements, public.v_shift_totals,
              public.v_offcut_list, public.v_transfer_values from anon;
revoke insert, update, delete, truncate on public.v_carcass_stock, public.v_carcass_profit, public.v_movements,
              public.v_shift_totals, public.v_offcut_list, public.v_transfer_values from authenticated;
grant select on public.v_carcass_stock, public.v_carcass_profit, public.v_movements, public.v_shift_totals,
              public.v_offcut_list, public.v_transfer_values to authenticated;

drop trigger if exists audit_app_settings on public.app_settings;
create trigger audit_app_settings after insert or update or delete on public.app_settings for each row execute function public.trg_audit();

revoke execute on function public.set_offcut_state(bigint, text) from public, anon, authenticated;
revoke execute on function public.record_sale(jsonb, text, bigint, numeric, text, smallint),
                          public.add_carcasses(text, numeric, smallint, numeric, int, timestamptz, text, text, text, int, boolean),
                          public.extract_offcut(bigint, int, numeric, text), public.write_off_offcut(bigint, text),
                          public.record_return(jsonb, boolean, text), public.reset_trial_data(text, text, boolean)
  from public, anon;
grant execute on function
  public.record_sale(jsonb, text, bigint, numeric, text, smallint),
  public.add_carcasses(text, numeric, smallint, numeric, int, timestamptz, text, text, text, int, boolean),
  public.extract_offcut(bigint, int, numeric, text), public.write_off_offcut(bigint, text),
  public.record_return(jsonb, boolean, text), public.reset_trial_data(text, text, boolean),
  public.decide_transfer(bigint, boolean, text)
to authenticated;

do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'app_settings') then
    alter publication supabase_realtime add table public.app_settings;
  end if;
end $$;

notify pgrst, 'reload schema';

-- =====================================================================
-- 22) تحديث 05 (v7.1) — تحويل جزء من العجل (نفس محتوى migration_05_transfer_part.sql)
-- =====================================================================
set check_function_bodies = off;

-- 1) الأعمدة
alter table public.carcasses add column if not exists parent_id bigint references public.carcasses(id);
alter table public.transfers
  add column if not exists weight_requested numeric(10,3),
  add column if not exists with_head        boolean not null default false,
  add column if not exists child_carcass_id bigint references public.carcasses(id);
create index if not exists carcasses_parent_idx on public.carcasses (parent_id) where parent_id is not null;

-- مصدر الذبيحة: شراء / رصيد افتتاحي / تحويل جزء
do $$
declare r record;
begin
  for r in select conname from pg_constraint where conrelid = 'public.carcasses'::regclass and contype = 'c'
            and pg_get_constraintdef(oid) ilike '%source%' loop
    execute format('alter table public.carcasses drop constraint %I', r.conname);
  end loop;
  for r in select conname from pg_constraint where conrelid = 'public.movements'::regclass and contype = 'c'
            and pg_get_constraintdef(oid) ilike '%meat_sale%sweets%offcut%count_adj%closing_adj%'
            and pg_get_constraintdef(oid) ilike '%kind = ANY%' loop
    execute format('alter table public.movements drop constraint %I', r.conname);
  end loop;
end $$;
alter table public.carcasses drop constraint if exists carc_source_chk;
alter table public.carcasses add constraint carc_source_chk check (source in ('purchase','opening','transfer'));
alter table public.movements drop constraint if exists mv_kind_chk;
alter table public.movements add constraint mv_kind_chk check (kind in ('meat_sale','sweets','offcut','count_adj','closing_adj','transfer_out'));

-- 2) العمليات: "تحويل جزء" بيتسجل من جوه البرنامج بس
create or replace function public.trg_movements_kind_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.kind = 'transfer_out' or (tg_op = 'UPDATE' and old.kind = 'transfer_out') then
    if not is_internal() then raise exception 'تحويل جزء من العجل بيتسجل من شاشة التحويلات بس'; end if;
  end if;
  return new;
end $$;
drop trigger if exists movements_kind_guard on public.movements;
create trigger movements_kind_guard before insert or update on public.movements
  for each row execute function public.trg_movements_kind_guard();

-- 3) تكلفة الأجزاء المحوّلة = وزنها × تكلفة كيلو الأصل (بتتحدّث مع أي تغيير في سعر الأصل)
create or replace function public.sync_child_costs(p_parent bigint) returns void
language plpgsql security definer set search_path = public as $$
declare p carcasses; ch carcasses; v_tot numeric; v_amt numeric; v_old numeric;
begin
  select * into p from carcasses where id = p_parent;
  if not found then return; end if;
  select sum(amount) into v_tot from carcass_costs where carcass_id = p_parent and status = 'active';
  for ch in select * from carcasses where parent_id = p_parent loop
    v_amt := case when v_tot is null then null else round(ch.original_weight * v_tot / p.original_weight, 2) end;
    select amount into v_old from carcass_costs where carcass_id = ch.id and kind = 'purchase' and status = 'active';
    if v_amt is distinct from v_old then
      update carcass_costs set status = 'void' where carcass_id = ch.id and kind = 'purchase' and status = 'active';
      if v_amt is not null then
        insert into carcass_costs (carcass_id, kind, description, amount, created_by)
        values (ch.id, 'purchase', 'تكلفة محوّلة من ' || p.code, v_amt, auth.uid());
      end if;
    end if;
  end loop;
end $$;

create or replace function public.trg_costs_sync() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from carcasses where parent_id = new.carcass_id) then perform sync_child_costs(new.carcass_id); end if;
  return null;
end $$;
drop trigger if exists carcass_costs_sync on public.carcass_costs;
create trigger carcass_costs_sync after insert or update on public.carcass_costs
  for each row execute function public.trg_costs_sync();

create or replace function public.trg_carcass_weight_sync() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.original_weight is distinct from old.original_weight then
    if exists (select 1 from carcasses where parent_id = new.id) then perform sync_child_costs(new.id); end if;
    if new.parent_id is not null then perform sync_child_costs(new.parent_id); end if;
  end if;
  return null;
end $$;
drop trigger if exists carcasses_weight_sync on public.carcasses;
create trigger carcasses_weight_sync after update of original_weight on public.carcasses
  for each row execute function public.trg_carcass_weight_sync();

-- 4) طلب التحويل: العجل كله (p_weight فاضي) أو جزء بالوزن
drop function if exists public.request_transfer(bigint, smallint, text);
create or replace function public.request_transfer(p_carcass bigint, p_to smallint, p_note text default null,
                                                   p_weight numeric default null, p_with_head boolean default false)
returns bigint language plpgsql security definer set search_path = public as $$
declare c carcasses; v_id bigint; v_rem numeric; v_w numeric := p_weight;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  select * into c from carcasses where id = p_carcass for update;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
  if not can_branch(c.branch_id) then raise exception 'الذبيحة دي مش في ملحمتك'; end if;
  if c.status <> 'active' then raise exception 'الذبيحة منتهية'; end if;
  if c.branch_id = p_to then raise exception 'الذبيحة موجودة بالفعل في الملحمة دي'; end if;
  if exists (select 1 from transfers where carcass_id = p_carcass and status = 'pending') then
    raise exception 'فيه تحويل مستني الاستلام للذبيحة % بالفعل', c.code;
  end if;
  v_rem := carcass_remaining(p_carcass);
  if v_w is not null then
    if v_w <= 0 then raise exception 'اكتب الوزن اللي هيتحوّل'; end if;
    if v_w > v_rem + 0.0005 then raise exception 'المتبقي في % (%) أقل من الوزن المحوّل (%)', c.code, v_rem, v_w; end if;
    if v_w >= v_rem - 0.0005 then v_w := null; end if;        -- اللي فاضل كله = تحويل العجل كله
  end if;
  insert into transfers (carcass_id, from_branch, to_branch, weight_at_request, weight_requested, with_head, note, requested_by)
  values (p_carcass, c.branch_id, p_to, coalesce(v_w, v_rem), v_w, coalesce(p_with_head, false) and v_w is not null and c.with_head,
          p_note, auth.uid())
  returning id into v_id;
  perform notify('info', 'transfer_requested', c.branch_id, c.id,
                 'تحويل ' || c.code || case when v_w is null then '' else ' (جزء)' end,
                 format('من %s إلى %s | %s كجم — مستني الاستلام',
                        (select name from branches where id = c.branch_id),
                        (select name from branches where id = p_to), coalesce(v_w, v_rem)),
                 jsonb_build_object('transfer_id', v_id));
  return v_id;
end $$;

-- 5) الاستلام: العجل كله بينتقل، والجزء بيبقى عجل جديد في الملحمة المستلمة
create or replace function public.decide_transfer(p_id bigint, p_approve boolean, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare t transfers; c carcasses; v_rem numeric; v_cost numeric; v_val numeric; v_w numeric;
        v_child bigint; v_code text; v_base text; n int := 1; v_to text; v_from text;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  select * into t from transfers where id = p_id for update;
  if not found then raise exception 'طلب التحويل غير موجود'; end if;
  if t.status <> 'pending' then raise exception 'التحويل اتعامل معاه قبل كده'; end if;
  if p_approve and not can_branch(t.to_branch) then
    raise exception 'الاستلام من الملحمة المستلمة أو المدير';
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
  select name into v_from from branches where id = t.from_branch;
  select name into v_to from branches where id = t.to_branch;
  select sum(amount) into v_cost from carcass_costs where carcass_id = c.id and status = 'active';

  perform set_config('app.internal', 'on', true);
  if t.weight_requested is null then
    -- العجل كله
    v_w := v_rem;
    update carcasses set branch_id = t.to_branch where id = c.id;
  else
    -- جزء: عجل جديد في المستلمة + خصم الوزن من الأصل
    v_w := t.weight_requested;
    if v_w > v_rem + 0.0005 then
      perform set_config('app.internal', 'off', true);
      raise exception 'المتبقي في % دلوقتي (% كجم) أقل من الوزن المحوّل (% كجم) — ارفض التحويل واعمله من جديد', c.code, v_rem, v_w;
    end if;
    v_base := left(c.code, 20) || ' — ' || replace(v_to, 'ملحمة ', '');
    v_code := v_base;
    while exists (select 1 from carcasses where code = v_code) loop
      n := n + 1; v_code := v_base || ' ' || n;
    end loop;
    insert into carcasses (code, kind, original_weight, branch_id, origin_branch_id, source, received_at, note, created_by, breed_id, with_head, parent_id)
    values (v_code, c.kind, v_w, t.to_branch, t.to_branch, 'transfer', now(), 'جزء من ' || c.code || ' (' || v_from || ')',
            auth.uid(), c.breed_id, t.with_head and c.with_head, c.id)
    returning id into v_child;
    if t.with_head and c.with_head then update carcasses set with_head = false where id = c.id; end if;
    insert into movements (carcass_id, kind, weight, note, created_by)
    values (c.id, 'transfer_out', v_w, 'تحويل ' || trim(to_char(v_w, 'FM999990.000')) || ' كجم لـ ' || v_to || ' (' || v_code || ')', auth.uid());
    perform sync_child_costs(c.id);
  end if;
  perform set_config('app.internal', 'off', true);

  update transfers set status = 'approved', weight_at_transfer = v_w, child_carcass_id = v_child,
         decided_by = auth.uid(), decided_at = now(), decision_note = p_note
   where id = p_id;

  v_val := case when v_cost is not null then round(v_w * v_cost / c.original_weight, 2) end;
  perform notify('info', 'transfer_approved', t.to_branch, coalesce(v_child, c.id),
                 'تم استلام ' || coalesce(v_code, c.code),
                 format('من %s إلى %s | %s كجم', v_from, v_to, v_w)
                 || case when v_child is not null then ' (جزء من ' || c.code || ')' else '' end
                 || case when v_val is not null then format(' × %s = %s ر.س | تكلفة %s ↓ %s وتكلفة %s ↑ %s',
                        round(v_cost / c.original_weight, 2), v_val, v_from, v_val, v_to, v_val)
                         else ' | سعر الشراء مش متسجل — القيمة هتتحسب لما يتسجل' end,
                 jsonb_build_object('transfer_id', p_id, 'weight', v_w, 'value', v_val, 'child_id', v_child));
end $$;

-- 6) الإقفال: التكلفة الصافية = التكلفة − اللي اتحوّل
create or replace function public.close_carcass(p_id bigint, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare c carcasses; v_rem numeric; v_cost numeric; v_rev numeric; v_tr numeric;
begin
  if not is_manager() then raise exception 'اعتماد الانتهاء للمدير فقط'; end if;
  select * into c from carcasses where id = p_id for update;
  if c.status = 'closed' then raise exception 'الذبيحة معتمدة بالفعل'; end if;
  select sum(amount) into v_cost from carcass_costs
   where carcass_id = p_id and kind = 'purchase' and status = 'active';
  if v_cost is null then
    if c.parent_id is not null then
      raise exception 'أدخل سعر شراء % الأول — تكلفة % بتتحسب منه', (select code from carcasses where id = c.parent_id), c.code;
    end if;
    raise exception 'أدخل سعر شراء الذبيحة % قبل الاعتماد', c.code;
  end if;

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

  select coalesce(sum(net_amount), 0) into v_rev from movements
   where carcass_id = p_id and status = 'active' and kind in ('meat_sale','sweets','offcut');
  select coalesce(sum(amount), 0) into v_cost from carcass_costs where carcass_id = p_id and status = 'active';
  select coalesce(sum(weight), 0) * v_cost / c.original_weight into v_tr from movements
   where carcass_id = p_id and status = 'active' and kind = 'transfer_out';
  v_cost := round(v_cost - v_tr, 2);
  perform notify('info', 'carcass_closed', c.branch_id, p_id,
                 'انتهاء واعتماد ' || c.code || ' — تقرير ربحية جديد',
                 format('الإيرادات %s | التكلفة %s | صافي الربح %s | تسوية الإقفال %s كجم',
                        v_rev, v_cost, v_rev - v_cost, v_rem)
                 || case when v_tr > 0 then format(' | منها اتحوّل بقيمة %s', round(v_tr, 2)) else '' end,
                 jsonb_build_object('revenue', v_rev, 'cost', v_cost, 'profit', v_rev - v_cost, 'closing_adj', v_rem));
end $$;

-- 7) العروض
drop view if exists public.v_carcass_profit;
drop view if exists public.v_carcass_stock;
drop view if exists public.v_movements;
drop view if exists public.v_transfer_values;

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
       coalesce(s.discount, 0) as discount,
       coalesce(s.out_kg, 0) as out_weight_kg,
       c.with_head,
       coalesce(s.pending_offcuts, 0) as pending_offcuts,
       coalesce(s.returns, 0) as returns_amount,
       coalesce(s.transfer_kg, 0) as transfer_out_kg,
       c.parent_id, pc.code as parent_code
  from public.carcasses c
  join public.branches b on b.id = c.branch_id
  left join public.breeds br on br.id = c.breed_id
  left join public.carcasses pc on pc.id = c.parent_id
  left join lateral (
    select sum(m.weight) filter (where m.in_weight) as total_kg,
           sum(m.weight)     filter (where m.kind = 'meat_sale') as meat_kg,
           sum(m.net_amount) filter (where m.kind = 'meat_sale') as meat_rev,
           sum(m.weight)     filter (where m.kind = 'sweets')    as sweets_kg,
           sum(m.net_amount) filter (where m.kind = 'sweets')    as sweets_rev,
           sum(m.weight)     filter (where m.kind = 'sweets' and m.is_free) as sweets_free_kg,
           sum(m.weight)     filter (where m.kind = 'offcut')    as offcut_kg,
           sum(m.net_amount) filter (where m.kind = 'offcut')    as offcut_rev,
           sum(m.weight)     filter (where m.kind = 'count_adj')   as count_adj_kg,
           sum(m.weight)     filter (where m.kind = 'closing_adj') as closing_adj_kg,
           sum(m.weight)     filter (where m.kind = 'transfer_out') as transfer_kg,
           sum(m.discount) as discount,
           sum(m.weight) filter (where not m.in_weight) as out_kg,
           count(*) filter (where m.kind in ('meat_sale','sweets','offcut') and m.return_of is null) as ops,
           count(*) filter (where m.kind = 'offcut' and m.offcut_state = 'pending') as pending_offcuts,
           -sum(m.net_amount) filter (where m.return_of is not null) as returns,
           max(m.created_at) as last_at
      from public.movements m
     where m.carcass_id = c.id and m.status = 'active'
  ) s on true
 where public.carcass_visible(c.id, c.branch_id, c.origin_branch_id);

-- total_cost = التكلفة كلها، net_cost = بعد خصم اللي اتحوّل للملحمة التانية
create view public.v_carcass_profit as
select s.*,
       k.purchase_cost, k.extra_cost, k.total_cost,
       round(k.total_cost / s.original_weight, 4) as cost_per_kg,
       round(s.transfer_out_kg * k.total_cost / s.original_weight, 2) as transfer_out_value,
       round(k.total_cost - s.transfer_out_kg * k.total_cost / s.original_weight, 2) as net_cost,
       round((s.original_weight - s.remaining_kg - s.transfer_out_kg) * k.total_cost / s.original_weight, 2) as cogs_to_date,
       round(s.remaining_kg * k.total_cost / s.original_weight, 2) as inventory_value,
       round(s.revenue - (s.original_weight - s.remaining_kg - s.transfer_out_kg) * k.total_cost / s.original_weight, 2) as profit_to_date,
       case when s.status = 'closed' then round(s.revenue - k.total_cost + s.transfer_out_kg * k.total_cost / s.original_weight, 2) end as final_profit,
       case when s.status = 'closed' and k.total_cost - s.transfer_out_kg * k.total_cost / s.original_weight > 0
            then round(100 * (s.revenue - k.total_cost + s.transfer_out_kg * k.total_cost / s.original_weight)
                       / (k.total_cost - s.transfer_out_kg * k.total_cost / s.original_weight), 2) end as roi_pct,
       case when s.status = 'closed' and s.revenue > 0
            then round(100 * (s.revenue - k.total_cost + s.transfer_out_kg * k.total_cost / s.original_weight) / s.revenue, 2) end as margin_pct,
       ((coalesce(s.closed_at, now()) at time zone 'Asia/Riyadh')::date
        - (s.received_at at time zone 'Asia/Riyadh')::date) + 1 as days_on_sale
  from public.v_carcass_stock s
  left join public.v_carcass_cost k on k.carcass_id = s.id
 where public.is_manager();

create view public.v_movements with (security_invoker = true) as
select m.id, m.carcass_id, c.code as carcass_code, c.kind as carcass_kind,
       m.branch_id, m.shift_id, m.kind, m.product_type_id, pt.name as product_name,
       m.weight, m.unit_price, m.net_amount as amount, m.is_free, m.over_limit, m.note,
       m.status, m.void_reason, m.created_by, m.created_at, m.updated_by, m.updated_at,
       (m.created_at at time zone 'Asia/Riyadh')::date as day,
       round(k.total_cost / c.original_weight, 4) as cost_per_kg,
       case when m.in_weight and c.id is not null then round(m.weight * k.total_cost / c.original_weight, 2) else 0 end as cogs,
       m.amount as gross_amount, m.discount, m.pay_method, m.customer_id, cu.name as customer_name,
       m.order_no, m.estimated, c.breed_id, br.name as breed_name, m.in_weight,
       m.return_of, m.source_offcut_id, m.offcut_state, (m.return_of is not null) as is_return, pt.is_head
  from public.movements m
  left join public.carcasses c on c.id = m.carcass_id
  left join public.product_types pt on pt.id = m.product_type_id
  left join public.v_carcass_cost k on k.carcass_id = m.carcass_id
  left join public.customers cu on cu.id = m.customer_id
  left join public.breeds br on br.id = c.breed_id;

create view public.v_transfer_values as
select t.id, t.carcass_id, c.code as carcass_code, c.kind as carcass_kind, t.from_branch, t.to_branch,
       t.weight_at_transfer, t.decided_at, t.status, t.weight_requested, t.child_carcass_id,
       round(k.total_cost / c.original_weight, 4) as cost_per_kg,
       round(t.weight_at_transfer * k.total_cost / c.original_weight, 2) as value
  from public.transfers t
  join public.carcasses c on c.id = t.carcass_id
  left join public.v_carcass_cost k on k.carcass_id = t.carcass_id
 where public.is_manager() and t.status = 'approved';

-- 8) الصلاحيات
revoke all on public.v_carcass_stock, public.v_carcass_profit, public.v_movements, public.v_transfer_values from anon;
revoke insert, update, delete, truncate on public.v_carcass_stock, public.v_carcass_profit, public.v_movements, public.v_transfer_values from authenticated;
grant select on public.v_carcass_stock, public.v_carcass_profit, public.v_movements, public.v_transfer_values to authenticated;
revoke execute on function public.sync_child_costs(bigint) from public, anon, authenticated;
revoke execute on function public.request_transfer(bigint, smallint, text, numeric, boolean) from public, anon;
grant execute on function public.request_transfer(bigint, smallint, text, numeric, boolean),
                          public.decide_transfer(bigint, boolean, text), public.close_carcass(bigint, text) to authenticated;

notify pgrst, 'reload schema';

-- =====================================================================
-- 23) تحديث 06 (v7.2) — أصناف مش بتتباع (نفس محتوى migration_06_unsellable.sql)
-- =====================================================================
set check_function_bodies = off;

alter table public.product_types add column if not exists sellable boolean not null default true;

-- طلّع خوارج: الصنف اللي مش بيتباع بيتخصم من الوزن وخلاص (مش بيدخل القايمة)
create or replace function public.extract_offcut(p_carcass bigint, p_product int, p_weight numeric default null, p_note text default null)
returns public.movements
language plpgsql security definer set search_path = public as $$
declare c carcasses; pt product_types; r movements; v_in boolean;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  select * into c from carcasses where id = p_carcass;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
  select * into pt from product_types where id = p_product;
  if not found or pt.category <> 'sweets' or not pt.active then raise exception 'الصنف غير صحيح'; end if;
  v_in := pt.in_carcass_weight and c.status = 'active';
  if (v_in or not pt.sellable) and coalesce(p_weight, 0) <= 0 then raise exception 'اكتب وزن %', pt.name; end if;
  if coalesce(p_weight, 0) < 0 then raise exception 'الوزن غير صحيح'; end if;
  if pt.is_head and exists (select 1 from movements m join product_types x on x.id = m.product_type_id
                             where m.carcass_id = c.id and m.status = 'active' and m.return_of is null and x.is_head
                               and m.kind in ('offcut','sweets') and m.source_offcut_id is null) then
    raise exception 'رأس % اتسجلت قبل كده', c.code;
  end if;
  insert into movements (carcass_id, kind, product_type_id, weight, is_free, amount, note)
  values (p_carcass, 'offcut', p_product, coalesce(p_weight, 0), true, 0, nullif(btrim(coalesce(p_note, '')), ''))
  returning * into r;
  if not pt.sellable then
    perform set_offcut_state(r.id, null);
    r.offcut_state := null;
  end if;
  return r;
end $$;

-- البيع: الصنف اللي مش بيتباع ما يتسجلش بيع
create or replace function public.trg_movements_sellable() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.kind = 'sweets' and new.return_of is null and new.status = 'active'
     and (tg_op = 'INSERT' or new.product_type_id is distinct from old.product_type_id)
     and exists (select 1 from product_types where id = new.product_type_id and not sellable) then
    raise exception 'الصنف ده مش بيتباع — بيتسجل من "طلّع خوارج" في صفحة العجل';
  end if;
  return new;
end $$;
drop trigger if exists movements_sellable on public.movements;
create trigger movements_sellable before insert or update on public.movements
  for each row execute function public.trg_movements_sellable();

-- لما صنف يتحوّل لـ "مش بيتباع": اللي مستني منه في القايمة بيخرج منها
create or replace function public.trg_products_sellable() returns trigger
language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if old.sellable and not new.sellable then
    for r in select id from movements where product_type_id = new.id and kind = 'offcut' and offcut_state = 'pending' and status = 'active' loop
      perform set_offcut_state(r.id, null);
    end loop;
  end if;
  return null;
end $$;
drop trigger if exists product_types_sellable on public.product_types;
create trigger product_types_sellable after update of sellable on public.product_types
  for each row execute function public.trg_products_sellable();

revoke execute on function public.extract_offcut(bigint, int, numeric, text) from public, anon;
grant execute on function public.extract_offcut(bigint, int, numeric, text) to authenticated;

notify pgrst, 'reload schema';

-- =====================================================================
-- 24) تحديث 07 (v7.3) — حذف بند من المصاريف الثابتة
-- =====================================================================
grant delete on public.fixed_costs to authenticated;
notify pgrst, 'reload schema';

-- =====================================================================
-- 25) تحديث 08 (v8) — صاحب الوردية + تكلفة اللحم بنسبة اللحم (نفس محتوى migration_08_v8.sql)
-- =====================================================================
set check_function_bodies = off;

-- ---------------------------------------------------------------------
-- 1) صاحب الوردية
-- ---------------------------------------------------------------------
create or replace function public.shift_owner(p_shift bigint) returns uuid
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select s.received_by from shifts s join profiles p on p.id = s.received_by
      where s.id = p_shift and p.role <> 'manager'),
    (select x.created_by from (
        select m.created_by, m.created_at from movements m join profiles p on p.id = m.created_by
         where m.shift_id = p_shift and p.role <> 'manager' and m.kind not in ('count_adj','closing_adj','transfer_out')
        union all
        select e.created_by, e.created_at from cash_entries e join profiles p on p.id = e.created_by
         where e.shift_id = p_shift and p.role <> 'manager'
      ) x order by x.created_at limit 1));
$$;

create or replace function public.assert_shift_access(p_branch smallint) returns void
language plpgsql security definer set search_path = public as $$
declare v bigint; o uuid;
begin
  if is_manager() or is_internal() or p_branch is null then return; end if;
  select id into v from shifts where branch_id = p_branch and status = 'open';
  if v is null then return; end if;
  o := shift_owner(v);
  if o is not null and o <> auth.uid() then
    raise exception 'الوردية مع % ولسه ما سلّمهاش — لازم يسلّمها الأول، أو المدير يسلّمها بداله',
      (select full_name from profiles where id = o);
  end if;
end $$;

create or replace function public.trg_shift_guard_mv() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform assert_shift_access(coalesce(new.branch_id,
    (select branch_id from carcasses where id = new.carcass_id),
    (select branch_id from movements where id = new.source_offcut_id), my_branch()));
  return new;
end $$;
drop trigger if exists movements_shift_guard on public.movements;
create trigger movements_shift_guard before insert on public.movements
  for each row execute function public.trg_shift_guard_mv();

create or replace function public.trg_shift_guard_ce() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform assert_shift_access(case when is_manager() then new.branch_id else my_branch() end);
  return new;
end $$;
drop trigger if exists cash_entries_shift_guard on public.cash_entries;
create trigger cash_entries_shift_guard before insert on public.cash_entries
  for each row execute function public.trg_shift_guard_ce();

-- حالة الوردية للشاشة
create or replace function public.current_shift_info(p_branch smallint) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s shifts; o uuid;
begin
  if not can_branch(p_branch) then return null; end if;
  select * into s from shifts where branch_id = p_branch and status = 'open';
  if not found then return jsonb_build_object('open', false); end if;
  o := shift_owner(s.id);
  return jsonb_build_object('open', true, 'shift_id', s.id, 'owner', o,
    'owner_name', (select full_name from profiles where id = o),
    'received_at', s.received_at, 'opened_at', s.opened_at,
    'mine', o is null or o = auth.uid());
end $$;

-- "نبّه المدير": كاشير مستني زميله يسلّم
create or replace function public.notify_shift_waiting(p_branch smallint) returns void
language plpgsql security definer set search_path = public as $$
declare v jsonb := current_shift_info(p_branch);
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  perform notify('warning', 'shift_waiting', p_branch, null,
    (select full_name from profiles where id = auth.uid()) || ' مستني يستلم الوردية — ' || (select name from branches where id = p_branch),
    'الوردية مع ' || coalesce(v->>'owner_name', '؟') || ' ولسه ما سلّمهاش. سلّمها بداله من اليومية لو مشي.',
    jsonb_build_object('shift_id', v->>'shift_id'));
end $$;

-- الاستلام والتسليم: نفس القاعدة
create or replace function public.trg_shift_guard_receive() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- استلام وردية فيها عمليات لكاشير تاني: ممنوع (إلا للمدير)
  if new.received_by is not null and old.received_by is null and not is_manager() then
    declare o uuid := shift_owner(new.id);
    begin
      if o is not null and o <> new.received_by then
        raise exception 'الوردية مع % ولسه ما سلّمهاش — لازم يسلّمها الأول، أو المدير يسلّمها بداله',
          (select full_name from profiles where id = o);
      end if;
    end;
  end if;
  -- تسليم وردية كاشير تاني: ممنوع (إلا للمدير)
  if new.status = 'closed' and old.status = 'open' and not is_manager() then
    declare o uuid := shift_owner(new.id);
    begin
      if o is not null and o <> auth.uid() then
        raise exception 'الوردية دي مع % — هو اللي يسلّمها، أو المدير', (select full_name from profiles where id = o);
      end if;
    end;
  end if;
  return new;
end $$;
drop trigger if exists shifts_owner_guard on public.shifts;
create trigger shifts_owner_guard before update on public.shifts
  for each row execute function public.trg_shift_guard_receive();

-- المرتجع بيتسجل داخلي، فبنتحقق قبله
create or replace function public.trg_shift_guard_return() returns trigger
language plpgsql security definer set search_path = public as $$
declare o uuid; v bigint;
begin
  if new.return_of is not null and not is_manager() then
    select id into v from shifts where branch_id = new.branch_id and status = 'open';
    if v is not null then
      o := shift_owner(v);
      if o is not null and o <> auth.uid() then
        raise exception 'الوردية مع % ولسه ما سلّمهاش — لازم يسلّمها الأول، أو المدير يسلّمها بداله',
          (select full_name from profiles where id = o);
      end if;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists movements_return_guard on public.movements;
create trigger movements_return_guard before insert on public.movements
  for each row execute function public.trg_shift_guard_return();

-- ---------------------------------------------------------------------
-- 2) نسبة اللحم المتوقعة
-- ---------------------------------------------------------------------
alter table public.carcasses add column if not exists est_yield numeric(5,4);
alter table public.carcasses drop constraint if exists carc_yield_chk;
alter table public.carcasses add constraint carc_yield_chk check (est_yield is null or (est_yield >= 0.3 and est_yield <= 1));

insert into public.app_settings (key, value) values
  ('yield_calf', '0.85'::jsonb), ('yield_sheep', '0.85'::jsonb)
on conflict (key) do nothing;

-- نسبة اللحم الفعلية لذبيحة منتهية = اللحم اللي خرج ÷ (الوزن − المحوّل − عجز الجرد)
create or replace function public.estimate_yield(p_kind text, p_weight numeric) returns numeric
language sql stable security definer set search_path = public as $$
  with x as (
    select c.original_weight w,
           sum(m.weight) filter (where m.kind = 'meat_sale' and m.in_weight) meat,
           c.original_weight - coalesce(sum(m.weight) filter (where m.kind = 'transfer_out'), 0)
                             - coalesce(sum(m.weight) filter (where m.kind = 'count_adj'), 0) base
      from carcasses c join movements m on m.carcass_id = c.id and m.status = 'active'
     where c.kind = p_kind and c.status = 'closed' and c.parent_id is null
     group by c.id
  ), y as (
    select least(greatest(meat / base, 0.3), 1) yv from x where base > 0 and meat > 0
     order by abs(w - p_weight) limit 5
  )
  select coalesce(
    (select round(avg(yv), 4) from y having count(*) >= 5),
    least(greatest(coalesce((select (value #>> '{}')::numeric from app_settings where key = 'yield_' || p_kind), 0.85), 0.3), 1));
$$;

create or replace function public.trg_carcass_yield() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.est_yield is null then
      new.est_yield := case when new.parent_id is not null then (select est_yield from carcasses where id = new.parent_id)
                            else estimate_yield(new.kind, new.original_weight) end;
    end if;
  elsif new.est_yield is distinct from old.est_yield and not is_manager() and not is_internal() then
    raise exception 'نسبة اللحم المتوقعة بيعدلها المدير بس';
  end if;
  return new;
end $$;
drop trigger if exists carcasses_yield on public.carcasses;
create trigger carcasses_yield before insert or update on public.carcasses
  for each row execute function public.trg_carcass_yield();
grant update (est_yield) on public.carcasses to authenticated;

-- الذبائح الموجودة دلوقتي تتحسب بالطريقة الجديدة (المنتهية بتفضل زي ما هي)
do $$
declare r record;
begin
  perform set_config('app.internal', 'on', true);
  for r in select id, kind, original_weight from carcasses where status = 'active' and est_yield is null and parent_id is null loop
    update carcasses set est_yield = estimate_yield(r.kind, r.original_weight) where id = r.id;
  end loop;
  update carcasses c set est_yield = p.est_yield from carcasses p
   where c.parent_id = p.id and c.status = 'active' and c.est_yield is null;
  perform set_config('app.internal', 'off', true);
end $$;

-- فرق التقدير وقيمة الذبيحة (للمدير)
create or replace function public.carcass_trueup(p_id bigint) returns numeric
language sql stable security definer set search_path = public as $$
  select case when not is_manager() then null else
    (select round(k.total_cost, 2) - coalesce(sum(case
          when m.kind = 'transfer_out' then round(m.weight * k.total_cost / c.original_weight, 2)
          when (m.kind = 'meat_sale' and m.in_weight) or m.kind = 'count_adj'
            then round(m.weight * k.total_cost / (c.original_weight * c.est_yield), 2)
          else 0 end), 0)
       from carcasses c
       join (select carcass_id, sum(amount) total_cost from carcass_costs where status = 'active' group by carcass_id) k on k.carcass_id = c.id
       left join movements m on m.carcass_id = c.id and m.status = 'active'
      where c.id = p_id and c.status = 'closed' and c.est_yield is not null
      group by k.total_cost) end;
$$;

-- قيمة الذبيحة في الدفاتر لحظة معيّنة (للتحويل الكامل)
create or replace function public.carcass_book_value(p_id bigint, p_at timestamptz) returns numeric
language sql stable security definer set search_path = public as $$
  select case when not is_manager() then null else
    (select round(k.total_cost, 2) - coalesce(sum(case
          when c.est_yield is null then case when m.in_weight then round(m.weight * k.total_cost / c.original_weight, 2) else 0 end
          when m.kind = 'transfer_out' then round(m.weight * k.total_cost / c.original_weight, 2)
          when (m.kind = 'meat_sale' and m.in_weight) or m.kind = 'count_adj'
            then round(m.weight * k.total_cost / (c.original_weight * c.est_yield), 2)
          else 0 end), 0)
       from carcasses c
       join (select carcass_id, sum(amount) total_cost from carcass_costs where status = 'active' group by carcass_id) k on k.carcass_id = c.id
       left join movements m on m.carcass_id = c.id and m.status = 'active' and m.created_at < p_at
      where c.id = p_id
      group by k.total_cost) end;
$$;

-- الإقفال: سطر تسوية دايماً عشان يشيل فرق التقدير
create or replace function public.close_carcass(p_id bigint, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare c carcasses; v_rem numeric; v_cost numeric; v_rev numeric; v_tr numeric; v_meat numeric; v_base numeric;
        v_act numeric; v_true numeric;
begin
  if not is_manager() then raise exception 'اعتماد الانتهاء للمدير فقط'; end if;
  select * into c from carcasses where id = p_id for update;
  if c.status = 'closed' then raise exception 'الذبيحة معتمدة بالفعل'; end if;
  select sum(amount) into v_cost from carcass_costs
   where carcass_id = p_id and kind = 'purchase' and status = 'active';
  if v_cost is null then
    if c.parent_id is not null then
      raise exception 'أدخل سعر شراء % الأول — تكلفة % بتتحسب منه', (select code from carcasses where id = c.parent_id), c.code;
    end if;
    raise exception 'أدخل سعر شراء الذبيحة % قبل الاعتماد', c.code;
  end if;

  perform set_config('app.internal', 'on', true);
  update transfers set status = 'rejected', decided_by = auth.uid(), decided_at = now(),
         decision_note = 'إلغاء تلقائي — الذبيحة انتهت'
   where carcass_id = p_id and status = 'pending';
  v_rem := carcass_remaining(p_id);
  if v_rem <> 0 or c.est_yield is not null then
    insert into movements (carcass_id, kind, weight, note, created_by)
    values (p_id, 'closing_adj', v_rem, coalesce('تسوية إقفال — ' || p_note, 'تسوية إقفال'), auth.uid());
  end if;
  update carcasses set status = 'closed', closed_at = now(), closed_by = auth.uid(),
         note = coalesce(p_note, note)
   where id = p_id;
  perform set_config('app.internal', 'off', true);

  select coalesce(sum(net_amount), 0) into v_rev from movements
   where carcass_id = p_id and status = 'active' and kind in ('meat_sale','sweets','offcut');
  select coalesce(sum(amount), 0) into v_cost from carcass_costs where carcass_id = p_id and status = 'active';
  select coalesce(sum(weight), 0) * v_cost / c.original_weight into v_tr from movements
   where carcass_id = p_id and status = 'active' and kind = 'transfer_out';
  select coalesce(sum(weight) filter (where kind = 'meat_sale' and in_weight), 0),
         c.original_weight - coalesce(sum(weight) filter (where kind in ('transfer_out','count_adj')), 0)
    into v_meat, v_base from movements where carcass_id = p_id and status = 'active';
  v_act := case when v_base > 0 then round(100 * v_meat / v_base, 1) end;
  v_true := carcass_trueup(p_id);
  v_cost := round(v_cost - v_tr, 2);
  perform notify(case when c.est_yield is not null and v_act < 100 * c.est_yield - 3 then 'warning' else 'info' end,
                 'carcass_closed', c.branch_id, p_id,
                 'انتهاء واعتماد ' || c.code || ' — تقرير ربحية جديد',
                 format('الإيرادات %s | التكلفة %s | صافي الربح %s', v_rev, v_cost, v_rev - v_cost)
                 || case when c.est_yield is not null then format(' | اللحم طلع %s%% والمتوقع %s%% | فرق تقدير الخوارج %s ر.س',
                        v_act, round(100 * c.est_yield, 1), coalesce(v_true, 0)) else format(' | تسوية الإقفال %s كجم', v_rem) end
                 || case when v_tr > 0 then format(' | منها اتحوّل بقيمة %s', round(v_tr, 2)) else '' end,
                 jsonb_build_object('revenue', v_rev, 'cost', v_cost, 'profit', v_rev - v_cost, 'closing_adj', v_rem,
                                    'yield', v_act, 'est_yield', c.est_yield, 'trueup', v_true));
end $$;

-- ---------------------------------------------------------------------
-- 3) العروض
-- ---------------------------------------------------------------------
drop view if exists public.v_carcass_profit;
drop view if exists public.v_carcass_stock;
drop view if exists public.v_movements;
drop view if exists public.v_transfer_values;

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
       coalesce(s.discount, 0) as discount,
       coalesce(s.out_kg, 0) as out_weight_kg,
       c.with_head,
       coalesce(s.pending_offcuts, 0) as pending_offcuts,
       coalesce(s.returns, 0) as returns_amount,
       coalesce(s.transfer_kg, 0) as transfer_out_kg,
       c.parent_id, pc.code as parent_code,
       c.est_yield,
       coalesce(s.meat_out_kg, 0) as meat_out_kg,
       case when c.original_weight - coalesce(s.transfer_kg, 0) - coalesce(s.count_adj_kg, 0) > 0
            then round(coalesce(s.meat_out_kg, 0) / (c.original_weight - coalesce(s.transfer_kg, 0) - coalesce(s.count_adj_kg, 0)), 4) end as actual_yield
  from public.carcasses c
  join public.branches b on b.id = c.branch_id
  left join public.breeds br on br.id = c.breed_id
  left join public.carcasses pc on pc.id = c.parent_id
  left join lateral (
    select sum(m.weight) filter (where m.in_weight) as total_kg,
           sum(m.weight)     filter (where m.kind = 'meat_sale') as meat_kg,
           sum(m.net_amount) filter (where m.kind = 'meat_sale') as meat_rev,
           sum(m.weight)     filter (where m.kind = 'meat_sale' and m.in_weight) as meat_out_kg,
           sum(m.weight)     filter (where m.kind = 'sweets')    as sweets_kg,
           sum(m.net_amount) filter (where m.kind = 'sweets')    as sweets_rev,
           sum(m.weight)     filter (where m.kind = 'sweets' and m.is_free) as sweets_free_kg,
           sum(m.weight)     filter (where m.kind = 'offcut')    as offcut_kg,
           sum(m.net_amount) filter (where m.kind = 'offcut')    as offcut_rev,
           sum(m.weight)     filter (where m.kind = 'count_adj')   as count_adj_kg,
           sum(m.weight)     filter (where m.kind = 'closing_adj') as closing_adj_kg,
           sum(m.weight)     filter (where m.kind = 'transfer_out') as transfer_kg,
           sum(m.discount) as discount,
           sum(m.weight) filter (where not m.in_weight) as out_kg,
           count(*) filter (where m.kind in ('meat_sale','sweets','offcut') and m.return_of is null) as ops,
           count(*) filter (where m.kind = 'offcut' and m.offcut_state = 'pending') as pending_offcuts,
           -sum(m.net_amount) filter (where m.return_of is not null) as returns,
           max(m.created_at) as last_at
      from public.movements m
     where m.carcass_id = c.id and m.status = 'active'
  ) s on true
 where public.carcass_visible(c.id, c.branch_id, c.origin_branch_id);

-- yield: تكلفة كيلو اللحم = التكلفة ÷ (الوزن × نسبة اللحم)، والخوارج صفر، والفرق يوم الإقفال
create view public.v_carcass_profit as
select s.*,
       k.purchase_cost, k.extra_cost, k.total_cost,
       round(k.total_cost / s.original_weight, 4) as cost_per_kg,
       case when s.est_yield is not null then round(k.total_cost / (s.original_weight * s.est_yield), 4) end as meat_cost_per_kg,
       round(s.transfer_out_kg * k.total_cost / s.original_weight, 2) as transfer_out_value,
       round(k.total_cost - s.transfer_out_kg * k.total_cost / s.original_weight, 2) as net_cost,
       x.cogs as cogs_to_date,
       case when s.status = 'closed' then 0 else round(k.total_cost - s.transfer_out_kg * k.total_cost / s.original_weight - x.cogs, 2) end as inventory_value,
       round(s.revenue - x.cogs, 2) as profit_to_date,
       case when s.status = 'closed' then round(s.revenue - k.total_cost + s.transfer_out_kg * k.total_cost / s.original_weight, 2) end as final_profit,
       case when s.status = 'closed' and k.total_cost - s.transfer_out_kg * k.total_cost / s.original_weight > 0
            then round(100 * (s.revenue - k.total_cost + s.transfer_out_kg * k.total_cost / s.original_weight)
                       / (k.total_cost - s.transfer_out_kg * k.total_cost / s.original_weight), 2) end as roi_pct,
       case when s.status = 'closed' and s.revenue > 0
            then round(100 * (s.revenue - k.total_cost + s.transfer_out_kg * k.total_cost / s.original_weight) / s.revenue, 2) end as margin_pct,
       case when s.status = 'closed' and s.est_yield is not null then public.carcass_trueup(s.id) end as trueup,
       ((coalesce(s.closed_at, now()) at time zone 'Asia/Riyadh')::date
        - (s.received_at at time zone 'Asia/Riyadh')::date) + 1 as days_on_sale
  from public.v_carcass_stock s
  left join public.v_carcass_cost k on k.carcass_id = s.id
  left join lateral (
    select case
      when k.total_cost is null then null
      when s.status = 'closed' then round(k.total_cost - s.transfer_out_kg * k.total_cost / s.original_weight, 2)
      when s.est_yield is null then round((s.original_weight - s.remaining_kg - s.transfer_out_kg) * k.total_cost / s.original_weight, 2)
      else round((s.meat_out_kg + s.count_adj_kg) * k.total_cost / (s.original_weight * s.est_yield), 2) end as cogs
  ) x on true
 where public.is_manager();

create view public.v_movements with (security_invoker = true) as
select m.id, m.carcass_id, c.code as carcass_code, c.kind as carcass_kind,
       m.branch_id, m.shift_id, m.kind, m.product_type_id, pt.name as product_name,
       m.weight, m.unit_price, m.net_amount as amount, m.is_free, m.over_limit, m.note,
       m.status, m.void_reason, m.created_by, m.created_at, m.updated_by, m.updated_at,
       (m.created_at at time zone 'Asia/Riyadh')::date as day,
       round(k.total_cost / c.original_weight, 4) as cost_per_kg,
       case
         when c.id is null then 0
         when k.total_cost is null then null
         when c.est_yield is null then case when m.in_weight then round(m.weight * k.total_cost / c.original_weight, 2) else 0 end
         when m.kind = 'transfer_out' then round(m.weight * k.total_cost / c.original_weight, 2)
         when (m.kind = 'meat_sale' and m.in_weight) or m.kind = 'count_adj'
           then round(m.weight * k.total_cost / (c.original_weight * c.est_yield), 2)
         when m.kind = 'closing_adj' then coalesce(public.carcass_trueup(c.id), 0)
         else 0 end as cogs,
       m.amount as gross_amount, m.discount, m.pay_method, m.customer_id, cu.name as customer_name,
       m.order_no, m.estimated, c.breed_id, br.name as breed_name, m.in_weight,
       m.return_of, m.source_offcut_id, m.offcut_state, (m.return_of is not null) as is_return, pt.is_head,
       c.est_yield
  from public.movements m
  left join public.carcasses c on c.id = m.carcass_id
  left join public.product_types pt on pt.id = m.product_type_id
  left join public.v_carcass_cost k on k.carcass_id = m.carcass_id
  left join public.customers cu on cu.id = m.customer_id
  left join public.breeds br on br.id = c.breed_id;

create view public.v_transfer_values as
select t.id, t.carcass_id, c.code as carcass_code, c.kind as carcass_kind, t.from_branch, t.to_branch,
       t.weight_at_transfer, t.decided_at, t.status, t.weight_requested, t.child_carcass_id,
       round(k.total_cost / c.original_weight, 4) as cost_per_kg,
       case when t.weight_requested is null and c.est_yield is not null then public.carcass_book_value(c.id, t.decided_at)
            else round(t.weight_at_transfer * k.total_cost / c.original_weight, 2) end as value
  from public.transfers t
  join public.carcasses c on c.id = t.carcass_id
  left join public.v_carcass_cost k on k.carcass_id = t.carcass_id
 where public.is_manager() and t.status = 'approved';

-- ---------------------------------------------------------------------
-- 4) الصلاحيات
-- ---------------------------------------------------------------------
revoke all on public.v_carcass_stock, public.v_carcass_profit, public.v_movements, public.v_transfer_values from anon;
revoke insert, update, delete, truncate on public.v_carcass_stock, public.v_carcass_profit, public.v_movements, public.v_transfer_values from authenticated;
grant select on public.v_carcass_stock, public.v_carcass_profit, public.v_movements, public.v_transfer_values to authenticated;
revoke execute on function public.assert_shift_access(smallint), public.shift_owner(bigint) from public, anon;
grant execute on function public.current_shift_info(smallint), public.notify_shift_waiting(smallint),
                          public.estimate_yield(text, numeric), public.carcass_trueup(bigint),
                          public.carcass_book_value(bigint, timestamptz), public.close_carcass(bigint, text) to authenticated;
grant execute on function public.shift_owner(bigint), public.assert_shift_access(smallint) to authenticated;

notify pgrst, 'reload schema';

-- =====================================================================
-- 26) تحديث 09 (v9) — يوم العمل، اعتماد اليوم، أدوات التصحيح (نفس محتوى migration_09_v9.sql)
-- =====================================================================
-- =====================================================================
-- تحديث 09 (v9): يوم العمل، اعتماد اليوم وقفله، أدوات تصحيح الأخطاء،
-- سبب التعديل والخصم، التصافي من بيانات البداية
-- يتشغّل بعد 08. آمن يتشغّل أكتر من مرة.
-- =====================================================================

-- 1) أعمدة جديدة
alter table public.shifts       add column if not exists business_day date;
alter table public.movements    add column if not exists business_day date;
alter table public.movements    add column if not exists discount_reason text;
alter table public.movements    add column if not exists is_correction boolean not null default false;
alter table public.movements    add column if not exists correction_of bigint references public.movements(id);
alter table public.movements    add column if not exists edit_reason text;
alter table public.movements    add column if not exists last_edit_reason text;
alter table public.cash_entries add column if not exists business_day date;
alter table public.cash_entries add column if not exists is_correction boolean not null default false;
alter table public.cash_entries add column if not exists correction_of bigint references public.cash_entries(id);
alter table public.cash_entries add column if not exists edit_reason text;
alter table public.cash_entries add column if not exists last_edit_reason text;
alter table public.carcasses    add column if not exists edit_reason text;
alter table public.carcasses    add column if not exists last_edit_reason text;
alter table public.carcass_costs add column if not exists reason text;
alter table public.shift_counts add column if not exists adj_movement_id bigint references public.movements(id);

create index if not exists shift_counts_carcass_time on public.shift_counts (carcass_id, created_at);
create index if not exists movements_bday on public.movements (branch_id, business_day);
create index if not exists cash_entries_bday on public.cash_entries (branch_id, business_day);

alter table public.movements drop constraint if exists mv_discount_reason_chk;
alter table public.movements add constraint mv_discount_reason_chk
  check (discount_reason is null or discount_reason in ('extra','rounding','price'));
alter table public.movements drop constraint if exists mv_amount_chk;
alter table public.movements add constraint mv_amount_chk check (amount >= 0 or return_of is not null or is_correction);
alter table public.movements drop constraint if exists mv_discount_chk;
alter table public.movements add constraint mv_discount_chk check (
  (return_of is null and not is_correction and discount >= 0 and discount <= amount) or
  ((return_of is not null or is_correction) and
   ((amount <= 0 and discount <= 0 and discount >= amount) or (amount >= 0 and discount >= 0 and discount <= amount))));
alter table public.movements drop constraint if exists mv_weight_positive;
alter table public.movements add constraint mv_weight_positive check (
  kind in ('count_adj','closing_adj') or weight > 0 or (return_of is not null and weight < 0)
  or (kind = 'offcut' and not in_weight and weight = 0) or (is_correction and weight <> 0));
alter table public.cash_entries drop constraint if exists cash_entries_amount_check;
alter table public.cash_entries drop constraint if exists ce_amount_chk;
alter table public.cash_entries add constraint ce_amount_chk check (amount > 0 or (is_correction and amount <> 0));

-- 2) جداول جديدة
create table if not exists public.day_approvals (
  branch_id   smallint not null references public.branches(id),
  day         date not null,
  approved_by uuid references public.profiles(id),
  approved_at timestamptz not null default now(),
  daftra_ref  text,
  note        text,
  totals      jsonb,
  primary key (branch_id, day)
);
create table if not exists public.day_reopens (
  id        bigserial primary key,
  branch_id smallint not null,
  day       date not null,
  reason    text not null,
  approval  jsonb,
  by_user   uuid default auth.uid(),
  at        timestamptz not null default now()
);
create table if not exists public.corrections_log (
  id        bigserial primary key,
  kind      text not null,
  ref_id    bigint,
  branch_id smallint,
  day       date,
  reason    text,
  data      jsonb,
  by_user   uuid default auth.uid(),
  at        timestamptz not null default now()
);
create table if not exists public.exception_reviews (
  key         text primary key,
  branch_id   smallint,
  day         date,
  note        text,
  responsible uuid references public.profiles(id),
  reviewed_by uuid default auth.uid(),
  reviewed_at timestamptz not null default now()
);
create table if not exists public.yield_seed (
  id        serial primary key,
  kind      text not null check (kind in ('calf','sheep')),
  weight    numeric(8,2) not null check (weight > 0),
  yield     numeric(5,4) not null check (yield between 0.3 and 1),
  with_head boolean not null default true,
  note      text
);

alter table public.day_approvals     enable row level security;
alter table public.day_reopens       enable row level security;
alter table public.corrections_log   enable row level security;
alter table public.exception_reviews enable row level security;
alter table public.yield_seed        enable row level security;
drop policy if exists da_read on public.day_approvals;
create policy da_read on public.day_approvals for select to authenticated using (public.is_active_user());
drop policy if exists dr_read on public.day_reopens;
create policy dr_read on public.day_reopens for select to authenticated using (public.is_manager());
drop policy if exists cl_read on public.corrections_log;
create policy cl_read on public.corrections_log for select to authenticated using (public.is_manager());
drop policy if exists er_all on public.exception_reviews;
create policy er_all on public.exception_reviews for all to authenticated using (public.is_manager()) with check (public.is_manager());
drop policy if exists ys_read on public.yield_seed;
create policy ys_read on public.yield_seed for select to authenticated using (public.is_manager());
grant select on public.day_approvals, public.day_reopens, public.corrections_log, public.yield_seed to authenticated;
grant select, insert, update, delete on public.exception_reviews to authenticated;

-- 3) يوم العمل: الوردية المفتوحة قبل 4 الفجر تتبع اليوم اللي قبله
create or replace function public.bday(p_ts timestamptz) returns date
language sql immutable as $$ select ((p_ts at time zone 'Asia/Riyadh') - interval '4 hours')::date $$;

create or replace function public.is_day_locked(p_branch smallint, p_day date) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from day_approvals where branch_id = p_branch and day = p_day)
$$;

-- البيانات القديمة: من غير تشغيل أي trigger
alter table public.shifts disable trigger user;
update public.shifts set business_day = public.bday(opened_at) where business_day is null;
alter table public.shifts enable trigger user;
alter table public.movements disable trigger user;
update public.movements m set business_day = coalesce((select s.business_day from public.shifts s where s.id = m.shift_id), public.bday(m.created_at))
 where m.business_day is null;
update public.movements set business_day = public.bday(created_at) where business_day is null;
alter table public.movements enable trigger user;
alter table public.cash_entries disable trigger user;
update public.cash_entries e set business_day = coalesce((select s.business_day from public.shifts s where s.id = e.shift_id), public.bday(e.created_at))
 where e.business_day is null;
alter table public.cash_entries enable trigger user;
alter table public.shift_counts disable trigger user;
update public.shift_counts sc set adj_movement_id = (
    select m.id from public.movements m
     where m.carcass_id = sc.carcass_id and m.kind = 'count_adj' and m.created_at = sc.created_at
     order by m.id limit 1)
 where sc.adj_movement_id is null;
alter table public.shift_counts enable trigger user;

create or replace function public.trg_shift_bday() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if true then
    new.business_day := bday(coalesce(new.opened_at, now()));
    if is_day_locked(new.branch_id, new.business_day) then
      new.business_day := (coalesce(new.opened_at, now()) at time zone 'Asia/Riyadh')::date;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists shifts_bday on public.shifts;
create trigger shifts_bday before insert on public.shifts for each row execute function public.trg_shift_bday();

-- الحركة تاخد يوم ورديتها. أدوات التصحيح تقدر تحطها في وردية مسلّمة (app.place_shift)
create or replace function public.trg_row_bday() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_place bigint;
begin
  if not is_internal() then
    if tg_op = 'INSERT' and new.is_correction then raise exception 'التصحيح بيتسجل من أدوات التصحيح'; end if;
    if tg_op = 'UPDATE' and (old.is_correction or new.is_correction is distinct from old.is_correction
                             or new.correction_of is distinct from old.correction_of) then
      raise exception 'سطور التصحيح متتعدلش — استخدم "تراجع عن التصحيح" أو صحّح من جديد';
    end if;
    if tg_op = 'INSERT' then new.correction_of := null; end if;
  end if;
  if tg_op = 'UPDATE' then new.business_day := old.business_day; return new; end if;
  new.business_day := null;
  v_place := nullif(current_setting('app.place_shift', true), '')::bigint;
  if v_place is not null and (is_internal() or is_manager()) then
    new.shift_id := v_place;
    new.created_at := coalesce(nullif(current_setting('app.place_at', true), '')::timestamptz, new.created_at);
    new.business_day := null;
  end if;
  if new.business_day is null then
    select business_day into new.business_day from shifts where id = new.shift_id;
    if new.business_day is null then new.business_day := bday(coalesce(new.created_at, now())); end if;
  end if;
  return new;
end $$;
drop trigger if exists movements_zz1_bday on public.movements;
create trigger movements_zz1_bday before insert or update on public.movements for each row execute function public.trg_row_bday();
drop trigger if exists cash_entries_zz1_bday on public.cash_entries;
create trigger cash_entries_zz1_bday before insert or update on public.cash_entries for each row execute function public.trg_row_bday();

-- 4) قفل اليوم المعتمد: لا إضافة ولا تعديل ولا إلغاء
create or replace function public.trg_day_lock() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and coalesce(current_setting('app.state_only', true), '') = 'on' then return new; end if;
  if tg_op in ('UPDATE','DELETE') and is_day_locked(old.branch_id, old.business_day) then
    raise exception 'يوم % معتمد ومقفول — التصحيح بيتسجل من "تصحيح يوم مقفول"', old.business_day;
  end if;
  if tg_op in ('INSERT','UPDATE') and is_day_locked(new.branch_id, new.business_day) then
    raise exception 'يوم % معتمد ومقفول', new.business_day;
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;
drop trigger if exists movements_zz2_lock on public.movements;
create trigger movements_zz2_lock before insert or update or delete on public.movements for each row execute function public.trg_day_lock();
drop trigger if exists cash_entries_zz2_lock on public.cash_entries;
create trigger cash_entries_zz2_lock before insert or update or delete on public.cash_entries for each row execute function public.trg_day_lock();

-- 5) سبب إجباري لأي تعديل أو إلغاء أو استرجاع
create or replace function public.trg_edit_reason() returns trigger
language plpgsql security definer set search_path = public as $$
declare ign text[] := array['edit_reason','last_edit_reason','updated_at','updated_by','over_limit','net_amount','offcut_state'];
begin
  if is_internal() or coalesce(current_setting('app.state_only', true), '') = 'on' then new.edit_reason := null; return new; end if;
  if (to_jsonb(old) - ign) = (to_jsonb(new) - ign) then new.edit_reason := null; return new; end if;
  if new.status = 'void' and old.status = 'active' then
    new.last_edit_reason := coalesce(nullif(btrim(new.edit_reason), ''), new.void_reason);
    new.edit_reason := null; return new;
  end if;
  if coalesce(btrim(new.edit_reason), '') = '' then raise exception 'اكتب سبب التعديل'; end if;
  new.last_edit_reason := btrim(new.edit_reason); new.edit_reason := null;
  return new;
end $$;
drop trigger if exists movements_zz3_reason on public.movements;
create trigger movements_zz3_reason before update on public.movements for each row execute function public.trg_edit_reason();
drop trigger if exists cash_entries_zz3_reason on public.cash_entries;
create trigger cash_entries_zz3_reason before update on public.cash_entries for each row execute function public.trg_edit_reason();

create or replace function public.trg_carcass_reason() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if is_internal() then new.edit_reason := null; return new; end if;
  if (new.original_weight, new.est_yield, new.with_head, new.received_at, new.kind, new.branch_id)
     is not distinct from (old.original_weight, old.est_yield, old.with_head, old.received_at, old.kind, old.branch_id) then
    new.edit_reason := null; return new;
  end if;
  if coalesce(btrim(new.edit_reason), '') = '' then raise exception 'اكتب سبب التعديل'; end if;
  new.last_edit_reason := btrim(new.edit_reason); new.edit_reason := null;
  return new;
end $$;
drop trigger if exists carcasses_zz_reason on public.carcasses;
create trigger carcasses_zz_reason before update on public.carcasses for each row execute function public.trg_carcass_reason();

-- 6) البرنامج "بيفهم" التعديل: أي تغيير في وزن عملية قبل جرد بيتعكس على فرق الجرد اللي بعدها
--    (أو على تسوية الإقفال)، فالمتبقي يفضل زي الميزان والعجز ما يتحسبش مرتين
create or replace function public.count_follow(p_carcass bigint, p_ts timestamptz, p_delta numeric) returns void
language plpgsql security definer set search_path = public as $$
declare sc shift_counts; s shifts; ca movements; v_mv bigint;
        v_int text := coalesce(current_setting('app.internal', true), '');
        v_nf  text := coalesce(current_setting('app.no_follow', true), '');
begin
  if p_delta is null or p_delta = 0 or p_carcass is null then return; end if;
  select * into sc from shift_counts where carcass_id = p_carcass and created_at > p_ts order by created_at, id limit 1;
  select * into ca from movements where carcass_id = p_carcass and kind = 'closing_adj' and status = 'active' and created_at > p_ts
   order by created_at limit 1;
  if sc.id is null and ca.id is null then return; end if;
  perform set_config('app.internal', 'on', true);
  perform set_config('app.no_follow', 'on', true);
  if ca.id is not null and (sc.id is null or ca.created_at < sc.created_at) then
    -- الذبيحة اتقفلت قبل أي جرد: تسوية الإقفال تمتص الفرق
    if is_day_locked(ca.branch_id, ca.business_day) then
      insert into movements (carcass_id, kind, weight, note, created_by, is_correction, correction_of)
      values (p_carcass, 'closing_adj', -p_delta, 'تصحيح تسوية إقفال يوم مقفول (' || ca.business_day || ')', auth.uid(),
              true, nullif(current_setting('app.corr_of', true), '')::bigint);
    else
      update movements set weight = weight - p_delta where id = ca.id;
    end if;
  else
    select * into s from shifts where id = sc.shift_id;
    if is_day_locked(s.branch_id, s.business_day) then
      insert into movements (carcass_id, kind, weight, note, created_by, is_correction, correction_of)
      values (p_carcass, 'count_adj', -p_delta, 'تصحيح جرد يوم مقفول (' || s.business_day || ')', auth.uid(),
              true, nullif(current_setting('app.corr_of', true), '')::bigint);
    else
      update shift_counts set expected_weight = expected_weight - p_delta where id = sc.id;
      if sc.adj_movement_id is not null then
        update movements set weight = weight - p_delta where id = sc.adj_movement_id;
      else
        perform set_config('app.place_shift', sc.shift_id::text, true);
        perform set_config('app.place_at', sc.created_at::text, true);
        insert into movements (carcass_id, kind, weight, note, created_by)
        values (p_carcass, 'count_adj', -p_delta, 'فرق جرد (تصحيح تلقائي)', auth.uid()) returning id into v_mv;
        perform set_config('app.place_shift', '', true);
        perform set_config('app.place_at', '', true);
        update shift_counts set adj_movement_id = v_mv where id = sc.id;
      end if;
    end if;
  end if;
  perform set_config('app.no_follow', v_nf, true);
  perform set_config('app.internal', v_int, true);
end $$;

create or replace function public.trg_mv_follow() returns trigger
language plpgsql security definer set search_path = public as $$
declare e_old numeric := 0; e_new numeric := 0;
begin
  -- فرق جرد التسليم/الاستلام: نربطه بسطر الجرد بتاعه
  if tg_op = 'INSERT' and new.kind = 'count_adj' and not new.is_correction then
    update shift_counts set adj_movement_id = new.id
     where carcass_id = new.carcass_id and created_at = new.created_at and adj_movement_id is null;
  end if;
  if coalesce(current_setting('app.no_follow', true), '') = 'on' then return null; end if;
  if tg_op = 'UPDATE' and coalesce(current_setting('app.state_only', true), '') = 'on' then return null; end if;
  if new.kind in ('count_adj','closing_adj') and not new.is_correction then return null; end if;
  if tg_op = 'UPDATE' then
    if old.carcass_id is not distinct from new.carcass_id and old.weight = new.weight
       and old.status = new.status and old.in_weight = new.in_weight then return null; end if;
    if old.carcass_id is not null and old.in_weight and old.status = 'active' then e_old := old.weight; end if;
  end if;
  if new.carcass_id is not null and new.in_weight and new.status = 'active' then e_new := new.weight; end if;
  if new.kind in ('count_adj','closing_adj') then
    -- سطر تصحيح جرد اتلغى: يتعامل زي أي وزن اتشال
    perform count_follow(new.carcass_id, new.created_at,
      (case when new.status = 'active' then new.weight else 0 end) - (case when tg_op = 'UPDATE' and old.status = 'active' then old.weight else 0 end));
    return null;
  end if;
  if tg_op = 'UPDATE' and old.carcass_id is distinct from new.carcass_id then
    perform count_follow(old.carcass_id, old.created_at, -e_old);
    perform count_follow(new.carcass_id, new.created_at, e_new);
  else
    perform count_follow(new.carcass_id, new.created_at, e_new - e_old);
  end if;
  return null;
end $$;
drop trigger if exists movements_zz9_follow on public.movements;
create trigger movements_zz9_follow after insert or update on public.movements for each row execute function public.trg_mv_follow();

-- الوردية المسلّمة: المتوقع في الدرج والشبكة يتحدّث لو اتعدّل فيها حاجة
create or replace function public.trg_refresh_closed_shift() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_shift bigint := case when tg_op = 'DELETE' then old.shift_id else new.shift_id end;
begin
  update shifts s set close_cash_expected = coalesce(s.opening_cash, 0) + t.cash_flow, card_expected = t.card_total
    from v_shift_totals t
   where s.id = v_shift and t.shift_id = s.id and s.status = 'closed';
  if tg_op = 'UPDATE' and old.shift_id is distinct from new.shift_id then
    update shifts s set close_cash_expected = coalesce(s.opening_cash, 0) + t.cash_flow, card_expected = t.card_total
      from v_shift_totals t where s.id = old.shift_id and t.shift_id = s.id and s.status = 'closed';
  end if;
  return null;
end $$;
drop trigger if exists movements_zz8_refresh on public.movements;
create trigger movements_zz8_refresh after insert or update or delete on public.movements for each row execute function public.trg_refresh_closed_shift();
drop trigger if exists cash_entries_zz8_refresh on public.cash_entries;
create trigger cash_entries_zz8_refresh after insert or update or delete on public.cash_entries for each row execute function public.trg_refresh_closed_shift();

-- 7) اعتماد اليوم وإعادة فتحه
create or replace function public.day_totals(p_branch smallint, p_day date) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'net_sales',   coalesce(sum(m.net_amount) filter (where m.kind in ('meat_sale','sweets','offcut')), 0),
    'cash_sales',  coalesce(sum(m.net_amount) filter (where m.kind in ('meat_sale','sweets','offcut') and m.pay_method = 'cash'), 0),
    'card_sales',  coalesce(sum(m.net_amount) filter (where m.kind in ('meat_sale','sweets','offcut') and m.pay_method = 'card'), 0),
    'credit_sales',coalesce(sum(m.net_amount) filter (where m.kind in ('meat_sale','sweets','offcut') and m.pay_method = 'credit'), 0),
    'discounts',   coalesce(sum(m.discount) filter (where m.kind in ('meat_sale','sweets','offcut') and m.return_of is null), 0),
    'entries',     (select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) from (
                      select kind k, sum(amount) v from cash_entries
                       where branch_id = p_branch and business_day = p_day and status = 'active' group by kind) z))
    from movements m
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active'
$$;

create or replace function public.approve_day(p_branch smallint, p_day date, p_ref text default null, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  if not is_manager() then raise exception 'اعتماد اليوم للمدير فقط'; end if;
  if p_day >= bday(now()) then
    raise exception 'يوم % لسه شغال — الاعتماد بيبقى بعد ما اليوم يخلص (من 4 الفجر اللي بعده)', p_day;
  end if;
  if exists (select 1 from shifts where branch_id = p_branch and business_day = p_day and status = 'open') then
    raise exception 'لسه فيه وردية مفتوحة في اليوم ده — لازم تتسلّم الأول';
  end if;
  if is_day_locked(p_branch, p_day) then raise exception 'اليوم ده معتمد بالفعل'; end if;
  v := day_totals(p_branch, p_day);
  insert into day_approvals (branch_id, day, approved_by, daftra_ref, note, totals)
  values (p_branch, p_day, auth.uid(), nullif(btrim(p_ref), ''), nullif(btrim(p_note), ''), v);
  return v;
end $$;

create or replace function public.reopen_day(p_branch smallint, p_day date, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare a day_approvals;
begin
  if not is_manager() then raise exception 'إعادة فتح اليوم للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب سبب إعادة الفتح'; end if;
  select * into a from day_approvals where branch_id = p_branch and day = p_day;
  if not found then raise exception 'اليوم ده مش معتمد'; end if;
  insert into day_reopens (branch_id, day, reason, approval) values (p_branch, p_day, btrim(p_reason), to_jsonb(a));
  delete from day_approvals where branch_id = p_branch and day = p_day;
end $$;

-- 8) أدوات التصحيح
create or replace function public.log_correction(p_kind text, p_ref bigint, p_branch smallint, p_day date, p_reason text, p_data jsonb)
returns void language sql security definer set search_path = public as $$
  insert into corrections_log (kind, ref_id, branch_id, day, reason, data) values (p_kind, p_ref, p_branch, p_day, p_reason, p_data)
$$;

-- (أ) تصحيح وزن الجرد: يظبط فرق الجرد ده والفرق اللي بعده مع بعض
create or replace function public.correct_count(p_count bigint, p_actual numeric, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare sc shift_counts; s shifts; v_delta numeric; v_mv bigint;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  if p_actual is null or p_actual < 0 then raise exception 'الوزن غير صحيح'; end if;
  select * into sc from shift_counts where id = p_count for update;
  if not found then raise exception 'الجرد غير موجود'; end if;
  select * into s from shifts where id = sc.shift_id;
  if is_day_locked(s.branch_id, s.business_day) then
    raise exception 'يوم % معتمد — سجّل المسؤول عن الفرق في الاستثناءات بدل التصحيح', s.business_day;
  end if;
  v_delta := sc.actual_weight - p_actual;
  if v_delta = 0 then return; end if;
  perform set_config('app.internal', 'on', true);
  perform set_config('app.no_follow', 'on', true);
  update shift_counts set actual_weight = p_actual,
         note = concat_ws(' — ', nullif(note, ''), 'تصحيح من ' || sc.actual_weight || ': ' || btrim(p_reason))
   where id = sc.id;
  if sc.adj_movement_id is not null then
    update movements set weight = weight + v_delta where id = sc.adj_movement_id;
  else
    perform set_config('app.place_shift', sc.shift_id::text, true);
    perform set_config('app.place_at', sc.created_at::text, true);
    insert into movements (carcass_id, kind, weight, note, created_by)
    values (sc.carcass_id, 'count_adj', v_delta, 'فرق جرد (تصحيح وزن)', auth.uid()) returning id into v_mv;
    perform set_config('app.place_shift', '', true);
    perform set_config('app.place_at', '', true);
    update shift_counts set adj_movement_id = v_mv where id = sc.id;
  end if;
  perform set_config('app.no_follow', '', true);
  perform count_follow(sc.carcass_id, sc.created_at, v_delta);
  perform set_config('app.internal', '', true);
  perform log_correction('count', sc.id, s.branch_id, s.business_day, btrim(p_reason),
                         jsonb_build_object('carcass_id', sc.carcass_id, 'from', sc.actual_weight, 'to', p_actual));
end $$;

-- (ب) تصحيح عدّ الدرج أو رقم الشبكة عند التسليم، أو عدّ الدرج عند الاستلام
create or replace function public.correct_shift_cash(p_shift bigint, p_cash numeric, p_card numeric, p_receipt numeric, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare s shifts; n shifts; v_open numeric;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  select * into s from shifts where id = p_shift for update;
  if not found then raise exception 'الوردية غير موجودة'; end if;
  if is_day_locked(s.branch_id, s.business_day) then raise exception 'يوم % معتمد ومقفول', s.business_day; end if;
  if coalesce(p_cash, 0) < 0 or coalesce(p_card, 0) < 0 or coalesce(p_receipt, 0) < 0 then raise exception 'المبلغ غير صحيح'; end if;
  if (p_cash is not null or p_card is not null) and s.status <> 'closed' then raise exception 'الوردية لسه ما اتسلّمتش'; end if;
  if p_receipt is not null then
    if s.receipt_cash is null then raise exception 'الوردية دي ما فيهاش عدّ استلام'; end if;
    v_open := p_receipt - (s.receipt_cash - coalesce(s.opening_cash, s.receipt_cash));
    update shifts set receipt_cash = p_receipt, opening_cash = v_open,
           receipt_cash_diff = case when open_cash_expected is null then null else v_open - open_cash_expected end
     where id = p_shift;
    update shifts x set close_cash_expected = v_open + t.cash_flow
      from v_shift_totals t where x.id = p_shift and t.shift_id = x.id and x.status = 'closed';
  end if;
  if p_cash is not null or p_card is not null then
    update shifts set close_cash_counted = coalesce(p_cash, close_cash_counted), card_machine = coalesce(p_card, card_machine)
     where id = p_shift;
  end if;
  if p_cash is not null then
    select * into n from shifts where prev_shift_id = p_shift;
    if found then
      if is_day_locked(n.branch_id, n.business_day) then raise exception 'يوم الوردية اللي بعدها معتمد'; end if;
      update shifts set open_cash_expected = p_cash,
             receipt_cash_diff = case when opening_cash is null then null else opening_cash - p_cash end
       where id = n.id;
    end if;
  end if;
  perform log_correction('shift_cash', p_shift, s.branch_id, s.business_day, btrim(p_reason),
    jsonb_build_object('cash_from', s.close_cash_counted, 'cash_to', p_cash, 'card_from', s.card_machine, 'card_to', p_card,
                       'receipt_from', s.receipt_cash, 'receipt_to', p_receipt));
end $$;

-- (ج) تصحيح وزن استلام الذبيحة: الفرق اللي الجرد امتصه بيتلغي معاه
create or replace function public.correct_received_weight(p_carcass bigint, p_weight numeric, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare c carcasses; v_delta numeric;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  if p_weight is null or p_weight <= 0 then raise exception 'الوزن غير صحيح'; end if;
  select * into c from carcasses where id = p_carcass for update;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
  v_delta := p_weight - c.original_weight;
  if v_delta = 0 then return; end if;
  update carcasses set original_weight = p_weight, edit_reason = btrim(p_reason) where id = p_carcass;   -- الجرد بيتظبط من trigger الوزن
  perform log_correction('received_weight', p_carcass, c.branch_id, null, btrim(p_reason),
                         jsonb_build_object('from', c.original_weight, 'to', p_weight));
end $$;

-- أي تعديل في وزن استلام الذبيحة (من الأداة أو من شاشة تعديل الذبيحة): أول جرد بعدها يمتص الفرق
create or replace function public.trg_carcass_weight_follow() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.original_weight is distinct from old.original_weight and coalesce(current_setting('app.no_follow', true), '') <> 'on' then
    perform count_follow(new.id, '-infinity'::timestamptz, old.original_weight - new.original_weight);
  end if;
  return null;
end $$;
drop trigger if exists carcasses_zz_weight_follow on public.carcasses;
create trigger carcasses_zz_weight_follow after update of original_weight on public.carcasses
  for each row execute function public.trg_carcass_weight_follow();

-- (د) عملية متأخرة لوردية مسلّمة (قبل اعتماد اليوم)
create or replace function public.place_in_shift(p_shift bigint, p_reason text) returns shifts
language plpgsql security definer set search_path = public as $$
declare s shifts;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب سبب الإدخال المتأخر'; end if;
  select * into s from shifts where id = p_shift;
  if not found then raise exception 'الوردية غير موجودة'; end if;
  if is_day_locked(s.branch_id, s.business_day) then raise exception 'يوم % معتمد — استخدم "تصحيح يوم مقفول"', s.business_day; end if;
  perform set_config('app.place_shift', s.id::text, true);
  perform set_config('app.place_at', (coalesce(s.closed_at, now()) - interval '1 microsecond')::text, true);
  return s;
end $$;
revoke execute on function public.place_in_shift(bigint, text) from public, anon, authenticated;

create or replace function public.add_late_entry(p_shift bigint, p_kind text, p_amount numeric, p_description text,
                                                 p_customer bigint, p_pay_method text, p_reason text)
returns public.cash_entries language plpgsql security definer set search_path = public as $$
declare s shifts; r cash_entries;
begin
  s := place_in_shift(p_shift, p_reason);
  insert into cash_entries (branch_id, kind, amount, description, customer_id, pay_method)
  values (s.branch_id, p_kind, p_amount, p_description, p_customer, coalesce(p_pay_method, 'cash'))
  returning * into r;
  perform set_config('app.place_shift', '', true); perform set_config('app.place_at', '', true);
  perform log_correction('late_entry', r.id, s.branch_id, s.business_day, btrim(p_reason), to_jsonb(r));
  return r;
end $$;

-- (هـ) تصحيح يوم مقفول: حركة عكسية + حركة صحيحة في يوم مفتوح، من غير أثر على درج النهارده
create or replace function public.correct_locked_sale(p_mv bigint, p_new jsonb, p_reason text)
returns setof public.movements language plpgsql security definer set search_path = public as $$
declare o movements; r movements; c_old carcasses; c_new carcasses; v_new_c bigint; v_w numeric; v_price numeric;
        v_amt numeric; v_disc numeric; v_pay text; v_cust bigint; v_closed boolean; e_o numeric := 0; e_n numeric := 0;
        v_inw boolean;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  select * into o from movements where id = p_mv;
  if not found or o.status <> 'active' or o.kind not in ('meat_sale','sweets') or o.return_of is not null
     or (o.is_correction and o.weight <= 0) then
    raise exception 'السطر ده مينفعش يتصحح';
  end if;
  if not is_day_locked(o.branch_id, o.business_day) then
    raise exception 'اليوم مش مقفول — عدّل السطر نفسه';
  end if;
  -- تصحيح قديم لسه في يوم مفتوح: نلغيه ونصحح من الأول
  perform undo_correction(o.id, 'movement', 'إعادة تصحيح: ' || btrim(p_reason));
  if exists (select 1 from movements where correction_of = o.id and is_correction and status = 'active') then
    raise exception 'السطر ده اتصحح في يوم اتقفل — صحّح سطر التصحيح نفسه';
  end if;
  select * into c_old from carcasses where id = o.carcass_id;
  perform set_config('app.internal', 'on', true);
  perform set_config('app.corr_of', o.id::text, true);
  v_closed := coalesce(c_old.status = 'closed', false);
  -- العكس
  insert into movements (carcass_id, branch_id, kind, product_type_id, weight, unit_price, amount, is_free, pay_method,
                         customer_id, discount, order_no, note, is_correction, correction_of, in_weight)
  values (o.carcass_id, o.branch_id, o.kind, o.product_type_id, -o.weight, o.unit_price, -o.amount, o.is_free, o.pay_method,
          o.customer_id, -o.discount, o.order_no, 'عكس — تصحيح يوم ' || o.business_day || ': ' || btrim(p_reason),
          true, o.id, o.in_weight and not v_closed)
  returning * into r;
  return next r;
  if o.in_weight and not v_closed then e_o := o.weight; end if;
  -- الصح (لو مش إلغاء بس)
  if p_new is not null and p_new <> '{}'::jsonb then
    v_new_c := coalesce(nullif(p_new->>'carcass_id', '')::bigint, o.carcass_id);
    select * into c_new from carcasses where id = v_new_c;
    if v_new_c is not null and c_new.id is null then raise exception 'الذبيحة غير موجودة'; end if;
    v_w     := coalesce(nullif(p_new->>'weight', '')::numeric, o.weight);
    v_price := case when p_new ? 'unit_price' then nullif(p_new->>'unit_price', '')::numeric else o.unit_price end;
    v_amt   := case when v_price is not null then round(v_w * v_price, 2)
                    else coalesce(nullif(p_new->>'amount', '')::numeric, o.amount) end;
    v_disc  := coalesce(nullif(p_new->>'discount', '')::numeric, 0);
    v_pay   := coalesce(nullif(p_new->>'pay_method', ''), o.pay_method);
    v_cust  := case when v_pay = 'credit' then coalesce(nullif(p_new->>'customer_id', '')::bigint, o.customer_id) end;
    if v_w <= 0 or v_amt < 0 or v_disc < 0 or v_disc > v_amt then raise exception 'القيم الجديدة غير صحيحة'; end if;
    if o.kind = 'meat_sale' and v_price is null then raise exception 'اكتب سعر الكيلو'; end if;
    if v_pay = 'credit' and v_cust is null then raise exception 'اختار العميل'; end if;
    v_inw := o.in_weight and coalesce(c_new.status, 'active') <> 'closed';
    insert into movements (carcass_id, branch_id, kind, product_type_id, weight, unit_price, amount, is_free, pay_method,
                           customer_id, discount, order_no, note, is_correction, correction_of, in_weight)
    values (v_new_c, coalesce(c_new.branch_id, o.branch_id), o.kind, o.product_type_id, v_w, v_price, v_amt, o.is_free, v_pay,
            v_cust, v_disc, o.order_no, 'تصحيح يوم ' || o.business_day || ': ' || btrim(p_reason), true, o.id, v_inw)
    returning * into r;
    return next r;
    if v_inw then e_n := v_w; end if;
  end if;
  -- الجرد اللي بعد السطر الأصلي كان امتص فرق الوزن: نعكسه هنا في يوم مفتوح
  if v_new_c is null or v_new_c = o.carcass_id then
    perform count_follow(o.carcass_id, o.created_at, e_n - e_o);
  else
    perform count_follow(o.carcass_id, o.created_at, -e_o);
    perform count_follow(v_new_c, o.created_at, e_n);
  end if;
  perform set_config('app.corr_of', '', true);
  perform set_config('app.internal', '', true);
  perform log_correction('locked_sale', o.id, o.branch_id, o.business_day, btrim(p_reason), p_new);
end $$;

create or replace function public.correct_locked_entry(p_entry bigint, p_new jsonb, p_reason text)
returns setof public.cash_entries language plpgsql security definer set search_path = public as $$
declare o cash_entries; r cash_entries; v_kind text; v_amt numeric; v_desc text; v_cust bigint; v_pay text;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  select * into o from cash_entries where id = p_entry;
  if not found or o.status <> 'active' or (o.is_correction and o.amount <= 0) then raise exception 'الحركة دي مينفعش تتصحح'; end if;
  if not is_day_locked(o.branch_id, o.business_day) then raise exception 'اليوم مش مقفول — عدّل الحركة نفسها'; end if;
  perform undo_correction(o.id, 'entry', 'إعادة تصحيح: ' || btrim(p_reason));
  if exists (select 1 from cash_entries where correction_of = o.id and is_correction and status = 'active') then
    raise exception 'الحركة دي اتصححت في يوم اتقفل — صحّح حركة التصحيح نفسها';
  end if;
  perform set_config('app.internal', 'on', true);
  insert into cash_entries (branch_id, kind, amount, description, customer_id, pay_method, is_correction, correction_of)
  values (o.branch_id, o.kind, -o.amount, coalesce(o.description, 'عكس') || ' — عكس تصحيح يوم ' || o.business_day,
          o.customer_id, o.pay_method, true, o.id)
  returning * into r;
  return next r;
  if p_new is not null and p_new <> '{}'::jsonb then
    v_kind := coalesce(nullif(p_new->>'kind', ''), o.kind);
    v_amt  := coalesce(nullif(p_new->>'amount', '')::numeric, o.amount);
    v_desc := coalesce(nullif(btrim(p_new->>'description'), ''), o.description, 'تصحيح');
    v_cust := case when v_kind = 'collection' then coalesce(nullif(p_new->>'customer_id', '')::bigint, o.customer_id) end;
    v_pay  := case when v_kind = 'collection' then coalesce(nullif(p_new->>'pay_method', ''), o.pay_method) else 'cash' end;
    if v_amt <= 0 then raise exception 'المبلغ غير صحيح'; end if;
    insert into cash_entries (branch_id, kind, amount, description, customer_id, pay_method, is_correction, correction_of)
    values (o.branch_id, v_kind, v_amt, v_desc || ' — تصحيح يوم ' || o.business_day, v_cust, v_pay, true, o.id)
    returning * into r;
    return next r;
  end if;
  perform set_config('app.internal', '', true);
  perform log_correction('locked_entry', o.id, o.branch_id, o.business_day, btrim(p_reason), p_new);
end $$;

-- (و) تراجع عن تصحيح لسه يومه مفتوح
create or replace function public.undo_correction(p_orig bigint, p_kind text, p_reason text)
returns int language plpgsql security definer set search_path = public as $$
declare n int := 0; r record; v_int text := coalesce(current_setting('app.internal', true), '');
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  perform set_config('app.internal', 'on', true);
  if p_kind = 'movement' then
    for r in select id, branch_id, business_day from movements
              where correction_of = p_orig and is_correction and status = 'active' order by id desc loop
      if not is_day_locked(r.branch_id, r.business_day) then
        update movements set status = 'void', void_reason = 'تراجع: ' || btrim(p_reason) where id = r.id;
        n := n + 1;
      end if;
    end loop;
  elsif p_kind = 'entry' then
    for r in select id, branch_id, business_day from cash_entries
              where correction_of = p_orig and is_correction and status = 'active' order by id desc loop
      if not is_day_locked(r.branch_id, r.business_day) then
        update cash_entries set status = 'void', void_reason = 'تراجع: ' || btrim(p_reason) where id = r.id;
        n := n + 1;
      end if;
    end loop;
  else
    raise exception 'نوع غير معروف';
  end if;
  perform set_config('app.internal', v_int, true);
  if n > 0 then perform log_correction('undo_' || p_kind, p_orig, null, null, btrim(p_reason), jsonb_build_object('rows', n)); end if;
  return n;
end $$;

-- 9) سعر الشراء: تعديل سعر موجود محتاج سبب
drop function if exists public.set_purchase_cost(bigint, numeric);
create or replace function public.set_purchase_cost(p_carcass bigint, p_amount numeric, p_reason text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_old numeric;
begin
  if not can_enter_cost() then raise exception 'ليس لديك صلاحية إدخال سعر الشراء'; end if;
  select amount into v_old from carcass_costs where carcass_id = p_carcass and kind = 'purchase' and status = 'active';
  if v_old is not null and v_old <> p_amount and coalesce(btrim(p_reason), '') = '' then
    raise exception 'اكتب سبب تعديل سعر الشراء';
  end if;
  update carcass_costs set status = 'void' where carcass_id = p_carcass and kind = 'purchase' and status = 'active';
  insert into carcass_costs (carcass_id, kind, description, amount, created_by, reason)
  values (p_carcass, 'purchase', 'سعر الشراء', p_amount, auth.uid(), nullif(btrim(p_reason), ''));
end $$;

-- 10) التصافي: الذبائح الحقيقية الأول، وبعدها بيانات البداية (ملف Excel)، وبعدها الافتراضي
insert into public.yield_seed (kind, weight, yield, with_head, note)
select * from (values
('calf', 90, 0.7467, true, 'Excel 2026-06-01'),
('calf', 79, 0.8525, true, 'Excel 2026-05-14'),
('calf', 86, 0.7953, true, 'Excel 2026-05-28'),
('calf', 86, 0.7977, true, 'Excel 2026-06-06'),
('calf', 75, 0.8213, true, 'Excel 2026-06-27'),
('calf', 56, 0.9107, true, 'Excel 2026-06-04'),
('calf', 66.5, 0.8722, true, 'Excel 2026-06-11'),
('calf', 75, 0.8333, true, 'Excel 2026-06-25'),
('calf', 68.5, 0.8343, true, 'Excel 2026-06-11'),
('calf', 46, 0.837, true, 'Excel 2026-07-02'),
('calf', 72, 0.8403, true, 'Excel 2026-06-24'),
('calf', 62.5, 0.8504, true, 'Excel 2026-06-04'),
('calf', 119.6, 0.814, true, 'Excel 2026-05-07'),
('calf', 75, 0.86, true, 'Excel 2026-06-29'),
('calf', 69.3, 0.8687, true, 'Excel 2026-05-07'),
('calf', 108, 0.7856, true, 'Excel 2026-05-09'),
('calf', 40, 0.875, true, 'Excel 2026-07-02'),
('calf', 70, 0.8929, true, 'Excel 2026-05-30'),
('calf', 88, 0.9006, true, 'Excel 2026-05-14'),
('calf', 92.5, 0.7946, true, 'Excel 2026-06-09'),
('calf', 100, 0.831, true, 'Excel 2026-05-18'),
('calf', 95.4, 0.8407, true, 'Excel 2026-05-05'),
('calf', 97, 0.8454, true, 'Excel 2026-07-02'),
('calf', 111, 0.8495, true, 'Excel 2026-05-11'),
('calf', 113, 0.8496, true, 'Excel 2026-06-25'),
('calf', 97.4, 0.8619, true, 'Excel 2026-05-20'),
('calf', 102, 0.8652, true, 'Excel 2026-06-30'),
('calf', 105, 0.8767, true, 'Excel 2026-05-19'),
('calf', 106.5, 0.8906, true, 'Excel 2026-05-20')
) v(kind, weight, yield, with_head, note)
where not exists (select 1 from public.yield_seed);

drop function if exists public.estimate_yield(text, numeric);
create or replace function public.estimate_yield(p_kind text, p_weight numeric, p_head boolean default true) returns numeric
language sql stable security definer set search_path = public as $$
  with real as (
    select c.original_weight w,
           least(greatest(
             sum(m.weight) filter (where m.kind = 'meat_sale' and m.in_weight)
             / nullif(c.original_weight - coalesce(sum(m.weight) filter (where m.kind = 'transfer_out'), 0)
                                        - coalesce(sum(m.weight) filter (where m.kind = 'count_adj'), 0), 0), 0.3), 1) yv
      from carcasses c join movements m on m.carcass_id = c.id and m.status = 'active'
     where c.kind = p_kind and c.status = 'closed' and c.parent_id is null and coalesce(c.with_head, true) = coalesce(p_head, true)
     group by c.id
     having sum(m.weight) filter (where m.kind = 'meat_sale' and m.in_weight) > 0
  ), pool as (
    select w, yv, 0 src from real where yv is not null
    union all
    select weight, yield, 1 from yield_seed
     where kind = p_kind and with_head = coalesce(p_head, true) and (select count(*) from real where yv is not null) < 5
  ), near as (select yv from pool order by src, abs(w - p_weight) limit 5)
  select coalesce(
    (select round(avg(yv), 4) from near having count(*) >= 5),
    least(greatest(coalesce((select (value #>> '{}')::numeric from app_settings where key = 'yield_' || p_kind), 0.85), 0.3), 1));
$$;
grant execute on function public.estimate_yield(text, numeric, boolean) to authenticated;

create or replace function public.trg_carcass_yield() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.est_yield is null then
      new.est_yield := case when new.parent_id is not null then (select est_yield from carcasses where id = new.parent_id)
                            else estimate_yield(new.kind, new.original_weight, coalesce(new.with_head, true)) end;
    end if;
  else
    if new.est_yield is distinct from old.est_yield and not is_manager() and not is_internal() then
      raise exception 'نسبة اللحم المتوقعة بيعدلها المدير بس';
    end if;
    -- الوزن أو الرأس اتصلح: التقدير يتحسب من جديد (لو المدير ما غيّرش النسبة بإيده في نفس التعديل)
    if new.parent_id is null and new.status = 'active' and old.est_yield is not null
       and new.est_yield is not distinct from old.est_yield
       and (new.with_head is distinct from old.with_head or new.original_weight is distinct from old.original_weight) then
      new.est_yield := estimate_yield(new.kind, new.original_weight, coalesce(new.with_head, true));
    end if;
  end if;
  return new;
end $$;

update public.app_settings set value = '0.825'::jsonb where key = 'yield_sheep' and value = '0.85'::jsonb;
insert into public.app_settings (key, value) values ('list_price_calf', '65'::jsonb), ('list_price_sheep', '65'::jsonb)
  on conflict (key) do nothing;

-- الذبائح الشغالة تاخد التقدير الجديد
select set_config('app.internal', 'on', false);
update public.carcasses set est_yield = public.estimate_yield(kind, original_weight, coalesce(with_head, true))
 where status = 'active' and parent_id is null and est_yield is not null;
update public.carcasses ch set est_yield = p.est_yield from public.carcasses p
 where ch.parent_id = p.id and ch.status = 'active' and ch.est_yield is not null;
select set_config('app.internal', '', false);

-- 11) العروض: اليوم = يوم العمل، والتصحيحات برّه درج النهارده
create or replace view public.v_movements with (security_invoker = true) as
SELECT m.id,
    m.carcass_id,
    c.code AS carcass_code,
    c.kind AS carcass_kind,
    m.branch_id,
    m.shift_id,
    m.kind,
    m.product_type_id,
    pt.name AS product_name,
    m.weight,
    m.unit_price,
    m.net_amount AS amount,
    m.is_free,
    m.over_limit,
    m.note,
    m.status,
    m.void_reason,
    m.created_by,
    m.created_at,
    m.updated_by,
    m.updated_at,
    COALESCE(m.business_day, bday(m.created_at)) AS day,
    round(k.total_cost / c.original_weight, 4) AS cost_per_kg,
        CASE
            WHEN c.id IS NULL THEN 0::numeric
            WHEN k.total_cost IS NULL THEN NULL::numeric
            WHEN c.est_yield IS NULL THEN
            CASE
                WHEN m.in_weight THEN round(m.weight * k.total_cost / c.original_weight, 2)
                ELSE 0::numeric
            END
            WHEN m.kind = 'transfer_out'::text THEN round(m.weight * k.total_cost / c.original_weight, 2)
            WHEN m.kind = 'meat_sale'::text AND m.in_weight OR m.kind = 'count_adj'::text THEN round(m.weight * k.total_cost / (c.original_weight * c.est_yield), 2)
            WHEN m.kind = 'closing_adj'::text THEN COALESCE(carcass_trueup(c.id), 0::numeric)
            ELSE 0::numeric
        END AS cogs,
    m.amount AS gross_amount,
    m.discount,
    m.pay_method,
    m.customer_id,
    cu.name AS customer_name,
    m.order_no,
    m.estimated,
    c.breed_id,
    br.name AS breed_name,
    m.in_weight,
    m.return_of,
    m.source_offcut_id,
    m.offcut_state,
    m.return_of IS NOT NULL AS is_return,
    pt.is_head,
    c.est_yield,
    m.business_day,
    m.is_correction,
    m.correction_of,
    m.discount_reason,
    m.last_edit_reason
   FROM movements m
     LEFT JOIN carcasses c ON c.id = m.carcass_id
     LEFT JOIN product_types pt ON pt.id = m.product_type_id
     LEFT JOIN v_carcass_cost k ON k.carcass_id = m.carcass_id
     LEFT JOIN customers cu ON cu.id = m.customer_id
     LEFT JOIN breeds br ON br.id = c.breed_id;

create or replace view public.v_cash_entries with (security_invoker = true) as
SELECT e.id,
    e.branch_id,
    e.shift_id,
    e.kind,
    e.amount,
    e.pay_method,
    e.description,
    e.customer_id,
    e.status,
    e.void_reason,
    e.created_by,
    e.created_at,
    e.updated_by,
    e.updated_at,
    COALESCE(e.business_day, bday(e.created_at)) AS day,
    cu.name AS customer_name,
    e.business_day,
    e.is_correction,
    e.correction_of,
    e.last_edit_reason
   FROM cash_entries e
     LEFT JOIN customers cu ON cu.id = e.customer_id;

create or replace view public.v_shift_totals with (security_invoker = true) as
SELECT s.id AS shift_id,
    s.branch_id,
    COALESCE(m.gross, 0::numeric) AS gross_sales,
    COALESCE(m.disc, 0::numeric) AS discounts,
    COALESCE(m.net, 0::numeric) AS net_sales,
    COALESCE(m.cash, 0::numeric) AS cash_sales,
    COALESCE(m.card, 0::numeric) AS card_sales,
    COALESCE(m.credit, 0::numeric) AS credit_sales,
    COALESCE(m.orders, 0::bigint) AS orders_count,
    COALESCE(m.est, 0::bigint) AS estimated_count,
    COALESCE(e.coll_cash, 0::numeric) AS collections_cash,
    COALESCE(e.coll_card, 0::numeric) AS collections_card,
    COALESCE(e.cash_in, 0::numeric) AS cash_in,
    COALESCE(e.expense, 0::numeric) AS expense,
    COALESCE(e.livestock, 0::numeric) AS livestock,
    COALESCE(e.allowance, 0::numeric) AS allowance,
    COALESCE(e.advance, 0::numeric) AS advance,
    COALESCE(e.withdrawal, 0::numeric) AS withdrawal,
    COALESCE(m.cash, 0::numeric) + COALESCE(e.coll_cash, 0::numeric) + COALESCE(e.cash_in, 0::numeric) - COALESCE(e.expense, 0::numeric) - COALESCE(e.livestock, 0::numeric) - COALESCE(e.allowance, 0::numeric) - COALESCE(e.advance, 0::numeric) - COALESCE(e.withdrawal, 0::numeric) AS cash_flow,
    COALESCE(m.card, 0::numeric) + COALESCE(e.coll_card, 0::numeric) AS card_total,
    COALESCE(m.ret, 0::numeric) AS returns_total,
    COALESCE(m.ret_cash, 0::numeric) AS returns_cash
   FROM shifts s
     LEFT JOIN LATERAL ( SELECT sum(x.amount) FILTER (WHERE x.return_of IS NULL) AS gross,
            sum(x.discount) FILTER (WHERE x.return_of IS NULL) AS disc,
            sum(x.net_amount) AS net,
            sum(x.net_amount) FILTER (WHERE x.pay_method = 'cash'::text) AS cash,
            sum(x.net_amount) FILTER (WHERE x.pay_method = 'card'::text) AS card,
            sum(x.net_amount) FILTER (WHERE x.pay_method = 'credit'::text) AS credit,
            - sum(x.net_amount) FILTER (WHERE x.return_of IS NOT NULL) AS ret,
            - sum(x.net_amount) FILTER (WHERE x.return_of IS NOT NULL AND x.pay_method = 'cash'::text) AS ret_cash,
            count(DISTINCT COALESCE(x.order_no, - x.id)) FILTER (WHERE x.return_of IS NULL AND (x.kind <> 'offcut'::text OR x.amount > 0::numeric)) AS orders,
            count(*) FILTER (WHERE x.estimated) AS est
           FROM movements x
          WHERE x.shift_id = s.id AND x.status = 'active'::text AND NOT x.is_correction AND (x.kind = ANY (ARRAY['meat_sale'::text, 'sweets'::text, 'offcut'::text]))) m ON true
     LEFT JOIN LATERAL ( SELECT sum(y.amount) FILTER (WHERE y.kind = 'collection'::text AND y.pay_method = 'cash'::text) AS coll_cash,
            sum(y.amount) FILTER (WHERE y.kind = 'collection'::text AND y.pay_method = 'card'::text) AS coll_card,
            sum(y.amount) FILTER (WHERE y.kind = 'cash_in'::text) AS cash_in,
            sum(y.amount) FILTER (WHERE y.kind = 'expense'::text) AS expense,
            sum(y.amount) FILTER (WHERE y.kind = 'livestock'::text) AS livestock,
            sum(y.amount) FILTER (WHERE y.kind = 'allowance'::text) AS allowance,
            sum(y.amount) FILTER (WHERE y.kind = 'advance'::text) AS advance,
            sum(y.amount) FILTER (WHERE y.kind = 'withdrawal'::text) AS withdrawal
           FROM cash_entries y
          WHERE y.shift_id = s.id AND y.status = 'active'::text AND NOT y.is_correction) e ON true;

-- 12) تسجيل البيعة: سبب المفاصلة (اختياري)
drop function if exists public.record_sale(jsonb, text, bigint, numeric, text, smallint);
CREATE OR REPLACE FUNCTION public.record_sale(p_lines jsonb, p_pay_method text DEFAULT 'cash'::text, p_customer bigint DEFAULT NULL::bigint, p_paid numeric DEFAULT NULL::numeric, p_note text DEFAULT NULL::text, p_branch smallint DEFAULT NULL::smallint, p_disc_reason text DEFAULT NULL::text)
 RETURNS SETOF movements
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  e jsonb; v_n int; i int; v_branch smallint; v_cb smallint; v_src bigint;
  v_amts numeric[] := '{}'; v_amt numeric; v_tot numeric := 0; v_disc numeric := 0; v_left numeric;
  v_big int := 0; v_d numeric; v_order bigint; r movements; v_w numeric; v_left_kg numeric;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'الطلب فاضي';
  end if;
  v_n := jsonb_array_length(p_lines);
  if v_n > 40 then raise exception 'الطلب فيه أسطر كتير'; end if;
  if coalesce(p_pay_method, '') not in ('cash','card','credit') then raise exception 'طريقة الدفع غير صحيحة'; end if;
  if p_pay_method = 'credit' and p_customer is null then raise exception 'اختار العميل للبيع الآجل'; end if;
  if p_disc_reason is not null and p_disc_reason not in ('extra','rounding','price') then raise exception 'سبب المفاصلة غير صحيح'; end if;

  for i in 0..v_n - 1 loop
    e := p_lines -> i;
    v_src := nullif(e->>'source_offcut_id', '')::bigint;
    if v_src is not null then
      select branch_id into v_cb from movements where id = v_src and kind = 'offcut';
      if v_cb is null then raise exception 'الصنف مش في قايمة الخوارج'; end if;
    elsif nullif(e->>'carcass_id', '') is not null then
      select branch_id into v_cb from carcasses where carcasses.id = (e->>'carcass_id')::bigint;
      if v_cb is null then raise exception 'الذبيحة غير موجودة'; end if;
    else
      v_cb := case when is_manager() then p_branch else my_branch() end;
      if v_cb is null then raise exception 'اختار الملحمة'; end if;
    end if;
    if v_branch is null then v_branch := v_cb;
    elsif v_branch <> v_cb then raise exception 'كل أصناف الطلب لازم تكون من نفس الملحمة'; end if;
    v_w := (e->>'weight')::numeric;
    if v_w is null or v_w <= 0 then raise exception 'الوزن غير صحيح في السطر %', i + 1; end if;
    if coalesce(e->>'kind', '') not in ('meat_sale','sweets') then raise exception 'نوع السطر غير صحيح'; end if;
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
    if v_disc = 0 or v_amts[i] = 0 or i = v_big then v_d := 0;
    else v_d := least(round(v_disc * v_amts[i] / v_tot, 2), v_amts[i]); end if;
    v_left := v_left - v_d;
    v_amts[i] := v_d;
  end loop;
  v_amts[v_big] := v_left;

  for i in 1..v_n loop
    e := p_lines -> (i - 1);
    v_src := nullif(e->>'source_offcut_id', '')::bigint;
    insert into movements (carcass_id, branch_id, kind, product_type_id, weight, unit_price, amount, is_free,
                           pay_method, customer_id, discount, order_no, estimated, note, source_offcut_id, discount_reason)
    values (case when v_src is null then nullif(e->>'carcass_id', '')::bigint end, v_branch,
            e->>'kind', (e->>'product_type_id')::int, (e->>'weight')::numeric,
            (e->>'unit_price')::numeric, coalesce((e->>'amount')::numeric, 0), coalesce((e->>'is_free')::boolean, false),
            p_pay_method, case when p_pay_method = 'credit' then p_customer end, v_amts[i], v_order,
            coalesce((e->>'estimated')::boolean, false),
            coalesce(nullif(btrim(e->>'note'), ''), nullif(btrim(p_note), '')), v_src,
            case when v_disc > 0 then p_disc_reason end)
    returning * into r;
    if v_src is not null then
      select o.weight - coalesce((select sum(x.weight) from movements x where x.source_offcut_id = o.id and x.status = 'active'), 0)
        into v_left_kg from movements o where o.id = v_src;
      if coalesce((e->>'offcut_done')::boolean, true) or (v_left_kg is not null and v_left_kg <= 0.0005
                                                          and (select weight from movements where id = v_src) > 0) then
        perform set_offcut_state(v_src, 'done');
      end if;
    end if;
    return next r;
  end loop;
end $function$;
grant execute on function public.record_sale(jsonb, text, bigint, numeric, text, smallint, text) to authenticated;

-- بيعة متأخرة لوردية مسلّمة: بتتحط قبل جرد التسليم، فالعجز اللي ظهر في الجرد بيتصلح لوحده
create or replace function public.add_late_sale(p_shift bigint, p_lines jsonb, p_pay_method text, p_customer bigint,
                                                p_paid numeric, p_note text, p_disc_reason text, p_reason text)
returns setof public.movements language plpgsql security definer set search_path = public as $$
declare s shifts; r movements;
begin
  s := place_in_shift(p_shift, p_reason);
  for r in select * from record_sale(p_lines, p_pay_method, p_customer, p_paid,
                                     concat_ws(' — ', nullif(btrim(p_note), ''), 'متأخرة: ' || btrim(p_reason)), s.branch_id, p_disc_reason) loop
    if r.branch_id <> s.branch_id then raise exception 'الذبيحة مش في ملحمة الوردية دي'; end if;
    return next r;
  end loop;
  perform set_config('app.place_shift', '', true); perform set_config('app.place_at', '', true);
  perform log_correction('late_sale', p_shift, s.branch_id, s.business_day, btrim(p_reason), p_lines);
end $$;
grant execute on function public.add_late_sale(bigint, jsonb, text, bigint, numeric, text, text, text) to authenticated;


-- 13) الحركة اللي بتتسجل من أداة التصحيح
CREATE OR REPLACE FUNCTION public.trg_movements_before()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  c        carcasses;
  o        movements;
  v_mgr    boolean := is_manager();
  v_int    boolean := is_internal();
  v_rem    numeric;
  v_sh     text;
  v_cat    text;
  v_head   boolean;
  v_st     text;
  v_br     smallint;
begin
  -- تغيير حالة صنف في قايمة الخوارج بس (من جوه البرنامج)
  if tg_op = 'UPDATE' and coalesce(current_setting('app.state_only', true), '') = 'on' then
    v_st := new.offcut_state; new := old; new.offcut_state := v_st; return new;
  end if;

  if not v_int and not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;

  -- سطور التصحيح: بتتسجل من أدوات التصحيح بس، وقيمها محسوبة هناك
  if tg_op = 'INSERT' and new.is_correction then
    if not v_int then raise exception 'سطور التصحيح بتتسجل من أدوات التصحيح'; end if;
    if new.carcass_id is not null then
      select * into c from carcasses where id = new.carcass_id for update;
      new.branch_id := coalesce(new.branch_id, c.branch_id);
    end if;
    if new.branch_id is null then raise exception 'اختار الملحمة'; end if;
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now(); new.status := 'active'; new.void_reason := null;
    new.updated_by := null; new.updated_at := null; new.over_limit := false; new.offcut_state := null;
    new.pay_method := coalesce(new.pay_method, 'cash'); new.discount := coalesce(new.discount, 0);
    new.estimated := false; new.in_weight := coalesce(new.in_weight, true);
    new.shift_id := open_shift_for(new.branch_id);
    return new;
  end if;
  if tg_op = 'UPDATE' and old.is_correction then
    if not v_int then raise exception 'سطور التصحيح متتعدلش — استخدم "تراجع عن التصحيح" أو صحّح من جديد'; end if;
    new.created_by := old.created_by; new.created_at := old.created_at; new.shift_id := old.shift_id;
    new.is_correction := true; new.correction_of := old.correction_of;
    new.updated_by := auth.uid(); new.updated_at := now();
    return new;
  end if;

  -- المرتجع: بيتسجل من زرار المرتجع بس، وقيمه محسوبة هناك
  if tg_op = 'INSERT' and new.return_of is not null then
    if not v_int then raise exception 'المرتجع بيتسجل من زرار المرتجع'; end if;
    if new.carcass_id is not null then perform 1 from carcasses where id = new.carcass_id for update; end if;
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now(); new.status := 'active'; new.void_reason := null;
    new.updated_by := null; new.updated_at := null; new.over_limit := false; new.offcut_state := null;
    new.shift_id := open_shift_for(new.branch_id);
    return new;
  end if;
  if tg_op = 'UPDATE' and old.return_of is not null then
    if not v_int and not v_mgr then
      if old.created_by is distinct from auth.uid() then raise exception 'لا يمكنك تعديل عملية موظف آخر'; end if;
      select status into v_sh from shifts where id = old.shift_id;
      if v_sh = 'closed' then raise exception 'الوردية اتقفلت — التعديل للمدير فقط'; end if;
    end if;
    if old.status = 'void' and new.status = 'active' and not v_mgr then raise exception 'استرجاع عملية ملغاة للمدير فقط'; end if;
    if new.status = 'void' and old.status = 'active' and coalesce(btrim(new.void_reason), '') = '' and not v_int then
      raise exception 'اكتب سبب الإلغاء';
    end if;
    v_st := new.status; v_sh := new.void_reason;
    new := old; new.status := v_st; new.void_reason := v_sh;
    new.updated_by := auth.uid(); new.updated_at := now();
    return new;
  end if;

  -- بيع من قايمة الخوارج: الذبيحة والصنف من القايمة
  if tg_op = 'INSERT' and new.source_offcut_id is not null then
    select * into o from movements where id = new.source_offcut_id for update;
    if not found or o.kind <> 'offcut' or o.status <> 'active' then raise exception 'الصنف مش في قايمة الخوارج'; end if;
    if o.offcut_state is distinct from 'pending' then raise exception 'الصنف ده اتباع أو اتشطب من القايمة'; end if;
    if new.kind <> 'sweets' then raise exception 'البيع من قايمة الخوارج بيتسجل حلويات'; end if;
    new.carcass_id := o.carcass_id; new.product_type_id := o.product_type_id;
  end if;

  if new.carcass_id is not null then
    select * into c from carcasses where id = new.carcass_id for update;
    if not found then raise exception 'الذبيحة غير موجودة'; end if;
  elsif new.kind <> 'sweets' then
    raise exception 'اختار الذبيحة';
  end if;

  -- الملحمة
  v_br := case when o.id is not null then o.branch_id
               when c.id is not null then c.branch_id
               when tg_op = 'UPDATE' then old.branch_id
               when v_mgr or v_int then new.branch_id
               else my_branch() end;
  if v_br is null then raise exception 'اختار الملحمة'; end if;
  if not v_int and not v_mgr and v_br is distinct from my_branch() then
    if my_branch() is null then raise exception 'حسابك مش مربوط بملحمة — كلّم المدير'; end if;
    raise exception 'الذبيحة % مش في ملحمتك', coalesce(c.code, '');
  end if;

  if tg_op = 'INSERT' then
    if new.kind in ('count_adj','closing_adj') and not v_int then
      raise exception 'فروقات الجرد تتسجل من تسليم واستلام الوردية فقط';
    end if;
    if c.status = 'closed' and not v_int and new.kind not in ('sweets','offcut') then
      raise exception 'الذبيحة % منتهية — تقدر تبيع منها حلويات بس', c.code;
    end if;
    new.branch_id  := v_br;
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now();
    new.status     := 'active';
    new.void_reason := null;
    new.updated_by := null; new.updated_at := null;
    new.shift_id   := open_shift_for(v_br);
    new.offcut_state := case when new.kind = 'offcut' then 'pending' end;
  else
    if not v_int and not v_mgr then
      if old.created_by is distinct from auth.uid() then raise exception 'لا يمكنك تعديل عملية موظف آخر'; end if;
      select status into v_sh from shifts where id = old.shift_id;
      if v_sh = 'closed' then raise exception 'الوردية اتقفلت — التعديل للمدير فقط'; end if;
      if old.status = 'void' then raise exception 'العملية ملغاة بالفعل'; end if;
      if new.carcass_id is distinct from old.carcass_id then raise exception 'تغيير الذبيحة للمدير فقط'; end if;
    end if;
    if old.kind in ('count_adj','closing_adj') and not v_int then
      raise exception 'فروقات الجرد لا تُعدّل يدوياً';
    end if;
    if new.kind <> old.kind then raise exception 'لا يمكن تغيير نوع العملية — ألغها وسجل عملية جديدة'; end if;
    if old.status = 'void' and new.status = 'active' and not v_mgr then raise exception 'استرجاع عملية ملغاة للمدير فقط'; end if;
    if new.status = 'void' and old.status = 'active' and coalesce(btrim(new.void_reason), '') = '' and not v_int then
      raise exception 'اكتب سبب الإلغاء';
    end if;
    if c.status = 'closed' and not v_int and (old.in_weight or new.kind not in ('sweets','offcut')) then
      raise exception 'الذبيحة % منتهية — أعد فتحها أولاً', c.code;
    end if;
    if new.status = 'void' and old.status = 'active' and old.kind = 'offcut'
       and exists (select 1 from movements x where x.source_offcut_id = old.id and x.status = 'active') then
      raise exception 'الصنف ده اتباع منه — ألغي البيعة الأول';
    end if;
    new.created_by := old.created_by; new.created_at := old.created_at; new.shift_id := old.shift_id;
    new.order_no   := old.order_no; new.source_offcut_id := old.source_offcut_id; new.return_of := old.return_of;
    new.offcut_state := old.offcut_state;
    new.branch_id  := case when new.carcass_id is distinct from old.carcass_id and c.id is not null then c.branch_id else old.branch_id end;
    new.updated_by := auth.uid(); new.updated_at := now();
  end if;

  -- الصنف
  if new.kind in ('sweets','offcut') then
    select category, is_head into v_cat, v_head from product_types where id = new.product_type_id;
    if v_cat is null then raise exception 'اختار الصنف'; end if;
    if not (v_cat = new.kind or (new.kind = 'offcut' and v_cat = 'sweets')) then raise exception 'نوع المنتج لا يتبع هذا القسم'; end if;
    if v_head and c.id is not null and not c.with_head
       and (tg_op = 'INSERT' or new.product_type_id is distinct from old.product_type_id or new.carcass_id is distinct from old.carcass_id) then
      raise exception '% اتوزن من غير رأس — مفيش رأس تتباع منه', c.code;
    end if;
    if tg_op = 'INSERT' and new.kind = 'sweets' and new.source_offcut_id is null and c.id is not null
       and exists (select 1 from movements x where x.carcass_id = c.id and x.kind = 'offcut' and x.status = 'active'
                    and x.offcut_state = 'pending' and x.product_type_id = new.product_type_id) then
      raise exception 'الصنف ده من % في قايمة الخوارج — بيعه من القايمة', c.code;
    end if;
  end if;

  -- التسعير
  if new.kind = 'meat_sale' then
    if new.unit_price is null then raise exception 'اكتب سعر الكيلو'; end if;
    new.is_free := false; new.product_type_id := null;
    new.amount := round(new.weight * new.unit_price, 2);
  elsif new.kind = 'offcut' then
    -- الخوارج: بتطلع من العجل لقايمة الخوارج من غير فلوس
    new.is_free := true; new.amount := 0; new.unit_price := null;
  elsif new.kind = 'sweets' then
    if new.is_free then
      new.amount := 0; new.unit_price := null;
    elsif new.unit_price is not null then
      new.amount := round(new.weight * new.unit_price, 2);
    end if;
  else
    new.amount := 0; new.unit_price := null; new.is_free := false; new.product_type_id := null;
  end if;

  -- طريقة الدفع والخصم
  if new.kind in ('meat_sale','sweets') then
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

  -- جوه وزن الذبيحة ولا برّه؟
  if new.kind in ('sweets','offcut') then
    if new.source_offcut_id is not null or c.id is null then
      new.in_weight := false;                       -- من القايمة (اتخصمت قبل كده) أو من غير ذبيحة
    elsif c.status = 'closed' then
      if tg_op = 'INSERT' or not v_int then new.in_weight := false; end if;
    elsif tg_op = 'INSERT' or new.product_type_id is distinct from old.product_type_id or new.carcass_id is distinct from old.carcass_id then
      select coalesce(pt.in_carcass_weight, true) into new.in_weight from product_types pt where pt.id = new.product_type_id;
    else
      new.in_weight := old.in_weight;
    end if;
    if c.id is null and exists (select 1 from product_types pt where pt.id = new.product_type_id and pt.in_carcass_weight) then
      raise exception 'الصنف ده جوه وزن العجل — اختار العجل اللي اتباع منه';
    end if;
  else
    new.in_weight := true;
  end if;

  -- التجاوز: لا يمنع البيع، فقط يعلّم العملية
  new.over_limit := false;
  if new.status = 'active' and new.in_weight and c.id is not null and new.kind in ('meat_sale','sweets','offcut') then
    select c.original_weight - coalesce(sum(m.weight), 0) into v_rem
      from movements m
     where m.carcass_id = new.carcass_id and m.status = 'active' and m.in_weight
       and (tg_op = 'INSERT' or m.id <> new.id);
    new.over_limit := (v_rem - new.weight) < 0;
  end if;
  return new;
end $function$;

-- 14) مسح بيانات التجربة يشمل الجداول الجديدة
CREATE OR REPLACE FUNCTION public.reset_trial_data(p_password text, p_confirm text, p_dry boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare v_hash text;
begin
  if not is_manager() then raise exception 'المسح للمدير بس'; end if;
  if coalesce((select value from app_settings where key = 'allow_reset'), 'false'::jsonb) <> 'true'::jsonb then
    raise exception 'مسح البيانات مقفول من الإعدادات';
  end if;
  if btrim(coalesce(p_confirm, '')) <> 'مسح' then raise exception 'اكتب كلمة "مسح" للتأكيد'; end if;
  select encrypted_password into v_hash from auth.users where id = auth.uid();
  if v_hash is null or coalesce(p_password, '') = '' or crypt(p_password, v_hash) <> v_hash then
    raise exception 'الباسورد غلط';
  end if;
  if coalesce(p_dry, false) then return; end if;   -- تأكيد بس (قبل تنزيل النسخة الاحتياطية)
  truncate table public.notifications, public.audit_log, public.transfers, public.shift_counts,
                 public.cash_entry_daftra, public.daftra_exports, public.cash_entries, public.movements,
                 public.carcass_costs, public.carcasses, public.shifts, public.customers,
                 public.day_approvals, public.day_reopens, public.corrections_log, public.exception_reviews
    restart identity cascade;
  perform setval('public.calf_code_seq', 1, false);
  perform setval('public.sheep_code_seq', 1, false);
  perform setval('public.order_no_seq', 1, false);
end $function$;

-- 15) الصلاحيات
revoke execute on function public.count_follow(bigint, timestamptz, numeric), public.log_correction(text, bigint, smallint, date, text, jsonb)
  from public, anon, authenticated;
grant execute on function
  public.approve_day(smallint, date, text, text), public.reopen_day(smallint, date, text), public.day_totals(smallint, date),
  public.correct_count(bigint, numeric, text), public.correct_shift_cash(bigint, numeric, numeric, numeric, text),
  public.undo_correction(bigint, text, text),
  public.correct_received_weight(bigint, numeric, text),
  public.add_late_entry(bigint, text, numeric, text, bigint, text, text),
  public.correct_locked_sale(bigint, jsonb, text), public.correct_locked_entry(bigint, jsonb, text),
  public.set_purchase_cost(bigint, numeric, text), public.add_late_sale(bigint, jsonb, text, bigint, numeric, text, text, text), public.is_day_locked(smallint, date), public.bday(timestamptz)
to authenticated;

notify pgrst, 'reload schema';

-- 16) الاستثناءات: كل اللي محتاج المدير يبص عليه في يوم وفرع
insert into public.app_settings (key, value) values ('carcass_alert_days', '7'::jsonb) on conflict (key) do nothing;

create or replace function public.day_exceptions(p_branch smallint, p_day date)
returns table (key text, kind text, level text, title text, detail text, ref jsonb)
language plpgsql stable security definer set search_path = public as $$
declare v_days int := coalesce((select (value #>> '{}')::int from app_settings where app_settings.key = 'carcass_alert_days'), 7);
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  -- خصم أكبر من 20% في الفاتورة
  return query
  select 'disc:' || coalesce(m.order_no, -min(m.id))::text, 'discount', 'bad',
         'خصم ' || round(100 * sum(m.discount) / nullif(sum(m.amount), 0)) || '% في فاتورة',
         'الإجمالي ' || sum(m.amount) || ' · الخصم ' || sum(m.discount)
           || coalesce(' · السبب: ' || max(case m.discount_reason when 'extra' then 'زيادة للزبون' when 'rounding' then 'تقريب' when 'price' then 'مفاصلة سعر' end), ''),
         jsonb_build_object('order_no', m.order_no, 'movement_id', min(m.id), 'by', max(m.created_by::text))
    from movements m
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active' and m.return_of is null
     and not m.is_correction and m.kind in ('meat_sale','sweets')
   group by coalesce(m.order_no, -m.id), m.order_no
  having sum(m.discount) > 0.2 * sum(m.amount) and sum(m.amount) > 0;
  -- إلغاءات
  return query
  select 'void:m' || m.id, 'void', 'warn', 'إلغاء ' || case m.kind when 'meat_sale' then 'بيع لحم' when 'sweets' then 'حلويات' when 'offcut' then 'خوارج' else m.kind end,
         coalesce(c.code || ' · ', '') || m.weight || ' كجم · ' || m.amount || ' · ' || coalesce(m.void_reason, ''),
         jsonb_build_object('movement_id', m.id, 'by', coalesce(m.updated_by, m.created_by)::text)
    from movements m left join carcasses c on c.id = m.carcass_id
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'void' and not m.is_correction;
  return query
  select 'void:e' || e.id, 'void', 'warn', 'إلغاء حركة درج',
         e.kind || ' · ' || e.amount || ' · ' || coalesce(e.description, '') || ' · ' || coalesce(e.void_reason, ''),
         jsonb_build_object('entry_id', e.id, 'by', coalesce(e.updated_by, e.created_by)::text)
    from cash_entries e
   where e.branch_id = p_branch and e.business_day = p_day and e.status = 'void' and not e.is_correction;
  -- مرتجعات
  return query
  select 'ret:' || m.id, 'return', 'info', 'مرتجع', coalesce(c.code || ' · ', '') || -m.weight || ' كجم · ' || -m.net_amount,
         jsonb_build_object('movement_id', m.id, 'by', m.created_by::text)
    from movements m left join carcasses c on c.id = m.carcass_id
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active' and m.return_of is not null;
  -- بدون مقابل
  return query
  select 'free:' || m.id, 'free', 'info', 'حلويات بدون مقابل', coalesce(c.code || ' · ', '') || coalesce(pt.name, '') || ' ' || m.weight || ' كجم',
         jsonb_build_object('movement_id', m.id, 'by', m.created_by::text)
    from movements m left join carcasses c on c.id = m.carcass_id left join product_types pt on pt.id = m.product_type_id
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active' and m.is_free and m.kind = 'sweets';
  -- بيع لحم تحت تكلفة الكيلو
  return query
  select 'below:' || v.id, 'below_cost', 'bad', 'بيع لحم تحت التكلفة',
         v.carcass_code || ' · ' || v.weight || ' كجم بـ ' || round(v.amount / v.weight, 2) || ' والتكلفة ' || round(v.cogs / v.weight, 2) || ' للكيلو',
         jsonb_build_object('movement_id', v.id, 'carcass_id', v.carcass_id, 'by', v.created_by::text)
    from v_movements v
   where v.branch_id = p_branch and v.day = p_day and v.status = 'active' and v.kind = 'meat_sale' and v.return_of is null
     and not v.is_correction and v.weight > 0 and v.cogs is not null and v.amount < v.cogs - 0.01;
  -- فروق الجرد (مع كشف الفرق المعكوس: تسليم + استلام عكسه = غالباً وزن اتكتب غلط)
  return query
  with sc as (
    select x.*, s.business_day, s.branch_id, c.code,
           (select row_to_json(y)::jsonb from (select n.id, n.diff, n.actual_weight, n.expected_weight, n.shift_id from shift_counts n
              where n.carcass_id = x.carcass_id and n.created_at > x.created_at order by n.created_at limit 1) y) nxt,
           (select n.diff from shift_counts n where n.carcass_id = x.carcass_id and n.created_at < x.created_at order by n.created_at desc limit 1) prv
      from shift_counts x join shifts s on s.id = x.shift_id join carcasses c on c.id = x.carcass_id
     where s.branch_id = p_branch and s.business_day = p_day and x.diff <> 0)
  select 'count:' || sc.id, case when (sc.nxt->>'diff')::numeric * sc.diff < 0 and least(abs((sc.nxt->>'diff')::numeric), abs(sc.diff)) >= 0.5 * greatest(abs((sc.nxt->>'diff')::numeric), abs(sc.diff))
                                 then 'count_flip' else 'count' end,
         case when abs(sc.diff) >= 1 then 'bad' else 'warn' end,
         case when (sc.nxt->>'diff')::numeric * sc.diff < 0 and least(abs((sc.nxt->>'diff')::numeric), abs(sc.diff)) >= 0.5 * greatest(abs((sc.nxt->>'diff')::numeric), abs(sc.diff))
              then 'فرق جرد واتعكس في اللي بعده — ' || sc.code else 'فرق جرد — ' || sc.code end,
         case sc.stage when 'close' then 'عند التسليم' else 'عند الاستلام' end || ': المفروض ' || sc.expected_weight || ' · الفعلي ' || sc.actual_weight
           || ' · ' || case when sc.diff < 0 then 'عجز ' else 'زيادة ' end || abs(sc.diff) || ' كجم'
           || coalesce(' · اللي بعده: ' || (sc.nxt->>'diff'), ''),
         jsonb_build_object('count_id', sc.id, 'carcass_id', sc.carcass_id, 'shift_id', sc.shift_id, 'stage', sc.stage, 'diff', sc.diff,
                            'actual', sc.actual_weight, 'expected', sc.expected_weight, 'next', sc.nxt, 'by', sc.created_by::text)
    from sc
   where not (coalesce(sc.prv, 0) * sc.diff < 0 and least(abs(sc.prv), abs(sc.diff)) >= 0.5 * greatest(abs(sc.prv), abs(sc.diff)));   -- نص التاني من فرق معكوس بيظهر مع الأول
  -- فروق الدرج والشبكة (مع كشف الفرق المعكوس في الاستلام اللي بعده)
  return query
  with sh as (
    select s.*, n.id n_id, n.receipt_cash_diff n_diff, n.receipt_cash n_receipt
      from shifts s left join shifts n on n.prev_shift_id = s.id
     where s.branch_id = p_branch and s.business_day = p_day)
  select 'cash:' || sh.id, case when sh.n_diff * (sh.close_cash_counted - sh.close_cash_expected) < 0
                                    and least(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected)) >= 0.5 * greatest(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected))
                                then 'cash_flip' else 'cash' end,
         case when abs(sh.close_cash_counted - sh.close_cash_expected) >= 10 then 'bad' else 'warn' end,
         case when sh.n_diff * (sh.close_cash_counted - sh.close_cash_expected) < 0
                   and least(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected)) >= 0.5 * greatest(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected))
              then 'فرق درج واتعكس في الاستلام' else 'فرق الدرج عند التسليم' end,
         'المتوقع ' || sh.close_cash_expected || ' · المعدود ' || sh.close_cash_counted || ' · الفرق ' || (sh.close_cash_counted - sh.close_cash_expected)
           || coalesce(' · فرق الاستلام بعده ' || sh.n_diff, ''),
         jsonb_build_object('shift_id', sh.id, 'next_shift_id', sh.n_id, 'diff', sh.close_cash_counted - sh.close_cash_expected,
                            'counted', sh.close_cash_counted, 'next_diff', sh.n_diff, 'next_receipt', sh.n_receipt, 'by', sh.closed_by::text)
    from sh where sh.status = 'closed' and sh.close_cash_counted is not null and sh.close_cash_counted <> sh.close_cash_expected;
  return query
  select 'card:' || s.id, 'card', case when abs(s.card_machine - s.card_expected) >= 10 then 'bad' else 'warn' end, 'فرق الشبكة',
         'البرنامج ' || s.card_expected || ' · الماكينة ' || s.card_machine || ' · الفرق ' || (s.card_machine - s.card_expected),
         jsonb_build_object('shift_id', s.id, 'diff', s.card_machine - s.card_expected, 'by', s.closed_by::text)
    from shifts s
   where s.branch_id = p_branch and s.business_day = p_day and s.status = 'closed' and s.card_machine is not null and s.card_machine <> s.card_expected;
  return query
  select 'rcash:' || s.id, 'receipt', case when abs(s.receipt_cash_diff) >= 10 then 'bad' else 'warn' end, 'فرق الدرج عند الاستلام',
         'المفروض ' || s.open_cash_expected || ' · المعدود ' || s.opening_cash || ' · الفرق ' || s.receipt_cash_diff,
         jsonb_build_object('shift_id', s.id, 'diff', s.receipt_cash_diff, 'by', s.received_by::text)
    from shifts s
   where s.branch_id = p_branch and s.business_day = p_day and coalesce(s.receipt_cash_diff, 0) <> 0
     and not exists (select 1 from shifts p where p.id = s.prev_shift_id and p.close_cash_counted is not null
                      and s.receipt_cash_diff * (p.close_cash_counted - p.close_cash_expected) < 0
                      and least(abs(s.receipt_cash_diff), abs(p.close_cash_counted - p.close_cash_expected)) >= 0.5 * greatest(abs(s.receipt_cash_diff), abs(p.close_cash_counted - p.close_cash_expected)));
  -- تعديل سعر الشراء أو الوزن أو النسبة
  return query
  select 'edit:' || a.id, 'carcass_edit', 'warn', 'تعديل ' || case when a.table_name = 'carcass_costs' then 'سعر الشراء' else 'الذبيحة' end || ' — ' || coalesce(c.code, ''),
         case when a.table_name = 'carcass_costs' then 'السعر القديم ' || (a.old_data->>'amount')
              else concat_ws(' · ',
                case when a.old_data->>'original_weight' is distinct from a.new_data->>'original_weight' then 'الوزن ' || (a.old_data->>'original_weight') || ' ← ' || (a.new_data->>'original_weight') end,
                case when a.old_data->>'est_yield' is distinct from a.new_data->>'est_yield' then 'النسبة ' || (a.old_data->>'est_yield') || ' ← ' || (a.new_data->>'est_yield') end) end
           || coalesce(' · ' || nullif(coalesce(a.new_data->>'last_edit_reason', a.new_data->>'reason'), ''), ''),
         jsonb_build_object('carcass_id', c.id, 'by', a.changed_by::text)
    from audit_log a
    left join carcasses c on c.id = case when a.table_name = 'carcass_costs' then (a.old_data->>'carcass_id')::bigint else a.record_id::bigint end
   where a.action = 'UPDATE' and bday(a.changed_at) = p_day and coalesce(c.branch_id, p_branch) = p_branch
     and ((a.table_name = 'carcass_costs' and a.old_data->>'kind' = 'purchase' and a.old_data->>'status' = 'active' and a.new_data->>'status' = 'void')
       or (a.table_name = 'carcasses' and (a.old_data->>'original_weight' is distinct from a.new_data->>'original_weight'
                                           or (a.old_data->>'est_yield' is distinct from a.new_data->>'est_yield' and a.changed_by is not null))));
  -- التصحيحات
  return query
  select 'corr:' || l.id, 'correction', 'info',
         case l.kind when 'count' then 'تصحيح وزن جرد' when 'shift_cash' then 'تصحيح عدّ الدرج/الشبكة' when 'received_weight' then 'تصحيح وزن استلام ذبيحة'
                     when 'late_sale' then 'بيعة متأخرة لوردية مسلّمة' when 'late_entry' then 'حركة درج متأخرة' when 'locked_sale' then 'تصحيح بيعة يوم مقفول'
                     when 'locked_entry' then 'تصحيح حركة درج يوم مقفول' else 'تراجع عن تصحيح' end,
         coalesce(l.reason, ''), jsonb_build_object('ref_id', l.ref_id, 'by', l.by_user::text)
    from corrections_log l
   where bday(l.at) = p_day and coalesce(l.branch_id, p_branch) = p_branch;
  -- ذبائح من غير سعر أو قاعدة كتير (حالة حالية، مش خاصة باليوم)
  return query
  select 'nocost:' || c.id, 'no_cost', 'bad', 'ذبيحة من غير سعر شراء — ' || c.code, 'الربح ناقص لحد ما السعر يتكتب',
         jsonb_build_object('carcass_id', c.id)
    from carcasses c
   where c.branch_id = p_branch and c.status = 'active'
     and not exists (select 1 from carcass_costs k where k.carcass_id = c.id and k.kind = 'purchase' and k.status = 'active')
     and c.parent_id is null;
  return query
  select 'old:' || c.id || ':' || p_day, 'old_carcass', 'warn', 'ذبيحة قاعدة من ' || (p_day - bday(c.received_at)) || ' يوم — ' || c.code,
         'المتبقي ' || round(carcass_remaining(c.id), 2) || ' كجم من ' || c.original_weight,
         jsonb_build_object('carcass_id', c.id)
    from carcasses c
   where c.branch_id = p_branch and c.status = 'active' and p_day - bday(c.received_at) >= v_days;
end $$;
grant execute on function public.day_exceptions(smallint, date) to authenticated;
notify pgrst, 'reload schema';

-- =====================================================================
-- 27) تصحيح 09ب
-- =====================================================================
-- =====================================================================
-- تصحيح 09ب: مينفعش يتعتمد يوم لسه شغال
-- اعتماد يوم العمل الحالي كان بيقفل الوردية اللي بتفتح بعده (زي إخراج الخوارج).
-- الاعتماد بقى للأيام اللي خلصت بس (بعد 4 الفجر اللي بعدها)،
-- وأي اعتماد ليوم لسه شغال بيتفتح تلقائياً مع تسجيل السبب.
-- يتشغّل بعد 09. آمن يتشغّل أكتر من مرة.
-- =====================================================================

create or replace function public.approve_day(p_branch smallint, p_day date, p_ref text default null, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  if not is_manager() then raise exception 'اعتماد اليوم للمدير فقط'; end if;
  if p_day >= bday(now()) then
    raise exception 'يوم % لسه شغال — الاعتماد بيبقى بعد ما اليوم يخلص (من 4 الفجر اللي بعده)', p_day;
  end if;
  if exists (select 1 from shifts where branch_id = p_branch and business_day = p_day and status = 'open') then
    raise exception 'لسه فيه وردية مفتوحة في اليوم ده — لازم تتسلّم الأول';
  end if;
  if is_day_locked(p_branch, p_day) then raise exception 'اليوم ده معتمد بالفعل'; end if;
  v := day_totals(p_branch, p_day);
  insert into day_approvals (branch_id, day, approved_by, daftra_ref, note, totals)
  values (p_branch, p_day, auth.uid(), nullif(btrim(p_ref), ''), nullif(btrim(p_note), ''), v);
  return v;
end $$;

insert into public.day_reopens (branch_id, day, reason, approval, by_user)
select a.branch_id, a.day, 'اتعتمد واليوم لسه شغال — اتفتح تلقائياً مع تصحيح 09ب', to_jsonb(a), null
  from public.day_approvals a where a.day >= public.bday(now());
delete from public.day_approvals where day >= public.bday(now());

notify pgrst, 'reload schema';

-- =====================================================================
-- 28) تحديث 10 (v10) — نفس محتوى migration_10_v10.sql
-- =====================================================================
-- =====================================================================
-- تحديث 10 (v10): حدود الكبدة والقلب، الرأس مرة واحدة، الدفع المقسوم
-- (كاش + شبكة + آجل)، وتعديل الفاتورة من غير مرتجع
-- يتشغّل بعد 09 و09ب. آمن يتشغّل أكتر من مرة.
-- =====================================================================

-- 1) حدود الصنف لكل ذبيحة: {"calf":{"warn":3,"max":6},"sheep":{...}}
alter table public.product_types add column if not exists limits jsonb;
update public.product_types set limits = '{"calf":{"warn":3,"max":6}}'::jsonb
 where limits is null and (name like '%كبدة%' or name like '%كبده%' or name like '%قلب%');

-- 2) الرأس مرة واحدة + الحد الأقصى للصنف من نفس الذبيحة
create or replace function public.trg_mv_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_head boolean; v_lim jsonb; v_kind text; v_code text; v_name text; v_max numeric; v_sum numeric;
begin
  if new.kind not in ('sweets','offcut') or new.status <> 'active' or new.return_of is not null
     or new.source_offcut_id is not null or new.carcass_id is null or new.is_correction then return new; end if;
  if tg_op = 'UPDATE' and old.status = 'active' and old.product_type_id is not distinct from new.product_type_id
     and old.carcass_id is not distinct from new.carcass_id and new.weight <= old.weight then return new; end if;
  select coalesce(is_head, false), limits, name into v_head, v_lim, v_name from product_types where id = new.product_type_id;
  select kind, code into v_kind, v_code from carcasses where id = new.carcass_id;
  if v_head and exists (
      select 1 from movements x join product_types p on p.id = x.product_type_id
       where x.carcass_id = new.carcass_id and x.id <> new.id and x.status = 'active' and x.kind in ('sweets','offcut')
         and x.return_of is null and x.source_offcut_id is null and p.is_head
         and not exists (select 1 from movements r where r.return_of = x.id and r.status = 'active')) then
    raise exception 'رأس % اتطلعت أو اتباعت قبل كده — مينفعش مرتين', v_code;
  end if;
  v_max := nullif(v_lim -> v_kind ->> 'max', '')::numeric;
  if v_max is not null then
    select coalesce(sum(x.weight), 0) into v_sum from movements x
     where x.carcass_id = new.carcass_id and x.product_type_id = new.product_type_id and x.id <> new.id
       and x.status = 'active' and x.kind in ('sweets','offcut') and x.source_offcut_id is null;
    if v_sum + new.weight > v_max + 0.0005 then
      raise exception '% من % هتبقى % كجم — مينفعش أكتر من % كجم', v_name, v_code, round(v_sum + new.weight, 3), v_max;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists movements_zz4_guard on public.movements;
create trigger movements_zz4_guard before insert or update on public.movements for each row execute function public.trg_mv_guard();

-- 3) حماية الحركة: الدفع المقسوم وتعديل الفاتورة (نفس الكاشير ونفس المبلغ)
CREATE OR REPLACE FUNCTION public.trg_movements_before()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  c        carcasses;
  o        movements;
  v_mgr    boolean := is_manager();
  v_int    boolean := is_internal();
  v_rem    numeric;
  v_sh     text;
  v_cat    text;
  v_head   boolean;
  v_st     text;
  v_br     smallint;
begin
  -- تغيير حالة صنف في قايمة الخوارج بس (من جوه البرنامج)
  if tg_op = 'UPDATE' and coalesce(current_setting('app.state_only', true), '') = 'on' then
    v_st := new.offcut_state; new := old; new.offcut_state := v_st; return new;
  end if;

  if not v_int and not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;

  -- سطور التصحيح: بتتسجل من أدوات التصحيح بس، وقيمها محسوبة هناك
  if tg_op = 'INSERT' and new.is_correction then
    if not v_int then raise exception 'سطور التصحيح بتتسجل من أدوات التصحيح'; end if;
    if new.carcass_id is not null then
      select * into c from carcasses where id = new.carcass_id for update;
      new.branch_id := coalesce(new.branch_id, c.branch_id);
    end if;
    if new.branch_id is null then raise exception 'اختار الملحمة'; end if;
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now(); new.status := 'active'; new.void_reason := null;
    new.updated_by := null; new.updated_at := null; new.over_limit := false; new.offcut_state := null;
    new.pay_method := coalesce(new.pay_method, 'cash'); new.discount := coalesce(new.discount, 0);
    new.estimated := false; new.in_weight := coalesce(new.in_weight, true);
    new.shift_id := open_shift_for(new.branch_id);
    return new;
  end if;
  if tg_op = 'UPDATE' and old.is_correction then
    if not v_int then raise exception 'سطور التصحيح متتعدلش — استخدم "تراجع عن التصحيح" أو صحّح من جديد'; end if;
    new.created_by := old.created_by; new.created_at := old.created_at; new.shift_id := old.shift_id;
    new.is_correction := true; new.correction_of := old.correction_of;
    new.updated_by := auth.uid(); new.updated_at := now();
    return new;
  end if;

  -- المرتجع: بيتسجل من زرار المرتجع بس، وقيمه محسوبة هناك
  if tg_op = 'INSERT' and new.return_of is not null then
    if not v_int then raise exception 'المرتجع بيتسجل من زرار المرتجع'; end if;
    if new.carcass_id is not null then perform 1 from carcasses where id = new.carcass_id for update; end if;
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now(); new.status := 'active'; new.void_reason := null;
    new.updated_by := null; new.updated_at := null; new.over_limit := false; new.offcut_state := null;
    new.shift_id := open_shift_for(new.branch_id);
    return new;
  end if;
  if tg_op = 'UPDATE' and old.return_of is not null then
    if not v_int and not v_mgr then
      if old.created_by is distinct from auth.uid() then raise exception 'لا يمكنك تعديل عملية موظف آخر'; end if;
      select status into v_sh from shifts where id = old.shift_id;
      if v_sh = 'closed' then raise exception 'الوردية اتقفلت — التعديل للمدير فقط'; end if;
    end if;
    if old.status = 'void' and new.status = 'active' and not v_mgr then raise exception 'استرجاع عملية ملغاة للمدير فقط'; end if;
    if new.status = 'void' and old.status = 'active' and coalesce(btrim(new.void_reason), '') = '' and not v_int then
      raise exception 'اكتب سبب الإلغاء';
    end if;
    v_st := new.status; v_sh := new.void_reason;
    new := old; new.status := v_st; new.void_reason := v_sh;
    new.updated_by := auth.uid(); new.updated_at := now();
    return new;
  end if;

  -- بيع من قايمة الخوارج: الذبيحة والصنف من القايمة
  if tg_op = 'INSERT' and new.source_offcut_id is not null then
    select * into o from movements where id = new.source_offcut_id for update;
    if not found or o.kind <> 'offcut' or o.status <> 'active' then raise exception 'الصنف مش في قايمة الخوارج'; end if;
    if o.offcut_state is distinct from 'pending' then raise exception 'الصنف ده اتباع أو اتشطب من القايمة'; end if;
    if new.kind <> 'sweets' then raise exception 'البيع من قايمة الخوارج بيتسجل حلويات'; end if;
    new.carcass_id := o.carcass_id; new.product_type_id := o.product_type_id;
  end if;

  if new.carcass_id is not null then
    select * into c from carcasses where id = new.carcass_id for update;
    if not found then raise exception 'الذبيحة غير موجودة'; end if;
  elsif new.kind <> 'sweets' then
    raise exception 'اختار الذبيحة';
  end if;

  -- الملحمة
  v_br := case when o.id is not null then o.branch_id
               when c.id is not null then c.branch_id
               when tg_op = 'UPDATE' then old.branch_id
               when v_mgr or v_int then new.branch_id
               else my_branch() end;
  if v_br is null then raise exception 'اختار الملحمة'; end if;
  if not v_int and not v_mgr and v_br is distinct from my_branch() then
    if my_branch() is null then raise exception 'حسابك مش مربوط بملحمة — كلّم المدير'; end if;
    raise exception 'الذبيحة % مش في ملحمتك', coalesce(c.code, '');
  end if;

  if tg_op = 'INSERT' then
    if new.kind in ('count_adj','closing_adj') and not v_int then
      raise exception 'فروقات الجرد تتسجل من تسليم واستلام الوردية فقط';
    end if;
    if c.status = 'closed' and not v_int and new.kind not in ('sweets','offcut') then
      raise exception 'الذبيحة % منتهية — تقدر تبيع منها حلويات بس', c.code;
    end if;
    new.branch_id  := v_br;
    new.created_by := case when v_int and nullif(current_setting('app.keep_creator', true), '') is not null
                           then current_setting('app.keep_creator', true)::uuid else coalesce(auth.uid(), new.created_by) end;
    new.created_at := now();
    new.status     := 'active';
    new.void_reason := null;
    new.updated_by := null; new.updated_at := null;
    new.shift_id   := open_shift_for(v_br);
    new.offcut_state := case when new.kind = 'offcut' then 'pending' end;
  else
    if not v_int and not v_mgr then
      if old.created_by is distinct from auth.uid() then raise exception 'لا يمكنك تعديل عملية موظف آخر'; end if;
      select status into v_sh from shifts where id = old.shift_id;
      if v_sh = 'closed' then raise exception 'الوردية اتقفلت — التعديل للمدير فقط'; end if;
      if old.status = 'void' then raise exception 'العملية ملغاة بالفعل'; end if;
      if new.carcass_id is distinct from old.carcass_id then raise exception 'تغيير الذبيحة للمدير فقط'; end if;
    end if;
    if old.kind in ('count_adj','closing_adj') and not v_int then
      raise exception 'فروقات الجرد لا تُعدّل يدوياً';
    end if;
    if new.kind <> old.kind then raise exception 'لا يمكن تغيير نوع العملية — ألغها وسجل عملية جديدة'; end if;
    if old.status = 'void' and new.status = 'active' and not v_mgr then raise exception 'استرجاع عملية ملغاة للمدير فقط'; end if;
    if new.status = 'void' and old.status = 'active' and coalesce(btrim(new.void_reason), '') = '' and not v_int then
      raise exception 'اكتب سبب الإلغاء';
    end if;
    if c.status = 'closed' and not v_int and (old.in_weight or new.kind not in ('sweets','offcut')) then
      raise exception 'الذبيحة % منتهية — أعد فتحها أولاً', c.code;
    end if;
    if new.status = 'void' and old.status = 'active' and old.kind = 'offcut'
       and exists (select 1 from movements x where x.source_offcut_id = old.id and x.status = 'active') then
      raise exception 'الصنف ده اتباع منه — ألغي البيعة الأول';
    end if;
    new.created_by := old.created_by; new.created_at := old.created_at; new.shift_id := old.shift_id;
    new.order_no   := old.order_no; new.source_offcut_id := old.source_offcut_id; new.return_of := old.return_of;
    new.offcut_state := old.offcut_state;
    new.branch_id  := case when new.carcass_id is distinct from old.carcass_id and c.id is not null then c.branch_id else old.branch_id end;
    new.updated_by := auth.uid(); new.updated_at := now();
  end if;

  -- الصنف
  if new.kind in ('sweets','offcut') then
    select category, is_head into v_cat, v_head from product_types where id = new.product_type_id;
    if v_cat is null then raise exception 'اختار الصنف'; end if;
    if not (v_cat = new.kind or (new.kind = 'offcut' and v_cat = 'sweets')) then raise exception 'نوع المنتج لا يتبع هذا القسم'; end if;
    if v_head and c.id is not null and not c.with_head
       and (tg_op = 'INSERT' or new.product_type_id is distinct from old.product_type_id or new.carcass_id is distinct from old.carcass_id) then
      raise exception '% اتوزن من غير رأس — مفيش رأس تتباع منه', c.code;
    end if;
    if tg_op = 'INSERT' and new.kind = 'sweets' and new.source_offcut_id is null and c.id is not null
       and exists (select 1 from movements x where x.carcass_id = c.id and x.kind = 'offcut' and x.status = 'active'
                    and x.offcut_state = 'pending' and x.product_type_id = new.product_type_id) then
      raise exception 'الصنف ده من % في قايمة الخوارج — بيعه من القايمة', c.code;
    end if;
  end if;

  -- التسعير
  if new.kind = 'meat_sale' then
    if new.unit_price is null then raise exception 'اكتب سعر الكيلو'; end if;
    new.is_free := false; new.product_type_id := null;
    -- المبلغ بيتحسب من الوزن والسعر لما يتغيروا بس (سطور الدفع المقسوم مبلغها محسوب بالظبط في record_sale)
    if coalesce(current_setting('app.keep_amount', true), '') <> 'on'
       and (tg_op = 'INSERT' or new.weight is distinct from old.weight or new.unit_price is distinct from old.unit_price) then
      new.amount := round(new.weight * new.unit_price, 2);
    end if;
  elsif new.kind = 'offcut' then
    -- الخوارج: بتطلع من العجل لقايمة الخوارج من غير فلوس
    new.is_free := true; new.amount := 0; new.unit_price := null;
  elsif new.kind = 'sweets' then
    if new.is_free then
      new.amount := 0; new.unit_price := null;
    elsif new.unit_price is not null and coalesce(current_setting('app.keep_amount', true), '') <> 'on'
          and (tg_op = 'INSERT' or new.weight is distinct from old.weight or new.unit_price is distinct from old.unit_price
               or new.is_free is distinct from old.is_free) then
      new.amount := round(new.weight * new.unit_price, 2);
    end if;
  else
    new.amount := 0; new.unit_price := null; new.is_free := false; new.product_type_id := null;
  end if;

  -- طريقة الدفع والخصم
  if new.kind in ('meat_sale','sweets') then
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

  -- جوه وزن الذبيحة ولا برّه؟
  if new.kind in ('sweets','offcut') then
    if new.source_offcut_id is not null or c.id is null then
      new.in_weight := false;                       -- من القايمة (اتخصمت قبل كده) أو من غير ذبيحة
    elsif c.status = 'closed' then
      if tg_op = 'INSERT' or not v_int then new.in_weight := false; end if;
    elsif tg_op = 'INSERT' or new.product_type_id is distinct from old.product_type_id or new.carcass_id is distinct from old.carcass_id then
      select coalesce(pt.in_carcass_weight, true) into new.in_weight from product_types pt where pt.id = new.product_type_id;
    else
      new.in_weight := old.in_weight;
    end if;
    if c.id is null and exists (select 1 from product_types pt where pt.id = new.product_type_id and pt.in_carcass_weight) then
      raise exception 'الصنف ده جوه وزن العجل — اختار العجل اللي اتباع منه';
    end if;
  else
    new.in_weight := true;
  end if;

  -- التجاوز: لا يمنع البيع، فقط يعلّم العملية
  new.over_limit := false;
  if new.status = 'active' and new.in_weight and c.id is not null and new.kind in ('meat_sale','sweets','offcut') then
    select c.original_weight - coalesce(sum(m.weight), 0) into v_rem
      from movements m
     where m.carcass_id = new.carcass_id and m.status = 'active' and m.in_weight
       and (tg_op = 'INSERT' or m.id <> new.id);
    new.over_limit := (v_rem - new.weight) < 0;
  end if;
  return new;
end $function$;

-- 4) تسجيل البيعة: الدفع ممكن يتقسم كاش/شبكة/آجل
drop function if exists public.record_sale(jsonb, text, bigint, numeric, text, smallint, text);
CREATE OR REPLACE FUNCTION public.record_sale(p_lines jsonb, p_pay_method text DEFAULT 'cash'::text, p_customer bigint DEFAULT NULL::bigint, p_paid numeric DEFAULT NULL::numeric, p_note text DEFAULT NULL::text, p_branch smallint DEFAULT NULL::smallint, p_disc_reason text DEFAULT NULL::text, p_split jsonb DEFAULT NULL::jsonb)
 RETURNS SETOF movements
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  e jsonb; v_n int; i int; v_branch smallint; v_cb smallint; v_src bigint;
  v_amts numeric[] := '{}'; v_amt numeric; v_tot numeric := 0; v_disc numeric := 0; v_left numeric;
  v_big int := 0; v_d numeric; v_order bigint; r movements; v_w numeric; v_left_kg numeric;
  v_meth text[] := array['cash','card','credit']; v_tgt numeric[] := array[0,0,0]::numeric[]; v_mi int := 1;
  v_net numeric; v_rest numeric; v_take numeric; v_pw numeric; v_pa numeric; v_pd numeric; v_sw numeric; v_sa numeric; v_sd numeric;
  v_last boolean; v_pay text; v_keep text := coalesce(current_setting('app.keep_amount', true), '');
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'الطلب فاضي';
  end if;
  v_n := jsonb_array_length(p_lines);
  if v_n > 40 then raise exception 'الطلب فيه أسطر كتير'; end if;
  if coalesce(p_pay_method, '') not in ('cash','card','credit') then raise exception 'طريقة الدفع غير صحيحة'; end if;
  if p_split is not null then
    v_tgt := array[coalesce((p_split->>'cash')::numeric, 0), coalesce((p_split->>'card')::numeric, 0), coalesce((p_split->>'credit')::numeric, 0)];
    if v_tgt[1] < 0 or v_tgt[2] < 0 or v_tgt[3] < 0 then raise exception 'مبالغ الدفع غير صحيحة'; end if;
    if v_tgt[3] > 0 and p_customer is null then raise exception 'اختار العميل للجزء الآجل'; end if;
  elsif p_pay_method = 'credit' and p_customer is null then raise exception 'اختار العميل للبيع الآجل'; end if;
  if p_disc_reason is not null and p_disc_reason not in ('extra','rounding','price') then raise exception 'سبب المفاصلة غير صحيح'; end if;

  for i in 0..v_n - 1 loop
    e := p_lines -> i;
    v_src := nullif(e->>'source_offcut_id', '')::bigint;
    if v_src is not null then
      select branch_id into v_cb from movements where id = v_src and kind = 'offcut';
      if v_cb is null then raise exception 'الصنف مش في قايمة الخوارج'; end if;
    elsif nullif(e->>'carcass_id', '') is not null then
      select branch_id into v_cb from carcasses where carcasses.id = (e->>'carcass_id')::bigint;
      if v_cb is null then raise exception 'الذبيحة غير موجودة'; end if;
    else
      v_cb := case when is_manager() then p_branch else my_branch() end;
      if v_cb is null then raise exception 'اختار الملحمة'; end if;
    end if;
    if v_branch is null then v_branch := v_cb;
    elsif v_branch <> v_cb then raise exception 'كل أصناف الطلب لازم تكون من نفس الملحمة'; end if;
    v_w := (e->>'weight')::numeric;
    if v_w is null or v_w <= 0 then raise exception 'الوزن غير صحيح في السطر %', i + 1; end if;
    if coalesce(e->>'kind', '') not in ('meat_sale','sweets') then raise exception 'نوع السطر غير صحيح'; end if;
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
  -- تعديل فاتورة: نفس رقم الطلب
  v_order := coalesce(case when is_internal() then nullif(current_setting('app.order_no', true), '')::bigint end, nextval('order_no_seq'));

  for i in 1..v_n loop
    if v_disc = 0 or v_amts[i] = 0 or i = v_big then v_d := 0;
    else v_d := least(round(v_disc * v_amts[i] / v_tot, 2), v_amts[i]); end if;
    v_left := v_left - v_d;
    v_amts[i] := v_d;
  end loop;
  v_amts[v_big] := v_left;

  if p_split is not null and abs(v_tgt[1] + v_tgt[2] + v_tgt[3] - (v_tot - v_disc)) > 0.005 then
    raise exception 'مجموع الدفع (%) لازم يساوي المطلوب (%)', v_tgt[1] + v_tgt[2] + v_tgt[3], v_tot - v_disc;
  end if;
  if p_split is null then v_mi := array_position(v_meth, p_pay_method); v_tgt[v_mi] := v_tot - v_disc;
  else while v_mi < 3 and v_tgt[v_mi] <= 0.0049 loop v_mi := v_mi + 1; end loop; end if;

  for i in 1..v_n loop
    e := p_lines -> (i - 1);
    v_src := nullif(e->>'source_offcut_id', '')::bigint;
    v_w := (e->>'weight')::numeric;
    v_amt := case when coalesce((e->>'is_free')::boolean, false) then 0
                  when e->>'unit_price' is not null then round(v_w * (e->>'unit_price')::numeric, 2)
                  else coalesce((e->>'amount')::numeric, 0) end;
    v_net := v_amt - v_amts[i];
    v_rest := v_net; v_sw := 0; v_sa := 0; v_sd := 0;
    loop
      -- السطر بيتقسم على طرق الدفع بالترتيب: كاش ثم شبكة ثم آجل
      v_take := least(v_rest, greatest(v_tgt[v_mi], 0));
      v_last := p_split is null or v_take >= v_rest or v_mi = 3;
      if v_last then v_take := v_rest; end if;
      if v_last then
        v_pw := v_w - v_sw; v_pd := v_amts[i] - v_sd; v_pa := v_amt - v_sa;
      else
        v_pw := round(v_w * v_take / v_net, 3); v_pd := floor(v_amts[i] * v_take / v_net * 100) / 100; v_pa := v_take + v_pd;
        if v_pw <= 0 or v_pw >= v_w - v_sw then raise exception 'السطر % صغير قوي يتقسم على طريقتين دفع', i; end if;
      end if;
      v_pay := v_meth[v_mi];
      perform set_config('app.keep_amount', case when v_last and v_sw = 0 then v_keep else 'on' end, true);
      insert into movements (carcass_id, branch_id, kind, product_type_id, weight, unit_price, amount, is_free,
                             pay_method, customer_id, discount, order_no, estimated, note, source_offcut_id, discount_reason)
      values (case when v_src is null then nullif(e->>'carcass_id', '')::bigint end, v_branch,
              e->>'kind', (e->>'product_type_id')::int, v_pw,
              (e->>'unit_price')::numeric, v_pa, coalesce((e->>'is_free')::boolean, false),
              v_pay, case when v_pay = 'credit' then p_customer end, v_pd, v_order,
              coalesce((e->>'estimated')::boolean, false),
              coalesce(nullif(btrim(e->>'note'), ''), nullif(btrim(p_note), '')), v_src,
              case when v_disc > 0 then p_disc_reason end)
      returning * into r;
      return next r;
      v_tgt[v_mi] := v_tgt[v_mi] - v_take;
      v_sw := v_sw + v_pw; v_sa := v_sa + v_pa; v_sd := v_sd + v_pd; v_rest := v_rest - v_take;
      if p_split is not null then while v_mi < 3 and v_tgt[v_mi] <= 0.0049 loop v_mi := v_mi + 1; end loop; end if;
      exit when v_last;
    end loop;
    perform set_config('app.keep_amount', v_keep, true);
    if v_src is not null then
      select o.weight - coalesce((select sum(x.weight) from movements x where x.source_offcut_id = o.id and x.status = 'active'), 0)
        into v_left_kg from movements o where o.id = v_src;
      if coalesce((e->>'offcut_done')::boolean, true) or (v_left_kg is not null and v_left_kg <= 0.0005
                                                          and (select weight from movements where id = v_src) > 0) then
        perform set_offcut_state(v_src, 'done');
      end if;
    end if;
  end loop;
end $function$;
grant execute on function public.record_sale(jsonb, text, bigint, numeric, text, smallint, text, jsonb) to authenticated;

-- 5) تعديل الفاتورة: كل حاجة (الوزن، السعر، الذبيحة، الصنف، الدفع، العميل، الخصم) من غير مرتجع.
--    الفاتورة القديمة بتتلغي والجديدة بتتسجل بنفس الرقم والوردية والوقت، فالجرد والدرج بيتظبطوا لوحدهم.
create or replace function public.edit_order(p_order_no bigint, p_lines jsonb, p_pay_method text, p_customer bigint,
                                             p_paid numeric, p_disc_reason text, p_split jsonb, p_reason text)
returns setof public.movements language plpgsql security definer set search_path = public as $$
declare v_rows movements[]; m movements; v_shift shifts; v_at timestamptz; v_by uuid; v_br smallint; e jsonb; c carcasses;
        v_old jsonb; r movements; v_srcs bigint[] := '{}'; v_src bigint; v_n int := 0; v_newtot numeric := 0; v_oldtot numeric;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب سبب التعديل'; end if;
  select array_agg(x order by x.id) into v_rows from movements x
   where x.order_no = p_order_no and x.status = 'active' and x.kind in ('meat_sale','sweets') and x.return_of is null and not x.is_correction;
  if v_rows is null then raise exception 'الفاتورة غير موجودة أو ملغاة'; end if;
  m := v_rows[1];
  v_br := m.branch_id; v_by := m.created_by;
  select min(x.created_at) into v_at from unnest(v_rows) x;
  select * into v_shift from shifts where id = m.shift_id;
  if exists (select 1 from unnest(v_rows) x where x.shift_id is distinct from m.shift_id) then raise exception 'الفاتورة متقسمة على أكتر من وردية'; end if;
  if exists (select 1 from movements x where x.return_of = any (select y.id from unnest(v_rows) y) and x.status = 'active') then
    raise exception 'الفاتورة دي عليها مرتجع — عدّل المرتجع الأول';
  end if;
  if is_day_locked(v_br, coalesce(m.business_day, bday(m.created_at))) then
    raise exception 'يوم % معتمد ومقفول — التعديل من "تصحيح يوم مقفول"', coalesce(m.business_day, bday(m.created_at));
  end if;
  if not is_manager() then
    if exists (select 1 from unnest(v_rows) x where x.created_by is distinct from auth.uid()) then raise exception 'الفاتورة دي مش بتاعتك'; end if;
    if v_shift.status is distinct from 'open' then raise exception 'الوردية اتقفلت — التعديل للمدير'; end if;
  end if;
  -- الذبائح الجديدة: نفس الملحمة، واللحم من ذبيحة منتهية بس لو كانت في الفاتورة الأصلية
  for e in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    if nullif(e->>'carcass_id', '') is not null then
      select * into c from carcasses where id = (e->>'carcass_id')::bigint;
      if not found then raise exception 'الذبيحة غير موجودة'; end if;
      if c.branch_id <> v_br then raise exception '% مش في نفس الملحمة', c.code; end if;
      if e->>'kind' = 'meat_sale' and c.status = 'closed' and not exists (select 1 from unnest(v_rows) x where x.carcass_id = c.id) then
        raise exception 'الذبيحة % منتهية', c.code;
      end if;
    end if;
  end loop;
  select jsonb_agg(jsonb_build_object('carcass', x.carcass_id, 'product', x.product_type_id, 'weight', x.weight, 'price', x.unit_price,
                                      'amount', x.amount, 'discount', x.discount, 'pay', x.pay_method, 'customer', x.customer_id)),
         sum(x.amount - x.discount)
    into v_old, v_oldtot from unnest(v_rows) x;
  perform set_config('app.internal', 'on', true);
  foreach m in array v_rows loop
    if m.source_offcut_id is not null then v_srcs := v_srcs || m.source_offcut_id; end if;
    update movements set status = 'void', void_reason = 'تعديل فاتورة: ' || btrim(p_reason) where id = m.id;
  end loop;
  foreach v_src in array v_srcs loop perform set_offcut_state(v_src, 'pending'); end loop;
  perform set_config('app.order_no', p_order_no::text, true);
  perform set_config('app.place_shift', v_shift.id::text, true);
  perform set_config('app.place_at', v_at::text, true);
  perform set_config('app.keep_creator', v_by::text, true);
  for r in select * from record_sale(p_lines, coalesce(p_pay_method, 'cash'), p_customer, p_paid, null, v_br, p_disc_reason, p_split) loop
    v_n := v_n + 1; v_newtot := v_newtot + r.amount - r.discount;
  end loop;
  perform set_config('app.keep_amount', 'on', true);
  update movements set last_edit_reason = btrim(p_reason) where order_no = p_order_no and status = 'active' and not is_correction;
  for r in select * from movements where order_no = p_order_no and status = 'active' and not is_correction order by id loop return next r; end loop;
  perform set_config('app.keep_amount', '', true);
  perform set_config('app.order_no', '', true); perform set_config('app.place_shift', '', true); perform set_config('app.place_at', '', true);
  perform set_config('app.keep_creator', '', true); perform set_config('app.internal', '', true);
  perform log_correction('order_edit', p_order_no, v_br, coalesce(v_shift.business_day, bday(v_at)), btrim(p_reason),
    jsonb_build_object('old', v_old, 'new', p_lines, 'summary', 'كان ' || v_oldtot || ' وبقى ' || v_newtot));
end $$;
grant execute on function public.edit_order(bigint, jsonb, text, bigint, numeric, text, jsonb, text) to authenticated;

-- 6) الاستثناءات: الفواتير المعدلة بدل "إلغاء"
create or replace function public.day_exceptions(p_branch smallint, p_day date)
returns table (key text, kind text, level text, title text, detail text, ref jsonb)
language plpgsql stable security definer set search_path = public as $$
declare v_days int := coalesce((select (value #>> '{}')::int from app_settings where app_settings.key = 'carcass_alert_days'), 7);
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  -- خصم أكبر من 20% في الفاتورة
  return query
  select 'disc:' || coalesce(m.order_no, -min(m.id))::text, 'discount', 'bad',
         'خصم ' || round(100 * sum(m.discount) / nullif(sum(m.amount), 0)) || '% في فاتورة',
         'الإجمالي ' || sum(m.amount) || ' · الخصم ' || sum(m.discount)
           || coalesce(' · السبب: ' || max(case m.discount_reason when 'extra' then 'زيادة للزبون' when 'rounding' then 'تقريب' when 'price' then 'مفاصلة سعر' end), ''),
         jsonb_build_object('order_no', m.order_no, 'movement_id', min(m.id), 'by', max(m.created_by::text))
    from movements m
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active' and m.return_of is null
     and not m.is_correction and m.kind in ('meat_sale','sweets')
   group by coalesce(m.order_no, -m.id), m.order_no
  having sum(m.discount) > 0.2 * sum(m.amount) and sum(m.amount) > 0;
  -- إلغاءات
  return query
  select 'void:m' || m.id, 'void', 'warn', 'إلغاء ' || case m.kind when 'meat_sale' then 'بيع لحم' when 'sweets' then 'حلويات' when 'offcut' then 'خوارج' else m.kind end,
         coalesce(c.code || ' · ', '') || m.weight || ' كجم · ' || m.amount || ' · ' || coalesce(m.void_reason, ''),
         jsonb_build_object('movement_id', m.id, 'by', coalesce(m.updated_by, m.created_by)::text)
    from movements m left join carcasses c on c.id = m.carcass_id
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'void' and not m.is_correction
     and coalesce(m.void_reason, '') not like 'تعديل فاتورة:%';
  return query
  select 'void:e' || e.id, 'void', 'warn', 'إلغاء حركة درج',
         e.kind || ' · ' || e.amount || ' · ' || coalesce(e.description, '') || ' · ' || coalesce(e.void_reason, ''),
         jsonb_build_object('entry_id', e.id, 'by', coalesce(e.updated_by, e.created_by)::text)
    from cash_entries e
   where e.branch_id = p_branch and e.business_day = p_day and e.status = 'void' and not e.is_correction;
  -- مرتجعات
  return query
  select 'ret:' || m.id, 'return', 'info', 'مرتجع', coalesce(c.code || ' · ', '') || -m.weight || ' كجم · ' || -m.net_amount,
         jsonb_build_object('movement_id', m.id, 'by', m.created_by::text)
    from movements m left join carcasses c on c.id = m.carcass_id
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active' and m.return_of is not null;
  -- بدون مقابل
  return query
  select 'free:' || m.id, 'free', 'info', 'حلويات بدون مقابل', coalesce(c.code || ' · ', '') || coalesce(pt.name, '') || ' ' || m.weight || ' كجم',
         jsonb_build_object('movement_id', m.id, 'by', m.created_by::text)
    from movements m left join carcasses c on c.id = m.carcass_id left join product_types pt on pt.id = m.product_type_id
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active' and m.is_free and m.kind = 'sweets';
  -- بيع لحم تحت تكلفة الكيلو
  return query
  select 'below:' || v.id, 'below_cost', 'bad', 'بيع لحم تحت التكلفة',
         v.carcass_code || ' · ' || v.weight || ' كجم بـ ' || round(v.amount / v.weight, 2) || ' والتكلفة ' || round(v.cogs / v.weight, 2) || ' للكيلو',
         jsonb_build_object('movement_id', v.id, 'carcass_id', v.carcass_id, 'by', v.created_by::text)
    from v_movements v
   where v.branch_id = p_branch and v.day = p_day and v.status = 'active' and v.kind = 'meat_sale' and v.return_of is null
     and not v.is_correction and v.weight > 0 and v.cogs is not null and v.amount < v.cogs - 0.01;
  -- فروق الجرد (مع كشف الفرق المعكوس: تسليم + استلام عكسه = غالباً وزن اتكتب غلط)
  return query
  with sc as (
    select x.*, s.business_day, s.branch_id, c.code,
           (select row_to_json(y)::jsonb from (select n.id, n.diff, n.actual_weight, n.expected_weight, n.shift_id from shift_counts n
              where n.carcass_id = x.carcass_id and n.created_at > x.created_at order by n.created_at limit 1) y) nxt,
           (select n.diff from shift_counts n where n.carcass_id = x.carcass_id and n.created_at < x.created_at order by n.created_at desc limit 1) prv
      from shift_counts x join shifts s on s.id = x.shift_id join carcasses c on c.id = x.carcass_id
     where s.branch_id = p_branch and s.business_day = p_day and x.diff <> 0)
  select 'count:' || sc.id, case when (sc.nxt->>'diff')::numeric * sc.diff < 0 and least(abs((sc.nxt->>'diff')::numeric), abs(sc.diff)) >= 0.5 * greatest(abs((sc.nxt->>'diff')::numeric), abs(sc.diff))
                                 then 'count_flip' else 'count' end,
         case when abs(sc.diff) >= 1 then 'bad' else 'warn' end,
         case when (sc.nxt->>'diff')::numeric * sc.diff < 0 and least(abs((sc.nxt->>'diff')::numeric), abs(sc.diff)) >= 0.5 * greatest(abs((sc.nxt->>'diff')::numeric), abs(sc.diff))
              then 'فرق جرد واتعكس في اللي بعده — ' || sc.code else 'فرق جرد — ' || sc.code end,
         case sc.stage when 'close' then 'عند التسليم' else 'عند الاستلام' end || ': المفروض ' || sc.expected_weight || ' · الفعلي ' || sc.actual_weight
           || ' · ' || case when sc.diff < 0 then 'عجز ' else 'زيادة ' end || abs(sc.diff) || ' كجم'
           || coalesce(' · اللي بعده: ' || (sc.nxt->>'diff'), ''),
         jsonb_build_object('count_id', sc.id, 'carcass_id', sc.carcass_id, 'shift_id', sc.shift_id, 'stage', sc.stage, 'diff', sc.diff,
                            'actual', sc.actual_weight, 'expected', sc.expected_weight, 'next', sc.nxt, 'by', sc.created_by::text)
    from sc
   where not (coalesce(sc.prv, 0) * sc.diff < 0 and least(abs(sc.prv), abs(sc.diff)) >= 0.5 * greatest(abs(sc.prv), abs(sc.diff)));   -- نص التاني من فرق معكوس بيظهر مع الأول
  -- فروق الدرج والشبكة (مع كشف الفرق المعكوس في الاستلام اللي بعده)
  return query
  with sh as (
    select s.*, n.id n_id, n.receipt_cash_diff n_diff, n.receipt_cash n_receipt
      from shifts s left join shifts n on n.prev_shift_id = s.id
     where s.branch_id = p_branch and s.business_day = p_day)
  select 'cash:' || sh.id, case when sh.n_diff * (sh.close_cash_counted - sh.close_cash_expected) < 0
                                    and least(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected)) >= 0.5 * greatest(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected))
                                then 'cash_flip' else 'cash' end,
         case when abs(sh.close_cash_counted - sh.close_cash_expected) >= 10 then 'bad' else 'warn' end,
         case when sh.n_diff * (sh.close_cash_counted - sh.close_cash_expected) < 0
                   and least(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected)) >= 0.5 * greatest(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected))
              then 'فرق درج واتعكس في الاستلام' else 'فرق الدرج عند التسليم' end,
         'المتوقع ' || sh.close_cash_expected || ' · المعدود ' || sh.close_cash_counted || ' · الفرق ' || (sh.close_cash_counted - sh.close_cash_expected)
           || coalesce(' · فرق الاستلام بعده ' || sh.n_diff, ''),
         jsonb_build_object('shift_id', sh.id, 'next_shift_id', sh.n_id, 'diff', sh.close_cash_counted - sh.close_cash_expected,
                            'counted', sh.close_cash_counted, 'next_diff', sh.n_diff, 'next_receipt', sh.n_receipt, 'by', sh.closed_by::text)
    from sh where sh.status = 'closed' and sh.close_cash_counted is not null and sh.close_cash_counted <> sh.close_cash_expected;
  return query
  select 'card:' || s.id, 'card', case when abs(s.card_machine - s.card_expected) >= 10 then 'bad' else 'warn' end, 'فرق الشبكة',
         'البرنامج ' || s.card_expected || ' · الماكينة ' || s.card_machine || ' · الفرق ' || (s.card_machine - s.card_expected),
         jsonb_build_object('shift_id', s.id, 'diff', s.card_machine - s.card_expected, 'by', s.closed_by::text)
    from shifts s
   where s.branch_id = p_branch and s.business_day = p_day and s.status = 'closed' and s.card_machine is not null and s.card_machine <> s.card_expected;
  return query
  select 'rcash:' || s.id, 'receipt', case when abs(s.receipt_cash_diff) >= 10 then 'bad' else 'warn' end, 'فرق الدرج عند الاستلام',
         'المفروض ' || s.open_cash_expected || ' · المعدود ' || s.opening_cash || ' · الفرق ' || s.receipt_cash_diff,
         jsonb_build_object('shift_id', s.id, 'diff', s.receipt_cash_diff, 'by', s.received_by::text)
    from shifts s
   where s.branch_id = p_branch and s.business_day = p_day and coalesce(s.receipt_cash_diff, 0) <> 0
     and not exists (select 1 from shifts p where p.id = s.prev_shift_id and p.close_cash_counted is not null
                      and s.receipt_cash_diff * (p.close_cash_counted - p.close_cash_expected) < 0
                      and least(abs(s.receipt_cash_diff), abs(p.close_cash_counted - p.close_cash_expected)) >= 0.5 * greatest(abs(s.receipt_cash_diff), abs(p.close_cash_counted - p.close_cash_expected)));
  -- تعديل سعر الشراء أو الوزن أو النسبة
  return query
  select 'edit:' || a.id, 'carcass_edit', 'warn', 'تعديل ' || case when a.table_name = 'carcass_costs' then 'سعر الشراء' else 'الذبيحة' end || ' — ' || coalesce(c.code, ''),
         case when a.table_name = 'carcass_costs' then 'السعر القديم ' || (a.old_data->>'amount')
              else concat_ws(' · ',
                case when a.old_data->>'original_weight' is distinct from a.new_data->>'original_weight' then 'الوزن ' || (a.old_data->>'original_weight') || ' ← ' || (a.new_data->>'original_weight') end,
                case when a.old_data->>'est_yield' is distinct from a.new_data->>'est_yield' then 'النسبة ' || (a.old_data->>'est_yield') || ' ← ' || (a.new_data->>'est_yield') end) end
           || coalesce(' · ' || nullif(coalesce(a.new_data->>'last_edit_reason', a.new_data->>'reason'), ''), ''),
         jsonb_build_object('carcass_id', c.id, 'by', a.changed_by::text)
    from audit_log a
    left join carcasses c on c.id = case when a.table_name = 'carcass_costs' then (a.old_data->>'carcass_id')::bigint else a.record_id::bigint end
   where a.action = 'UPDATE' and bday(a.changed_at) = p_day and coalesce(c.branch_id, p_branch) = p_branch
     and ((a.table_name = 'carcass_costs' and a.old_data->>'kind' = 'purchase' and a.old_data->>'status' = 'active' and a.new_data->>'status' = 'void')
       or (a.table_name = 'carcasses' and (a.old_data->>'original_weight' is distinct from a.new_data->>'original_weight'
                                           or (a.old_data->>'est_yield' is distinct from a.new_data->>'est_yield' and a.changed_by is not null))));
  -- التصحيحات
  return query
  select 'corr:' || l.id, 'correction', 'info',
         case l.kind when 'count' then 'تصحيح وزن جرد' when 'shift_cash' then 'تصحيح عدّ الدرج/الشبكة' when 'received_weight' then 'تصحيح وزن استلام ذبيحة'
                     when 'late_sale' then 'بيعة متأخرة لوردية مسلّمة' when 'late_entry' then 'حركة درج متأخرة' when 'locked_sale' then 'تصحيح بيعة يوم مقفول'
                     when 'locked_entry' then 'تصحيح حركة درج يوم مقفول' when 'order_edit' then 'تعديل فاتورة' else 'تراجع عن تصحيح' end,
         coalesce(l.reason, '') || coalesce(' · ' || (l.data->>'summary'), ''),
         jsonb_build_object('ref_id', l.ref_id, 'by', l.by_user::text, 'order_no', case when l.kind = 'order_edit' then l.ref_id end)
    from corrections_log l
   where bday(l.at) = p_day and coalesce(l.branch_id, p_branch) = p_branch;
  -- ذبائح من غير سعر أو قاعدة كتير (حالة حالية، مش خاصة باليوم)
  return query
  select 'nocost:' || c.id, 'no_cost', 'bad', 'ذبيحة من غير سعر شراء — ' || c.code, 'الربح ناقص لحد ما السعر يتكتب',
         jsonb_build_object('carcass_id', c.id)
    from carcasses c
   where c.branch_id = p_branch and c.status = 'active'
     and not exists (select 1 from carcass_costs k where k.carcass_id = c.id and k.kind = 'purchase' and k.status = 'active')
     and c.parent_id is null;
  return query
  select 'old:' || c.id || ':' || p_day, 'old_carcass', 'warn', 'ذبيحة قاعدة من ' || (p_day - bday(c.received_at)) || ' يوم — ' || c.code,
         'المتبقي ' || round(carcass_remaining(c.id), 2) || ' كجم من ' || c.original_weight,
         jsonb_build_object('carcass_id', c.id)
    from carcasses c
   where c.branch_id = p_branch and c.status = 'active' and p_day - bday(c.received_at) >= v_days;
end $$;
grant execute on function public.day_exceptions(smallint, date) to authenticated;

notify pgrst, 'reload schema';

-- =====================================================================
-- 29) تحديث 11 (v11) — نفس محتوى migration_11_v11.sql
-- =====================================================================
-- =====================================================================
-- تحديث 11 (v11): كاشير على أكتر من ملحمة، لون الذبيحة، اسم/لون جديد عند
-- استلام التحويل، أكتر من موازنة شبكة في قفل الوردية، وبيع "معرفش" وتوزيعه
-- يتشغّل بعد 10. آمن يتشغّل أكتر من مرة.
-- =====================================================================

-- 1) الكاشير ممكن يشتغل في أكتر من ملحمة — وردية واحدة بس مفتوحة في نفس الوقت
alter table public.profiles add column if not exists branches smallint[];
update public.profiles set branches = array[branch_id] where branches is null and branch_id is not null;

create or replace function public.my_branches() returns smallint[]
language sql stable security definer set search_path = public as $$
  select coalesce(branches, case when branch_id is not null then array[branch_id] end, '{}'::smallint[])
    from profiles where id = auth.uid() and active
$$;

create or replace function public.set_user_branches(p_id uuid, p_branches smallint[]) returns void
language plpgsql security definer set search_path = public as $$
declare v smallint[];
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  select array_agg(distinct b order by b) into v from unnest(coalesce(p_branches, '{}')) b where b in (select id from branches);
  update profiles set branches = v,
         branch_id = case when v is null then branch_id when branch_id = any(v) then branch_id else v[1] end
   where id = p_id;
end $$;

create or replace function public.set_my_branch(p_branch smallint) returns smallint
language plpgsql security definer set search_path = public as $$
declare v_other smallint;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if is_manager() then return p_branch; end if;
  if not (p_branch = any(my_branches())) then raise exception 'مش مسموحلك تشتغل في الملحمة دي'; end if;
  select s.branch_id into v_other from shifts s
   where s.status = 'open' and s.branch_id <> p_branch and coalesce(s.received_by, s.opened_by) = auth.uid() limit 1;
  if v_other is not null then
    raise exception 'ورديتك شغالة في % — اقفلها الأول عشان تشتغل في الملحمة التانية', (select name from branches where id = v_other);
  end if;
  update profiles set branch_id = p_branch where id = auth.uid();
  return p_branch;
end $$;

-- 2) لون الشريط اللي على الذبيحة (اختياري)
alter table public.carcasses add column if not exists color text;
-- ألوان الشريط في جدول (المدير يقدر يزود لون من غير تعديل في بنية الداتابيز)
create table if not exists public.carcass_colors (
  key text primary key,
  label text not null,
  hex text,
  sort_order integer not null default 0,
  active boolean not null default true
);
insert into public.carcass_colors (key, label, hex, sort_order) values
  ('red','أحمر','#D64545',1), ('blue','أزرق','#3B7DD8',2), ('green','أخضر','#3FA34D',3), ('white','أبيض','#F5F5F5',4),
  ('black','أسود','#222222',5), ('clear','شفاف',null,6), ('yellow','أصفر','#F2C230',7), ('orange','برتقالي','#F28C28',8),
  ('purple','بنفسجي','#8E5BD1',9), ('pink','وردي','#EE7FB0',10), ('brown','بني','#8B5A2B',11), ('gray','رمادي','#8A8F98',12),
  ('sky','سماوي','#4CC3E8',13)
on conflict (key) do nothing;
alter table public.carcass_colors enable row level security;
drop policy if exists cc_all on public.carcass_colors;
create policy cc_all on public.carcass_colors for all using (is_manager()) with check (is_manager());
drop policy if exists cc_read on public.carcass_colors;
create policy cc_read on public.carcass_colors for select using (is_active_user());
revoke all on public.carcass_colors from anon;
grant select, insert, update, delete on public.carcass_colors to authenticated;
alter table public.carcasses drop constraint if exists carc_color_chk;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'carcasses_color_fk') then
    alter table public.carcasses add constraint carcasses_color_fk foreign key (color) references public.carcass_colors(key) on update cascade;
  end if;
end $$;

create or replace function public.set_carcass_color(p_id bigint, p_color text) returns void
language plpgsql security definer set search_path = public as $$
declare c carcasses;
begin
  if nullif(p_color, '') is not null and not exists (select 1 from carcass_colors where key = p_color and active) then raise exception 'اللون غير صحيح'; end if;
  select * into c from carcasses where id = p_id;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
  if not is_manager() and not (c.created_by = auth.uid() and c.created_at > now() - interval '2 hours') then
    raise exception 'تغيير اللون للمدير فقط';
  end if;
  perform set_config('app.internal', 'on', true);
  update carcasses set color = nullif(p_color, '') where id = p_id;
  perform set_config('app.internal', '', true);
end $$;

CREATE OR REPLACE FUNCTION public.trg_carcasses_before()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
      if not is_manager() and not is_internal() then raise exception 'تغيير اسم الذبيحة للمدير فقط'; end if;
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
end $function$;

alter table public.carcasses add column if not exists tag_no integer;
create or replace view public.v_carcass_stock as
SELECT c.id,
    c.code,
    c.kind,
    c.branch_id,
    b.name AS branch_name,
    c.origin_branch_id,
    c.status,
    c.source,
    c.original_weight,
    c.received_at,
    c.closed_at,
    c.created_by,
    c.note,
    COALESCE(s.meat_kg, 0::numeric) AS meat_kg,
    COALESCE(s.meat_rev, 0::numeric) AS meat_rev,
    COALESCE(s.sweets_kg, 0::numeric) AS sweets_kg,
    COALESCE(s.sweets_rev, 0::numeric) AS sweets_rev,
    COALESCE(s.sweets_free_kg, 0::numeric) AS sweets_free_kg,
    COALESCE(s.offcut_kg, 0::numeric) AS offcut_kg,
    COALESCE(s.offcut_rev, 0::numeric) AS offcut_rev,
    COALESCE(s.count_adj_kg, 0::numeric) AS count_adj_kg,
    COALESCE(s.closing_adj_kg, 0::numeric) AS closing_adj_kg,
    COALESCE(s.meat_rev, 0::numeric) + COALESCE(s.sweets_rev, 0::numeric) + COALESCE(s.offcut_rev, 0::numeric) AS revenue,
    c.original_weight - COALESCE(s.total_kg, 0::numeric) AS remaining_kg,
    round(100::numeric * (COALESCE(s.sweets_kg, 0::numeric) + COALESCE(s.offcut_kg, 0::numeric)) / c.original_weight, 2) AS byproduct_pct,
    round(100::numeric * COALESCE(s.sweets_kg, 0::numeric) / c.original_weight, 2) AS sweets_pct,
    round(100::numeric * COALESCE(s.offcut_kg, 0::numeric) / c.original_weight, 2) AS offcut_pct,
    c.status = 'active'::text AND (c.original_weight - COALESCE(s.total_kg, 0::numeric)) < 0::numeric AS overrun,
    c.status = 'active'::text AND (c.original_weight - COALESCE(s.total_kg, 0::numeric)) <= 0::numeric AS at_zero,
    COALESCE(s.ops, 0::bigint) AS ops_count,
    s.last_at,
    (EXISTS ( SELECT 1
           FROM transfers t
          WHERE t.carcass_id = c.id AND t.status = 'pending'::text)) AS transfer_pending,
    c.breed_id,
    br.name AS breed_name,
    COALESCE(s.discount, 0::numeric) AS discount,
    COALESCE(s.out_kg, 0::numeric) AS out_weight_kg,
    c.with_head,
    COALESCE(s.pending_offcuts, 0::bigint) AS pending_offcuts,
    COALESCE(s.returns, 0::numeric) AS returns_amount,
    COALESCE(s.transfer_kg, 0::numeric) AS transfer_out_kg,
    c.parent_id,
    pc.code AS parent_code,
    c.est_yield,
    COALESCE(s.meat_out_kg, 0::numeric) AS meat_out_kg,
        CASE
            WHEN (c.original_weight - COALESCE(s.transfer_kg, 0::numeric) - COALESCE(s.count_adj_kg, 0::numeric)) > 0::numeric THEN round(COALESCE(s.meat_out_kg, 0::numeric) / (c.original_weight - COALESCE(s.transfer_kg, 0::numeric) - COALESCE(s.count_adj_kg, 0::numeric)), 4)
            ELSE NULL::numeric
        END AS actual_yield,
    c.color,
    c.tag_no
   FROM carcasses c
     JOIN branches b ON b.id = c.branch_id
     LEFT JOIN breeds br ON br.id = c.breed_id
     LEFT JOIN carcasses pc ON pc.id = c.parent_id
     LEFT JOIN LATERAL ( SELECT sum(m.weight) FILTER (WHERE m.in_weight) AS total_kg,
            sum(m.weight) FILTER (WHERE m.kind = 'meat_sale'::text) AS meat_kg,
            sum(m.net_amount) FILTER (WHERE m.kind = 'meat_sale'::text) AS meat_rev,
            sum(m.weight) FILTER (WHERE m.kind = 'meat_sale'::text AND m.in_weight) AS meat_out_kg,
            sum(m.weight) FILTER (WHERE m.kind = 'sweets'::text) AS sweets_kg,
            sum(m.net_amount) FILTER (WHERE m.kind = 'sweets'::text) AS sweets_rev,
            sum(m.weight) FILTER (WHERE m.kind = 'sweets'::text AND m.is_free) AS sweets_free_kg,
            sum(m.weight) FILTER (WHERE m.kind = 'offcut'::text) AS offcut_kg,
            sum(m.net_amount) FILTER (WHERE m.kind = 'offcut'::text) AS offcut_rev,
            sum(m.weight) FILTER (WHERE m.kind = 'count_adj'::text) AS count_adj_kg,
            sum(m.weight) FILTER (WHERE m.kind = 'closing_adj'::text) AS closing_adj_kg,
            sum(m.weight) FILTER (WHERE m.kind = 'transfer_out'::text) AS transfer_kg,
            sum(m.discount) AS discount,
            sum(m.weight) FILTER (WHERE NOT m.in_weight) AS out_kg,
            count(*) FILTER (WHERE (m.kind = ANY (ARRAY['meat_sale'::text, 'sweets'::text, 'offcut'::text])) AND m.return_of IS NULL) AS ops,
            count(*) FILTER (WHERE m.kind = 'offcut'::text AND m.offcut_state = 'pending'::text) AS pending_offcuts,
            - sum(m.net_amount) FILTER (WHERE m.return_of IS NOT NULL) AS returns,
            max(m.created_at) AS last_at
           FROM movements m
          WHERE m.carcass_id = c.id AND m.status = 'active'::text) s ON true
  WHERE carcass_visible(c.id, c.branch_id, c.origin_branch_id);

-- 3) التحويل: المستلم يقدر يغيّر الاسم واللون
alter table public.transfers add column if not exists from_code text;
alter table public.transfers add column if not exists to_code text;
alter table public.transfers add column if not exists to_color text;
drop function if exists public.decide_transfer(bigint, boolean, text);
CREATE OR REPLACE FUNCTION public.decide_transfer(p_id bigint, p_approve boolean, p_note text DEFAULT NULL::text, p_code text DEFAULT NULL::text, p_color text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare t transfers; c carcasses; v_rem numeric; v_cost numeric; v_val numeric; v_w numeric;
        v_child bigint; v_code text; v_base text; n int := 1; v_to text; v_from text;
        v_new text := nullif(btrim(coalesce(p_code, '')), ''); v_name text;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  select * into t from transfers where id = p_id for update;
  if not found then raise exception 'طلب التحويل غير موجود'; end if;
  if t.status <> 'pending' then raise exception 'التحويل اتعامل معاه قبل كده'; end if;
  if p_approve and not can_branch(t.to_branch) then
    raise exception 'الاستلام من الملحمة المستلمة أو المدير';
  end if;
  if not p_approve and not (can_branch(t.to_branch) or can_branch(t.from_branch)) then
    raise exception 'ليس لديك صلاحية على هذا التحويل';
  end if;
  select * into c from carcasses where id = t.carcass_id for update;
  if p_color is not null and (p_color <> '' and not exists (select 1 from carcass_colors cc where cc.key = p_color and cc.active)) then raise exception 'اللون غير صحيح'; end if;

  if not p_approve then
    update transfers set status = 'rejected', decided_by = auth.uid(), decided_at = now(), decision_note = p_note
     where id = p_id;
    return;
  end if;

  if c.branch_id <> t.from_branch then raise exception 'الذبيحة لم تعد في الملحمة المرسلة'; end if;
  if c.status <> 'active' then raise exception 'الذبيحة منتهية'; end if;
  v_rem := carcass_remaining(c.id);
  select name into v_from from branches where id = t.from_branch;
  select name into v_to from branches where id = t.to_branch;
  select sum(amount) into v_cost from carcass_costs where carcass_id = c.id and status = 'active';

  perform set_config('app.internal', 'on', true);
  if t.weight_requested is null then
    -- العجل كله
    v_w := v_rem;
    v_name := coalesce(v_new, c.code);
    update carcasses set branch_id = t.to_branch, code = v_name,
           color = case when p_color is null then color when p_color = '' then null else p_color end
     where id = c.id;
  else
    -- جزء: عجل جديد في المستلمة + خصم الوزن من الأصل
    v_w := t.weight_requested;
    if v_w > v_rem + 0.0005 then
      perform set_config('app.internal', 'off', true);
      raise exception 'المتبقي في % دلوقتي (% كجم) أقل من الوزن المحوّل (% كجم) — ارفض التحويل واعمله من جديد', c.code, v_rem, v_w;
    end if;
    if v_new is not null then
      v_code := v_new;
    else
      v_base := left(c.code, 20) || ' — ' || replace(v_to, 'ملحمة ', '');
      v_code := v_base;
      while exists (select 1 from carcasses where code = v_code) loop
        n := n + 1; v_code := v_base || ' ' || n;
      end loop;
    end if;
    insert into carcasses (code, kind, original_weight, branch_id, origin_branch_id, source, received_at, note, created_by, breed_id, with_head, parent_id)
    values (v_code, c.kind, v_w, t.to_branch, t.to_branch, 'transfer', now(), 'جزء من ' || c.code || ' (' || v_from || ')',
            auth.uid(), c.breed_id, t.with_head and c.with_head, c.id)
    returning id into v_child;
    update carcasses set color = case when p_color is null then c.color when p_color = '' then null else p_color end where id = v_child;
    if t.with_head and c.with_head then update carcasses set with_head = false where id = c.id; end if;
    insert into movements (carcass_id, kind, weight, note, created_by)
    values (c.id, 'transfer_out', v_w, 'تحويل ' || trim(to_char(v_w, 'FM999990.000')) || ' كجم لـ ' || v_to || ' (' || v_code || ')', auth.uid());
    perform sync_child_costs(c.id);
  end if;
  perform set_config('app.internal', 'off', true);

  update transfers set status = 'approved', weight_at_transfer = v_w, child_carcass_id = v_child,
         from_code = c.code, to_code = coalesce(v_code, v_name),
         to_color = (select color from carcasses where id = coalesce(v_child, c.id)),
         decided_by = auth.uid(), decided_at = now(), decision_note = p_note
   where id = p_id;

  v_val := case when v_cost is not null then round(v_w * v_cost / c.original_weight, 2) end;
  perform notify('info', 'transfer_approved', t.to_branch, coalesce(v_child, c.id),
                 'تم استلام ' || coalesce(v_code, v_name, c.code) || case when v_name is not null and v_name <> c.code then ' (كان ' || c.code || ')' else '' end,
                 format('من %s إلى %s | %s كجم', v_from, v_to, v_w)
                 || case when v_child is not null then ' (جزء من ' || c.code || ')' else '' end
                 || case when v_val is not null then format(' × %s = %s ر.س | تكلفة %s ↓ %s وتكلفة %s ↑ %s',
                        round(v_cost / c.original_weight, 2), v_val, v_from, v_val, v_to, v_val)
                         else ' | سعر الشراء مش متسجل — القيمة هتتحسب لما يتسجل' end,
                 jsonb_build_object('transfer_id', p_id, 'weight', v_w, 'value', v_val, 'child_id', v_child));
end $function$;

-- 4) قفل الوردية: أكتر من موازنة شبكة
alter table public.shifts add column if not exists card_batches jsonb;
drop function if exists public.close_shift(smallint, jsonb, numeric, numeric, text);
CREATE OR REPLACE FUNCTION public.close_shift(p_branch smallint, p_counts jsonb, p_cash numeric, p_card numeric, p_note text DEFAULT NULL::text, p_card_batches jsonb DEFAULT NULL::jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_shift bigint; s shifts; r record; v_actual numeric; v_note text; v_exp numeric;
  v_diffs jsonb := '[]'::jsonb; v_n int := 0; v_tot numeric := 0;
  t record; v_cash_exp numeric; v_cash_diff numeric; v_card_diff numeric; v_bn text;
begin
  if not can_branch(p_branch) then raise exception 'ليس لديك صلاحية على هذه الملحمة'; end if;
  if p_cash is null or p_cash < 0 then raise exception 'اكتب النقدي المعدود في الدرج'; end if;
  if p_card_batches is not null then
    if jsonb_typeof(p_card_batches) <> 'array' or exists (select 1 from jsonb_array_elements(p_card_batches) x
        where jsonb_typeof(x) <> 'number' or (x #>> '{}')::numeric < 0) then
      raise exception 'مبالغ الموازنات غير صحيحة';
    end if;
    p_card := (select coalesce(sum((x #>> '{}')::numeric), 0) from jsonb_array_elements(p_card_batches) x);   -- إجمالي الشبكة = مجموع الموازنات
  end if;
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
                    card_expected = t.card_total, card_machine = p_card, card_batches = p_card_batches, summary = to_jsonb(t)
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
end $function$;

grant execute on function public.my_branches(), public.set_user_branches(uuid, smallint[]), public.set_my_branch(smallint),
  public.set_carcass_color(bigint, text), public.decide_transfer(bigint, boolean, text, text, text),
  public.close_shift(smallint, jsonb, numeric, numeric, text, jsonb) to authenticated;
grant select on public.v_carcass_stock to authenticated;

notify pgrst, 'reload schema';


-- 5) "معرفش": البيع (لحم أو حلويات) من غير ما يتعرف العجل، والمدير يوزّعه بعدين
alter table public.movements drop constraint if exists mv_carcass_needed;
alter table public.movements add constraint mv_carcass_needed check (carcass_id is not null or kind in ('sweets','meat_sale'));
CREATE OR REPLACE FUNCTION public.trg_movements_before()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  c        carcasses;
  o        movements;
  v_mgr    boolean := is_manager();
  v_int    boolean := is_internal();
  v_rem    numeric;
  v_sh     text;
  v_cat    text;
  v_head   boolean;
  v_st     text;
  v_br     smallint;
begin
  -- تغيير حالة صنف في قايمة الخوارج بس (من جوه البرنامج)
  if tg_op = 'UPDATE' and coalesce(current_setting('app.state_only', true), '') = 'on' then
    v_st := new.offcut_state; new := old; new.offcut_state := v_st; return new;
  end if;

  if not v_int and not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;

  -- سطور التصحيح: بتتسجل من أدوات التصحيح بس، وقيمها محسوبة هناك
  if tg_op = 'INSERT' and new.is_correction then
    if not v_int then raise exception 'سطور التصحيح بتتسجل من أدوات التصحيح'; end if;
    if new.carcass_id is not null then
      select * into c from carcasses where id = new.carcass_id for update;
      new.branch_id := coalesce(new.branch_id, c.branch_id);
    end if;
    if new.branch_id is null then raise exception 'اختار الملحمة'; end if;
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now(); new.status := 'active'; new.void_reason := null;
    new.updated_by := null; new.updated_at := null; new.over_limit := false; new.offcut_state := null;
    new.pay_method := coalesce(new.pay_method, 'cash'); new.discount := coalesce(new.discount, 0);
    new.estimated := false; new.in_weight := coalesce(new.in_weight, true);
    new.shift_id := open_shift_for(new.branch_id);
    return new;
  end if;
  if tg_op = 'UPDATE' and old.is_correction then
    if not v_int then raise exception 'سطور التصحيح متتعدلش — استخدم "تراجع عن التصحيح" أو صحّح من جديد'; end if;
    new.created_by := old.created_by; new.created_at := old.created_at; new.shift_id := old.shift_id;
    new.is_correction := true; new.correction_of := old.correction_of;
    new.updated_by := auth.uid(); new.updated_at := now();
    return new;
  end if;

  -- المرتجع: بيتسجل من زرار المرتجع بس، وقيمه محسوبة هناك
  if tg_op = 'INSERT' and new.return_of is not null then
    if not v_int then raise exception 'المرتجع بيتسجل من زرار المرتجع'; end if;
    if new.carcass_id is not null then perform 1 from carcasses where id = new.carcass_id for update; end if;
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now(); new.status := 'active'; new.void_reason := null;
    new.updated_by := null; new.updated_at := null; new.over_limit := false; new.offcut_state := null;
    new.shift_id := open_shift_for(new.branch_id);
    return new;
  end if;
  if tg_op = 'UPDATE' and old.return_of is not null then
    if not v_int and not v_mgr then
      if old.created_by is distinct from auth.uid() then raise exception 'لا يمكنك تعديل عملية موظف آخر'; end if;
      select status into v_sh from shifts where id = old.shift_id;
      if v_sh = 'closed' then raise exception 'الوردية اتقفلت — التعديل للمدير فقط'; end if;
    end if;
    if old.status = 'void' and new.status = 'active' and not v_mgr then raise exception 'استرجاع عملية ملغاة للمدير فقط'; end if;
    if new.status = 'void' and old.status = 'active' and coalesce(btrim(new.void_reason), '') = '' and not v_int then
      raise exception 'اكتب سبب الإلغاء';
    end if;
    v_st := new.status; v_sh := new.void_reason;
    new := old; new.status := v_st; new.void_reason := v_sh;
    new.updated_by := auth.uid(); new.updated_at := now();
    return new;
  end if;

  -- بيع من قايمة الخوارج: الذبيحة والصنف من القايمة
  if tg_op = 'INSERT' and new.source_offcut_id is not null then
    select * into o from movements where id = new.source_offcut_id for update;
    if not found or o.kind <> 'offcut' or o.status <> 'active' then raise exception 'الصنف مش في قايمة الخوارج'; end if;
    if o.offcut_state is distinct from 'pending' then raise exception 'الصنف ده اتباع أو اتشطب من القايمة'; end if;
    if new.kind <> 'sweets' then raise exception 'البيع من قايمة الخوارج بيتسجل حلويات'; end if;
    new.carcass_id := o.carcass_id; new.product_type_id := o.product_type_id;
  end if;

  if new.carcass_id is not null then
    select * into c from carcasses where id = new.carcass_id for update;
    if not found then raise exception 'الذبيحة غير موجودة'; end if;
  elsif new.kind not in ('sweets','meat_sale') then   -- البيع ممكن يبقى "معرفش" (من غير ذبيحة) لحد ما المدير يوزّعه
    raise exception 'اختار الذبيحة';
  end if;

  -- الملحمة
  v_br := case when o.id is not null then o.branch_id
               when c.id is not null then c.branch_id
               when tg_op = 'UPDATE' then old.branch_id
               when v_mgr or v_int then new.branch_id
               else my_branch() end;
  if v_br is null then raise exception 'اختار الملحمة'; end if;
  if not v_int and not v_mgr and v_br is distinct from my_branch() then
    if my_branch() is null then raise exception 'حسابك مش مربوط بملحمة — كلّم المدير'; end if;
    raise exception 'الذبيحة % مش في ملحمتك', coalesce(c.code, '');
  end if;

  if tg_op = 'INSERT' then
    if new.kind in ('count_adj','closing_adj') and not v_int then
      raise exception 'فروقات الجرد تتسجل من تسليم واستلام الوردية فقط';
    end if;
    if c.status = 'closed' and not v_int and new.kind not in ('sweets','offcut') then
      raise exception 'الذبيحة % منتهية — تقدر تبيع منها حلويات بس', c.code;
    end if;
    new.branch_id  := v_br;
    new.created_by := case when v_int and nullif(current_setting('app.keep_creator', true), '') is not null
                           then current_setting('app.keep_creator', true)::uuid else coalesce(auth.uid(), new.created_by) end;
    new.created_at := now();
    new.status     := 'active';
    new.void_reason := null;
    new.updated_by := null; new.updated_at := null;
    new.shift_id   := open_shift_for(v_br);
    new.offcut_state := case when new.kind = 'offcut' then 'pending' end;
  else
    if not v_int and not v_mgr then
      if old.created_by is distinct from auth.uid() then raise exception 'لا يمكنك تعديل عملية موظف آخر'; end if;
      select status into v_sh from shifts where id = old.shift_id;
      if v_sh = 'closed' then raise exception 'الوردية اتقفلت — التعديل للمدير فقط'; end if;
      if old.status = 'void' then raise exception 'العملية ملغاة بالفعل'; end if;
      if new.carcass_id is distinct from old.carcass_id then raise exception 'تغيير الذبيحة للمدير فقط'; end if;
    end if;
    if old.kind in ('count_adj','closing_adj') and not v_int then
      raise exception 'فروقات الجرد لا تُعدّل يدوياً';
    end if;
    if new.kind <> old.kind then raise exception 'لا يمكن تغيير نوع العملية — ألغها وسجل عملية جديدة'; end if;
    if old.status = 'void' and new.status = 'active' and not v_mgr then raise exception 'استرجاع عملية ملغاة للمدير فقط'; end if;
    if new.status = 'void' and old.status = 'active' and coalesce(btrim(new.void_reason), '') = '' and not v_int then
      raise exception 'اكتب سبب الإلغاء';
    end if;
    if c.status = 'closed' and not v_int and (old.in_weight or new.kind not in ('sweets','offcut')) then
      raise exception 'الذبيحة % منتهية — أعد فتحها أولاً', c.code;
    end if;
    if new.status = 'void' and old.status = 'active' and old.kind = 'offcut'
       and exists (select 1 from movements x where x.source_offcut_id = old.id and x.status = 'active') then
      raise exception 'الصنف ده اتباع منه — ألغي البيعة الأول';
    end if;
    new.created_by := old.created_by; new.created_at := old.created_at; new.shift_id := old.shift_id;
    new.order_no   := old.order_no; new.source_offcut_id := old.source_offcut_id; new.return_of := old.return_of;
    new.offcut_state := old.offcut_state;
    new.branch_id  := case when new.carcass_id is distinct from old.carcass_id and c.id is not null then c.branch_id else old.branch_id end;
    new.updated_by := auth.uid(); new.updated_at := now();
  end if;

  -- الصنف
  if new.kind in ('sweets','offcut') then
    select category, is_head into v_cat, v_head from product_types where id = new.product_type_id;
    if v_cat is null then raise exception 'اختار الصنف'; end if;
    if not (v_cat = new.kind or (new.kind = 'offcut' and v_cat = 'sweets')) then raise exception 'نوع المنتج لا يتبع هذا القسم'; end if;
    if v_head and c.id is not null and not c.with_head
       and (tg_op = 'INSERT' or new.product_type_id is distinct from old.product_type_id or new.carcass_id is distinct from old.carcass_id) then
      raise exception '% اتوزن من غير رأس — مفيش رأس تتباع منه', c.code;
    end if;
    if tg_op = 'INSERT' and new.kind = 'sweets' and new.source_offcut_id is null and c.id is not null
       and exists (select 1 from movements x where x.carcass_id = c.id and x.kind = 'offcut' and x.status = 'active'
                    and x.offcut_state = 'pending' and x.product_type_id = new.product_type_id) then
      raise exception 'الصنف ده من % في قايمة الخوارج — بيعه من القايمة', c.code;
    end if;
  end if;

  -- التسعير
  if new.kind = 'meat_sale' then
    if new.unit_price is null then raise exception 'اكتب سعر الكيلو'; end if;
    new.is_free := false; new.product_type_id := null;
    -- المبلغ بيتحسب من الوزن والسعر لما يتغيروا بس (سطور الدفع المقسوم مبلغها محسوب بالظبط في record_sale)
    if coalesce(current_setting('app.keep_amount', true), '') <> 'on'
       and (tg_op = 'INSERT' or new.weight is distinct from old.weight or new.unit_price is distinct from old.unit_price) then
      new.amount := round(new.weight * new.unit_price, 2);
    end if;
  elsif new.kind = 'offcut' then
    -- الخوارج: بتطلع من العجل لقايمة الخوارج من غير فلوس
    new.is_free := true; new.amount := 0; new.unit_price := null;
  elsif new.kind = 'sweets' then
    if new.is_free then
      new.amount := 0; new.unit_price := null;
    elsif new.unit_price is not null and coalesce(current_setting('app.keep_amount', true), '') <> 'on'
          and (tg_op = 'INSERT' or new.weight is distinct from old.weight or new.unit_price is distinct from old.unit_price
               or new.is_free is distinct from old.is_free) then
      new.amount := round(new.weight * new.unit_price, 2);
    end if;
  else
    new.amount := 0; new.unit_price := null; new.is_free := false; new.product_type_id := null;
  end if;

  -- طريقة الدفع والخصم
  if new.kind in ('meat_sale','sweets') then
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

  -- جوه وزن الذبيحة ولا برّه؟
  if new.kind in ('sweets','offcut') then
    if new.source_offcut_id is not null or c.id is null then
      new.in_weight := false;                       -- من القايمة (اتخصمت قبل كده) أو من غير ذبيحة
    elsif c.status = 'closed' then
      if tg_op = 'INSERT' or not v_int then new.in_weight := false; end if;
    elsif tg_op = 'INSERT' or new.product_type_id is distinct from old.product_type_id or new.carcass_id is distinct from old.carcass_id then
      select coalesce(pt.in_carcass_weight, true) into new.in_weight from product_types pt where pt.id = new.product_type_id;
    else
      new.in_weight := old.in_weight;
    end if;
  else
    new.in_weight := c.id is not null;
  end if;

  -- التجاوز: لا يمنع البيع، فقط يعلّم العملية
  new.over_limit := false;
  if new.status = 'active' and new.in_weight and c.id is not null and new.kind in ('meat_sale','sweets','offcut') then
    select c.original_weight - coalesce(sum(m.weight), 0) into v_rem
      from movements m
     where m.carcass_id = new.carcass_id and m.status = 'active' and m.in_weight
       and (tg_op = 'INSERT' or m.id <> new.id);
    new.over_limit := (v_rem - new.weight) < 0;
  end if;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.correct_locked_sale(p_mv bigint, p_new jsonb, p_reason text)
 RETURNS SETOF movements
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare o movements; r movements; c_old carcasses; c_new carcasses; v_new_c bigint; v_w numeric; v_price numeric;
        v_amt numeric; v_disc numeric; v_pay text; v_cust bigint; v_closed boolean; e_o numeric := 0; e_n numeric := 0;
        v_inw boolean;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  select * into o from movements where id = p_mv;
  if not found or o.status <> 'active' or o.kind not in ('meat_sale','sweets') or o.return_of is not null
     or (o.is_correction and o.weight <= 0) then
    raise exception 'السطر ده مينفعش يتصحح';
  end if;
  if not is_day_locked(o.branch_id, o.business_day) then
    raise exception 'اليوم مش مقفول — عدّل السطر نفسه';
  end if;
  -- تصحيح قديم لسه في يوم مفتوح: نلغيه ونصحح من الأول
  perform undo_correction(o.id, 'movement', 'إعادة تصحيح: ' || btrim(p_reason));
  if exists (select 1 from movements where correction_of = o.id and is_correction and status = 'active') then
    raise exception 'السطر ده اتصحح في يوم اتقفل — صحّح سطر التصحيح نفسه';
  end if;
  select * into c_old from carcasses where id = o.carcass_id;
  perform set_config('app.internal', 'on', true);
  perform set_config('app.corr_of', o.id::text, true);
  v_closed := coalesce(c_old.status = 'closed', false);
  -- العكس
  insert into movements (carcass_id, branch_id, kind, product_type_id, weight, unit_price, amount, is_free, pay_method,
                         customer_id, discount, order_no, note, is_correction, correction_of, in_weight)
  values (o.carcass_id, o.branch_id, o.kind, o.product_type_id, -o.weight, o.unit_price, -o.amount, o.is_free, o.pay_method,
          o.customer_id, -o.discount, o.order_no, 'عكس — تصحيح يوم ' || o.business_day || ': ' || btrim(p_reason),
          true, o.id, o.in_weight and not v_closed)
  returning * into r;
  return next r;
  if o.in_weight and not v_closed then e_o := o.weight; end if;
  -- الصح (لو مش إلغاء بس)
  if p_new is not null and p_new <> '{}'::jsonb then
    v_new_c := coalesce(nullif(p_new->>'carcass_id', '')::bigint, o.carcass_id);
    select * into c_new from carcasses where id = v_new_c;
    if v_new_c is not null and c_new.id is null then raise exception 'الذبيحة غير موجودة'; end if;
    v_w     := coalesce(nullif(p_new->>'weight', '')::numeric, o.weight);
    v_price := case when p_new ? 'unit_price' then nullif(p_new->>'unit_price', '')::numeric else o.unit_price end;
    v_amt   := case when v_price is not null then round(v_w * v_price, 2)
                    else coalesce(nullif(p_new->>'amount', '')::numeric, o.amount) end;
    v_disc  := coalesce(nullif(p_new->>'discount', '')::numeric, 0);
    v_pay   := coalesce(nullif(p_new->>'pay_method', ''), o.pay_method);
    v_cust  := case when v_pay = 'credit' then coalesce(nullif(p_new->>'customer_id', '')::bigint, o.customer_id) end;
    if v_w <= 0 or v_amt < 0 or v_disc < 0 or v_disc > v_amt then raise exception 'القيم الجديدة غير صحيحة'; end if;
    if o.kind = 'meat_sale' and v_price is null then raise exception 'اكتب سعر الكيلو'; end if;
    if v_pay = 'credit' and v_cust is null then raise exception 'اختار العميل'; end if;
    v_inw := case when o.carcass_id is null and v_new_c is not null   -- "معرفش" اتعرف عجله
                  then coalesce(c_new.status, 'active') <> 'closed'
                       and (o.kind = 'meat_sale' or coalesce((select in_carcass_weight from product_types where id = o.product_type_id), true))
                  else o.in_weight and coalesce(c_new.status, 'active') <> 'closed' end;
    insert into movements (carcass_id, branch_id, kind, product_type_id, weight, unit_price, amount, is_free, pay_method,
                           customer_id, discount, order_no, note, is_correction, correction_of, in_weight)
    values (v_new_c, coalesce(c_new.branch_id, o.branch_id), o.kind, o.product_type_id, v_w, v_price, v_amt, o.is_free, v_pay,
            v_cust, v_disc, o.order_no, 'تصحيح يوم ' || o.business_day || ': ' || btrim(p_reason), true, o.id, v_inw)
    returning * into r;
    return next r;
    if v_inw then e_n := v_w; end if;
  end if;
  -- الجرد اللي بعد السطر الأصلي كان امتص فرق الوزن: نعكسه هنا في يوم مفتوح
  if v_new_c is null or v_new_c = o.carcass_id then
    perform count_follow(o.carcass_id, o.created_at, e_n - e_o);
  else
    perform count_follow(o.carcass_id, o.created_at, -e_o);
    perform count_follow(v_new_c, o.created_at, e_n);
  end if;
  perform set_config('app.corr_of', '', true);
  perform set_config('app.internal', '', true);
  perform log_correction('locked_sale', o.id, o.branch_id, o.business_day, btrim(p_reason), p_new);
end $function$;

-- توزيع سطر "معرفش" على عجل أو أكتر: نفس الوردية والوقت والمبلغ، والجرد بيتظبط لوحده
create or replace function public.assign_unknown(p_mv bigint, p_parts jsonb, p_note text default null)
returns setof public.movements language plpgsql security definer set search_path = public as $$
declare o movements; e jsonb; n int; i int := 0; c carcasses; v_tot numeric := 0;
        v_sw numeric := 0; v_sa numeric := 0; v_sd numeric := 0; v_pw numeric; v_pa numeric; v_pd numeric; r movements;
        v_why text := 'توزيع معرفش' || coalesce(': ' || nullif(btrim(p_note), ''), '');
begin
  if not is_manager() then raise exception 'التوزيع للمدير'; end if;
  select * into o from movements where id = p_mv for update;
  if not found or o.status <> 'active' or o.carcass_id is not null or o.kind not in ('meat_sale','sweets')
     or o.return_of is not null or o.is_correction then raise exception 'السطر ده مش "معرفش"'; end if;
  if exists (select 1 from movements x where x.return_of = o.id and x.status = 'active') then raise exception 'السطر ده عليه مرتجع'; end if;
  n := jsonb_array_length(coalesce(p_parts, '[]'::jsonb));
  if n = 0 then raise exception 'اختار العجل'; end if;
  for e in select * from jsonb_array_elements(p_parts) loop
    select * into c from carcasses where id = nullif(e->>'carcass_id', '')::bigint;
    if not found then raise exception 'اختار العجل'; end if;
    if c.branch_id <> o.branch_id then raise exception '% مش في نفس الملحمة', c.code; end if;
    if coalesce(nullif(e->>'weight', '')::numeric, 0) <= 0 then raise exception 'الوزن غير صحيح'; end if;
    v_tot := v_tot + (e->>'weight')::numeric;
  end loop;
  if abs(v_tot - o.weight) > 0.0005 then raise exception 'مجموع الأوزان (%) لازم يساوي وزن السطر (%)', v_tot, o.weight; end if;
  if is_day_locked(o.branch_id, o.business_day) then
    if n > 1 then raise exception 'يوم % معتمد — وزّعه على عجل واحد بس', o.business_day; end if;
    return query select * from correct_locked_sale(o.id, jsonb_build_object('carcass_id', p_parts->0->>'carcass_id'), v_why);
    return;
  end if;
  perform set_config('app.internal', 'on', true);
  update movements set status = 'void', void_reason = v_why where id = o.id;
  perform set_config('app.place_shift', o.shift_id::text, true);
  perform set_config('app.place_at', o.created_at::text, true);
  perform set_config('app.keep_creator', o.created_by::text, true);
  perform set_config('app.keep_amount', 'on', true);
  for e in select * from jsonb_array_elements(p_parts) loop
    i := i + 1;
    if i = n then v_pw := o.weight - v_sw; v_pa := o.amount - v_sa; v_pd := o.discount - v_sd;
    else v_pw := (e->>'weight')::numeric; v_pa := round(o.amount * v_pw / o.weight, 2); v_pd := floor(o.discount * v_pw / o.weight * 100) / 100; end if;
    insert into movements (carcass_id, branch_id, kind, product_type_id, weight, unit_price, amount, is_free, pay_method, customer_id,
                           discount, order_no, estimated, note, discount_reason, last_edit_reason)
    values ((e->>'carcass_id')::bigint, o.branch_id, o.kind, o.product_type_id, v_pw, o.unit_price, v_pa, o.is_free, o.pay_method, o.customer_id,
            v_pd, o.order_no, o.estimated, o.note, o.discount_reason, v_why)
    returning * into r;
    return next r;
    v_sw := v_sw + v_pw; v_sa := v_sa + v_pa; v_sd := v_sd + v_pd;
  end loop;
  perform set_config('app.keep_amount', '', true); perform set_config('app.keep_creator', '', true);
  perform set_config('app.place_shift', '', true); perform set_config('app.place_at', '', true); perform set_config('app.internal', '', true);
  perform log_correction('unknown_assign', o.id, o.branch_id, o.business_day, v_why, p_parts);
end $$;
grant execute on function public.assign_unknown(bigint, jsonb, text) to authenticated;

create or replace function public.day_exceptions(p_branch smallint, p_day date)
returns table (key text, kind text, level text, title text, detail text, ref jsonb)
language plpgsql stable security definer set search_path = public as $$
declare v_days int := coalesce((select (value #>> '{}')::int from app_settings where app_settings.key = 'carcass_alert_days'), 7);
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  -- خصم أكبر من 20% في الفاتورة
  return query
  select 'disc:' || coalesce(m.order_no, -min(m.id))::text, 'discount', 'bad',
         'خصم ' || round(100 * sum(m.discount) / nullif(sum(m.amount), 0)) || '% في فاتورة',
         'الإجمالي ' || sum(m.amount) || ' · الخصم ' || sum(m.discount)
           || coalesce(' · السبب: ' || max(case m.discount_reason when 'extra' then 'زيادة للزبون' when 'rounding' then 'تقريب' when 'price' then 'مفاصلة سعر' end), ''),
         jsonb_build_object('order_no', m.order_no, 'movement_id', min(m.id), 'by', max(m.created_by::text))
    from movements m
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active' and m.return_of is null
     and not m.is_correction and m.kind in ('meat_sale','sweets')
   group by coalesce(m.order_no, -m.id), m.order_no
  having sum(m.discount) > 0.2 * sum(m.amount) and sum(m.amount) > 0;
  -- بيع "معرفش": محتاج يتوزّع على العجل اللي طلع منه
  return query
  select 'unk:' || m.id, 'unknown', 'warn', 'معرفش — ' || case when m.kind = 'meat_sale' then 'لحم' else coalesce(pt.name, 'حلويات') end,
         m.weight || ' كجم · ' || (m.amount - m.discount) || ' ر.س — وزّعه على العجل اللي طلع منه',
         jsonb_build_object('unknown_id', m.id, 'by', m.created_by::text)
    from movements m left join product_types pt on pt.id = m.product_type_id
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active' and m.carcass_id is null
     and m.kind in ('meat_sale','sweets') and m.return_of is null and not m.is_correction;
  -- إلغاءات
  return query
  select 'void:m' || m.id, 'void', 'warn', 'إلغاء ' || case m.kind when 'meat_sale' then 'بيع لحم' when 'sweets' then 'حلويات' when 'offcut' then 'خوارج' else m.kind end,
         coalesce(c.code || ' · ', '') || m.weight || ' كجم · ' || m.amount || ' · ' || coalesce(m.void_reason, ''),
         jsonb_build_object('movement_id', m.id, 'by', coalesce(m.updated_by, m.created_by)::text)
    from movements m left join carcasses c on c.id = m.carcass_id
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'void' and not m.is_correction
     and coalesce(m.void_reason, '') not like 'تعديل فاتورة:%' and coalesce(m.void_reason, '') not like 'توزيع معرفش%';
  return query
  select 'void:e' || e.id, 'void', 'warn', 'إلغاء حركة درج',
         e.kind || ' · ' || e.amount || ' · ' || coalesce(e.description, '') || ' · ' || coalesce(e.void_reason, ''),
         jsonb_build_object('entry_id', e.id, 'by', coalesce(e.updated_by, e.created_by)::text)
    from cash_entries e
   where e.branch_id = p_branch and e.business_day = p_day and e.status = 'void' and not e.is_correction;
  -- مرتجعات
  return query
  select 'ret:' || m.id, 'return', 'info', 'مرتجع', coalesce(c.code || ' · ', '') || -m.weight || ' كجم · ' || -m.net_amount,
         jsonb_build_object('movement_id', m.id, 'by', m.created_by::text)
    from movements m left join carcasses c on c.id = m.carcass_id
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active' and m.return_of is not null;
  -- بدون مقابل
  return query
  select 'free:' || m.id, 'free', 'info', 'حلويات بدون مقابل', coalesce(c.code || ' · ', '') || coalesce(pt.name, '') || ' ' || m.weight || ' كجم',
         jsonb_build_object('movement_id', m.id, 'by', m.created_by::text)
    from movements m left join carcasses c on c.id = m.carcass_id left join product_types pt on pt.id = m.product_type_id
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active' and m.is_free and m.kind = 'sweets';
  -- بيع لحم تحت تكلفة الكيلو
  return query
  select 'below:' || v.id, 'below_cost', 'bad', 'بيع لحم تحت التكلفة',
         v.carcass_code || ' · ' || v.weight || ' كجم بـ ' || round(v.amount / v.weight, 2) || ' والتكلفة ' || round(v.cogs / v.weight, 2) || ' للكيلو',
         jsonb_build_object('movement_id', v.id, 'carcass_id', v.carcass_id, 'by', v.created_by::text)
    from v_movements v
   where v.branch_id = p_branch and v.day = p_day and v.status = 'active' and v.kind = 'meat_sale' and v.return_of is null
     and not v.is_correction and v.weight > 0 and v.cogs is not null and v.amount < v.cogs - 0.01;
  -- فروق الجرد (مع كشف الفرق المعكوس: تسليم + استلام عكسه = غالباً وزن اتكتب غلط)
  return query
  with sc as (
    select x.*, s.business_day, s.branch_id, c.code,
           (select row_to_json(y)::jsonb from (select n.id, n.diff, n.actual_weight, n.expected_weight, n.shift_id from shift_counts n
              where n.carcass_id = x.carcass_id and n.created_at > x.created_at order by n.created_at limit 1) y) nxt,
           (select n.diff from shift_counts n where n.carcass_id = x.carcass_id and n.created_at < x.created_at order by n.created_at desc limit 1) prv
      from shift_counts x join shifts s on s.id = x.shift_id join carcasses c on c.id = x.carcass_id
     where s.branch_id = p_branch and s.business_day = p_day and x.diff <> 0)
  select 'count:' || sc.id, case when (sc.nxt->>'diff')::numeric * sc.diff < 0 and least(abs((sc.nxt->>'diff')::numeric), abs(sc.diff)) >= 0.5 * greatest(abs((sc.nxt->>'diff')::numeric), abs(sc.diff))
                                 then 'count_flip' else 'count' end,
         case when abs(sc.diff) >= 1 then 'bad' else 'warn' end,
         case when (sc.nxt->>'diff')::numeric * sc.diff < 0 and least(abs((sc.nxt->>'diff')::numeric), abs(sc.diff)) >= 0.5 * greatest(abs((sc.nxt->>'diff')::numeric), abs(sc.diff))
              then 'فرق جرد واتعكس في اللي بعده — ' || sc.code else 'فرق جرد — ' || sc.code end,
         case sc.stage when 'close' then 'عند التسليم' else 'عند الاستلام' end || ': المفروض ' || sc.expected_weight || ' · الفعلي ' || sc.actual_weight
           || ' · ' || case when sc.diff < 0 then 'عجز ' else 'زيادة ' end || abs(sc.diff) || ' كجم'
           || coalesce(' · اللي بعده: ' || (sc.nxt->>'diff'), ''),
         jsonb_build_object('count_id', sc.id, 'carcass_id', sc.carcass_id, 'shift_id', sc.shift_id, 'stage', sc.stage, 'diff', sc.diff,
                            'actual', sc.actual_weight, 'expected', sc.expected_weight, 'next', sc.nxt, 'by', sc.created_by::text)
    from sc
   where not (coalesce(sc.prv, 0) * sc.diff < 0 and least(abs(sc.prv), abs(sc.diff)) >= 0.5 * greatest(abs(sc.prv), abs(sc.diff)));   -- نص التاني من فرق معكوس بيظهر مع الأول
  -- فروق الدرج والشبكة (مع كشف الفرق المعكوس في الاستلام اللي بعده)
  return query
  with sh as (
    select s.*, n.id n_id, n.receipt_cash_diff n_diff, n.receipt_cash n_receipt
      from shifts s left join shifts n on n.prev_shift_id = s.id
     where s.branch_id = p_branch and s.business_day = p_day)
  select 'cash:' || sh.id, case when sh.n_diff * (sh.close_cash_counted - sh.close_cash_expected) < 0
                                    and least(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected)) >= 0.5 * greatest(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected))
                                then 'cash_flip' else 'cash' end,
         case when abs(sh.close_cash_counted - sh.close_cash_expected) >= 10 then 'bad' else 'warn' end,
         case when sh.n_diff * (sh.close_cash_counted - sh.close_cash_expected) < 0
                   and least(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected)) >= 0.5 * greatest(abs(sh.n_diff), abs(sh.close_cash_counted - sh.close_cash_expected))
              then 'فرق درج واتعكس في الاستلام' else 'فرق الدرج عند التسليم' end,
         'المتوقع ' || sh.close_cash_expected || ' · المعدود ' || sh.close_cash_counted || ' · الفرق ' || (sh.close_cash_counted - sh.close_cash_expected)
           || coalesce(' · فرق الاستلام بعده ' || sh.n_diff, ''),
         jsonb_build_object('shift_id', sh.id, 'next_shift_id', sh.n_id, 'diff', sh.close_cash_counted - sh.close_cash_expected,
                            'counted', sh.close_cash_counted, 'next_diff', sh.n_diff, 'next_receipt', sh.n_receipt, 'by', sh.closed_by::text)
    from sh where sh.status = 'closed' and sh.close_cash_counted is not null and sh.close_cash_counted <> sh.close_cash_expected;
  return query
  select 'card:' || s.id, 'card', case when abs(s.card_machine - s.card_expected) >= 10 then 'bad' else 'warn' end, 'فرق الشبكة',
         'البرنامج ' || s.card_expected || ' · الماكينة ' || s.card_machine || ' · الفرق ' || (s.card_machine - s.card_expected),
         jsonb_build_object('shift_id', s.id, 'diff', s.card_machine - s.card_expected, 'by', s.closed_by::text)
    from shifts s
   where s.branch_id = p_branch and s.business_day = p_day and s.status = 'closed' and s.card_machine is not null and s.card_machine <> s.card_expected;
  return query
  select 'rcash:' || s.id, 'receipt', case when abs(s.receipt_cash_diff) >= 10 then 'bad' else 'warn' end, 'فرق الدرج عند الاستلام',
         'المفروض ' || s.open_cash_expected || ' · المعدود ' || s.opening_cash || ' · الفرق ' || s.receipt_cash_diff,
         jsonb_build_object('shift_id', s.id, 'diff', s.receipt_cash_diff, 'by', s.received_by::text)
    from shifts s
   where s.branch_id = p_branch and s.business_day = p_day and coalesce(s.receipt_cash_diff, 0) <> 0
     and not exists (select 1 from shifts p where p.id = s.prev_shift_id and p.close_cash_counted is not null
                      and s.receipt_cash_diff * (p.close_cash_counted - p.close_cash_expected) < 0
                      and least(abs(s.receipt_cash_diff), abs(p.close_cash_counted - p.close_cash_expected)) >= 0.5 * greatest(abs(s.receipt_cash_diff), abs(p.close_cash_counted - p.close_cash_expected)));
  -- تعديل سعر الشراء أو الوزن أو النسبة
  return query
  select 'edit:' || a.id, 'carcass_edit', 'warn', 'تعديل ' || case when a.table_name = 'carcass_costs' then 'سعر الشراء' else 'الذبيحة' end || ' — ' || coalesce(c.code, ''),
         case when a.table_name = 'carcass_costs' then 'السعر القديم ' || (a.old_data->>'amount')
              else concat_ws(' · ',
                case when a.old_data->>'original_weight' is distinct from a.new_data->>'original_weight' then 'الوزن ' || (a.old_data->>'original_weight') || ' ← ' || (a.new_data->>'original_weight') end,
                case when a.old_data->>'est_yield' is distinct from a.new_data->>'est_yield' then 'النسبة ' || (a.old_data->>'est_yield') || ' ← ' || (a.new_data->>'est_yield') end) end
           || coalesce(' · ' || nullif(coalesce(a.new_data->>'last_edit_reason', a.new_data->>'reason'), ''), ''),
         jsonb_build_object('carcass_id', c.id, 'by', a.changed_by::text)
    from audit_log a
    left join carcasses c on c.id = case when a.table_name = 'carcass_costs' then (a.old_data->>'carcass_id')::bigint else a.record_id::bigint end
   where a.action = 'UPDATE' and bday(a.changed_at) = p_day and coalesce(c.branch_id, p_branch) = p_branch
     and ((a.table_name = 'carcass_costs' and a.old_data->>'kind' = 'purchase' and a.old_data->>'status' = 'active' and a.new_data->>'status' = 'void')
       or (a.table_name = 'carcasses' and (a.old_data->>'original_weight' is distinct from a.new_data->>'original_weight'
                                           or (a.old_data->>'est_yield' is distinct from a.new_data->>'est_yield' and a.changed_by is not null))));
  -- التصحيحات
  return query
  select 'corr:' || l.id, 'correction', 'info',
         case l.kind when 'count' then 'تصحيح وزن جرد' when 'shift_cash' then 'تصحيح عدّ الدرج/الشبكة' when 'received_weight' then 'تصحيح وزن استلام ذبيحة'
                     when 'late_sale' then 'بيعة متأخرة لوردية مسلّمة' when 'late_entry' then 'حركة درج متأخرة' when 'locked_sale' then 'تصحيح بيعة يوم مقفول'
                     when 'locked_entry' then 'تصحيح حركة درج يوم مقفول' when 'order_edit' then 'تعديل فاتورة' when 'unknown_assign' then 'توزيع معرفش على عجل' else 'تراجع عن تصحيح' end,
         coalesce(l.reason, '') || coalesce(' · ' || (l.data->>'summary'), ''),
         jsonb_build_object('ref_id', l.ref_id, 'by', l.by_user::text, 'order_no', case when l.kind = 'order_edit' then l.ref_id end)
    from corrections_log l
   where bday(l.at) = p_day and coalesce(l.branch_id, p_branch) = p_branch;
  -- ذبائح من غير سعر أو قاعدة كتير (حالة حالية، مش خاصة باليوم)
  return query
  select 'nocost:' || c.id, 'no_cost', 'bad', 'ذبيحة من غير سعر شراء — ' || c.code, 'الربح ناقص لحد ما السعر يتكتب',
         jsonb_build_object('carcass_id', c.id)
    from carcasses c
   where c.branch_id = p_branch and c.status = 'active'
     and not exists (select 1 from carcass_costs k where k.carcass_id = c.id and k.kind = 'purchase' and k.status = 'active')
     and c.parent_id is null;
  return query
  select 'old:' || c.id || ':' || p_day, 'old_carcass', 'warn', 'ذبيحة قاعدة من ' || (p_day - bday(c.received_at)) || ' يوم — ' || c.code,
         'المتبقي ' || round(carcass_remaining(c.id), 2) || ' كجم من ' || c.original_weight,
         jsonb_build_object('carcass_id', c.id)
    from carcasses c
   where c.branch_id = p_branch and c.status = 'active' and p_day - bday(c.received_at) >= v_days;
end $$;
grant execute on function public.day_exceptions(smallint, date) to authenticated;

notify pgrst, 'reload schema';

-- ---------------------------------------------------------------------
-- 6) فتح لون الشريط وسبب التعديل في "تعديل الذبيحة" (نفس تصحيح 11ج)
-- ---------------------------------------------------------------------
create or replace function public.trg_carcass_color_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.color is distinct from old.color
     and coalesce(current_setting('app.internal', true), '') <> 'on'
     and not is_manager()
     and not (old.created_by = auth.uid() and old.created_at > now() - interval '2 hours') then
    raise exception 'تغيير اللون للمدير فقط';
  end if;
  return new;
end $$;
revoke execute on function public.trg_carcass_color_guard() from public, anon;

drop trigger if exists carcasses_zz_color on public.carcasses;
create trigger carcasses_zz_color before update of color on public.carcasses
  for each row execute function public.trg_carcass_color_guard();

grant update (color, edit_reason) on public.carcasses to authenticated;


-- ---------------------------------------------------------------------
-- 7) تشفية دهون + تشفية عظام: من غير بيع (لو مش موجودين)
-- ---------------------------------------------------------------------
insert into public.product_types (name, category, applies_to, active, sort, in_carcass_weight, is_head, sellable)
select v.n, 'sweets', 'both', true,
       coalesce((select max(sort) from public.product_types where category = 'sweets'), 0) + v.o, true, false, false
  from (values ('تشفية دهون', 1), ('تشفية عظام', 2)) v(n, o)
on conflict (name, category) do nothing;

-- ---------------------------------------------------------------------
-- 8) المفاصلة بالزيادة لحد 5 ريال (نفس تحديث 11هـ)
-- ---------------------------------------------------------------------
alter table public.movements drop constraint if exists mv_discount_reason_chk;
alter table public.movements add constraint mv_discount_reason_chk
  check (discount_reason is null or discount_reason in ('extra','rounding','price','up'));
alter table public.movements drop constraint if exists mv_discount_chk;
alter table public.movements add constraint mv_discount_chk check (
  (return_of is null and not is_correction and discount >= -5 and discount <= amount) or
  ((return_of is not null or is_correction) and
   ((amount <= 0 and discount <= 0 and discount >= amount) or (amount >= 0 and discount >= 0 and discount <= amount)
    or (amount <= 0 and discount >= 0 and discount <= 5) or (amount >= 0 and discount < 0 and discount >= -5))));

do $$
declare d text;
begin
  d := pg_get_functiondef('public.record_sale(jsonb,text,bigint,numeric,text,smallint,text,jsonb)'::regprocedure);
  if position('v_tot + 5' in d) = 0 then
    d := replace(d, 'if p_paid > v_tot then raise exception ''المدفوع (%) أكبر من إجمالي الطلب (%)'', p_paid, v_tot; end if;',
                    'if p_paid > v_tot + 5 then raise exception ''المدفوع (%) أكبر من الإجمالي (%) بأكتر من 5 ريال'', p_paid, v_tot; end if;');
    d := replace(d, 'case when v_disc > 0 then p_disc_reason end)', 'case when v_disc > 0 then p_disc_reason when v_disc < 0 then ''up'' end)');
    if position('v_tot + 5' in d) = 0 or position('''up'' end)' in d) = 0 then raise exception 'record_sale: النص اتغير — التحديث ما اتطبقش'; end if;
    execute d;
  end if;
end $$;

do $$
declare d text;
begin
  d := pg_get_functiondef('public.trg_movements_before()'::regprocedure);
  if position('discount_reason, '''') <> ''up''' in d) = 0 then
    d := replace(d, 'if new.discount < 0 then raise exception ''الخصم غير صحيح''; end if;',
                    'if new.discount < -5 or (new.discount < 0 and coalesce(new.discount_reason, '''') <> ''up'' and new.return_of is null) then raise exception ''الخصم غير صحيح''; end if;');
    if position('discount_reason, '''') <> ''up''' in d) = 0 then raise exception 'trg_movements_before: النص اتغير — التحديث ما اتطبقش'; end if;
    execute d;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 9) منع تكرار البيعة لما النت يعلّق (نفس تحديث 11و)
-- ---------------------------------------------------------------------
alter table public.movements add column if not exists client_ref text;
create index if not exists movements_client_ref on public.movements (client_ref) where client_ref is not null;

create or replace function public.record_sale_once(p_ref text, p_lines jsonb, p_pay_method text, p_customer bigint default null,
  p_paid numeric default null, p_note text default null, p_branch smallint default null, p_disc_reason text default null,
  p_split jsonb default null)
returns setof public.movements language plpgsql security definer set search_path = public as $$
declare r movements; v_ids bigint[] := '{}'; v_int text := coalesce(current_setting('app.internal', true), '');
begin
  if coalesce(btrim(p_ref), '') = '' then
    return query select * from record_sale(p_lines, p_pay_method, p_customer, p_paid, p_note, p_branch, p_disc_reason, p_split);
    return;
  end if;
  -- محاولتين بنفس الرقم في نفس اللحظة: التانية تستنى الأولى تخلص
  perform pg_advisory_xact_lock(hashtextextended('sale:' || p_ref, 0));
  if exists (select 1 from movements where client_ref = p_ref) then
    return query select * from movements where client_ref = p_ref and status = 'active' order by id;
    return;
  end if;
  for r in select * from record_sale(p_lines, p_pay_method, p_customer, p_paid, p_note, p_branch, p_disc_reason, p_split) loop
    v_ids := v_ids || r.id;
  end loop;
  perform set_config('app.internal', 'on', true);
  update movements set client_ref = p_ref where id = any(v_ids);
  perform set_config('app.internal', v_int, true);
  return query select * from movements where id = any(v_ids) order by id;
end $$;
revoke execute on function public.record_sale_once(text, jsonb, text, bigint, numeric, text, smallint, text, jsonb) from public, anon;
grant execute on function public.record_sale_once(text, jsonb, text, bigint, numeric, text, smallint, text, jsonb) to authenticated;

-- ---------------------------------------------------------------------
-- 10) رقم الذبيحة + طريقة التمييز (ألوان / أرقام)
-- ---------------------------------------------------------------------
alter table public.carcasses add column if not exists tag_no integer;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'carcasses_tag_no_check') then
    alter table public.carcasses add constraint carcasses_tag_no_check check (tag_no is null or tag_no > 0);
  end if;
end $$;

create or replace function public.next_tag_no(p_branch smallint)
returns integer language sql stable security definer set search_path = public as $$
  select case when is_active_user() then coalesce(max(tag_no), 0) + 1 end
    from carcasses where branch_id = p_branch and status = 'active';
$$;

create or replace function public.set_carcass_tag(p_id bigint, p_tag integer)
returns void language plpgsql security definer set search_path = public as $$
declare c carcasses;
begin
  select * into c from carcasses where id = p_id;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
  if p_tag is not null and p_tag <= 0 then raise exception 'الرقم غير صحيح'; end if;
  if not is_manager() and not (c.created_by = auth.uid() and c.created_at > now() - interval '2 hours') then
    raise exception 'تغيير الرقم للمدير فقط';
  end if;
  if p_tag is not null and exists (select 1 from carcasses x where x.branch_id = c.branch_id and x.id <> c.id and x.status = 'active' and x.tag_no = p_tag) then
    raise exception 'الرقم % مستخدم في ذبيحة تانية شغالة في نفس الملحمة', p_tag;
  end if;
  perform set_config('app.internal', 'on', true);
  update carcasses set tag_no = p_tag where id = p_id;
  perform set_config('app.internal', '', true);
end $$;
revoke execute on function public.next_tag_no(smallint) from public, anon;
revoke execute on function public.set_carcass_tag(bigint, integer) from public, anon;
grant execute on function public.next_tag_no(smallint) to authenticated;
grant execute on function public.set_carcass_tag(bigint, integer) to authenticated;

create or replace function public.trg_app_settings_guard()
returns trigger language plpgsql as $$
begin
  if new.key = 'carcass_id_mode' and new.value not in ('"colors"'::jsonb, '"numbers"'::jsonb) then
    raise exception 'طريقة تمييز الذبائح: colors أو numbers بس';
  end if;
  return new;
end $$;
drop trigger if exists app_settings_guard on public.app_settings;
create trigger app_settings_guard before insert or update on public.app_settings for each row execute function public.trg_app_settings_guard();
insert into public.app_settings (key, value) values ('carcass_id_mode', '"colors"'::jsonb) on conflict (key) do nothing;

create or replace view public.v_carcass_stock as
SELECT c.id,
    c.code,
    c.kind,
    c.branch_id,
    b.name AS branch_name,
    c.origin_branch_id,
    c.status,
    c.source,
    c.original_weight,
    c.received_at,
    c.closed_at,
    c.created_by,
    c.note,
    COALESCE(s.meat_kg, 0::numeric) AS meat_kg,
    COALESCE(s.meat_rev, 0::numeric) AS meat_rev,
    COALESCE(s.sweets_kg, 0::numeric) AS sweets_kg,
    COALESCE(s.sweets_rev, 0::numeric) AS sweets_rev,
    COALESCE(s.sweets_free_kg, 0::numeric) AS sweets_free_kg,
    COALESCE(s.offcut_kg, 0::numeric) AS offcut_kg,
    COALESCE(s.offcut_rev, 0::numeric) AS offcut_rev,
    COALESCE(s.count_adj_kg, 0::numeric) AS count_adj_kg,
    COALESCE(s.closing_adj_kg, 0::numeric) AS closing_adj_kg,
    COALESCE(s.meat_rev, 0::numeric) + COALESCE(s.sweets_rev, 0::numeric) + COALESCE(s.offcut_rev, 0::numeric) AS revenue,
    c.original_weight - COALESCE(s.total_kg, 0::numeric) AS remaining_kg,
    round(100::numeric * (COALESCE(s.sweets_kg, 0::numeric) + COALESCE(s.offcut_kg, 0::numeric)) / c.original_weight, 2) AS byproduct_pct,
    round(100::numeric * COALESCE(s.sweets_kg, 0::numeric) / c.original_weight, 2) AS sweets_pct,
    round(100::numeric * COALESCE(s.offcut_kg, 0::numeric) / c.original_weight, 2) AS offcut_pct,
    c.status = 'active'::text AND (c.original_weight - COALESCE(s.total_kg, 0::numeric)) < 0::numeric AS overrun,
    c.status = 'active'::text AND (c.original_weight - COALESCE(s.total_kg, 0::numeric)) <= 0::numeric AS at_zero,
    COALESCE(s.ops, 0::bigint) AS ops_count,
    s.last_at,
    (EXISTS ( SELECT 1
           FROM transfers t
          WHERE t.carcass_id = c.id AND t.status = 'pending'::text)) AS transfer_pending,
    c.breed_id,
    br.name AS breed_name,
    COALESCE(s.discount, 0::numeric) AS discount,
    COALESCE(s.out_kg, 0::numeric) AS out_weight_kg,
    c.with_head,
    COALESCE(s.pending_offcuts, 0::bigint) AS pending_offcuts,
    COALESCE(s.returns, 0::numeric) AS returns_amount,
    COALESCE(s.transfer_kg, 0::numeric) AS transfer_out_kg,
    c.parent_id,
    pc.code AS parent_code,
    c.est_yield,
    COALESCE(s.meat_out_kg, 0::numeric) AS meat_out_kg,
        CASE
            WHEN (c.original_weight - COALESCE(s.transfer_kg, 0::numeric) - COALESCE(s.count_adj_kg, 0::numeric)) > 0::numeric THEN round(COALESCE(s.meat_out_kg, 0::numeric) / (c.original_weight - COALESCE(s.transfer_kg, 0::numeric) - COALESCE(s.count_adj_kg, 0::numeric)), 4)
            ELSE NULL::numeric
        END AS actual_yield,
    c.color,
    c.tag_no
   FROM carcasses c
     JOIN branches b ON b.id = c.branch_id
     LEFT JOIN breeds br ON br.id = c.breed_id
     LEFT JOIN carcasses pc ON pc.id = c.parent_id
     LEFT JOIN LATERAL ( SELECT sum(m.weight) FILTER (WHERE m.in_weight) AS total_kg,
            sum(m.weight) FILTER (WHERE m.kind = 'meat_sale'::text) AS meat_kg,
            sum(m.net_amount) FILTER (WHERE m.kind = 'meat_sale'::text) AS meat_rev,
            sum(m.weight) FILTER (WHERE m.kind = 'meat_sale'::text AND m.in_weight) AS meat_out_kg,
            sum(m.weight) FILTER (WHERE m.kind = 'sweets'::text) AS sweets_kg,
            sum(m.net_amount) FILTER (WHERE m.kind = 'sweets'::text) AS sweets_rev,
            sum(m.weight) FILTER (WHERE m.kind = 'sweets'::text AND m.is_free) AS sweets_free_kg,
            sum(m.weight) FILTER (WHERE m.kind = 'offcut'::text) AS offcut_kg,
            sum(m.net_amount) FILTER (WHERE m.kind = 'offcut'::text) AS offcut_rev,
            sum(m.weight) FILTER (WHERE m.kind = 'count_adj'::text) AS count_adj_kg,
            sum(m.weight) FILTER (WHERE m.kind = 'closing_adj'::text) AS closing_adj_kg,
            sum(m.weight) FILTER (WHERE m.kind = 'transfer_out'::text) AS transfer_kg,
            sum(m.discount) AS discount,
            sum(m.weight) FILTER (WHERE NOT m.in_weight) AS out_kg,
            count(*) FILTER (WHERE (m.kind = ANY (ARRAY['meat_sale'::text, 'sweets'::text, 'offcut'::text])) AND m.return_of IS NULL) AS ops,
            count(*) FILTER (WHERE m.kind = 'offcut'::text AND m.offcut_state = 'pending'::text) AS pending_offcuts,
            - sum(m.net_amount) FILTER (WHERE m.return_of IS NOT NULL) AS returns,
            max(m.created_at) AS last_at
           FROM movements m
          WHERE m.carcass_id = c.id AND m.status = 'active'::text) s ON true
  WHERE carcass_visible(c.id, c.branch_id, c.origin_branch_id);
grant select on public.v_carcass_stock to authenticated;
