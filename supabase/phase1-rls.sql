-- ═══════════════════════════════════════════════════════════════
-- المرحلة 1: إغلاق الوصول المجهول لجدول workspace
-- شغّل هذا الملف في Supabase ← SQL Editor، في نفس الساعة التي تنشر فيها index.html الجديد.
-- قبل التشغيل: (1) نسخة احتياطية من صف workspace، (2) أوقف Allow new users to sign up،
--              (3) أنشئ حسابات الموظفين في Authentication ← Users (Auto Confirm).
-- ═══════════════════════════════════════════════════════════════

-- 1) من يُسمح له بالدخول للبيانات: حساب Supabase مسجّل هنا فقط
create table if not exists public.app_members (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  note       text,
  created_at timestamptz not null default now()
);
alter table public.app_members enable row level security;
revoke all on public.app_members from anon, authenticated;
grant select on public.app_members to authenticated;
drop policy if exists members_read_self on public.app_members;
create policy members_read_self on public.app_members
  for select to authenticated using (user_id = (select auth.uid()));

-- دالة مساعدة (security definer حتى لا تتوقف على سياسات app_members نفسها)
create or replace function public.is_app_member() returns boolean
  language sql stable security definer set search_path = public
as $$ select exists (select 1 from public.app_members where user_id = auth.uid()) $$;
revoke all on function public.is_app_member() from public, anon;
grant execute on function public.is_app_member() to authenticated;

-- 2) أضف كل حسابات Supabase الموجودة حالياً كأعضاء.
--    بما أن التسجيل المفتوح موقوف، كل الحسابات أنشأها المدير بنفسه. راجع القائمة قبل التشغيل:
--    select id, email, created_at from auth.users order by created_at;
insert into public.app_members (user_id, note)
select id, email from auth.users
on conflict (user_id) do nothing;

-- 3) جدول workspace: لا شيء للمجهول، والقراءة والكتابة للأعضاء فقط
alter table public.workspace enable row level security;
revoke all on public.workspace from anon;
revoke delete, truncate on public.workspace from authenticated;
grant select, insert, update on public.workspace to authenticated;

drop policy if exists ws_read   on public.workspace;
drop policy if exists ws_insert on public.workspace;
drop policy if exists ws_update on public.workspace;
create policy ws_read   on public.workspace for select to authenticated using (public.is_app_member());
create policy ws_insert on public.workspace for insert to authenticated with check (public.is_app_member() and id = 1);
create policy ws_update on public.workspace for update to authenticated
  using (public.is_app_member()) with check (public.is_app_member() and id = 1);
-- لا سياسة delete: لا أحد يحذف الصف من التطبيق.

-- 4) تحقق سريع: يجب أن يظهر rowsecurity = true
select relname, relrowsecurity as rowsecurity from pg_class
where relname in ('workspace', 'app_members') and relnamespace = 'public'::regnamespace;

-- ═══════════════════════════════════════════════════════════════
-- لاحقاً: إضافة موظف جديد
--   1) Authentication ← Users ← Add user (Auto Confirm) بالبريد اسم_المستخدم@penetron.local
--   2) insert into public.app_members (user_id, note)
--      select id, email from auth.users where email = 'اسم_المستخدم@penetron.local';
-- إيقاف موظف: delete from public.app_members where user_id = (select id from auth.users where email = '...');
-- ═══════════════════════════════════════════════════════════════

-- ═══════════════════════════════════════════════════════════════
-- تراجع طارئ (يعيد الثغرة! استخدمه فقط إن توقف التطبيق ولم يُحل بسرعة)
--   drop policy ws_read on public.workspace; drop policy ws_insert on public.workspace; drop policy ws_update on public.workspace;
--   alter table public.workspace disable row level security;
--   grant select, insert, update on public.workspace to anon;
-- ═══════════════════════════════════════════════════════════════
