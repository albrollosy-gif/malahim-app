-- =====================================================================
--  تحديث 05 (v7.1) — تحويل جزء من العجل
--  • ذياب تقدر تحوّل العجل كله أو جزء منه (بالوزن) للقمة.
--  • الجزء المحوّل بيبقى عجل جديد في القمة باسم "عجل X — القمة"،
--    وتكلفته = وزنه × تكلفة كيلو العجل الأصلي (بتتحسب لوحدها حتى لو السعر اتدخل بعد التحويل).
--  • العجل الأصلي بيتخصم منه الوزن المحوّل، وتكلفته الصافية بتقل بنفس القيمة.
--  طريقة التشغيل: الصق الملف كله في SQL Editor في Supabase ثم Run.
--  (لازم تحديث 04 يكون اتشغّل). آمن لو اتشغّل مرتين.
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
