-- =====================================================================
--  تحديث 1: تسمية الذبيحة يدوياً + تعديل الاسم من المدير
--  شغّله مرة واحدة في SQL Editor في Supabase
-- =====================================================================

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
notify pgrst, 'reload schema';
