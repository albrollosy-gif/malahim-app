-- =====================================================================
-- تصحيح 11ج: "ليس لديك صلاحية" في تعديل الذبيحة
-- السبب: عمود لون الشريط (color) وعمود سبب التعديل (edit_reason) ما اتفتحوش للتعديل من شاشة "تعديل الذبيحة".
-- الحل: نفتحهم، والبرنامج نفسه بيتأكد إن تغيير اللون للمدير (أو اللي ضاف الذبيحة خلال ساعتين).
-- آمن تشغّله أكتر من مرة.
-- =====================================================================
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

notify pgrst, 'reload schema';
