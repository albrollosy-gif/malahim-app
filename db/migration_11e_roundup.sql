-- =====================================================================
-- تحديث 11هـ: المفاصلة بالزيادة (العميل يدفع أكتر بريال أو اتنين — لحد 5 ريال)
-- بتتسجل "زيادة تقريب" (خصم بالسالب)، والدرج والتقارير بتحسبها صح.
-- آمن تشغّله أكتر من مرة.
-- =====================================================================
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

notify pgrst, 'reload schema';
