-- =====================================================================
-- تصحيح 09ب: مينفعش يتعتمد يوم لسه شغال
-- اعتماد يوم العمل الحالي كان بيقفل الوردية اللي بتفتح بعده (زي إخراج الخوارج).
-- الاعتماد بقى للأيام اللي خلصت بس (بعد 4 الفجر اللي بعدها)،
-- وأي اعتماد ليوم لسه شغال بيتفتح تلقائياً مع تسجيل السبب.
-- يتشغّل بعد 09. آمن يتشغّل أكتر من مرة.
-- =====================================================================

create or replace function public.approve_day(p_branch smallint, p_day date, p_ref text default null, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  if not is_manager() then raise exception 'اعتماد اليوم للمدير فقط'; end if;
  if p_day >= bday(now()) then
    raise exception 'يوم % لسه شغال — الاعتماد بيبقى بعد ما اليوم يخلص (من 4 الفجر اللي بعده)', p_day;
  end if;
  if exists (select 1 from shifts where branch_id = p_branch and business_day = p_day and status = 'open') then
    raise exception 'لسه فيه وردية مفتوحة في اليوم ده — لازم تتسلّم الأول';
  end if;
  if is_day_locked(p_branch, p_day) then raise exception 'اليوم ده معتمد بالفعل'; end if;
  v := day_totals(p_branch, p_day);
  insert into day_approvals (branch_id, day, approved_by, daftra_ref, note, totals)
  values (p_branch, p_day, auth.uid(), nullif(btrim(p_ref), ''), nullif(btrim(p_note), ''), v);
  return v;
end $$;

insert into public.day_reopens (branch_id, day, reason, approval, by_user)
select a.branch_id, a.day, 'اتعتمد واليوم لسه شغال — اتفتح تلقائياً مع تصحيح 09ب', to_jsonb(a), null
  from public.day_approvals a where a.day >= public.bday(now());
delete from public.day_approvals where day >= public.bday(now());

notify pgrst, 'reload schema';
