-- =====================================================================
--  تحديث 06 (v7.2) — أصناف "مش بتتباع" (زي الشحم والدهون)
--  • الصنف اللي "مش بيتباع" بيظهر في "طلّع خوارج" بس: وزنه بيتخصم من العجل
--    على طول، ومش بيدخل قايمة الخوارج ولا شاشة البيع.
--  طريقة التشغيل: الصق الملف كله في SQL Editor في Supabase ثم Run.
--  (لازم تحديث 05 يكون اتشغّل). آمن لو اتشغّل مرتين.
-- =====================================================================
set check_function_bodies = off;

alter table public.product_types add column if not exists sellable boolean not null default true;

-- طلّع خوارج: الصنف اللي مش بيتباع بيتخصم من الوزن وخلاص (مش بيدخل القايمة)
create or replace function public.extract_offcut(p_carcass bigint, p_product int, p_weight numeric default null, p_note text default null)
returns public.movements
language plpgsql security definer set search_path = public as $$
declare c carcasses; pt product_types; r movements; v_in boolean;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  select * into c from carcasses where id = p_carcass;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
  select * into pt from product_types where id = p_product;
  if not found or pt.category <> 'sweets' or not pt.active then raise exception 'الصنف غير صحيح'; end if;
  v_in := pt.in_carcass_weight and c.status = 'active';
  if (v_in or not pt.sellable) and coalesce(p_weight, 0) <= 0 then raise exception 'اكتب وزن %', pt.name; end if;
  if coalesce(p_weight, 0) < 0 then raise exception 'الوزن غير صحيح'; end if;
  if pt.is_head and exists (select 1 from movements m join product_types x on x.id = m.product_type_id
                             where m.carcass_id = c.id and m.status = 'active' and m.return_of is null and x.is_head
                               and m.kind in ('offcut','sweets') and m.source_offcut_id is null) then
    raise exception 'رأس % اتسجلت قبل كده', c.code;
  end if;
  insert into movements (carcass_id, kind, product_type_id, weight, is_free, amount, note)
  values (p_carcass, 'offcut', p_product, coalesce(p_weight, 0), true, 0, nullif(btrim(coalesce(p_note, '')), ''))
  returning * into r;
  if not pt.sellable then
    perform set_offcut_state(r.id, null);
    r.offcut_state := null;
  end if;
  return r;
end $$;

-- البيع: الصنف اللي مش بيتباع ما يتسجلش بيع
create or replace function public.trg_movements_sellable() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.kind = 'sweets' and new.return_of is null and new.status = 'active'
     and (tg_op = 'INSERT' or new.product_type_id is distinct from old.product_type_id)
     and exists (select 1 from product_types where id = new.product_type_id and not sellable) then
    raise exception 'الصنف ده مش بيتباع — بيتسجل من "طلّع خوارج" في صفحة العجل';
  end if;
  return new;
end $$;
drop trigger if exists movements_sellable on public.movements;
create trigger movements_sellable before insert or update on public.movements
  for each row execute function public.trg_movements_sellable();

-- لما صنف يتحوّل لـ "مش بيتباع": اللي مستني منه في القايمة بيخرج منها
create or replace function public.trg_products_sellable() returns trigger
language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if old.sellable and not new.sellable then
    for r in select id from movements where product_type_id = new.id and kind = 'offcut' and offcut_state = 'pending' and status = 'active' loop
      perform set_offcut_state(r.id, null);
    end loop;
  end if;
  return null;
end $$;
drop trigger if exists product_types_sellable on public.product_types;
create trigger product_types_sellable after update of sellable on public.product_types
  for each row execute function public.trg_products_sellable();

revoke execute on function public.extract_offcut(bigint, int, numeric, text) from public, anon;
grant execute on function public.extract_offcut(bigint, int, numeric, text) to authenticated;

notify pgrst, 'reload schema';
