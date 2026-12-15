-- =====================================================================
--  تحديث 08 (v8)
--  1) الوردية بتاعة اللي استلمها (أو اللي عمل فيها أول عملية):
--     أي كاشير تاني ما يقدرش يستلم ولا يبيع ولا يصرف فيها لحد ما صاحبها يسلّم
--     (المدير يقدر يسلّم بداله).
--  2) تكلفة اللحم بنسبة اللحم المتوقعة لكل عجل (من أقرب 5 عجول في الوزن خلصت)،
--     والخوارج تكلفتها صفر، والفرق بيتصحح يوم الإقفال ("فرق تقدير الخوارج").
--     الذبائح المنتهية قبل التحديث بتفضل بالطريقة القديمة زي ما هي.
--  طريقة التشغيل: الصق الملف كله في SQL Editor في Supabase ثم Run.
--  (لازم تحديث 07 يكون اتشغّل). آمن لو اتشغّل مرتين.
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
