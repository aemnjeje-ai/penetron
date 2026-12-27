-- ═══════════════════════════════════════════════════════════════
-- المرحلة 7: منع الحفظ بنسخة قديمة فوق بيانات السحابة
-- السبب: يوم 26 ديسمبر رفع جهاز نسخة 23 ديسمبر فوق كل شيء (17 قيداً، ترحيل أسابيع 63-65، تسويات الأجور).
-- هذا الملف لا يُشغَّل إلا بعد موافقة صاحب المنظومة. شغّله في Supabase ← SQL Editor بعد نشر إصدار 77 من index.html.
--
-- ماذا يفعل: قبل أي تحديث لصف workspace من حساب مستخدم (غير المستثنى)، يرفض الحفظ إذا:
--   1) نزل رقم آخر قيد (journalCounter)، أو
--   2) نقص عدد القيود في الدفتر، أو
--   3) أسبوع أجور كان «منقولاً للمحاسبة» صار غير منقول أو حُذف، أو
--   4) نقص عدد العمال الذين «استلموا» أجرهم في أسبوع، أو
--   5) راتب كان مدفوعاً (حالته ليست «معلق») رجع «معلق» أو حُذف.
-- الحساب المستثنى (صاحب المنظومة) يحفظ كالمعتاد. والكتابة من SQL Editor أو الاسترجاع (بلا مستخدم مسجّل) لا تُفحص.
-- عند الرفض يرجع الخطأ برسالة تبدأ بـ PENETRON_GUARD، وإصدار 77 من التطبيق يوقف المزامنة ويعرض نافذة التعارض.
--
-- ما قد يمنعه وهو صحيح (لغير المستثنى فقط): حذف قيد أو دفعة أو سلفة أو صرف مواد يحذف قيده، إلغاء نقل أسبوع،
-- إزالة علامة «استلم» عن عامل، وإعادة نقل أسبوع بعدد عمال أقل. هذه تبقى ممكنة من حساب صاحب المنظومة.
-- ═══════════════════════════════════════════════════════════════

-- 1) من يُستثنى من الفحص
create table if not exists public.workspace_guard_exempt (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  note       text,
  created_at timestamptz not null default now()
);
alter table public.workspace_guard_exempt enable row level security;
revoke all on public.workspace_guard_exempt from anon, authenticated;
-- لا سياسات: لا يقرؤه ولا يعدّله أحد من التطبيق. الدالة أدناه تقرؤه لأنها security definer.

insert into public.workspace_guard_exempt (user_id, note)
select id, email from auth.users where email = 'ayman@penetron.local'
on conflict (user_id) do nothing;

-- 2) الفحص
create or replace function public.workspace_guard_stale_save() returns trigger
  language plpgsql security definer set search_path = public
as $$
declare
  v_uid     uuid := auth.uid();
  v_old_ctr numeric;
  v_new_ctr numeric;
  v_old_n   int;
  v_new_n   int;
  v_bad     text;
  v_hint    text := 'نسخة هذا الجهاز غالباً أقدم من السحابة. حمّل نسخة السحابة أو ادمج، أو اطلب التعديل من صاحب المنظومة.';
begin
  if v_uid is null then return new; end if;                                   -- SQL Editor / restore / service role
  if exists (select 1 from public.workspace_guard_exempt where user_id = v_uid) then return new; end if;

  -- 1) رقم آخر قيد لا ينزل
  v_old_ctr := case when jsonb_typeof(old.data->'journalCounter') = 'number' then (old.data->>'journalCounter')::numeric else 0 end;
  v_new_ctr := case when jsonb_typeof(new.data->'journalCounter') = 'number' then (new.data->>'journalCounter')::numeric else 0 end;
  if v_new_ctr < v_old_ctr then
    raise exception using errcode = 'P0001', hint = v_hint,
      message = format('PENETRON_GUARD: رقم آخر قيد ينزل من %s إلى %s', v_old_ctr, v_new_ctr);
  end if;

  -- 2) عدد القيود لا ينقص (القيود الدولارية المولّدة تلقائياً supUsdAuto لا تُحسب لأنها تُبنى من جديد)
  select count(*) into v_old_n from jsonb_array_elements(case when jsonb_typeof(old.data->'journal') = 'array' then old.data->'journal' else '[]'::jsonb end) e where not (e ? 'supUsdAuto');
  select count(*) into v_new_n from jsonb_array_elements(case when jsonb_typeof(new.data->'journal') = 'array' then new.data->'journal' else '[]'::jsonb end) e where not (e ? 'supUsdAuto');
  if v_new_n < v_old_n then
    raise exception using errcode = 'P0001', hint = v_hint,
      message = format('PENETRON_GUARD: الحفظ يحذف %s قيداً من الدفتر (%s ← %s)', v_old_n - v_new_n, v_old_n, v_new_n);
  end if;

  -- 3) أسبوع منقول للمحاسبة لا يرجع غير منقول ولا يُحذف
  select string_agg(coalesce(o->>'label', o->>'id'), '، ') into v_bad
  from jsonb_array_elements(case when jsonb_typeof(old.data->'weeks') = 'array' then old.data->'weeks' else '[]'::jsonb end) o
  where o->'transferred' = 'true'::jsonb
    and not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(new.data->'weeks') = 'array' then new.data->'weeks' else '[]'::jsonb end) n
                    where n->'id' = o->'id' and n->'transferred' = 'true'::jsonb);
  if v_bad is not null then
    raise exception using errcode = 'P0001', hint = v_hint,
      message = format('PENETRON_GUARD: الحفظ يلغي نقل أسابيع للمحاسبة: %s', v_bad);
  end if;

  -- 4) عدد العمال الذين «استلموا» في أسبوع لا ينقص (بالعدد لا بالاسم، حتى لا يُمنع تعديل اسم عامل)
  select string_agg(coalesce(o->>'label', o->>'id'), '، ') into v_bad
  from jsonb_array_elements(case when jsonb_typeof(old.data->'weeks') = 'array' then old.data->'weeks' else '[]'::jsonb end) o
  where (select count(*) from jsonb_array_elements(case when jsonb_typeof(o->'workers') = 'array' then o->'workers' else '[]'::jsonb end) ow
         where ow->'paid' = 'true'::jsonb)
      > coalesce((select count(*)
                  from jsonb_array_elements(case when jsonb_typeof(new.data->'weeks') = 'array' then new.data->'weeks' else '[]'::jsonb end) n,
                       jsonb_array_elements(case when jsonb_typeof(n->'workers') = 'array' then n->'workers' else '[]'::jsonb end) nw
                  where n->'id' = o->'id' and nw->'paid' = 'true'::jsonb), 0);
  if v_bad is not null then
    raise exception using errcode = 'P0001', hint = v_hint,
      message = format('PENETRON_GUARD: الحفظ يلغي تسوية أجور عمال في: %s', v_bad);
  end if;

  -- 5) راتب مدفوع لا يرجع «معلق» ولا يُحذف
  select count(*) into v_old_n
  from jsonb_array_elements(case when jsonb_typeof(old.data->'salaryPayments') = 'array' then old.data->'salaryPayments' else '[]'::jsonb end) o
  where coalesce(o->>'status', '') not in ('', 'معلق')
    and not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(new.data->'salaryPayments') = 'array' then new.data->'salaryPayments' else '[]'::jsonb end) n
                    where n->'id' = o->'id' and coalesce(n->>'status', '') not in ('', 'معلق'));
  if v_old_n > 0 then
    raise exception using errcode = 'P0001', hint = v_hint,
      message = format('PENETRON_GUARD: الحفظ يعيد %s راتباً مدفوعاً إلى «معلق»', v_old_n);
  end if;

  return new;
end $$;
revoke all on function public.workspace_guard_stale_save() from public, anon, authenticated;

drop trigger if exists workspace_guard_stale_save on public.workspace;
create trigger workspace_guard_stale_save
  before update on public.workspace
  for each row when (old.data is distinct from new.data)
  execute function public.workspace_guard_stale_save();

-- 3) تحقق: يجب أن يظهر حساب واحد مستثنى، والمشغّل مفعّل
select e.note as exempt_account from public.workspace_guard_exempt e;
select tgname, tgenabled from pg_trigger where tgrelid = 'public.workspace'::regclass and tgname = 'workspace_guard_stale_save';

-- ═══════════════════════════════════════════════════════════════
-- إيقاف مؤقت (إن منع عملاً صحيحاً):  alter table public.workspace disable trigger workspace_guard_stale_save;
-- إعادة التشغيل:                      alter table public.workspace enable trigger workspace_guard_stale_save;
-- استثناء حساب آخر:  insert into public.workspace_guard_exempt (user_id, note) select id, email from auth.users where email = '...';
-- تراجع كامل:
--   drop trigger if exists workspace_guard_stale_save on public.workspace;
--   drop function if exists public.workspace_guard_stale_save();
--   drop table if exists public.workspace_guard_exempt;
-- ═══════════════════════════════════════════════════════════════
