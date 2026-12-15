-- =====================================================================
-- تحديث 09 (v9): يوم العمل، اعتماد اليوم وقفله، أدوات تصحيح الأخطاء،
-- سبب التعديل والخصم، التصافي من بيانات البداية
-- يتشغّل بعد 08. آمن يتشغّل أكتر من مرة.
-- =====================================================================

-- 1) أعمدة جديدة
alter table public.shifts       add column if not exists business_day date;
alter table public.movements    add column if not exists business_day date;
alter table public.movements    add column if not exists discount_reason text;
alter table public.movements    add column if not exists is_correction boolean not null default false;
alter table public.movements    add column if not exists correction_of bigint references public.movements(id);
alter table public.movements    add column if not exists edit_reason text;
alter table public.movements    add column if not exists last_edit_reason text;
alter table public.cash_entries add column if not exists business_day date;
alter table public.cash_entries add column if not exists is_correction boolean not null default false;
alter table public.cash_entries add column if not exists correction_of bigint references public.cash_entries(id);
alter table public.cash_entries add column if not exists edit_reason text;
alter table public.cash_entries add column if not exists last_edit_reason text;
alter table public.carcasses    add column if not exists edit_reason text;
alter table public.carcasses    add column if not exists last_edit_reason text;
alter table public.carcass_costs add column if not exists reason text;
alter table public.shift_counts add column if not exists adj_movement_id bigint references public.movements(id);

create index if not exists shift_counts_carcass_time on public.shift_counts (carcass_id, created_at);
create index if not exists movements_bday on public.movements (branch_id, business_day);
create index if not exists cash_entries_bday on public.cash_entries (branch_id, business_day);

alter table public.movements drop constraint if exists mv_discount_reason_chk;
alter table public.movements add constraint mv_discount_reason_chk
  check (discount_reason is null or discount_reason in ('extra','rounding','price'));
alter table public.movements drop constraint if exists mv_amount_chk;
alter table public.movements add constraint mv_amount_chk check (amount >= 0 or return_of is not null or is_correction);
alter table public.movements drop constraint if exists mv_discount_chk;
alter table public.movements add constraint mv_discount_chk check (
  (return_of is null and not is_correction and discount >= 0 and discount <= amount) or
  ((return_of is not null or is_correction) and
   ((amount <= 0 and discount <= 0 and discount >= amount) or (amount >= 0 and discount >= 0 and discount <= amount))));
alter table public.movements drop constraint if exists mv_weight_positive;
alter table public.movements add constraint mv_weight_positive check (
  kind in ('count_adj','closing_adj') or weight > 0 or (return_of is not null and weight < 0)
  or (kind = 'offcut' and not in_weight and weight = 0) or (is_correction and weight <> 0));
alter table public.cash_entries drop constraint if exists cash_entries_amount_check;
alter table public.cash_entries drop constraint if exists ce_amount_chk;
alter table public.cash_entries add constraint ce_amount_chk check (amount > 0 or (is_correction and amount <> 0));

-- 2) جداول جديدة
create table if not exists public.day_approvals (
  branch_id   smallint not null references public.branches(id),
  day         date not null,
  approved_by uuid references public.profiles(id),
  approved_at timestamptz not null default now(),
  daftra_ref  text,
  note        text,
  totals      jsonb,
  primary key (branch_id, day)
);
create table if not exists public.day_reopens (
  id        bigserial primary key,
  branch_id smallint not null,
  day       date not null,
  reason    text not null,
  approval  jsonb,
  by_user   uuid default auth.uid(),
  at        timestamptz not null default now()
);
create table if not exists public.corrections_log (
  id        bigserial primary key,
  kind      text not null,
  ref_id    bigint,
  branch_id smallint,
  day       date,
  reason    text,
  data      jsonb,
  by_user   uuid default auth.uid(),
  at        timestamptz not null default now()
);
create table if not exists public.exception_reviews (
  key         text primary key,
  branch_id   smallint,
  day         date,
  note        text,
  responsible uuid references public.profiles(id),
  reviewed_by uuid default auth.uid(),
  reviewed_at timestamptz not null default now()
);
create table if not exists public.yield_seed (
  id        serial primary key,
  kind      text not null check (kind in ('calf','sheep')),
  weight    numeric(8,2) not null check (weight > 0),
  yield     numeric(5,4) not null check (yield between 0.3 and 1),
  with_head boolean not null default true,
  note      text
);

alter table public.day_approvals     enable row level security;
alter table public.day_reopens       enable row level security;
alter table public.corrections_log   enable row level security;
alter table public.exception_reviews enable row level security;
alter table public.yield_seed        enable row level security;
drop policy if exists da_read on public.day_approvals;
create policy da_read on public.day_approvals for select to authenticated using (public.is_active_user());
drop policy if exists dr_read on public.day_reopens;
create policy dr_read on public.day_reopens for select to authenticated using (public.is_manager());
drop policy if exists cl_read on public.corrections_log;
create policy cl_read on public.corrections_log for select to authenticated using (public.is_manager());
drop policy if exists er_all on public.exception_reviews;
create policy er_all on public.exception_reviews for all to authenticated using (public.is_manager()) with check (public.is_manager());
drop policy if exists ys_read on public.yield_seed;
create policy ys_read on public.yield_seed for select to authenticated using (public.is_manager());
grant select on public.day_approvals, public.day_reopens, public.corrections_log, public.yield_seed to authenticated;
grant select, insert, update, delete on public.exception_reviews to authenticated;

-- 3) يوم العمل: الوردية المفتوحة قبل 4 الفجر تتبع اليوم اللي قبله
create or replace function public.bday(p_ts timestamptz) returns date
language sql immutable as $$ select ((p_ts at time zone 'Asia/Riyadh') - interval '4 hours')::date $$;

create or replace function public.is_day_locked(p_branch smallint, p_day date) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from day_approvals where branch_id = p_branch and day = p_day)
$$;

-- البيانات القديمة: من غير تشغيل أي trigger
alter table public.shifts disable trigger user;
update public.shifts set business_day = public.bday(opened_at) where business_day is null;
alter table public.shifts enable trigger user;
alter table public.movements disable trigger user;
update public.movements m set business_day = coalesce((select s.business_day from public.shifts s where s.id = m.shift_id), public.bday(m.created_at))
 where m.business_day is null;
update public.movements set business_day = public.bday(created_at) where business_day is null;
alter table public.movements enable trigger user;
alter table public.cash_entries disable trigger user;
update public.cash_entries e set business_day = coalesce((select s.business_day from public.shifts s where s.id = e.shift_id), public.bday(e.created_at))
 where e.business_day is null;
alter table public.cash_entries enable trigger user;
alter table public.shift_counts disable trigger user;
update public.shift_counts sc set adj_movement_id = (
    select m.id from public.movements m
     where m.carcass_id = sc.carcass_id and m.kind = 'count_adj' and m.created_at = sc.created_at
     order by m.id limit 1)
 where sc.adj_movement_id is null;
alter table public.shift_counts enable trigger user;

create or replace function public.trg_shift_bday() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if true then
    new.business_day := bday(coalesce(new.opened_at, now()));
    if is_day_locked(new.branch_id, new.business_day) then
      new.business_day := (coalesce(new.opened_at, now()) at time zone 'Asia/Riyadh')::date;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists shifts_bday on public.shifts;
create trigger shifts_bday before insert on public.shifts for each row execute function public.trg_shift_bday();

-- الحركة تاخد يوم ورديتها. أدوات التصحيح تقدر تحطها في وردية مسلّمة (app.place_shift)
create or replace function public.trg_row_bday() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_place bigint;
begin
  if not is_internal() then
    if tg_op = 'INSERT' and new.is_correction then raise exception 'التصحيح بيتسجل من أدوات التصحيح'; end if;
    if tg_op = 'UPDATE' and (old.is_correction or new.is_correction is distinct from old.is_correction
                             or new.correction_of is distinct from old.correction_of) then
      raise exception 'سطور التصحيح متتعدلش — استخدم "تراجع عن التصحيح" أو صحّح من جديد';
    end if;
    if tg_op = 'INSERT' then new.correction_of := null; end if;
  end if;
  if tg_op = 'UPDATE' then new.business_day := old.business_day; return new; end if;
  new.business_day := null;
  v_place := nullif(current_setting('app.place_shift', true), '')::bigint;
  if v_place is not null and (is_internal() or is_manager()) then
    new.shift_id := v_place;
    new.created_at := coalesce(nullif(current_setting('app.place_at', true), '')::timestamptz, new.created_at);
    new.business_day := null;
  end if;
  if new.business_day is null then
    select business_day into new.business_day from shifts where id = new.shift_id;
    if new.business_day is null then new.business_day := bday(coalesce(new.created_at, now())); end if;
  end if;
  return new;
end $$;
drop trigger if exists movements_zz1_bday on public.movements;
create trigger movements_zz1_bday before insert or update on public.movements for each row execute function public.trg_row_bday();
drop trigger if exists cash_entries_zz1_bday on public.cash_entries;
create trigger cash_entries_zz1_bday before insert or update on public.cash_entries for each row execute function public.trg_row_bday();

-- 4) قفل اليوم المعتمد: لا إضافة ولا تعديل ولا إلغاء
create or replace function public.trg_day_lock() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and coalesce(current_setting('app.state_only', true), '') = 'on' then return new; end if;
  if tg_op in ('UPDATE','DELETE') and is_day_locked(old.branch_id, old.business_day) then
    raise exception 'يوم % معتمد ومقفول — التصحيح بيتسجل من "تصحيح يوم مقفول"', old.business_day;
  end if;
  if tg_op in ('INSERT','UPDATE') and is_day_locked(new.branch_id, new.business_day) then
    raise exception 'يوم % معتمد ومقفول', new.business_day;
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;
drop trigger if exists movements_zz2_lock on public.movements;
create trigger movements_zz2_lock before insert or update or delete on public.movements for each row execute function public.trg_day_lock();
drop trigger if exists cash_entries_zz2_lock on public.cash_entries;
create trigger cash_entries_zz2_lock before insert or update or delete on public.cash_entries for each row execute function public.trg_day_lock();

-- 5) سبب إجباري لأي تعديل أو إلغاء أو استرجاع
create or replace function public.trg_edit_reason() returns trigger
language plpgsql security definer set search_path = public as $$
declare ign text[] := array['edit_reason','last_edit_reason','updated_at','updated_by','over_limit','net_amount','offcut_state'];
begin
  if is_internal() or coalesce(current_setting('app.state_only', true), '') = 'on' then new.edit_reason := null; return new; end if;
  if (to_jsonb(old) - ign) = (to_jsonb(new) - ign) then new.edit_reason := null; return new; end if;
  if new.status = 'void' and old.status = 'active' then
    new.last_edit_reason := coalesce(nullif(btrim(new.edit_reason), ''), new.void_reason);
    new.edit_reason := null; return new;
  end if;
  if coalesce(btrim(new.edit_reason), '') = '' then raise exception 'اكتب سبب التعديل'; end if;
  new.last_edit_reason := btrim(new.edit_reason); new.edit_reason := null;
  return new;
end $$;
drop trigger if exists movements_zz3_reason on public.movements;
create trigger movements_zz3_reason before update on public.movements for each row execute function public.trg_edit_reason();
drop trigger if exists cash_entries_zz3_reason on public.cash_entries;
create trigger cash_entries_zz3_reason before update on public.cash_entries for each row execute function public.trg_edit_reason();

create or replace function public.trg_carcass_reason() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if is_internal() then new.edit_reason := null; return new; end if;
  if (new.original_weight, new.est_yield, new.with_head, new.received_at, new.kind, new.branch_id)
     is not distinct from (old.original_weight, old.est_yield, old.with_head, old.received_at, old.kind, old.branch_id) then
    new.edit_reason := null; return new;
  end if;
  if coalesce(btrim(new.edit_reason), '') = '' then raise exception 'اكتب سبب التعديل'; end if;
  new.last_edit_reason := btrim(new.edit_reason); new.edit_reason := null;
  return new;
end $$;
drop trigger if exists carcasses_zz_reason on public.carcasses;
create trigger carcasses_zz_reason before update on public.carcasses for each row execute function public.trg_carcass_reason();

-- 6) البرنامج "بيفهم" التعديل: أي تغيير في وزن عملية قبل جرد بيتعكس على فرق الجرد اللي بعدها
--    (أو على تسوية الإقفال)، فالمتبقي يفضل زي الميزان والعجز ما يتحسبش مرتين
create or replace function public.count_follow(p_carcass bigint, p_ts timestamptz, p_delta numeric) returns void
language plpgsql security definer set search_path = public as $$
declare sc shift_counts; s shifts; ca movements; v_mv bigint;
        v_int text := coalesce(current_setting('app.internal', true), '');
        v_nf  text := coalesce(current_setting('app.no_follow', true), '');
begin
  if p_delta is null or p_delta = 0 or p_carcass is null then return; end if;
  select * into sc from shift_counts where carcass_id = p_carcass and created_at > p_ts order by created_at, id limit 1;
  select * into ca from movements where carcass_id = p_carcass and kind = 'closing_adj' and status = 'active' and created_at > p_ts
   order by created_at limit 1;
  if sc.id is null and ca.id is null then return; end if;
  perform set_config('app.internal', 'on', true);
  perform set_config('app.no_follow', 'on', true);
  if ca.id is not null and (sc.id is null or ca.created_at < sc.created_at) then
    -- الذبيحة اتقفلت قبل أي جرد: تسوية الإقفال تمتص الفرق
    if is_day_locked(ca.branch_id, ca.business_day) then
      insert into movements (carcass_id, kind, weight, note, created_by, is_correction, correction_of)
      values (p_carcass, 'closing_adj', -p_delta, 'تصحيح تسوية إقفال يوم مقفول (' || ca.business_day || ')', auth.uid(),
              true, nullif(current_setting('app.corr_of', true), '')::bigint);
    else
      update movements set weight = weight - p_delta where id = ca.id;
    end if;
  else
    select * into s from shifts where id = sc.shift_id;
    if is_day_locked(s.branch_id, s.business_day) then
      insert into movements (carcass_id, kind, weight, note, created_by, is_correction, correction_of)
      values (p_carcass, 'count_adj', -p_delta, 'تصحيح جرد يوم مقفول (' || s.business_day || ')', auth.uid(),
              true, nullif(current_setting('app.corr_of', true), '')::bigint);
    else
      update shift_counts set expected_weight = expected_weight - p_delta where id = sc.id;
      if sc.adj_movement_id is not null then
        update movements set weight = weight - p_delta where id = sc.adj_movement_id;
      else
        perform set_config('app.place_shift', sc.shift_id::text, true);
        perform set_config('app.place_at', sc.created_at::text, true);
        insert into movements (carcass_id, kind, weight, note, created_by)
        values (p_carcass, 'count_adj', -p_delta, 'فرق جرد (تصحيح تلقائي)', auth.uid()) returning id into v_mv;
        perform set_config('app.place_shift', '', true);
        perform set_config('app.place_at', '', true);
        update shift_counts set adj_movement_id = v_mv where id = sc.id;
      end if;
    end if;
  end if;
  perform set_config('app.no_follow', v_nf, true);
  perform set_config('app.internal', v_int, true);
end $$;

create or replace function public.trg_mv_follow() returns trigger
language plpgsql security definer set search_path = public as $$
declare e_old numeric := 0; e_new numeric := 0;
begin
  -- فرق جرد التسليم/الاستلام: نربطه بسطر الجرد بتاعه
  if tg_op = 'INSERT' and new.kind = 'count_adj' and not new.is_correction then
    update shift_counts set adj_movement_id = new.id
     where carcass_id = new.carcass_id and created_at = new.created_at and adj_movement_id is null;
  end if;
  if coalesce(current_setting('app.no_follow', true), '') = 'on' then return null; end if;
  if tg_op = 'UPDATE' and coalesce(current_setting('app.state_only', true), '') = 'on' then return null; end if;
  if new.kind in ('count_adj','closing_adj') and not new.is_correction then return null; end if;
  if tg_op = 'UPDATE' then
    if old.carcass_id is not distinct from new.carcass_id and old.weight = new.weight
       and old.status = new.status and old.in_weight = new.in_weight then return null; end if;
    if old.carcass_id is not null and old.in_weight and old.status = 'active' then e_old := old.weight; end if;
  end if;
  if new.carcass_id is not null and new.in_weight and new.status = 'active' then e_new := new.weight; end if;
  if new.kind in ('count_adj','closing_adj') then
    -- سطر تصحيح جرد اتلغى: يتعامل زي أي وزن اتشال
    perform count_follow(new.carcass_id, new.created_at,
      (case when new.status = 'active' then new.weight else 0 end) - (case when tg_op = 'UPDATE' and old.status = 'active' then old.weight else 0 end));
    return null;
  end if;
  if tg_op = 'UPDATE' and old.carcass_id is distinct from new.carcass_id then
    perform count_follow(old.carcass_id, old.created_at, -e_old);
    perform count_follow(new.carcass_id, new.created_at, e_new);
  else
    perform count_follow(new.carcass_id, new.created_at, e_new - e_old);
  end if;
  return null;
end $$;
drop trigger if exists movements_zz9_follow on public.movements;
create trigger movements_zz9_follow after insert or update on public.movements for each row execute function public.trg_mv_follow();

-- الوردية المسلّمة: المتوقع في الدرج والشبكة يتحدّث لو اتعدّل فيها حاجة
create or replace function public.trg_refresh_closed_shift() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_shift bigint := case when tg_op = 'DELETE' then old.shift_id else new.shift_id end;
begin
  update shifts s set close_cash_expected = coalesce(s.opening_cash, 0) + t.cash_flow, card_expected = t.card_total
    from v_shift_totals t
   where s.id = v_shift and t.shift_id = s.id and s.status = 'closed';
  if tg_op = 'UPDATE' and old.shift_id is distinct from new.shift_id then
    update shifts s set close_cash_expected = coalesce(s.opening_cash, 0) + t.cash_flow, card_expected = t.card_total
      from v_shift_totals t where s.id = old.shift_id and t.shift_id = s.id and s.status = 'closed';
  end if;
  return null;
end $$;
drop trigger if exists movements_zz8_refresh on public.movements;
create trigger movements_zz8_refresh after insert or update or delete on public.movements for each row execute function public.trg_refresh_closed_shift();
drop trigger if exists cash_entries_zz8_refresh on public.cash_entries;
create trigger cash_entries_zz8_refresh after insert or update or delete on public.cash_entries for each row execute function public.trg_refresh_closed_shift();

-- 7) اعتماد اليوم وإعادة فتحه
create or replace function public.day_totals(p_branch smallint, p_day date) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'net_sales',   coalesce(sum(m.net_amount) filter (where m.kind in ('meat_sale','sweets','offcut')), 0),
    'cash_sales',  coalesce(sum(m.net_amount) filter (where m.kind in ('meat_sale','sweets','offcut') and m.pay_method = 'cash'), 0),
    'card_sales',  coalesce(sum(m.net_amount) filter (where m.kind in ('meat_sale','sweets','offcut') and m.pay_method = 'card'), 0),
    'credit_sales',coalesce(sum(m.net_amount) filter (where m.kind in ('meat_sale','sweets','offcut') and m.pay_method = 'credit'), 0),
    'discounts',   coalesce(sum(m.discount) filter (where m.kind in ('meat_sale','sweets','offcut') and m.return_of is null), 0),
    'entries',     (select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) from (
                      select kind k, sum(amount) v from cash_entries
                       where branch_id = p_branch and business_day = p_day and status = 'active' group by kind) z))
    from movements m
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'active'
$$;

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

create or replace function public.reopen_day(p_branch smallint, p_day date, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare a day_approvals;
begin
  if not is_manager() then raise exception 'إعادة فتح اليوم للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب سبب إعادة الفتح'; end if;
  select * into a from day_approvals where branch_id = p_branch and day = p_day;
  if not found then raise exception 'اليوم ده مش معتمد'; end if;
  insert into day_reopens (branch_id, day, reason, approval) values (p_branch, p_day, btrim(p_reason), to_jsonb(a));
  delete from day_approvals where branch_id = p_branch and day = p_day;
end $$;

-- 8) أدوات التصحيح
create or replace function public.log_correction(p_kind text, p_ref bigint, p_branch smallint, p_day date, p_reason text, p_data jsonb)
returns void language sql security definer set search_path = public as $$
  insert into corrections_log (kind, ref_id, branch_id, day, reason, data) values (p_kind, p_ref, p_branch, p_day, p_reason, p_data)
$$;

-- (أ) تصحيح وزن الجرد: يظبط فرق الجرد ده والفرق اللي بعده مع بعض
create or replace function public.correct_count(p_count bigint, p_actual numeric, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare sc shift_counts; s shifts; v_delta numeric; v_mv bigint;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  if p_actual is null or p_actual < 0 then raise exception 'الوزن غير صحيح'; end if;
  select * into sc from shift_counts where id = p_count for update;
  if not found then raise exception 'الجرد غير موجود'; end if;
  select * into s from shifts where id = sc.shift_id;
  if is_day_locked(s.branch_id, s.business_day) then
    raise exception 'يوم % معتمد — سجّل المسؤول عن الفرق في الاستثناءات بدل التصحيح', s.business_day;
  end if;
  v_delta := sc.actual_weight - p_actual;
  if v_delta = 0 then return; end if;
  perform set_config('app.internal', 'on', true);
  perform set_config('app.no_follow', 'on', true);
  update shift_counts set actual_weight = p_actual,
         note = concat_ws(' — ', nullif(note, ''), 'تصحيح من ' || sc.actual_weight || ': ' || btrim(p_reason))
   where id = sc.id;
  if sc.adj_movement_id is not null then
    update movements set weight = weight + v_delta where id = sc.adj_movement_id;
  else
    perform set_config('app.place_shift', sc.shift_id::text, true);
    perform set_config('app.place_at', sc.created_at::text, true);
    insert into movements (carcass_id, kind, weight, note, created_by)
    values (sc.carcass_id, 'count_adj', v_delta, 'فرق جرد (تصحيح وزن)', auth.uid()) returning id into v_mv;
    perform set_config('app.place_shift', '', true);
    perform set_config('app.place_at', '', true);
    update shift_counts set adj_movement_id = v_mv where id = sc.id;
  end if;
  perform set_config('app.no_follow', '', true);
  perform count_follow(sc.carcass_id, sc.created_at, v_delta);
  perform set_config('app.internal', '', true);
  perform log_correction('count', sc.id, s.branch_id, s.business_day, btrim(p_reason),
                         jsonb_build_object('carcass_id', sc.carcass_id, 'from', sc.actual_weight, 'to', p_actual));
end $$;

-- (ب) تصحيح عدّ الدرج أو رقم الشبكة عند التسليم، أو عدّ الدرج عند الاستلام
create or replace function public.correct_shift_cash(p_shift bigint, p_cash numeric, p_card numeric, p_receipt numeric, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare s shifts; n shifts; v_open numeric;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  select * into s from shifts where id = p_shift for update;
  if not found then raise exception 'الوردية غير موجودة'; end if;
  if is_day_locked(s.branch_id, s.business_day) then raise exception 'يوم % معتمد ومقفول', s.business_day; end if;
  if coalesce(p_cash, 0) < 0 or coalesce(p_card, 0) < 0 or coalesce(p_receipt, 0) < 0 then raise exception 'المبلغ غير صحيح'; end if;
  if (p_cash is not null or p_card is not null) and s.status <> 'closed' then raise exception 'الوردية لسه ما اتسلّمتش'; end if;
  if p_receipt is not null then
    if s.receipt_cash is null then raise exception 'الوردية دي ما فيهاش عدّ استلام'; end if;
    v_open := p_receipt - (s.receipt_cash - coalesce(s.opening_cash, s.receipt_cash));
    update shifts set receipt_cash = p_receipt, opening_cash = v_open,
           receipt_cash_diff = case when open_cash_expected is null then null else v_open - open_cash_expected end
     where id = p_shift;
    update shifts x set close_cash_expected = v_open + t.cash_flow
      from v_shift_totals t where x.id = p_shift and t.shift_id = x.id and x.status = 'closed';
  end if;
  if p_cash is not null or p_card is not null then
    update shifts set close_cash_counted = coalesce(p_cash, close_cash_counted), card_machine = coalesce(p_card, card_machine)
     where id = p_shift;
  end if;
  if p_cash is not null then
    select * into n from shifts where prev_shift_id = p_shift;
    if found then
      if is_day_locked(n.branch_id, n.business_day) then raise exception 'يوم الوردية اللي بعدها معتمد'; end if;
      update shifts set open_cash_expected = p_cash,
             receipt_cash_diff = case when opening_cash is null then null else opening_cash - p_cash end
       where id = n.id;
    end if;
  end if;
  perform log_correction('shift_cash', p_shift, s.branch_id, s.business_day, btrim(p_reason),
    jsonb_build_object('cash_from', s.close_cash_counted, 'cash_to', p_cash, 'card_from', s.card_machine, 'card_to', p_card,
                       'receipt_from', s.receipt_cash, 'receipt_to', p_receipt));
end $$;

-- (ج) تصحيح وزن استلام الذبيحة: الفرق اللي الجرد امتصه بيتلغي معاه
create or replace function public.correct_received_weight(p_carcass bigint, p_weight numeric, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare c carcasses; v_delta numeric;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  if p_weight is null or p_weight <= 0 then raise exception 'الوزن غير صحيح'; end if;
  select * into c from carcasses where id = p_carcass for update;
  if not found then raise exception 'الذبيحة غير موجودة'; end if;
  v_delta := p_weight - c.original_weight;
  if v_delta = 0 then return; end if;
  update carcasses set original_weight = p_weight, edit_reason = btrim(p_reason) where id = p_carcass;   -- الجرد بيتظبط من trigger الوزن
  perform log_correction('received_weight', p_carcass, c.branch_id, null, btrim(p_reason),
                         jsonb_build_object('from', c.original_weight, 'to', p_weight));
end $$;

-- أي تعديل في وزن استلام الذبيحة (من الأداة أو من شاشة تعديل الذبيحة): أول جرد بعدها يمتص الفرق
create or replace function public.trg_carcass_weight_follow() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.original_weight is distinct from old.original_weight and coalesce(current_setting('app.no_follow', true), '') <> 'on' then
    perform count_follow(new.id, '-infinity'::timestamptz, old.original_weight - new.original_weight);
  end if;
  return null;
end $$;
drop trigger if exists carcasses_zz_weight_follow on public.carcasses;
create trigger carcasses_zz_weight_follow after update of original_weight on public.carcasses
  for each row execute function public.trg_carcass_weight_follow();

-- (د) عملية متأخرة لوردية مسلّمة (قبل اعتماد اليوم)
create or replace function public.place_in_shift(p_shift bigint, p_reason text) returns shifts
language plpgsql security definer set search_path = public as $$
declare s shifts;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب سبب الإدخال المتأخر'; end if;
  select * into s from shifts where id = p_shift;
  if not found then raise exception 'الوردية غير موجودة'; end if;
  if is_day_locked(s.branch_id, s.business_day) then raise exception 'يوم % معتمد — استخدم "تصحيح يوم مقفول"', s.business_day; end if;
  perform set_config('app.place_shift', s.id::text, true);
  perform set_config('app.place_at', (coalesce(s.closed_at, now()) - interval '1 microsecond')::text, true);
  return s;
end $$;
revoke execute on function public.place_in_shift(bigint, text) from public, anon, authenticated;

create or replace function public.add_late_entry(p_shift bigint, p_kind text, p_amount numeric, p_description text,
                                                 p_customer bigint, p_pay_method text, p_reason text)
returns public.cash_entries language plpgsql security definer set search_path = public as $$
declare s shifts; r cash_entries;
begin
  s := place_in_shift(p_shift, p_reason);
  insert into cash_entries (branch_id, kind, amount, description, customer_id, pay_method)
  values (s.branch_id, p_kind, p_amount, p_description, p_customer, coalesce(p_pay_method, 'cash'))
  returning * into r;
  perform set_config('app.place_shift', '', true); perform set_config('app.place_at', '', true);
  perform log_correction('late_entry', r.id, s.branch_id, s.business_day, btrim(p_reason), to_jsonb(r));
  return r;
end $$;

-- (هـ) تصحيح يوم مقفول: حركة عكسية + حركة صحيحة في يوم مفتوح، من غير أثر على درج النهارده
create or replace function public.correct_locked_sale(p_mv bigint, p_new jsonb, p_reason text)
returns setof public.movements language plpgsql security definer set search_path = public as $$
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
    v_inw := o.in_weight and coalesce(c_new.status, 'active') <> 'closed';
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
end $$;

create or replace function public.correct_locked_entry(p_entry bigint, p_new jsonb, p_reason text)
returns setof public.cash_entries language plpgsql security definer set search_path = public as $$
declare o cash_entries; r cash_entries; v_kind text; v_amt numeric; v_desc text; v_cust bigint; v_pay text;
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  select * into o from cash_entries where id = p_entry;
  if not found or o.status <> 'active' or (o.is_correction and o.amount <= 0) then raise exception 'الحركة دي مينفعش تتصحح'; end if;
  if not is_day_locked(o.branch_id, o.business_day) then raise exception 'اليوم مش مقفول — عدّل الحركة نفسها'; end if;
  perform undo_correction(o.id, 'entry', 'إعادة تصحيح: ' || btrim(p_reason));
  if exists (select 1 from cash_entries where correction_of = o.id and is_correction and status = 'active') then
    raise exception 'الحركة دي اتصححت في يوم اتقفل — صحّح حركة التصحيح نفسها';
  end if;
  perform set_config('app.internal', 'on', true);
  insert into cash_entries (branch_id, kind, amount, description, customer_id, pay_method, is_correction, correction_of)
  values (o.branch_id, o.kind, -o.amount, coalesce(o.description, 'عكس') || ' — عكس تصحيح يوم ' || o.business_day,
          o.customer_id, o.pay_method, true, o.id)
  returning * into r;
  return next r;
  if p_new is not null and p_new <> '{}'::jsonb then
    v_kind := coalesce(nullif(p_new->>'kind', ''), o.kind);
    v_amt  := coalesce(nullif(p_new->>'amount', '')::numeric, o.amount);
    v_desc := coalesce(nullif(btrim(p_new->>'description'), ''), o.description, 'تصحيح');
    v_cust := case when v_kind = 'collection' then coalesce(nullif(p_new->>'customer_id', '')::bigint, o.customer_id) end;
    v_pay  := case when v_kind = 'collection' then coalesce(nullif(p_new->>'pay_method', ''), o.pay_method) else 'cash' end;
    if v_amt <= 0 then raise exception 'المبلغ غير صحيح'; end if;
    insert into cash_entries (branch_id, kind, amount, description, customer_id, pay_method, is_correction, correction_of)
    values (o.branch_id, v_kind, v_amt, v_desc || ' — تصحيح يوم ' || o.business_day, v_cust, v_pay, true, o.id)
    returning * into r;
    return next r;
  end if;
  perform set_config('app.internal', '', true);
  perform log_correction('locked_entry', o.id, o.branch_id, o.business_day, btrim(p_reason), p_new);
end $$;

-- (و) تراجع عن تصحيح لسه يومه مفتوح
create or replace function public.undo_correction(p_orig bigint, p_kind text, p_reason text)
returns int language plpgsql security definer set search_path = public as $$
declare n int := 0; r record; v_int text := coalesce(current_setting('app.internal', true), '');
begin
  if not is_manager() then raise exception 'للمدير فقط'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'اكتب السبب'; end if;
  perform set_config('app.internal', 'on', true);
  if p_kind = 'movement' then
    for r in select id, branch_id, business_day from movements
              where correction_of = p_orig and is_correction and status = 'active' order by id desc loop
      if not is_day_locked(r.branch_id, r.business_day) then
        update movements set status = 'void', void_reason = 'تراجع: ' || btrim(p_reason) where id = r.id;
        n := n + 1;
      end if;
    end loop;
  elsif p_kind = 'entry' then
    for r in select id, branch_id, business_day from cash_entries
              where correction_of = p_orig and is_correction and status = 'active' order by id desc loop
      if not is_day_locked(r.branch_id, r.business_day) then
        update cash_entries set status = 'void', void_reason = 'تراجع: ' || btrim(p_reason) where id = r.id;
        n := n + 1;
      end if;
    end loop;
  else
    raise exception 'نوع غير معروف';
  end if;
  perform set_config('app.internal', v_int, true);
  if n > 0 then perform log_correction('undo_' || p_kind, p_orig, null, null, btrim(p_reason), jsonb_build_object('rows', n)); end if;
  return n;
end $$;

-- 9) سعر الشراء: تعديل سعر موجود محتاج سبب
drop function if exists public.set_purchase_cost(bigint, numeric);
create or replace function public.set_purchase_cost(p_carcass bigint, p_amount numeric, p_reason text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_old numeric;
begin
  if not can_enter_cost() then raise exception 'ليس لديك صلاحية إدخال سعر الشراء'; end if;
  select amount into v_old from carcass_costs where carcass_id = p_carcass and kind = 'purchase' and status = 'active';
  if v_old is not null and v_old <> p_amount and coalesce(btrim(p_reason), '') = '' then
    raise exception 'اكتب سبب تعديل سعر الشراء';
  end if;
  update carcass_costs set status = 'void' where carcass_id = p_carcass and kind = 'purchase' and status = 'active';
  insert into carcass_costs (carcass_id, kind, description, amount, created_by, reason)
  values (p_carcass, 'purchase', 'سعر الشراء', p_amount, auth.uid(), nullif(btrim(p_reason), ''));
end $$;

-- 10) التصافي: الذبائح الحقيقية الأول، وبعدها بيانات البداية (ملف Excel)، وبعدها الافتراضي
insert into public.yield_seed (kind, weight, yield, with_head, note)
select * from (values
('calf', 90, 0.7467, true, 'Excel 2026-06-01'),
('calf', 79, 0.8525, true, 'Excel 2026-05-14'),
('calf', 86, 0.7953, true, 'Excel 2026-05-28'),
('calf', 86, 0.7977, true, 'Excel 2026-06-06'),
('calf', 75, 0.8213, true, 'Excel 2026-06-27'),
('calf', 56, 0.9107, true, 'Excel 2026-06-04'),
('calf', 66.5, 0.8722, true, 'Excel 2026-06-11'),
('calf', 75, 0.8333, true, 'Excel 2026-06-25'),
('calf', 68.5, 0.8343, true, 'Excel 2026-06-11'),
('calf', 46, 0.837, true, 'Excel 2026-07-02'),
('calf', 72, 0.8403, true, 'Excel 2026-06-24'),
('calf', 62.5, 0.8504, true, 'Excel 2026-06-04'),
('calf', 119.6, 0.814, true, 'Excel 2026-05-07'),
('calf', 75, 0.86, true, 'Excel 2026-06-29'),
('calf', 69.3, 0.8687, true, 'Excel 2026-05-07'),
('calf', 108, 0.7856, true, 'Excel 2026-05-09'),
('calf', 40, 0.875, true, 'Excel 2026-07-02'),
('calf', 70, 0.8929, true, 'Excel 2026-05-30'),
('calf', 88, 0.9006, true, 'Excel 2026-05-14'),
('calf', 92.5, 0.7946, true, 'Excel 2026-06-09'),
('calf', 100, 0.831, true, 'Excel 2026-05-18'),
('calf', 95.4, 0.8407, true, 'Excel 2026-05-05'),
('calf', 97, 0.8454, true, 'Excel 2026-07-02'),
('calf', 111, 0.8495, true, 'Excel 2026-05-11'),
('calf', 113, 0.8496, true, 'Excel 2026-06-25'),
('calf', 97.4, 0.8619, true, 'Excel 2026-05-20'),
('calf', 102, 0.8652, true, 'Excel 2026-06-30'),
('calf', 105, 0.8767, true, 'Excel 2026-05-19'),
('calf', 106.5, 0.8906, true, 'Excel 2026-05-20')
) v(kind, weight, yield, with_head, note)
where not exists (select 1 from public.yield_seed);

drop function if exists public.estimate_yield(text, numeric);
create or replace function public.estimate_yield(p_kind text, p_weight numeric, p_head boolean default true) returns numeric
language sql stable security definer set search_path = public as $$
  with real as (
    select c.original_weight w,
           least(greatest(
             sum(m.weight) filter (where m.kind = 'meat_sale' and m.in_weight)
             / nullif(c.original_weight - coalesce(sum(m.weight) filter (where m.kind = 'transfer_out'), 0)
                                        - coalesce(sum(m.weight) filter (where m.kind = 'count_adj'), 0), 0), 0.3), 1) yv
      from carcasses c join movements m on m.carcass_id = c.id and m.status = 'active'
     where c.kind = p_kind and c.status = 'closed' and c.parent_id is null and coalesce(c.with_head, true) = coalesce(p_head, true)
     group by c.id
     having sum(m.weight) filter (where m.kind = 'meat_sale' and m.in_weight) > 0
  ), pool as (
    select w, yv, 0 src from real where yv is not null
    union all
    select weight, yield, 1 from yield_seed
     where kind = p_kind and with_head = coalesce(p_head, true) and (select count(*) from real where yv is not null) < 5
  ), near as (select yv from pool order by src, abs(w - p_weight) limit 5)
  select coalesce(
    (select round(avg(yv), 4) from near having count(*) >= 5),
    least(greatest(coalesce((select (value #>> '{}')::numeric from app_settings where key = 'yield_' || p_kind), 0.85), 0.3), 1));
$$;
grant execute on function public.estimate_yield(text, numeric, boolean) to authenticated;

create or replace function public.trg_carcass_yield() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.est_yield is null then
      new.est_yield := case when new.parent_id is not null then (select est_yield from carcasses where id = new.parent_id)
                            else estimate_yield(new.kind, new.original_weight, coalesce(new.with_head, true)) end;
    end if;
  else
    if new.est_yield is distinct from old.est_yield and not is_manager() and not is_internal() then
      raise exception 'نسبة اللحم المتوقعة بيعدلها المدير بس';
    end if;
    -- الوزن أو الرأس اتصلح: التقدير يتحسب من جديد (لو المدير ما غيّرش النسبة بإيده في نفس التعديل)
    if new.parent_id is null and new.status = 'active' and old.est_yield is not null
       and new.est_yield is not distinct from old.est_yield
       and (new.with_head is distinct from old.with_head or new.original_weight is distinct from old.original_weight) then
      new.est_yield := estimate_yield(new.kind, new.original_weight, coalesce(new.with_head, true));
    end if;
  end if;
  return new;
end $$;

update public.app_settings set value = '0.825'::jsonb where key = 'yield_sheep' and value = '0.85'::jsonb;
insert into public.app_settings (key, value) values ('list_price_calf', '65'::jsonb), ('list_price_sheep', '65'::jsonb)
  on conflict (key) do nothing;

-- الذبائح الشغالة تاخد التقدير الجديد
select set_config('app.internal', 'on', false);
update public.carcasses set est_yield = public.estimate_yield(kind, original_weight, coalesce(with_head, true))
 where status = 'active' and parent_id is null and est_yield is not null;
update public.carcasses ch set est_yield = p.est_yield from public.carcasses p
 where ch.parent_id = p.id and ch.status = 'active' and ch.est_yield is not null;
select set_config('app.internal', '', false);

-- 11) العروض: اليوم = يوم العمل، والتصحيحات برّه درج النهارده
create or replace view public.v_movements with (security_invoker = true) as
SELECT m.id,
    m.carcass_id,
    c.code AS carcass_code,
    c.kind AS carcass_kind,
    m.branch_id,
    m.shift_id,
    m.kind,
    m.product_type_id,
    pt.name AS product_name,
    m.weight,
    m.unit_price,
    m.net_amount AS amount,
    m.is_free,
    m.over_limit,
    m.note,
    m.status,
    m.void_reason,
    m.created_by,
    m.created_at,
    m.updated_by,
    m.updated_at,
    COALESCE(m.business_day, bday(m.created_at)) AS day,
    round(k.total_cost / c.original_weight, 4) AS cost_per_kg,
        CASE
            WHEN c.id IS NULL THEN 0::numeric
            WHEN k.total_cost IS NULL THEN NULL::numeric
            WHEN c.est_yield IS NULL THEN
            CASE
                WHEN m.in_weight THEN round(m.weight * k.total_cost / c.original_weight, 2)
                ELSE 0::numeric
            END
            WHEN m.kind = 'transfer_out'::text THEN round(m.weight * k.total_cost / c.original_weight, 2)
            WHEN m.kind = 'meat_sale'::text AND m.in_weight OR m.kind = 'count_adj'::text THEN round(m.weight * k.total_cost / (c.original_weight * c.est_yield), 2)
            WHEN m.kind = 'closing_adj'::text THEN COALESCE(carcass_trueup(c.id), 0::numeric)
            ELSE 0::numeric
        END AS cogs,
    m.amount AS gross_amount,
    m.discount,
    m.pay_method,
    m.customer_id,
    cu.name AS customer_name,
    m.order_no,
    m.estimated,
    c.breed_id,
    br.name AS breed_name,
    m.in_weight,
    m.return_of,
    m.source_offcut_id,
    m.offcut_state,
    m.return_of IS NOT NULL AS is_return,
    pt.is_head,
    c.est_yield,
    m.business_day,
    m.is_correction,
    m.correction_of,
    m.discount_reason,
    m.last_edit_reason
   FROM movements m
     LEFT JOIN carcasses c ON c.id = m.carcass_id
     LEFT JOIN product_types pt ON pt.id = m.product_type_id
     LEFT JOIN v_carcass_cost k ON k.carcass_id = m.carcass_id
     LEFT JOIN customers cu ON cu.id = m.customer_id
     LEFT JOIN breeds br ON br.id = c.breed_id;

create or replace view public.v_cash_entries with (security_invoker = true) as
SELECT e.id,
    e.branch_id,
    e.shift_id,
    e.kind,
    e.amount,
    e.pay_method,
    e.description,
    e.customer_id,
    e.status,
    e.void_reason,
    e.created_by,
    e.created_at,
    e.updated_by,
    e.updated_at,
    COALESCE(e.business_day, bday(e.created_at)) AS day,
    cu.name AS customer_name,
    e.business_day,
    e.is_correction,
    e.correction_of,
    e.last_edit_reason
   FROM cash_entries e
     LEFT JOIN customers cu ON cu.id = e.customer_id;

create or replace view public.v_shift_totals with (security_invoker = true) as
SELECT s.id AS shift_id,
    s.branch_id,
    COALESCE(m.gross, 0::numeric) AS gross_sales,
    COALESCE(m.disc, 0::numeric) AS discounts,
    COALESCE(m.net, 0::numeric) AS net_sales,
    COALESCE(m.cash, 0::numeric) AS cash_sales,
    COALESCE(m.card, 0::numeric) AS card_sales,
    COALESCE(m.credit, 0::numeric) AS credit_sales,
    COALESCE(m.orders, 0::bigint) AS orders_count,
    COALESCE(m.est, 0::bigint) AS estimated_count,
    COALESCE(e.coll_cash, 0::numeric) AS collections_cash,
    COALESCE(e.coll_card, 0::numeric) AS collections_card,
    COALESCE(e.cash_in, 0::numeric) AS cash_in,
    COALESCE(e.expense, 0::numeric) AS expense,
    COALESCE(e.livestock, 0::numeric) AS livestock,
    COALESCE(e.allowance, 0::numeric) AS allowance,
    COALESCE(e.advance, 0::numeric) AS advance,
    COALESCE(e.withdrawal, 0::numeric) AS withdrawal,
    COALESCE(m.cash, 0::numeric) + COALESCE(e.coll_cash, 0::numeric) + COALESCE(e.cash_in, 0::numeric) - COALESCE(e.expense, 0::numeric) - COALESCE(e.livestock, 0::numeric) - COALESCE(e.allowance, 0::numeric) - COALESCE(e.advance, 0::numeric) - COALESCE(e.withdrawal, 0::numeric) AS cash_flow,
    COALESCE(m.card, 0::numeric) + COALESCE(e.coll_card, 0::numeric) AS card_total,
    COALESCE(m.ret, 0::numeric) AS returns_total,
    COALESCE(m.ret_cash, 0::numeric) AS returns_cash
   FROM shifts s
     LEFT JOIN LATERAL ( SELECT sum(x.amount) FILTER (WHERE x.return_of IS NULL) AS gross,
            sum(x.discount) FILTER (WHERE x.return_of IS NULL) AS disc,
            sum(x.net_amount) AS net,
            sum(x.net_amount) FILTER (WHERE x.pay_method = 'cash'::text) AS cash,
            sum(x.net_amount) FILTER (WHERE x.pay_method = 'card'::text) AS card,
            sum(x.net_amount) FILTER (WHERE x.pay_method = 'credit'::text) AS credit,
            - sum(x.net_amount) FILTER (WHERE x.return_of IS NOT NULL) AS ret,
            - sum(x.net_amount) FILTER (WHERE x.return_of IS NOT NULL AND x.pay_method = 'cash'::text) AS ret_cash,
            count(DISTINCT COALESCE(x.order_no, - x.id)) FILTER (WHERE x.return_of IS NULL AND (x.kind <> 'offcut'::text OR x.amount > 0::numeric)) AS orders,
            count(*) FILTER (WHERE x.estimated) AS est
           FROM movements x
          WHERE x.shift_id = s.id AND x.status = 'active'::text AND NOT x.is_correction AND (x.kind = ANY (ARRAY['meat_sale'::text, 'sweets'::text, 'offcut'::text]))) m ON true
     LEFT JOIN LATERAL ( SELECT sum(y.amount) FILTER (WHERE y.kind = 'collection'::text AND y.pay_method = 'cash'::text) AS coll_cash,
            sum(y.amount) FILTER (WHERE y.kind = 'collection'::text AND y.pay_method = 'card'::text) AS coll_card,
            sum(y.amount) FILTER (WHERE y.kind = 'cash_in'::text) AS cash_in,
            sum(y.amount) FILTER (WHERE y.kind = 'expense'::text) AS expense,
            sum(y.amount) FILTER (WHERE y.kind = 'livestock'::text) AS livestock,
            sum(y.amount) FILTER (WHERE y.kind = 'allowance'::text) AS allowance,
            sum(y.amount) FILTER (WHERE y.kind = 'advance'::text) AS advance,
            sum(y.amount) FILTER (WHERE y.kind = 'withdrawal'::text) AS withdrawal
           FROM cash_entries y
          WHERE y.shift_id = s.id AND y.status = 'active'::text AND NOT y.is_correction) e ON true;

-- 12) تسجيل البيعة: سبب المفاصلة (اختياري)
drop function if exists public.record_sale(jsonb, text, bigint, numeric, text, smallint);
CREATE OR REPLACE FUNCTION public.record_sale(p_lines jsonb, p_pay_method text DEFAULT 'cash'::text, p_customer bigint DEFAULT NULL::bigint, p_paid numeric DEFAULT NULL::numeric, p_note text DEFAULT NULL::text, p_branch smallint DEFAULT NULL::smallint, p_disc_reason text DEFAULT NULL::text)
 RETURNS SETOF movements
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  e jsonb; v_n int; i int; v_branch smallint; v_cb smallint; v_src bigint;
  v_amts numeric[] := '{}'; v_amt numeric; v_tot numeric := 0; v_disc numeric := 0; v_left numeric;
  v_big int := 0; v_d numeric; v_order bigint; r movements; v_w numeric; v_left_kg numeric;
begin
  if not is_active_user() then raise exception 'الحساب غير مفعّل'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'الطلب فاضي';
  end if;
  v_n := jsonb_array_length(p_lines);
  if v_n > 40 then raise exception 'الطلب فيه أسطر كتير'; end if;
  if coalesce(p_pay_method, '') not in ('cash','card','credit') then raise exception 'طريقة الدفع غير صحيحة'; end if;
  if p_pay_method = 'credit' and p_customer is null then raise exception 'اختار العميل للبيع الآجل'; end if;
  if p_disc_reason is not null and p_disc_reason not in ('extra','rounding','price') then raise exception 'سبب المفاصلة غير صحيح'; end if;

  for i in 0..v_n - 1 loop
    e := p_lines -> i;
    v_src := nullif(e->>'source_offcut_id', '')::bigint;
    if v_src is not null then
      select branch_id into v_cb from movements where id = v_src and kind = 'offcut';
      if v_cb is null then raise exception 'الصنف مش في قايمة الخوارج'; end if;
    elsif nullif(e->>'carcass_id', '') is not null then
      select branch_id into v_cb from carcasses where carcasses.id = (e->>'carcass_id')::bigint;
      if v_cb is null then raise exception 'الذبيحة غير موجودة'; end if;
    else
      v_cb := case when is_manager() then p_branch else my_branch() end;
      if v_cb is null then raise exception 'اختار الملحمة'; end if;
    end if;
    if v_branch is null then v_branch := v_cb;
    elsif v_branch <> v_cb then raise exception 'كل أصناف الطلب لازم تكون من نفس الملحمة'; end if;
    v_w := (e->>'weight')::numeric;
    if v_w is null or v_w <= 0 then raise exception 'الوزن غير صحيح في السطر %', i + 1; end if;
    if coalesce(e->>'kind', '') not in ('meat_sale','sweets') then raise exception 'نوع السطر غير صحيح'; end if;
    if e->>'kind' = 'meat_sale' and e->>'unit_price' is null then raise exception 'اكتب سعر الكيلو'; end if;
    if coalesce((e->>'is_free')::boolean, false) then v_amt := 0;
    elsif e->>'unit_price' is not null then v_amt := round(v_w * (e->>'unit_price')::numeric, 2);
    else v_amt := coalesce((e->>'amount')::numeric, 0);
    end if;
    if v_amt < 0 then raise exception 'المبلغ غير صحيح'; end if;
    v_amts := v_amts || v_amt;
    v_tot := v_tot + v_amt;
    if v_big = 0 or v_amt > v_amts[v_big] then v_big := i + 1; end if;
  end loop;

  if p_paid is not null then
    if p_paid < 0 then raise exception 'المبلغ المدفوع غير صحيح'; end if;
    if p_paid > v_tot then raise exception 'المدفوع (%) أكبر من إجمالي الطلب (%)', p_paid, v_tot; end if;
    v_disc := round(v_tot - p_paid, 2);
  end if;
  v_left := v_disc;
  v_order := nextval('order_no_seq');

  for i in 1..v_n loop
    if v_disc = 0 or v_amts[i] = 0 or i = v_big then v_d := 0;
    else v_d := least(round(v_disc * v_amts[i] / v_tot, 2), v_amts[i]); end if;
    v_left := v_left - v_d;
    v_amts[i] := v_d;
  end loop;
  v_amts[v_big] := v_left;

  for i in 1..v_n loop
    e := p_lines -> (i - 1);
    v_src := nullif(e->>'source_offcut_id', '')::bigint;
    insert into movements (carcass_id, branch_id, kind, product_type_id, weight, unit_price, amount, is_free,
                           pay_method, customer_id, discount, order_no, estimated, note, source_offcut_id, discount_reason)
    values (case when v_src is null then nullif(e->>'carcass_id', '')::bigint end, v_branch,
            e->>'kind', (e->>'product_type_id')::int, (e->>'weight')::numeric,
            (e->>'unit_price')::numeric, coalesce((e->>'amount')::numeric, 0), coalesce((e->>'is_free')::boolean, false),
            p_pay_method, case when p_pay_method = 'credit' then p_customer end, v_amts[i], v_order,
            coalesce((e->>'estimated')::boolean, false),
            coalesce(nullif(btrim(e->>'note'), ''), nullif(btrim(p_note), '')), v_src,
            case when v_disc > 0 then p_disc_reason end)
    returning * into r;
    if v_src is not null then
      select o.weight - coalesce((select sum(x.weight) from movements x where x.source_offcut_id = o.id and x.status = 'active'), 0)
        into v_left_kg from movements o where o.id = v_src;
      if coalesce((e->>'offcut_done')::boolean, true) or (v_left_kg is not null and v_left_kg <= 0.0005
                                                          and (select weight from movements where id = v_src) > 0) then
        perform set_offcut_state(v_src, 'done');
      end if;
    end if;
    return next r;
  end loop;
end $function$;
grant execute on function public.record_sale(jsonb, text, bigint, numeric, text, smallint, text) to authenticated;

-- بيعة متأخرة لوردية مسلّمة: بتتحط قبل جرد التسليم، فالعجز اللي ظهر في الجرد بيتصلح لوحده
create or replace function public.add_late_sale(p_shift bigint, p_lines jsonb, p_pay_method text, p_customer bigint,
                                                p_paid numeric, p_note text, p_disc_reason text, p_reason text)
returns setof public.movements language plpgsql security definer set search_path = public as $$
declare s shifts; r movements;
begin
  s := place_in_shift(p_shift, p_reason);
  for r in select * from record_sale(p_lines, p_pay_method, p_customer, p_paid,
                                     concat_ws(' — ', nullif(btrim(p_note), ''), 'متأخرة: ' || btrim(p_reason)), s.branch_id, p_disc_reason) loop
    if r.branch_id <> s.branch_id then raise exception 'الذبيحة مش في ملحمة الوردية دي'; end if;
    return next r;
  end loop;
  perform set_config('app.place_shift', '', true); perform set_config('app.place_at', '', true);
  perform log_correction('late_sale', p_shift, s.branch_id, s.business_day, btrim(p_reason), p_lines);
end $$;
grant execute on function public.add_late_sale(bigint, jsonb, text, bigint, numeric, text, text, text) to authenticated;


-- 13) الحركة اللي بتتسجل من أداة التصحيح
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
  elsif new.kind <> 'sweets' then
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
    new.created_by := coalesce(auth.uid(), new.created_by);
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
    new.amount := round(new.weight * new.unit_price, 2);
  elsif new.kind = 'offcut' then
    -- الخوارج: بتطلع من العجل لقايمة الخوارج من غير فلوس
    new.is_free := true; new.amount := 0; new.unit_price := null;
  elsif new.kind = 'sweets' then
    if new.is_free then
      new.amount := 0; new.unit_price := null;
    elsif new.unit_price is not null then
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
    if c.id is null and exists (select 1 from product_types pt where pt.id = new.product_type_id and pt.in_carcass_weight) then
      raise exception 'الصنف ده جوه وزن العجل — اختار العجل اللي اتباع منه';
    end if;
  else
    new.in_weight := true;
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

-- 14) مسح بيانات التجربة يشمل الجداول الجديدة
CREATE OR REPLACE FUNCTION public.reset_trial_data(p_password text, p_confirm text, p_dry boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare v_hash text;
begin
  if not is_manager() then raise exception 'المسح للمدير بس'; end if;
  if coalesce((select value from app_settings where key = 'allow_reset'), 'false'::jsonb) <> 'true'::jsonb then
    raise exception 'مسح البيانات مقفول من الإعدادات';
  end if;
  if btrim(coalesce(p_confirm, '')) <> 'مسح' then raise exception 'اكتب كلمة "مسح" للتأكيد'; end if;
  select encrypted_password into v_hash from auth.users where id = auth.uid();
  if v_hash is null or coalesce(p_password, '') = '' or crypt(p_password, v_hash) <> v_hash then
    raise exception 'الباسورد غلط';
  end if;
  if coalesce(p_dry, false) then return; end if;   -- تأكيد بس (قبل تنزيل النسخة الاحتياطية)
  truncate table public.notifications, public.audit_log, public.transfers, public.shift_counts,
                 public.cash_entry_daftra, public.daftra_exports, public.cash_entries, public.movements,
                 public.carcass_costs, public.carcasses, public.shifts, public.customers,
                 public.day_approvals, public.day_reopens, public.corrections_log, public.exception_reviews
    restart identity cascade;
  perform setval('public.calf_code_seq', 1, false);
  perform setval('public.sheep_code_seq', 1, false);
  perform setval('public.order_no_seq', 1, false);
end $function$;

-- 15) الصلاحيات
revoke execute on function public.count_follow(bigint, timestamptz, numeric), public.log_correction(text, bigint, smallint, date, text, jsonb)
  from public, anon, authenticated;
grant execute on function
  public.approve_day(smallint, date, text, text), public.reopen_day(smallint, date, text), public.day_totals(smallint, date),
  public.correct_count(bigint, numeric, text), public.correct_shift_cash(bigint, numeric, numeric, numeric, text),
  public.undo_correction(bigint, text, text),
  public.correct_received_weight(bigint, numeric, text),
  public.add_late_entry(bigint, text, numeric, text, bigint, text, text),
  public.correct_locked_sale(bigint, jsonb, text), public.correct_locked_entry(bigint, jsonb, text),
  public.set_purchase_cost(bigint, numeric, text), public.add_late_sale(bigint, jsonb, text, bigint, numeric, text, text, text), public.is_day_locked(smallint, date), public.bday(timestamptz)
to authenticated;

notify pgrst, 'reload schema';

-- 16) الاستثناءات: كل اللي محتاج المدير يبص عليه في يوم وفرع
insert into public.app_settings (key, value) values ('carcass_alert_days', '7'::jsonb) on conflict (key) do nothing;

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
  -- إلغاءات
  return query
  select 'void:m' || m.id, 'void', 'warn', 'إلغاء ' || case m.kind when 'meat_sale' then 'بيع لحم' when 'sweets' then 'حلويات' when 'offcut' then 'خوارج' else m.kind end,
         coalesce(c.code || ' · ', '') || m.weight || ' كجم · ' || m.amount || ' · ' || coalesce(m.void_reason, ''),
         jsonb_build_object('movement_id', m.id, 'by', coalesce(m.updated_by, m.created_by)::text)
    from movements m left join carcasses c on c.id = m.carcass_id
   where m.branch_id = p_branch and m.business_day = p_day and m.status = 'void' and not m.is_correction;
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
                     when 'locked_entry' then 'تصحيح حركة درج يوم مقفول' else 'تراجع عن تصحيح' end,
         coalesce(l.reason, ''), jsonb_build_object('ref_id', l.ref_id, 'by', l.by_user::text)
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
