-- منظومة الحفظ والمراجعة: جدول واحد منفصل، كل حساب يرى صفوفه فقط.
-- لا يغيّر هذا الملف أي جدول أو سياسة موجودة.
create table if not exists public.hifz_docs (
  user_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  id         text not null check (id = 'settings' or id ~ '^\d{4}-\d{2}-\d{2}$'),
  data       jsonb not null check (pg_column_size(data) < 20000),
  updated_at timestamptz not null default now(),
  primary key (user_id, id)
);
alter table public.hifz_docs enable row level security;
revoke all on public.hifz_docs from anon, authenticated;
grant select, insert, update on public.hifz_docs to authenticated;
create policy hifz_read   on public.hifz_docs for select to authenticated using (user_id = (select auth.uid()));
create policy hifz_insert on public.hifz_docs for insert to authenticated with check (user_id = (select auth.uid()));
create policy hifz_update on public.hifz_docs for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
