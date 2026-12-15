-- =====================================================================
--  تحديث 03 — أصناف برّه وزن الذبيحة + بيع الحلويات والخوارج بعد انتهاء الذبيحة
--  • كل صنف حلويات/خوارج له إعداد: جوه وزن الذبيحة أو برّه.
--    الأصناف اللي برّه (زي الكبدة والكلاوي) بتتسجل إيرادها على الذبيحة،
--    لكن ما بتنقصش المتبقي ولا بتحمل تكلفة (تكلفة العجل كلها على وزنه).
--  • بعد اعتماد انتهاء الذبيحة: مسموح ببيع حلويات وخوارج منها (زي الرأس بعد أيام)
--    والبيعة دي إيراد بس ومش بتأثر في الوزن. بيع اللحم من ذبيحة منتهية ممنوع.
--  • العمليات القديمة بتفضل زي ما هي — التغيير من أول بيعة جاية.
--  طريقة التشغيل: الصق الملف كله في SQL Editor في Supabase ثم Run.
--  (لازم تحديث 02 يكون اتشغّل). آمن لو اتشغّل مرتين.
-- =====================================================================
set check_function_bodies = off;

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
