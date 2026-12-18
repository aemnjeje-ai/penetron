-- ═══════════════════════════════════════════════════════════════════
-- حضور — المرحلة 5: موظف بجهاز ثابت (مثل خالد في صالة العرض)
-- يعتمد على phase2 و phase4. إضافة فقط، وأوامر الرجوع في آخر الملف.
--
-- att_workers.fixed_place: إن وُضع، يُقبل تسجيل هذا الموظف بلا GPS، ويُحسب على هذا المكان.
-- الدليل على المكان هو الجهاز نفسه: الرابط يُربط بأول متصفح يفتحه (كمبيوتر الصالة)،
-- وأي جهاز آخر يُرفض. att_checkins.fixed يميّز هذه التسجيلات.
-- ═══════════════════════════════════════════════════════════════════

alter table public.att_workers  add column if not exists fixed_place text;
alter table public.att_checkins add column if not exists fixed boolean not null default false;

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
    return jsonb_build_object('ok', false, 'msg', 'هذا الرابط مربوط بجهاز آخر. تواصل مع المهندس.');
  end if;
  if p_kind not in ('in', 'out') then
    return jsonb_build_object('ok', false, 'msg', 'نوع تسجيل غير معروف');
  end if;
  -- جهاز ثابت (كمبيوتر الصالة): الجهاز المربوط هو دليل المكان، والـ GPS غير مطلوب
  if w.fixed_place is null and (p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180) then
    return jsonb_build_object('ok', false, 'msg', 'لم يصل الموقع. شغّل الـ GPS وحاول مرة أخرى.');
  end if;
  if p_lat is not null and (p_lat not between -90 and 90 or p_lng not between -180 and 180) then
    p_lat := null; p_lng := null;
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

  if w.fixed_place is not null then
    insert into public.att_checkins (worker_id, worker_name, kind, client_at, offline, day, lat, lng, accuracy_m, project, distance_m, inside, fixed)
    values (w.id, w.name, p_kind, v_client, v_offline, v_day, p_lat, p_lng, p_acc, w.fixed_place, null, true, true);
    return jsonb_build_object('ok', true, 'name', w.name, 'kind', p_kind, 'project', w.fixed_place, 'inside', true, 'fixed', true,
      'offline', v_offline, 'time', to_char(v_client at time zone 'Africa/Tripoli', 'HH24:MI'));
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

create or replace function public.att_my_week(p_token text, p_device text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public', 'extensions'
as $function$
declare w public.att_workers;
begin
  select * into w from public.att_workers
   where token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex') and active;
  if not found or (w.device_id is not null and w.device_id <> p_device) then
    return jsonb_build_object('ok', false);
  end if;
  return jsonb_build_object('ok', true, 'name', w.name, 'fixed', w.fixed_place, 'days', coalesce((
    select jsonb_agg(x order by x->>'day' desc) from (
      select jsonb_build_object('day', day, 'project', coalesce(eng_project, project),
               'in',  to_char(min(client_at) filter (where kind = 'in')  at time zone 'Africa/Tripoli', 'HH24:MI'),
               'out', to_char(max(client_at) filter (where kind = 'out') at time zone 'Africa/Tripoli', 'HH24:MI'),
               'status', max(status)) as x
        from public.att_checkins
       where worker_id = w.id and day > (now() at time zone 'Africa/Tripoli')::date - 8
       group by day, coalesce(eng_project, project)) t), '[]'::jsonb));
end $function$;

-- ═══ للرجوع ═══
--   1) أعد إنشاء att_checkin من phase4-shared-sites.sql و att_my_week من phase2-attendance.sql
--   2) alter table public.att_checkins drop column if exists fixed;
--      alter table public.att_workers  drop column if exists fixed_place;

-- ═══ 61-ب: آخر فتح للرابط (att_workers.seen_at) ═══
-- att_my_week يسجّل وقت الفتح ولا يربط الجهاز؛ الربط يبقى عند أول تسجيل حضور.
alter table public.att_workers add column if not exists seen_at timestamptz;
-- (نسخة att_my_week المطبّقة = النسخة أعلاه + السطر التالي قبل return:)
--   update public.att_workers set seen_at = now() where id = w.id;
-- للرجوع: alter table public.att_workers drop column if exists seen_at;  ثم أعد att_my_week أعلاه.
