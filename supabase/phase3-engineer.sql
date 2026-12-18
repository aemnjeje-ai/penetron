-- ═══════════════════════════════════════════════════════════════════
-- حضور العمال — المرحلة 3: رابط المهندس المشرف + سجل تعديل المواقع
-- يعتمد على phase2-attendance.sql. كل ما هنا إضافة، وأوامر الحذف في آخر الملف.
--
-- المهندس يفتح eng/#e=TOKEN بلا دخول للمنظومة، ويستطيع فقط:
--   • رؤية المشاريع الجارية/التي لم تبدأ ومواقعها المحفوظة
--   • حفظ موقع مشروع من GPS موبايله (يُسجَّل في att_site_log باسمه)
--   • رؤية من سجّل في موقع ما في يوم ما (آخر 7 أيام)
--   • تسجيل قراره لكل عامل (يوم كامل / نصف / غياب) في att_checkins.eng_*
-- لا يستطيع الكتابة في كشف الأجور: الكشف يُكتب من المنظومة فقط عند «اعتماد المحدد»،
-- وقرار المهندس يظهر هناك جاهزاً ومحدداً.
-- ═══════════════════════════════════════════════════════════════════

create table if not exists public.att_engineers (
  id          uuid primary key default gen_random_uuid(),
  name        text not null unique,
  token_hash  text not null unique,
  device_id   text,
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);

create table if not exists public.att_site_log (
  id          bigserial primary key,
  project     text not null,
  lat         double precision not null,
  lng         double precision not null,
  radius_m    integer,
  accuracy_m  double precision,
  source      text not null check (source in ('eng-gps', 'office-gps', 'office-map', 'office-link', 'office-radius', 'office-delete')),
  by_name     text,
  prev_lat    double precision,
  prev_lng    double precision,
  at          timestamptz not null default now()
);
create index if not exists att_site_log_project on public.att_site_log (project, at desc);

alter table public.att_checkins add column if not exists eng_decision numeric check (eng_decision in (0, 0.5, 1));
alter table public.att_checkins add column if not exists eng_by text;
alter table public.att_checkins add column if not exists eng_at timestamptz;

alter table public.att_engineers enable row level security;
alter table public.att_site_log  enable row level security;

revoke all on public.att_engineers, public.att_site_log from anon;
grant select, insert, update, delete on public.att_engineers to authenticated;
grant select, insert on public.att_site_log to authenticated;
grant usage on sequence public.att_site_log_id_seq to authenticated;

drop policy if exists att_engineers_members on public.att_engineers;
create policy att_engineers_members on public.att_engineers
  for all to authenticated using (public.is_app_member()) with check (public.is_app_member());
drop policy if exists att_site_log_read on public.att_site_log;
create policy att_site_log_read on public.att_site_log
  for select to authenticated using (public.is_app_member());
drop policy if exists att_site_log_add on public.att_site_log;
create policy att_site_log_add on public.att_site_log
  for insert to authenticated with check (public.is_app_member());

-- ── داخلي: التحقق من رابط المهندس وربطه بأول موبايل (غير متاح للعموم) ──
create or replace function public.att_eng_auth(p_token text, p_device text)
returns public.att_engineers
language plpgsql security definer set search_path = public, extensions
as $$
declare e public.att_engineers;
begin
  if p_token is null or length(p_token) < 16 or p_device is null or length(p_device) < 8 or length(p_device) > 100 then
    return null;
  end if;
  select * into e from public.att_engineers
   where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex') and active;
  if not found then return null; end if;
  if e.device_id is null then
    update public.att_engineers set device_id = p_device where id = e.id;
    e.device_id := p_device;
  elsif e.device_id <> p_device then
    return null;
  end if;
  return e;
end $$;
revoke all on function public.att_eng_auth(text, text) from public, anon, authenticated;

-- ── داخلي: أسماء المشاريع الجارية والتي لم تبدأ من بيانات المنظومة ──
create or replace function public.att_open_projects()
returns setof text
language sql stable security definer set search_path = public
as $$
  select distinct trim(p->>'name')
    from public.workspace w, jsonb_array_elements(coalesce(w.data->'projects', '[]'::jsonb)) p
   where coalesce(trim(p->>'name'), '') <> ''
     and coalesce(p->>'status', '') !~ 'منجز'
$$;
revoke all on function public.att_open_projects() from public, anon, authenticated;

-- ── المهندس: من أنا + المشاريع ومواقعها ──
create or replace function public.att_eng_home(p_token text, p_device text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare e public.att_engineers;
begin
  e := public.att_eng_auth(p_token, p_device);
  if e.id is null then
    return jsonb_build_object('ok', false, 'msg', 'الرابط غير صالح، أو أُوقف، أو مربوط بموبايل آخر. تواصل مع الإدارة.');
  end if;
  return jsonb_build_object('ok', true, 'name', e.name,
    'today', to_char((now() at time zone 'Africa/Tripoli')::date, 'YYYY-MM-DD'),
    'projects', coalesce((
      select jsonb_agg(jsonb_build_object('name', n, 'lat', s.lat, 'lng', s.lng, 'radius', s.radius_m,
                                          'updated', to_char(s.updated_at at time zone 'Africa/Tripoli', 'YYYY-MM-DD'))
                       order by (s.project is null), n)
        from public.att_open_projects() n
        left join public.att_sites s on s.project = n and s.active), '[]'::jsonb));
end $$;

-- ── المهندس: حفظ موقع مشروع من GPS موبايله ──
create or replace function public.att_eng_save_site(
  p_token text, p_device text, p_project text,
  p_lat double precision, p_lng double precision, p_acc double precision
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare e public.att_engineers; old public.att_sites;
begin
  e := public.att_eng_auth(p_token, p_device);
  if e.id is null then return jsonb_build_object('ok', false, 'msg', 'الرابط غير صالح'); end if;
  if not exists (select 1 from public.att_open_projects() n where n = p_project) then
    return jsonb_build_object('ok', false, 'msg', 'المشروع غير موجود أو منجز');
  end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
    return jsonb_build_object('ok', false, 'msg', 'لم يصل الموقع');
  end if;
  if coalesce(p_acc, 9999) > 150 then
    return jsonb_build_object('ok', false, 'msg', 'دقة الموقع ضعيفة (أكثر من 150 م). انتظر قليلاً في مكان مكشوف وحاول مجدداً.');
  end if;
  select * into old from public.att_sites where project = p_project;
  insert into public.att_sites (project, lat, lng, radius_m, active, updated_at, updated_by)
  values (p_project, p_lat, p_lng, coalesce(old.radius_m, 200), true, now(), null)   -- updated_by = مستخدم المنظومة (uuid)؛ اسم المهندس في att_site_log
  on conflict (project) do update set lat = excluded.lat, lng = excluded.lng, active = true,
    updated_at = now(), updated_by = null;
  insert into public.att_site_log (project, lat, lng, radius_m, accuracy_m, source, by_name, prev_lat, prev_lng)
  values (p_project, p_lat, p_lng, coalesce(old.radius_m, 200), p_acc, 'eng-gps', 'م. ' || e.name, old.lat, old.lng);
  return jsonb_build_object('ok', true, 'radius', coalesce(old.radius_m, 200), 'moved',
    case when old.lat is null then null
         else round(6371000 * 2 * asin(sqrt(power(sin(radians(p_lat - old.lat) / 2), 2)
              + cos(radians(old.lat)) * cos(radians(p_lat)) * power(sin(radians(p_lng - old.lng) / 2), 2)))) end);
end $$;

-- ── المهندس: حضور يوم في مشروع ──
create or replace function public.att_eng_day(p_token text, p_device text, p_project text, p_day date)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare e public.att_engineers; v_today date := (now() at time zone 'Africa/Tripoli')::date;
begin
  e := public.att_eng_auth(p_token, p_device);
  if e.id is null then return jsonb_build_object('ok', false, 'msg', 'الرابط غير صالح'); end if;
  if p_day is null or p_day > v_today or p_day < v_today - 7 then
    return jsonb_build_object('ok', false, 'msg', 'يمكن مراجعة آخر 7 أيام فقط');
  end if;
  return jsonb_build_object('ok', true,
    'rows', coalesce((
      select jsonb_agg(r order by r->>'name') from (
        select jsonb_build_object(
          'name', c.worker_name,
          'in',  to_char(min(c.client_at) filter (where c.kind = 'in')  at time zone 'Africa/Tripoli', 'HH24:MI'),
          'out', to_char(max(c.client_at) filter (where c.kind = 'out') at time zone 'Africa/Tripoli', 'HH24:MI'),
          'outside', bool_or(not c.inside),
          'dist', max(c.distance_m),
          'offline', bool_or(c.offline),
          'acc', max(c.accuracy_m),
          'eng', max(c.eng_decision),
          'eng_by', max(c.eng_by),
          'final', bool_or(c.status <> 'new')) r
        from public.att_checkins c
        where c.day = p_day and c.project = p_project
        group by c.worker_name) x), '[]'::jsonb),
    'missing', coalesce((
      select jsonb_agg(w.name order by w.name) from public.att_workers w
       where w.active and not exists (select 1 from public.att_checkins c where c.day = p_day and c.worker_name = w.name)), '[]'::jsonb));
end $$;

-- ── المهندس: قراره لعامل في يوم ومشروع (لا يمس ما اعتمدته الإدارة) ──
create or replace function public.att_eng_decide(
  p_token text, p_device text, p_project text, p_day date, p_worker text, p_decision numeric
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare e public.att_engineers; v_n integer; v_today date := (now() at time zone 'Africa/Tripoli')::date;
begin
  e := public.att_eng_auth(p_token, p_device);
  if e.id is null then return jsonb_build_object('ok', false, 'msg', 'الرابط غير صالح'); end if;
  if p_decision is not null and p_decision not in (0, 0.5, 1) then
    return jsonb_build_object('ok', false, 'msg', 'قرار غير معروف');
  end if;
  if p_day is null or p_day > v_today or p_day < v_today - 7 then
    return jsonb_build_object('ok', false, 'msg', 'يمكن مراجعة آخر 7 أيام فقط');
  end if;
  if exists (select 1 from public.att_checkins where day = p_day and project = p_project and worker_name = p_worker and status <> 'new') then
    return jsonb_build_object('ok', false, 'msg', 'اعتمدته الإدارة في كشف الأجور، ولا يمكن تغييره من هنا');
  end if;
  update public.att_checkins
     set eng_decision = p_decision,
         eng_by = case when p_decision is null then null else e.name end,
         eng_at = case when p_decision is null then null else now() end
   where day = p_day and project = p_project and worker_name = p_worker and status = 'new';
  get diagnostics v_n = row_count;
  if v_n = 0 then return jsonb_build_object('ok', false, 'msg', 'لا توجد تسجيلات لهذا العامل في هذا اليوم'); end if;
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.att_eng_home(text, text) from public;
revoke all on function public.att_eng_save_site(text, text, text, double precision, double precision, double precision) from public;
revoke all on function public.att_eng_day(text, text, text, date) from public;
revoke all on function public.att_eng_decide(text, text, text, date, text, numeric) from public;
grant execute on function public.att_eng_home(text, text) to anon, authenticated;
grant execute on function public.att_eng_save_site(text, text, text, double precision, double precision, double precision) to anon, authenticated;
grant execute on function public.att_eng_day(text, text, text, date) to anon, authenticated;
grant execute on function public.att_eng_decide(text, text, text, date, text, numeric) to anon, authenticated;

-- ═══ للرجوع (حذف المرحلة 3 فقط، والمرحلة 2 تبقى كما هي) ═══
--   drop function if exists public.att_eng_decide(text, text, text, date, text, numeric);
--   drop function if exists public.att_eng_day(text, text, text, date);
--   drop function if exists public.att_eng_save_site(text, text, text, double precision, double precision, double precision);
--   drop function if exists public.att_eng_home(text, text);
--   drop function if exists public.att_open_projects();
--   drop function if exists public.att_eng_auth(text, text);
--   alter table public.att_checkins drop column if exists eng_decision, drop column if exists eng_by, drop column if exists eng_at;
--   drop table if exists public.att_site_log, public.att_engineers;
