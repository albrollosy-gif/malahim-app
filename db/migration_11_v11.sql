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
