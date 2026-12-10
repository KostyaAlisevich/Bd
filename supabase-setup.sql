-- «Фон и Плоть» — настройка базы Supabase. Вставь целиком в SQL Editor и нажми Run (один раз).

-- ===== Таблицы =====
create table if not exists public.settings(
  id int primary key default 1 check (id = 1),
  motd text not null default '',
  zmax int not null default 75,
  day_seconds int not null default 240,
  loot numeric not null default 1,
  reg_open boolean not null default true);
insert into public.settings default values on conflict do nothing;

create table if not exists public.admins(user_id uuid primary key references auth.users(id) on delete cascade);

create table if not exists public.profiles(
  id uuid primary key references auth.users(id) on delete cascade,
  nick text not null,
  best_time int not null default 0,
  best_days int not null default 0,
  kills int not null default 0,
  games int not null default 0,
  hidden boolean not null default false);
create unique index if not exists profiles_nick_lower on public.profiles (lower(nick));
create index if not exists profiles_top on public.profiles (best_days desc, best_time desc);

create table if not exists public.private_info(
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  created_at timestamptz not null default now(),
  last_login timestamptz,
  banned_until timestamptz,
  ban_reason text);

create table if not exists public.notifications(
  id bigserial primary key,
  to_user uuid references auth.users(id) on delete cascade,
  title text not null,
  body text not null,
  created_at timestamptz not null default now());

create table if not exists public.notif_reads(
  user_id uuid primary key references auth.users(id) on delete cascade,
  last_read timestamptz not null default 'epoch');

create table if not exists public.rooms(
  code text primary key,
  seed int not null,
  host uuid,
  created_at timestamptz not null default now());

-- Закрываем таблицы от прямого доступа из браузера: всё идёт только через функции ниже.
alter table public.settings     enable row level security;
alter table public.admins       enable row level security;
alter table public.profiles     enable row level security;
alter table public.private_info enable row level security;
alter table public.notifications enable row level security;
alter table public.notif_reads  enable row level security;
alter table public.rooms        enable row level security;
revoke all on all tables in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;

-- ===== Вспомогательные функции =====
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from admins where user_id = auth.uid()) $$;

create or replace function public.is_banned(u uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select coalesce((select banned_until > now() from private_info where id = u), false) $$;

-- ===== Создание профиля при регистрации =====
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare n text := trim(coalesce(new.raw_user_meta_data->>'nick', ''));
begin
  if not (select reg_open from settings where id = 1) then raise exception 'Регистрация временно закрыта'; end if;
  if char_length(n) < 2 or char_length(n) > 16 or n ~ '[<>&"''/]' then raise exception 'Недопустимый ник'; end if;
  insert into profiles(id, nick) values (new.id, n);
  insert into private_info(id, email) values (new.id, new.email);
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ===== Публичные функции (доступны без входа) =====
create or replace function public.get_settings() returns jsonb
language sql stable security definer set search_path = public as
$$ select jsonb_build_object('motd', motd, 'zmax', zmax, 'day', day_seconds, 'loot', loot, 'reg', case when reg_open then 1 else 0 end) from settings where id = 1 $$;

create or replace function public.reg_check(p_nick text) returns text
language plpgsql security definer set search_path = public as $$
declare n text := trim(coalesce(p_nick, ''));
begin
  if not (select reg_open from settings where id = 1) then return 'Регистрация временно закрыта'; end if;
  if char_length(n) < 2 or char_length(n) > 16 or n ~ '[<>&"''/]' then return 'Ник: 2–16 символов, без < > & " '' /'; end if;
  if exists(select 1 from profiles where lower(nick) = lower(n)) then return 'Этот ник уже занят'; end if;
  return null;
end $$;

-- ===== Функции для вошедших игроков =====
create or replace function public.me(p_login boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p profiles; b private_info; bn boolean;
begin
  if auth.uid() is null then raise exception 'Нужно войти в аккаунт'; end if;
  select * into p from profiles where id = auth.uid();
  select * into b from private_info where id = auth.uid();
  bn := coalesce(b.banned_until > now(), false);
  if not bn then
    if p_login then update private_info set last_login = now() where id = auth.uid(); end if;
    update profiles set hidden = false where id = auth.uid() and hidden;
  end if;
  return jsonb_build_object('nick', p.nick, 'admin', is_admin(), 'best_days', p.best_days, 'best_time', p.best_time,
    'kills', p.kills, 'games', p.games, 'banned', bn,
    'banned_until', case when bn then b.banned_until end, 'ban_reason', case when bn then b.ban_reason end);
end $$;

create or replace function public.submit_stats(p_t int, p_k int) returns void
language plpgsql security definer set search_path = public as $$
declare d int; t int := least(greatest(coalesce(p_t, 0), 0), 10000000); k int := least(greatest(coalesce(p_k, 0), 0), 2000);
begin
  if auth.uid() is null or is_banned(auth.uid()) then raise exception 'Нужно войти в аккаунт'; end if;
  select greatest(day_seconds, 60) into d from settings where id = 1;
  update profiles set best_time = greatest(best_time, t), best_days = greatest(best_days, t / d),
    kills = kills + k, games = games + 1 where id = auth.uid();
end $$;

create or replace function public.top_players() returns table(nick text, best_days int, best_time int)
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or is_banned(auth.uid()) then raise exception 'Нужно войти в аккаунт'; end if;
  return query select p.nick, p.best_days, p.best_time from profiles p
    where p.best_time > 0 and not p.hidden order by p.best_days desc, p.best_time desc limit 20;
end $$;

create or replace function public.my_notifs() returns jsonb
language plpgsql security definer set search_path = public as $$
declare lr timestamptz; cr timestamptz; l jsonb;
begin
  if auth.uid() is null or is_banned(auth.uid()) then raise exception 'Нужно войти в аккаунт'; end if;
  select last_read into lr from notif_reads where user_id = auth.uid(); lr := coalesce(lr, 'epoch');
  select created_at into cr from private_info where id = auth.uid();
  select coalesce(jsonb_agg(to_jsonb(x) order by x.id desc), '[]'::jsonb) into l from (
    select n.id, n.title, n.body, n.created_at, (n.to_user is null) as bc, (n.created_at <= lr) as rd
    from notifications n
    where (n.to_user = auth.uid() or (n.to_user is null and n.created_at >= cr)) and n.created_at > now() - interval '30 days'
    order by n.id desc limit 30) x;
  return jsonb_build_object('list', l, 'unread', (select count(*) from jsonb_array_elements(l) e where not (e->>'rd')::boolean));
end $$;

create or replace function public.notif_read() returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Нужно войти в аккаунт'; end if;
  insert into notif_reads(user_id, last_read) values (auth.uid(), now())
  on conflict (user_id) do update set last_read = now();
end $$;

create or replace function public.room_create() returns jsonb
language plpgsql security definer set search_path = public as $$
declare c text; al text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; s int := floor(random() * 99999999)::int + 1000;
begin
  if auth.uid() is null or is_banned(auth.uid()) then raise exception 'Нужно войти в аккаунт'; end if;
  delete from rooms where created_at < now() - interval '6 hours';
  for i in 1..20 loop
    c := '';
    for j in 1..5 loop c := c || substr(al, 1 + floor(random() * 32)::int, 1); end loop;
    begin
      insert into rooms(code, seed, host) values (c, s, auth.uid());
      return jsonb_build_object('code', c, 'seed', s);
    exception when unique_violation then null;
    end;
  end loop;
  raise exception 'Не удалось создать комнату';
end $$;

create or replace function public.room_join(p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r rooms;
begin
  if auth.uid() is null or is_banned(auth.uid()) then raise exception 'Нужно войти в аккаунт'; end if;
  select * into r from rooms where code = upper(trim(coalesce(p_code, ''))) and created_at > now() - interval '6 hours';
  if not found then raise exception 'Комната не найдена'; end if;
  return jsonb_build_object('code', r.code, 'seed', r.seed);
end $$;

-- ===== Функции админа =====
create or replace function public.admin_users() returns table(id uuid, email text, nick text, created_at timestamptz,
  last_login timestamptz, best_days int, best_time int, total_kills int, games int, banned_until text, ban_reason text, banned int)
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Нет доступа'; end if;
  return query select i.id, i.email, p.nick, i.created_at, i.last_login, p.best_days, p.best_time, p.kills, p.games,
    case when i.banned_until > now() then (case when i.banned_until > '9000-01-01'::timestamptz then '9999-12-31' else to_char(i.banned_until, 'YYYY-MM-DD HH24:MI') end) end,
    case when i.banned_until > now() then i.ban_reason end,
    (case when i.banned_until > now() then 1 else 0 end)
  from private_info i join profiles p on p.id = i.id order by i.created_at desc limit 2000;
end $$;

create or replace function public.admin_ban(p_id uuid, p_minutes int, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Нет доступа'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Укажи причину'; end if;
  if exists(select 1 from admins where user_id = p_id) then raise exception 'Админа банить нельзя'; end if;
  update private_info set
    banned_until = case when p_minutes > 0 then now() + make_interval(mins => p_minutes) else '9999-12-31'::timestamptz end,
    ban_reason = left(trim(p_reason), 255)
  where id = p_id;
  update profiles set hidden = true where id = p_id;
end $$;

create or replace function public.admin_unban(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Нет доступа'; end if;
  update private_info set banned_until = null, ban_reason = null where id = p_id;
  update profiles set hidden = false where id = p_id;
end $$;

create or replace function public.admin_settings(p_motd text, p_zmax int, p_day int, p_loot numeric, p_reg boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Нет доступа'; end if;
  update settings set motd = left(coalesce(p_motd, ''), 200), zmax = least(greatest(p_zmax, 10), 200),
    day_seconds = least(greatest(p_day, 60), 3600), loot = least(greatest(p_loot, 0.2), 3), reg_open = coalesce(p_reg, true) where id = 1;
  return get_settings();
end $$;

create or replace function public.admin_notify(p_to uuid, p_title text, p_body text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Нет доступа'; end if;
  if coalesce(trim(p_title), '') = '' or coalesce(trim(p_body), '') = '' then raise exception 'Заполни заголовок и текст'; end if;
  if p_to is not null and not exists(select 1 from profiles where id = p_to) then raise exception 'Получатель не найден'; end if;
  insert into notifications(to_user, title, body) values (p_to, left(trim(p_title), 80), left(trim(p_body), 500));
end $$;

create or replace function public.admin_notifs() returns table(id bigint, title text, created_at timestamptz, user_id uuid, nick text)
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Нет доступа'; end if;
  return query select n.id, n.title, n.created_at, n.to_user, p.nick from notifications n
    left join profiles p on p.id = n.to_user order by n.id desc limit 50;
end $$;

create or replace function public.admin_notif_del(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Нет доступа'; end if;
  delete from notifications where id = p_id;
end $$;

-- ===== Права на вызов функций =====
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.get_settings(), public.reg_check(text) to anon, authenticated;
grant execute on function public.me(boolean), public.submit_stats(int, int), public.top_players(), public.my_notifs(),
  public.notif_read(), public.room_create(), public.room_join(text), public.admin_users(), public.admin_ban(uuid, int, text),
  public.admin_unban(uuid), public.admin_settings(text, int, int, numeric, boolean), public.admin_notify(uuid, text, text),
  public.admin_notifs(), public.admin_notif_del(bigint) to authenticated;
