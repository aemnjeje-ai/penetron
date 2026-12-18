-- ═══════════════════════════════════════════════════════════════════
-- حضور العمال — المرحلة 4: المواقع المتجاورة/المتداخلة (مثل هنقر 1 وهنقر 2)
-- يعتمد على phase2 و phase3. إضافة فقط، وأوامر الرجوع في آخر الملف.
--
-- المبدأ: الـ GPS يثبت أن العامل حضر للموقع، أما «على أي مشروع» فقرار المهندس.
--   • att_checkins.candidates : كل المشاريع التي وقع العامل داخل دائرتها (إن كانت أكثر من واحد)
--   • att_checkins.project    : المقترح — مشروع وصوله اليوم، ثم آخر مشروع حُسب عليه، ثم الأقرب
--   • att_checkins.eng_project: تغيير المهندس للمشروع (يغلب المقترح)
-- ═══════════════════════════════════════════════════════════════════

alter table public.att_checkins add column if not exists candidates text[];
alter table public.att_checkins add column if not exists eng_project text;

create or replace function public.att_checkin(p_token text, p_device text, p_kind text, p_lat double precision, p_lng double precision, p_acc double precision, p_client_at timestamp with time zone)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public', 'extensions'
as $function$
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
  v_cands text[];
  v_pick text;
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
  v_client := coalesce(p_client_at, now());
  if v_client > now() + interval '5 minutes' or v_client < now() - interval '3 days' then
    v_client := now();
  end if;
  v_offline := (now() - v_client) > interval '10 minutes';
  v_day := (v_client at time zone 'Africa/Tripoli')::date;
  select count(*) into v_n from public.att_checkins where worker_id = w.id and day = v_day;
  if v_n >= 20 then
    return jsonb_build_object('ok', false, 'msg', 'تجاوزت عدد المحاولات لليوم');
  end if;
  if p_kind = 'in' then
    select * into v_prev from public.att_checkins where worker_id = w.id and day = v_day and kind = 'in' order by client_at limit 1;
    if found then
      return jsonb_build_object('ok', true, 'dup', true, 'name', w.name, 'project', coalesce(v_prev.eng_project, v_prev.project),
        'msg', 'وصولك مسجّل اليوم الساعة ' || to_char(v_prev.client_at at time zone 'Africa/Tripoli', 'HH24:MI'));
    end if;
  end if;

  -- الأقرب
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

  -- كل المشاريع التي يقع العامل داخل دائرتها
  select array_agg(x.project order by x.d) into v_cands from (
    select st.project,
           2 * 6371000 * asin(sqrt(power(sin(radians(p_lat - st.lat) / 2), 2) +
             cos(radians(st.lat)) * cos(radians(p_lat)) * power(sin(radians(p_lng - st.lng) / 2), 2))) as d,
           st.radius_m
      from public.att_sites st where st.active) x
   where x.d <= x.radius_m;

  if coalesce(array_length(v_cands, 1), 0) > 1 then
    -- 1) مشروع وصوله اليوم  2) آخر مشروع حُسب عليه قبل اليوم  3) الأقرب
    select coalesce(c.eng_project, c.project) into v_pick from public.att_checkins c
     where c.worker_id = w.id and c.day = v_day and coalesce(c.eng_project, c.project) = any(v_cands)
     order by c.client_at limit 1;
    if v_pick is null then
      select coalesce(c.eng_project, c.project) into v_pick from public.att_checkins c
       where c.worker_id = w.id and c.day < v_day and coalesce(c.eng_project, c.project) = any(v_cands)
       order by c.day desc, c.client_at desc limit 1;
    end if;
    if v_pick is not null then
      v_proj := v_pick;
      select round(2 * 6371000 * asin(sqrt(power(sin(radians(p_lat - st.lat) / 2), 2) +
               cos(radians(st.lat)) * cos(radians(p_lat)) * power(sin(radians(p_lng - st.lng) / 2), 2))))::integer
        into v_dist from public.att_sites st where st.project = v_pick;
    end if;
  else
    v_cands := null;
  end if;

  insert into public.att_checkins (worker_id, worker_name, kind, client_at, offline, day, lat, lng, accuracy_m, project, distance_m, inside, candidates)
  values (w.id, w.name, p_kind, v_client, v_offline, v_day, p_lat, p_lng, p_acc, v_proj, v_dist, v_inside, v_cands);
  return jsonb_build_object('ok', true, 'name', w.name, 'kind', p_kind, 'project', v_proj, 'distance', v_dist,
    'inside', v_inside, 'offline', v_offline, 'shared', v_cands is not null,
    'time', to_char(v_client at time zone 'Africa/Tripoli', 'HH24:MI'));
end $function$;

-- ── المهندس: حضور يوم في مشروع (يشمل من سُجّل في موقع مشترك مع هذا المشروع) ──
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
          'final', bool_or(c.status <> 'new'),
          'project', coalesce(max(c.eng_project), (array_agg(c.project order by c.client_at))[1]),
          'eng_project', max(c.eng_project),
          'candidates', (select jsonb_agg(distinct u) from public.att_checkins c3, unnest(c3.candidates) u
                          where c3.day = p_day and c3.worker_name = c.worker_name)) r
        from public.att_checkins c
        where c.day = p_day
          and c.worker_name in (select c2.worker_name from public.att_checkins c2
                                 where c2.day = p_day and (coalesce(c2.eng_project, c2.project) = p_project or p_project = any(c2.candidates)))
        group by c.worker_name) x), '[]'::jsonb),
    'missing', coalesce((
      select jsonb_agg(w.name order by w.name) from public.att_workers w
       where w.active and not exists (select 1 from public.att_checkins c where c.day = p_day and c.worker_name = w.name)), '[]'::jsonb));
end $$;

-- ── المهندس: قراره لعامل في يوم (كل تسجيلات العامل في ذلك اليوم) ──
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
  if exists (select 1 from public.att_checkins where day = p_day and worker_name = p_worker and status <> 'new') then
    return jsonb_build_object('ok', false, 'msg', 'اعتمدته الإدارة في كشف الأجور، ولا يمكن تغييره من هنا');
  end if;
  update public.att_checkins
     set eng_decision = p_decision,
         eng_by = case when p_decision is null then null else e.name end,
         eng_at = case when p_decision is null then null else now() end
   where day = p_day and worker_name = p_worker and status = 'new';
  get diagnostics v_n = row_count;
  if v_n = 0 then return jsonb_build_object('ok', false, 'msg', 'لا توجد تسجيلات لهذا العامل في هذا اليوم'); end if;
  return jsonb_build_object('ok', true);
end $$;

-- ── المهندس: تغيير المشروع الذي يُحسب عليه العامل في يوم ──
create or replace function public.att_eng_set_project(
  p_token text, p_device text, p_day date, p_worker text, p_project text
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare e public.att_engineers; v_n integer; v_today date := (now() at time zone 'Africa/Tripoli')::date;
begin
  e := public.att_eng_auth(p_token, p_device);
  if e.id is null then return jsonb_build_object('ok', false, 'msg', 'الرابط غير صالح'); end if;
  if p_day is null or p_day > v_today or p_day < v_today - 7 then
    return jsonb_build_object('ok', false, 'msg', 'يمكن مراجعة آخر 7 أيام فقط');
  end if;
  if not exists (select 1 from public.att_open_projects() n where n = p_project) then
    return jsonb_build_object('ok', false, 'msg', 'المشروع غير موجود أو منجز');
  end if;
  if exists (select 1 from public.att_checkins where day = p_day and worker_name = p_worker and status <> 'new') then
    return jsonb_build_object('ok', false, 'msg', 'اعتمدته الإدارة في كشف الأجور، ولا يمكن تغييره من هنا');
  end if;
  update public.att_checkins
     set eng_project = p_project, eng_by = coalesce(eng_by, e.name), eng_at = now()
   where day = p_day and worker_name = p_worker and status = 'new';
  get diagnostics v_n = row_count;
  if v_n = 0 then return jsonb_build_object('ok', false, 'msg', 'لا توجد تسجيلات لهذا العامل في هذا اليوم'); end if;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.att_eng_set_project(text, text, date, text, text) from public;
grant execute on function public.att_eng_set_project(text, text, date, text, text) to anon, authenticated;

-- ═══ للرجوع ═══
--   1) أعد إنشاء att_checkin و att_eng_day و att_eng_decide من phase2-attendance.sql و phase3-engineer.sql
--   2) drop function if exists public.att_eng_set_project(text, text, date, text, text);
--   3) alter table public.att_checkins drop column if exists candidates, drop column if exists eng_project;
