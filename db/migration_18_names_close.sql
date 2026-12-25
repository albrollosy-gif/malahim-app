-- =====================================================================
-- migration 18 — الكاشير يقفل العجل اللي خلص، ويغيّر اسم الذبيحة
--   * carcasses.orig_code: الاسم الأول للذبيحة (بيتحفظ لوحده أول ما الاسم يتغيّر)
--   * rename_carcass(): الكاشير يغيّر اسم ذبيحة في ملحمته (أو المدير)
--   * close_carcass(): الكاشير يقفل ذبيحة في ملحمته، حتى لو سعر الشراء لسه ماتسجلش
--   * decide_transfer(): لو المستلم غيّر اسم "جزء من العجل"، الاسم في الملحمة التانية بيتحفظ كاسم أصلي
-- آمن يتشغّل أكتر من مرة.
-- =====================================================================

alter table carcasses add column if not exists orig_code text;

-- v_carcass_stock: نضيف orig_code في الآخر (من غير ما نغيّر أي عمود موجود)
do $$
declare d text;
begin
  if not exists (select 1 from pg_attribute where attrelid = 'v_carcass_stock'::regclass and attname = 'orig_code' and not attisdropped) then
    d := pg_get_viewdef('v_carcass_stock'::regclass, false);
    if d !~ '\s+FROM\s+\(*carcasses c\M' then raise exception 'v_carcass_stock: مش لاقي FROM carcasses c'; end if;
    d := regexp_replace(d, '(\s+FROM\s+\(*carcasses c\M)', ', c.orig_code\1');
    execute 'create or replace view v_carcass_stock as ' || d;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- تريجر الذبائح: الاسم الأصلي بيتحفظ لوحده
-- ---------------------------------------------------------------------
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
    new.orig_code := nullif(btrim(coalesce(new.orig_code, '')), '');
    if new.orig_code = new.code then new.orig_code := null; end if;
    new.origin_branch_id := new.branch_id;
    new.status := 'active';
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.created_at := now();
  else
    if new.kind <> old.kind then raise exception 'لا يمكن تغيير نوع الذبيحة'; end if;
    new.code := btrim(new.code);
    if new.code <> old.code then
      if not is_manager() and not is_internal() then raise exception 'تغيير اسم الذبيحة من زرار "تغيير الاسم"'; end if;
      if new.code = '' or length(new.code) > 30 then raise exception 'اسم الذبيحة غير صحيح'; end if;
      if exists (select 1 from carcasses where code = new.code and id <> old.id) then
        raise exception 'الاسم "%" مستخدم لذبيحة تانية', new.code;
      end if;
      -- أول اسم بيفضل محفوظ؛ لو رجع للاسم الأصلي يتشال
      new.orig_code := case when old.orig_code is null then old.code
                            when new.code = old.orig_code then null
                            else old.orig_code end;
    else
      new.orig_code := old.orig_code;
    end if;
    if not is_internal() then
      if new.branch_id <> old.branch_id then raise exception 'نقل الذبيحة يتم عن طريق التحويلات فقط'; end if;
      if new.status <> old.status then raise exception 'إنهاء الذبيحة يتم من زرار إنهاء'; end if;
    end if;
    new.created_by := old.created_by; new.created_at := old.created_at; new.origin_branch_id := old.origin_branch_id;
  end if;
  if new.breed_id is not null then
    select kind into v_bk from breeds where id = new.breed_id;
    if v_bk is distinct from new.kind then raise exception 'النوع المختار لا يتبع % ', case new.kind when 'calf' then 'العجول' else 'الأغنام' end; end if;
  end if;
  return new;
end $function$;

-- ---------------------------------------------------------------------
-- تغيير اسم الذبيحة: الكاشير في ملحمته، أو المدير
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.rename_carcass(p_id bigint, p_name text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c carcasses; v text := btrim(coalesce(p_name, ''));
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  select * into c from carcasses where id = p_id for update;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
  if not can_branch(c.branch_id) then raise exception 'الذبيحة % مش في ملحمتك', c.code; end if;
  if v = '' then raise exception 'اكتب الاسم الجديد'; end if;
  if length(v) > 30 then raise exception 'اسم الذبيحة طويل — 30 حرف بحد أقصى'; end if;
  if v = c.code then return c.code; end if;
  if exists (select 1 from carcasses where code = v and id <> p_id) then
    raise exception 'الاسم "%" مستخدم لذبيحة تانية — اختار اسم مختلف', v;
  end if;
  perform set_config('app.internal', 'on', true);
  update carcasses set code = v where id = p_id;
  perform set_config('app.internal', '', true);
  return v;
end $function$;

revoke all on function public.rename_carcass(bigint, text) from public, anon;
grant execute on function public.rename_carcass(bigint, text) to authenticated;

-- ---------------------------------------------------------------------
-- إنهاء الذبيحة: الكاشير في ملحمته أو المدير. سعر الشراء مش شرط.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.close_carcass(p_id bigint, p_note text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c carcasses; v_rem numeric; v_cost numeric; v_rev numeric; v_tr numeric; v_meat numeric; v_base numeric;
        v_act numeric; v_true numeric; v_has_cost boolean; v_mgr boolean := is_manager(); v_who text; v_level text;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  select * into c from carcasses where id = p_id for update;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
  if c.status = 'closed' then raise exception 'الذبيحة منتهية بالفعل'; end if;
  if not can_branch(c.branch_id) then raise exception 'الذبيحة % مش في ملحمتك', c.code; end if;
  v_has_cost := exists (select 1 from carcass_costs where carcass_id = p_id and kind = 'purchase' and status = 'active');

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
  select coalesce(sum(weight) filter (where kind = 'meat_sale' and in_weight), 0),
         c.original_weight - coalesce(sum(weight) filter (where kind in ('transfer_out','count_adj')), 0)
    into v_meat, v_base from movements where carcass_id = p_id and status = 'active';
  v_act := case when v_base > 0 then round(100 * v_meat / v_base, 1) end;
  select full_name into v_who from profiles where id = auth.uid();

  if v_has_cost or c.parent_id is not null and exists (select 1 from carcass_costs where carcass_id = p_id and status = 'active') then
    select coalesce(sum(amount), 0) into v_cost from carcass_costs where carcass_id = p_id and status = 'active';
    select coalesce(sum(weight), 0) * v_cost / c.original_weight into v_tr from movements
     where carcass_id = p_id and status = 'active' and kind = 'transfer_out';
    -- فرق تقدير الخوارج (نفس حساب carcass_trueup، من غير شرط المدير عشان الكاشير يقدر يقفل)
    if c.est_yield is not null then
      select round(v_cost, 2) - coalesce(sum(case
               when m.kind = 'transfer_out' then round(m.weight * v_cost / c.original_weight, 2)
               when (m.kind = 'meat_sale' and m.in_weight) or m.kind = 'count_adj'
                 then round(m.weight * v_cost / (c.original_weight * c.est_yield), 2)
               else 0 end), 0)
        into v_true from movements m where m.carcass_id = p_id and m.status = 'active';
    end if;
    v_cost := round(v_cost - v_tr, 2);
  end if;

  v_level := case when not v_mgr and abs(v_rem) >= 1 then 'warning'
                  when c.est_yield is not null and v_act < 100 * c.est_yield - 3 then 'warning' else 'info' end;
  perform notify(v_level, 'carcass_closed', c.branch_id, p_id,
                 'انتهاء ' || c.code || case when v_mgr then ' — تقرير ربحية جديد' else ' — قفله ' || coalesce(v_who, 'الكاشير') end,
                 case when v_cost is null then 'سعر الشراء مش متسجل — الربح هيتحسب لما يتسجل | الإيرادات ' || v_rev
                      else format('الإيرادات %s | التكلفة %s | صافي الربح %s', v_rev, v_cost, v_rev - v_cost) end
                 || case when c.est_yield is not null and v_cost is not null then format(' | اللحم طلع %s%% والمتوقع %s%% | فرق تقدير الخوارج %s ر.س',
                        v_act, round(100 * c.est_yield, 1), coalesce(v_true, 0)) else '' end
                 || case when v_rem <> 0 then format(' | تسوية الإقفال %s كجم%s', v_rem, case when v_rem > 0 then ' عجز' else ' زيادة' end) else '' end
                 || case when coalesce(v_tr, 0) > 0 then format(' | منها اتحوّل بقيمة %s', round(v_tr, 2)) else '' end,
                 jsonb_build_object('revenue', v_rev, 'cost', v_cost, 'profit', v_rev - v_cost, 'closing_adj', v_rem,
                                    'yield', v_act, 'est_yield', c.est_yield, 'trueup', v_true,
                                    'closed_by_manager', v_mgr, 'no_cost', v_cost is null));
end $function$;

-- ---------------------------------------------------------------------
-- استلام التحويل: لو "جزء من العجل" اتسمّى باسم جديد، اسمه في الملحمة التانية يتحفظ كاسم أصلي
-- ---------------------------------------------------------------------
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
  if v_new is not null and length(v_new) > 30 then raise exception 'اسم الذبيحة طويل — 30 حرف بحد أقصى'; end if;
  if v_new is not null and exists (select 1 from carcasses where code = v_new and id <> c.id) then
    raise exception 'الاسم "%" مستخدم لذبيحة تانية — اختار اسم مختلف', v_new;
  end if;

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
    -- العجل كله (لو الاسم اتغيّر، التريجر بيحفظ الاسم القديم كاسم أصلي)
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
    insert into carcasses (code, orig_code, kind, original_weight, branch_id, origin_branch_id, source, received_at, note, created_by, breed_id, with_head, parent_id)
    values (v_code, case when v_new is not null then c.code end, c.kind, v_w, t.to_branch, t.to_branch, 'transfer', now(), 'جزء من ' || c.code || ' (' || v_from || ')',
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
