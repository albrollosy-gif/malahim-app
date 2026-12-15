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
