-- =====================================================================
-- تحديث 11د: تشفية دهون + تشفية عظام = من غير بيع (التلقائي)
-- لو الصنف مش موجود بيتعمل، ولو موجود بيتعلّم عليه "من غير بيع".
-- وزنهم بيتخصم من العجل لما يتطلعوا من "🦴 طلّع خوارج"، وبيظهروا في تقرير "الخوارج اللي ما اتباعتش".
-- =====================================================================
insert into public.product_types (name, category, applies_to, active, sort, in_carcass_weight, is_head, sellable)
select v.n, 'sweets', 'both', true,
       coalesce((select max(sort) from public.product_types where category = 'sweets'), 0) + v.o, true, false, false
  from (values ('تشفية دهون', 1), ('تشفية عظام', 2)) v(n, o)
on conflict (name, category) do update set sellable = false, active = true, in_carcass_weight = true;

notify pgrst, 'reload schema';

select name, case when sellable then 'بيتباع' else 'من غير بيع' end as الحالة
  from public.product_types where name in ('تشفية دهون', 'تشفية عظام');
