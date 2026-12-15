-- =====================================================================
-- تحديث 11ز: الألوان من جدول + رقم الذبيحة + طريقة التمييز (ألوان/أرقام)
-- معظمه موجود عندك بالفعل، والملف بيكمّل الناقص: رقم الذبيحة في قايمة الذبائح عشان الشاشة تعرضه.
-- آمن تشغّله أكتر من مرة.
-- =====================================================================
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

notify pgrst, 'reload schema';
