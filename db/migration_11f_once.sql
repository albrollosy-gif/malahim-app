-- =====================================================================
-- تحديث 11و: منع تسجيل نفس البيعة مرتين لما النت يعلّق والكاشير يدوس كذا مرة
-- كل بيعة بتاخد "رقم محاولة" من الشاشة. لو نفس الرقم وصل تاني، البرنامج بيرجّع
-- البيعة اللي اتسجلت بدل ما يسجلها من جديد.
-- آمن تشغّله أكتر من مرة، والنسخة القديمة من البرنامج بتفضل شغالة.
-- =====================================================================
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

notify pgrst, 'reload schema';
