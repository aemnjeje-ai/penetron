-- ═══════════════════════════════════════════════════════════════
-- المرحلة 2: تسجيل حضور العمال من هواتفهم (GPS)
-- مبدأ الأمان: صفحة العامل لا تقرأ ولا تكتب أي جدول مباشرة.
-- كل ما تستطيعه هو استدعاء دالتين (att_checkin, att_my_week) تتحققان من رابط العامل وموبايله.
-- الجداول نفسها مقفلة على أعضاء المنظومة (is_app_member) فقط، ولا صلاحية للمجهول عليها.
-- جدول workspace وسياسات المرحلة 1 لا تُلمس.
-- ═══════════════════════════════════════════════════════════════

-- 1) مواقع المشاريع (يحفظها المهندس من الموقع)
create table if not exists public.att_sites (
  project    text primary key,
  lat        double precision not null check (lat between -90 and 90),
  lng        double precision not null check (lng between -180 and 180),
  radius_m   integer not null default 200 check (radius_m between 30 and 3000),
  active     boolean not null default true,
  updated_at timestamptz not null default now(),
  updated_by uuid default auth.uid()
);

-- 2) العمال وروابطهم (يُحفظ هاش الرابط فقط، لا الرابط نفسه)
create table if not exists public.att_workers (
  id         uuid primary key default gen_random_uuid(),
  name       text not null unique,
  token_hash text not null unique,
  device_id  text,                       -- يُربط بأول موبايل يفتح الرابط
  active     boolean not null default true,
  created_at timestamptz not null default now()
);

-- 3) التسجيلات
create table if not exists public.att_checkins (
  id          bigserial primary key,
  worker_id   uuid not null references public.att_workers (id) on delete cascade,
  worker_name text not null,
  kind        text not null check (kind in ('in', 'out')),
  at          timestamptz not null default now(),   -- وقت وصول التسجيل للسيرفر
  client_at   timestamptz not null,                 -- وقت الضغط في الموبايل (مهم عند انقطاع النت)
  offline     boolean not null default false,       -- أُرسل لاحقاً بعد انقطاع النت
  day         date not null,                        -- اليوم بتوقيت ليبيا
  lat         double precision,
  lng         double precision,
  accuracy_m  double precision,
  project     text,                                 -- أقرب موقع مشروع
  distance_m  integer,
  inside      boolean not null default false,       -- داخل دائرة الموقع؟
  status      text not null default 'new' check (status in ('new', 'approved', 'rejected')),
  reviewed_by uuid,
  reviewed_at timestamptz
);
create index if not exists att_checkins_day_idx on public.att_checkins (day);
create index if not exists att_checkins_worker_day_idx on public.att_checkins (worker_id, day);

-- 4) الصلاحيات: لا شيء للمجهول. أعضاء المنظومة فقط عبر RLS.
alter table public.att_sites    enable row level security;
alter table public.att_workers  enable row level security;
alter table public.att_checkins enable row level security;
revoke all on public.att_sites, public.att_workers, public.att_checkins from anon;
revoke all on public.att_sites, public.att_workers, public.att_checkins from authenticated;
grant select, insert, update, delete on public.att_sites   to authenticated;
grant select, insert, update, delete on public.att_workers to authenticated;
grant select, update                 on public.att_checkins to authenticated;
revoke all on sequence public.att_checkins_id_seq from anon, authenticated;

drop policy if exists att_sites_members    on public.att_sites;
drop policy if exists att_workers_members  on public.att_workers;
drop policy if exists att_checkins_read    on public.att_checkins;
drop policy if exists att_checkins_review  on public.att_checkins;
create policy att_sites_members   on public.att_sites   for all    to authenticated using (public.is_app_member()) with check (public.is_app_member());
create policy att_workers_members on public.att_workers for all    to authenticated using (public.is_app_member()) with check (public.is_app_member());
create policy att_checkins_read   on public.att_checkins for select to authenticated using (public.is_app_member());
create policy att_checkins_review on public.att_checkins for update to authenticated using (public.is_app_member()) with check (public.is_app_member());
-- لا insert ولا delete للتسجيلات من التطبيق: تُنشأ فقط عبر att_checkin.

-- 5) دالة التسجيل (الشيء الوحيد المتاح لصفحة العامل)
create or replace function public.att_checkin(
  p_token text, p_device text, p_kind text,
  p_lat double precision, p_lng double precision, p_acc double precision,
  p_client_at timestamptz
) returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare
  w public.att_workers;
  s record;
  v_client timestamptz;
  v_offline boolean := false;
  v_day date;
  v_dist integer;
  v_inside boolean := false;
  v_n integer;
  v_prev public.att_checkins;
  v_proj text;
begin
  if p_token is null or length(p_token) < 16 or p_device is null or length(p_device) < 8 or length(p_device) > 100 then
    return jsonb_build_object('ok', false, 'msg', 'رابط غير صالح');
  end if;
  select * into w from public.att_workers
   where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex') and active;
  if not found then
    return jsonb_build_object('ok', false, 'msg', 'الرابط غير صالح أو أُوقف. تواصل مع المهندس.');
  end if;
  if w.device_id is null then
    update public.att_workers set device_id = p_device where id = w.id;
  elsif w.device_id <> p_device then
    return jsonb_build_object('ok', false, 'msg', 'هذا الرابط مربوط بموبايل آخر. تواصل مع المهندس.');
  end if;
  if p_kind not in ('in', 'out') then
    return jsonb_build_object('ok', false, 'msg', 'نوع تسجيل غير معروف');
  end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
    return jsonb_build_object('ok', false, 'msg', 'لم يصل الموقع. شغّل الـ GPS وحاول مرة أخرى.');
  end if;

  -- وقت الموبايل يُقبل فقط إن كان معقولاً (حتى 3 أيام للخلف عند انقطاع النت، ولا مستقبل)
  v_client := coalesce(p_client_at, now());
  if v_client > now() + interval '5 minutes' or v_client < now() - interval '3 days' then
    v_client := now();
  end if;
  v_offline := (now() - v_client) > interval '10 minutes';
  v_day := (v_client at time zone 'Africa/Tripoli')::date;

  -- حد أقصى 20 تسجيلاً للعامل في اليوم
  select count(*) into v_n from public.att_checkins where worker_id = w.id and day = v_day;
  if v_n >= 20 then
    return jsonb_build_object('ok', false, 'msg', 'تجاوزت عدد المحاولات لليوم');
  end if;

  -- وصول مكرر في نفس اليوم: لا نسجّل مرتين
  if p_kind = 'in' then
    select * into v_prev from public.att_checkins where worker_id = w.id and day = v_day and kind = 'in' order by client_at limit 1;
    if found then
      return jsonb_build_object('ok', true, 'dup', true, 'name', w.name, 'project', v_prev.project,
        'msg', 'وصولك مسجّل اليوم الساعة ' || to_char(v_prev.client_at at time zone 'Africa/Tripoli', 'HH24:MI'));
    end if;
  end if;

  -- أقرب موقع مشروع (معادلة هافرساين بالأمتار)
  select st.project, st.radius_m,
         round(2 * 6371000 * asin(sqrt(
           power(sin(radians(p_lat - st.lat) / 2), 2) +
           cos(radians(st.lat)) * cos(radians(p_lat)) * power(sin(radians(p_lng - st.lng) / 2), 2))))::integer as d
    into s
    from public.att_sites st where st.active
   order by d limit 1;
  if found then
    v_proj := s.project;
    v_dist := s.d;
    v_inside := s.d <= s.radius_m;
  end if;

  insert into public.att_checkins (worker_id, worker_name, kind, client_at, offline, day, lat, lng, accuracy_m, project, distance_m, inside)
  values (w.id, w.name, p_kind, v_client, v_offline, v_day, p_lat, p_lng, p_acc, v_proj, v_dist, v_inside);

  return jsonb_build_object('ok', true, 'name', w.name, 'kind', p_kind, 'project', v_proj, 'distance', v_dist,
    'inside', v_inside, 'offline', v_offline, 'time', to_char(v_client at time zone 'Africa/Tripoli', 'HH24:MI'));
end $$;

-- 6) أيام العامل هذا الأسبوع (يرى بياناته هو فقط)
create or replace function public.att_my_week(p_token text, p_device text) returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare w public.att_workers;
begin
  select * into w from public.att_workers
   where token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex') and active;
  if not found or (w.device_id is not null and w.device_id <> p_device) then
    return jsonb_build_object('ok', false);
  end if;
  return jsonb_build_object('ok', true, 'name', w.name, 'days', coalesce((
    select jsonb_agg(x order by x->>'day' desc) from (
      select jsonb_build_object('day', day, 'project', project,
               'in',  to_char(min(client_at) filter (where kind = 'in')  at time zone 'Africa/Tripoli', 'HH24:MI'),
               'out', to_char(max(client_at) filter (where kind = 'out') at time zone 'Africa/Tripoli', 'HH24:MI'),
               'status', max(status)) as x
        from public.att_checkins
       where worker_id = w.id and day > (now() at time zone 'Africa/Tripoli')::date - 8
       group by day, project) t), '[]'::jsonb));
end $$;

revoke all on function public.att_checkin(text, text, text, double precision, double precision, double precision, timestamptz) from public;
revoke all on function public.att_my_week(text, text) from public;
grant execute on function public.att_checkin(text, text, text, double precision, double precision, double precision, timestamptz) to anon, authenticated;
grant execute on function public.att_my_week(text, text) to anon, authenticated;

-- تحقق: يجب أن تظهر rowsecurity = true للجداول الثلاثة
select relname, relrowsecurity from pg_class
 where relname in ('att_sites', 'att_workers', 'att_checkins') and relnamespace = 'public'::regnamespace;

-- ═══════════════════════════════════════════════════════════════
-- تراجع كامل (يحذف ميزة الحضور فقط، ولا يمس workspace):
--   drop function if exists public.att_checkin(text, text, text, double precision, double precision, double precision, timestamptz);
--   drop function if exists public.att_my_week(text, text);
--   drop table if exists public.att_checkins, public.att_workers, public.att_sites;
-- ═══════════════════════════════════════════════════════════════
