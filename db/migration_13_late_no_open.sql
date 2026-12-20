-- migration 13: الإدخال المتأخر في وردية مقفولة مايفتحش وردية جديدة
-- المشكلة: تسجيل متأخر (add_late_entry / add_late_sale / تصحيح جرد) وقت ما مفيش وردية مفتوحة
-- كان بيفتح وردية فاضية بتاريخ الساعة دي، والكاشير اللي بعده بيستلمها فيوم الشغل يطلع غلط.
create or replace function public.open_shift_for(p_branch smallint) returns bigint
language plpgsql security definer set search_path to 'public' as $function$
declare v bigint; p shifts; v_place bigint := nullif(current_setting('app.place_shift', true), '')::bigint;
begin
  -- السطر رايح لوردية محددة (place_in_shift) في نفس الملحمة: مانفتحش وردية جديدة
  if v_place is not null and exists (select 1 from shifts where id = v_place and branch_id = p_branch) then return v_place; end if;
  select id into v from shifts where branch_id = p_branch and status = 'open';
  if v is null then
    select * into p from shifts where branch_id = p_branch and status = 'closed' order by closed_at desc nulls last, id desc limit 1;
    insert into shifts (branch_id, opened_by, prev_shift_id, open_cash_expected, opening_cash)
      values (p_branch, auth.uid(), p.id, p.close_cash_counted, coalesce(p.close_cash_counted, 0))
      on conflict (branch_id) where status = 'open' do nothing returning id into v;
    if v is null then select id into v from shifts where branch_id = p_branch and status = 'open'; end if;
  end if;
  return v;
end $function$;
