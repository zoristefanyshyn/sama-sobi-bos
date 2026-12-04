-- «Сама собі бос» — схема бази для Supabase
-- Запусти весь файл один раз: Supabase → SQL Editor → New query → встав → Run.

create extension if not exists pgcrypto;

-- ---------- Таблиці ----------
create table if not exists public.profiles (
  id            uuid primary key references auth.users(id) on delete cascade,
  name          text check (char_length(name) <= 40),
  about         text check (char_length(about) <= 160),
  "values"      text[] not null default '{}',
  goals         text[] not null default '{}',
  interests     text[] not null default '{}',
  weekly_goal   int  not null default 2 check (weekly_goal between 1 and 14),
  extra         jsonb not null default '{}'::jsonb,   -- PR-пропозиції, відхилені назви
  onboarded_at  timestamptz,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table if not exists public.pillars (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name       text not null check (char_length(name) <= 60),
  color      text not null default '#d6336c' check (color ~ '^#[0-9a-fA-F]{6}$'),
  bank       int,
  position   int not null default 0,
  created_at timestamptz not null default now()
);

create table if not exists public.ideas (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title      text not null default '' check (char_length(title) <= 200),
  body       text not null default '' check (char_length(body) <= 20000),
  pillar_id  uuid references public.pillars(id) on delete set null,
  format     text not null default 'Пост' check (format in ('Пост','Карусель','Рілс','Сторіз')),
  status     text not null default 'idea' check (status in ('idea','draft','posted')),
  planned_on date,
  posted_on  date,
  from_pr    boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Події для метрик. Зберігаємо лише назву дії і технічні деталі, без текстів ідей.
create table if not exists public.events (
  id         bigint generated always as identity primary key,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name       text not null check (name ~ '^[a-z_]{2,40}$'),
  props      jsonb not null default '{}'::jsonb check (pg_column_size(props) < 2000),
  created_at timestamptz not null default now()
);

-- Хто бачить сторінку метрик (admin.html). Заповнюється вручну, див. README.
create table if not exists public.admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);

create index if not exists pillars_user_idx on public.pillars(user_id);
create index if not exists ideas_user_idx   on public.ideas(user_id);
create index if not exists events_user_idx  on public.events(user_id, created_at);
create index if not exists events_name_idx  on public.events(name, created_at);

-- ---------- Безпека: кожна бачить і змінює тільки своє ----------
alter table public.profiles enable row level security;
alter table public.pillars  enable row level security;
alter table public.ideas    enable row level security;
alter table public.events   enable row level security;
alter table public.admins   enable row level security;   -- без політик: недоступна з застосунку

drop policy if exists "own profile select" on public.profiles;
drop policy if exists "own profile insert" on public.profiles;
drop policy if exists "own profile update" on public.profiles;
create policy "own profile select" on public.profiles for select to authenticated using (id = auth.uid());
create policy "own profile insert" on public.profiles for insert to authenticated with check (id = auth.uid());
create policy "own profile update" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "own pillars" on public.pillars;
create policy "own pillars" on public.pillars for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "own ideas" on public.ideas;
create policy "own ideas" on public.ideas for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "own events insert" on public.events;
drop policy if exists "own events select" on public.events;
create policy "own events insert" on public.events for insert to authenticated with check (user_id = auth.uid());
create policy "own events select" on public.events for select to authenticated using (user_id = auth.uid());
drop policy if exists "own events delete" on public.events;
create policy "own events delete" on public.events for delete to authenticated using (user_id = auth.uid());

-- ---------- Тригери ----------
create or replace function public.touch_updated_at() returns trigger
language plpgsql set search_path = '' as $$ begin new.updated_at = now(); return new; end $$;

drop trigger if exists profiles_touch on public.profiles;
create trigger profiles_touch before update on public.profiles for each row execute function public.touch_updated_at();
drop trigger if exists ideas_touch on public.ideas;
create trigger ideas_touch before update on public.ideas for each row execute function public.touch_updated_at();

-- Новий акаунт → порожній профіль і подія signed_up
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (id) values (new.id) on conflict do nothing;
  insert into public.events (user_id, name) values (new.id, 'signed_up');
  return new;
end $$;

revoke all on function public.handle_new_user() from public, anon, authenticated;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- Метрики для власниці ----------
create or replace function public.admin_metrics(days int default 30) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  d int := greatest(7, least(coalesce(days, 30), 180));
  r jsonb;
begin
  if not exists (select 1 from public.admins a where a.user_id = auth.uid()) then
    raise exception 'not allowed' using errcode = '42501';
  end if;

  select jsonb_build_object(
    'generated_at', now(),
    'days', d,
    'users_total',  (select count(*) from public.profiles),
    'new_users',    (select count(*) from public.profiles where created_at > now() - make_interval(days => d)),
    'dau', (select count(distinct user_id) from public.events where created_at > now() - interval '1 day'),
    'wau', (select count(distinct user_id) from public.events where created_at > now() - interval '7 days'),
    'mau', (select count(distinct user_id) from public.events where created_at > now() - interval '30 days'),
    'ideas_total',  (select count(*) from public.ideas),
    'posts_total',  (select count(*) from public.ideas where status = 'posted'),
    'posts_period', (select count(*) from public.ideas where status = 'posted' and posted_on > current_date - d),
    'funnel', jsonb_build_object(
      'signed_up',   (select count(*) from public.profiles),
      'onboarded',   (select count(*) from public.profiles where onboarded_at is not null),
      'first_idea',  (select count(distinct user_id) from public.ideas),
      'scheduled',   (select count(distinct user_id) from public.ideas where planned_on is not null),
      'first_post',  (select count(distinct user_id) from public.ideas where status = 'posted')
    ),
    -- Активація: перший пост протягом 7 днів після реєстрації
    'activated_7d', (select count(*) from public.profiles p
                     where exists (select 1 from public.ideas i
                                   where i.user_id = p.id and i.status = 'posted'
                                     and i.posted_on <= (p.created_at + interval '7 days')::date)),
    -- Утримання 1-го тижня: зареєструвались 14–7 днів тому і повернулись через 7+ днів
    'retention_w1', (select jsonb_build_object(
                       'cohort', count(*),
                       'returned', count(*) filter (where exists (
                          select 1 from public.events e
                          where e.user_id = p.id and e.created_at >= p.created_at + interval '7 days')))
                     from public.profiles p
                     where p.created_at between now() - interval '14 days' and now() - interval '7 days'),
    'daily', (select coalesce(jsonb_agg(x order by x.day), '[]'::jsonb) from (
                select g::date as day,
                  (select count(*) from public.profiles pr where pr.created_at::date = g::date) as signups,
                  (select count(distinct e.user_id) from public.events e where e.created_at::date = g::date) as active,
                  (select count(*) from public.events e where e.name = 'idea_created' and e.created_at::date = g::date) as ideas,
                  (select count(*) from public.events e where e.name = 'post_published' and e.created_at::date = g::date) as posts
                from generate_series(current_date - (d - 1), current_date, interval '1 day') g) x),
    'events', (select coalesce(jsonb_object_agg(name, c), '{}'::jsonb) from (
                 select name, count(*) as c from public.events
                 where created_at > now() - make_interval(days => d) group by name) ev),
    'formats', (select coalesce(jsonb_object_agg(format, c), '{}'::jsonb) from (
                 select format, count(*) as c from public.ideas group by format) f)
  ) into r;
  return r;
end $$;

revoke all on function public.admin_metrics(int) from public, anon;
grant execute on function public.admin_metrics(int) to authenticated;
