-- =====================================================================
--  تحديث 04 (v7)
--  • العجل: سؤال "اتوزن بالرأس؟" — من غير رأس يمنع بيع الرأس منه.
--  • الحلويات بقت: رأس، كبدة وقلب، كوارع، عظم.
--  • الخوارج = "طلّع من العجل لقايمة الخوارج" من غير فلوس، والبيع بعد كده من القايمة.
--  • بيع كبدة/كوارع من غير ذبيحة ("معرفش").
--  • مرتجع المبيعات.
--  • قيمة التحويل بين الملحمتين (للمدير).
--  • تصنيف اليومية على حسابات دفترة (للمدير).
--  • أسعار جاهزة لشاشة البيع + مسح بيانات التجربة من الإعدادات.
--  طريقة التشغيل: الصق الملف كله في SQL Editor في Supabase ثم Run.
--  (لازم تحديثات 02 و03 يكونوا اتشغّلوا). آمن لو اتشغّل مرتين.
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
