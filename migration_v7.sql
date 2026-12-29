-- 10τSEND Update v7 (29.12.2026): keine Runden mehr. Globale Mitspieler-Liste, Konten sind Mitspieler,
-- jeder sieht nur Spiele, in denen er mitgespielt (oder die er eingetragen) hat. Sicherung: Schema backup_20261229b.

-- 0) Hilfsfunktionen ----------------------------------------------------------------------------------
create or replace function is_approved() returns boolean
language sql security definer stable set search_path = public as $$
  select exists (select 1 from profiles where user_id = auth.uid() and status = 'approved');
$$;
grant execute on function is_approved() to authenticated;

-- 1) Mitspieler: global, eindeutige Namen, optional mit Konto verknüpft --------------------------------
drop trigger if exists players_link_check on players;
alter table players drop constraint if exists players_group_name_key;
drop index if exists players_group_user_key;
alter table players alter column group_id drop not null;
alter table players alter column group_id drop default;
alter table players add column if not exists created_by uuid default auth.uid();
create unique index if not exists players_name_ci on players (lower(name));
create unique index if not exists players_user_uq on players (user_id) where user_id is not null;

drop policy if exists "group all" on players;
drop policy if exists "players read" on players;
drop policy if exists "players add guest" on players;
create policy "players read" on players for select to authenticated using (is_approved());
create policy "players add guest" on players for insert to authenticated with check (is_approved() and user_id is null);

-- Konto -> Mitspieler (legt an oder übernimmt einen gleichnamigen Gast)
create or replace function ensure_player(p_user uuid) returns text
language plpgsql security definer set search_path = public as $$
declare nm text; base text; i int := 2; pid uuid;
begin
  select name into nm from players where user_id = p_user;
  if found then return nm; end if;
  select coalesce(nullif(trim(display_name), ''), split_part(email, '@', 1)) into base from profiles where user_id = p_user;
  if base is null then return null; end if;
  select id into pid from players where lower(name) = lower(base) and user_id is null;
  if found then update players set user_id = p_user where id = pid; return (select name from players where id = pid); end if;
  nm := base;
  while exists (select 1 from players where lower(name) = lower(nm)) loop nm := base || ' ' || i; i := i + 1; end loop;
  insert into players (name, user_id, created_by) values (nm, p_user, p_user);
  return nm;
end $$;
revoke execute on function ensure_player(uuid) from public, anon, authenticated;

-- Bestehende Konten verknüpfen
update players set user_id = (select user_id from profiles where email = 'alexanderschliephake@googlemail.com') where name = 'Alex' and user_id is null;
update players set user_id = (select user_id from profiles where email = 'carolinafriedrich@icloud.com') where name = 'Lilly' and user_id is null;
select ensure_player(user_id) from profiles where status = 'approved';

-- 2) Spiele: Ersteller merken, Sichtbarkeit nach Teilnahme ---------------------------------------------
alter table games add column if not exists created_by uuid default auth.uid();
update games set created_by = (select user_id from profiles where email = 'alexanderschliephake@googlemail.com') where created_by is null;
alter table games  alter column group_id drop not null;  alter table games  alter column group_id drop default;
alter table rounds alter column group_id drop not null;  alter table rounds alter column group_id drop default;
alter table game_photos alter column group_id drop not null; alter table game_photos alter column group_id drop default;

create or replace function sees_game(p_names text[], p_creator uuid) returns boolean
language sql security definer stable set search_path = public as $$
  select is_approved() and (p_creator = auth.uid()
    or exists (select 1 from players p where p.user_id = auth.uid() and p.name = any(p_names)));
$$;
grant execute on function sees_game(text[], uuid) to authenticated;

drop policy if exists "group all" on games;
drop policy if exists "games read" on games;
drop policy if exists "games add" on games;
drop policy if exists "games change" on games;
drop policy if exists "games remove" on games;
create policy "games read"   on games for select to authenticated using (sees_game(player_names, created_by));
create policy "games add"    on games for insert to authenticated with check (is_approved() and created_by = auth.uid());
create policy "games change" on games for update to authenticated using (sees_game(player_names, created_by)) with check (sees_game(player_names, created_by));
create policy "games remove" on games for delete to authenticated using (sees_game(player_names, created_by));

drop policy if exists "group all" on rounds;
drop policy if exists "rounds via game" on rounds;
create policy "rounds via game" on rounds for all to authenticated
  using (exists (select 1 from games g where g.id = rounds.game_id and sees_game(g.player_names, g.created_by)))
  with check (exists (select 1 from games g where g.id = rounds.game_id and sees_game(g.player_names, g.created_by)));

drop policy if exists "group all" on game_photos;
drop policy if exists "photos via game" on game_photos;
create policy "photos via game" on game_photos for all to authenticated
  using (exists (select 1 from games g where g.id = game_photos.game_id and sees_game(g.player_names, g.created_by)))
  with check (exists (select 1 from games g where g.id = game_photos.game_id and sees_game(g.player_names, g.created_by)));

-- Foto-Dateien: neue Uploads im Ordner des Kontos; lesen dürfen alle Freigegebenen
drop policy if exists "photos read"   on storage.objects;
drop policy if exists "photos insert" on storage.objects;
drop policy if exists "photos update" on storage.objects;
drop policy if exists "photos delete" on storage.objects;
create policy "photos read" on storage.objects for select to authenticated using (bucket_id = 'game-photos' and is_approved());
create policy "photos insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'game-photos' and is_approved() and (storage.foldername(name))[1] = auth.uid()::text);
create policy "photos update" on storage.objects for update to authenticated
  using (bucket_id = 'game-photos' and (storage.foldername(name))[1] = auth.uid()::text)
  with check (bucket_id = 'game-photos' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "photos delete" on storage.objects for delete to authenticated
  using (bucket_id = 'game-photos' and (storage.foldername(name))[1] = auth.uid()::text);

-- 3) Gemeinsame Hausregeln für alle ----------------------------------------------------------------------
create table if not exists app_notes (key text primary key, value text not null default '', updated_at timestamptz not null default now());
alter table app_notes enable row level security;
drop policy if exists "notes read" on app_notes;
drop policy if exists "notes add" on app_notes;
drop policy if exists "notes change" on app_notes;
create policy "notes read"   on app_notes for select to authenticated using (is_approved());
create policy "notes add"    on app_notes for insert to authenticated with check (is_approved());
create policy "notes change" on app_notes for update to authenticated using (is_approved()) with check (is_approved());
insert into app_notes (key, value)
  select 'house_rules', coalesce((select value from notes where key = 'house_rules' order by length(value) desc limit 1), '')
  on conflict (key) do nothing;

-- 4) Standard-Mitspieler pro Konto -------------------------------------------------------------------------
alter table profiles add column if not exists default_partners text[] not null default '{}';
create or replace function set_my_defaults(p_names text[]) returns void
language sql security definer set search_path = public as $$
  update profiles set default_partners = coalesce(p_names, '{}') where user_id = auth.uid();
$$;
grant execute on function set_my_defaults(text[]) to authenticated;

-- 5) Mitspieler-Übersicht (für alle Freigegebenen; Konto-Adresse nur für Admin) ---------------------------
create or replace function players_overview()
returns table (id uuid, name text, linked boolean, me boolean, account text, games int)
language sql security definer stable set search_path = public as $$
  select p.id, p.name, p.user_id is not null, coalesce(p.user_id = auth.uid(), false),
    case when is_admin() then (select pr.email from profiles pr where pr.user_id = p.user_id) end,
    (select count(*)::int from games g where p.name = any(g.player_names) and g.ended_at is not null)
  from players p where is_approved() order by lower(p.name);
$$;
grant execute on function players_overview() to authenticated;

-- 6) Admin: Gast einem Konto zuordnen, Gast löschen -------------------------------------------------------
create or replace function admin_assign_guest(p_guest uuid, p_user uuid) returns text
language plpgsql security definer set search_path = public as $$
declare gname text; acc players%rowtype; cnt int;
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  select name into gname from players where id = p_guest and user_id is null;
  if not found then raise exception 'Das ist kein Gast-Name'; end if;
  select * into acc from players where user_id = p_user;
  if not found then update players set user_id = p_user where id = p_guest; return gname; end if;
  select count(*) into cnt from games where acc.name = any(player_names);
  if cnt = 0 then
    delete from players where id = acc.id;
    update players set user_id = p_user where id = p_guest;
    return gname;
  end if;
  if exists (select 1 from games where gname = any(player_names) and acc.name = any(player_names)) then
    raise exception 'Beide Namen kommen im selben Spiel vor – Zusammenführen nicht möglich';
  end if;
  update games set player_names = array_replace(player_names, gname, acc.name),
                   winner = case when winner = gname then acc.name else winner end
    where gname = any(player_names);
  update rounds set player = acc.name where player = gname;
  delete from players where id = p_guest;
  return acc.name;
end $$;

create or replace function admin_delete_player(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  if exists (select 1 from players p join games g on p.name = any(g.player_names) where p.id = p_id) then
    raise exception 'Dieser Name kommt in Spielen vor und kann nicht gelöscht werden';
  end if;
  delete from players where id = p_id and user_id is null;
end $$;
grant execute on function admin_assign_guest(uuid, uuid), admin_delete_player(uuid) to authenticated;

-- 7) Neue Konten: Link ohne Runde, Freigabe legt Mitspieler an ---------------------------------------------
alter table join_links alter column group_id drop not null;
drop function if exists admin_join_link(uuid);
create function admin_join_link(p_group uuid default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare tok uuid;
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  insert into join_links (group_id, created_by) values (null, auth.uid()) returning token into tok;
  return tok;
end $$;
grant execute on function admin_join_link(uuid) to authenticated;

create or replace function join_info(p_token uuid)
returns table (group_name text, valid boolean, expires_at timestamptz)
language sql security definer stable set search_path = public as $$
  select coalesce(g.name, '10τSEND'), (l.used_at is null and l.expires_at > now()), l.expires_at
  from join_links l left join groups g on g.id = l.group_id where l.token = p_token;
$$;

create or replace function join_group(p_token uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare l join_links%rowtype; st text;
begin
  if auth.uid() is null then raise exception 'Bitte zuerst einloggen'; end if;
  select * into l from join_links where token = p_token for update;
  if not found then raise exception 'Dieser Link ist ungültig.'; end if;
  select status into st from profiles where user_id = auth.uid();
  if st is null then raise exception 'Konto nicht gefunden'; end if;
  if st = 'approved' then perform ensure_player(auth.uid()); return l.group_id; end if;
  if l.used_at is not null or l.expires_at <= now() then raise exception 'Dieser Link ist abgelaufen oder wurde schon benutzt.'; end if;
  if st = 'rejected' then raise exception 'Dieses Konto ist gesperrt.'; end if;
  update profiles set status = 'approved' where user_id = auth.uid();
  perform ensure_player(auth.uid());
  update join_links set used_by = auth.uid(), used_at = now() where token = p_token;
  return l.group_id;
end $$;

create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare nm text; l join_links%rowtype; jt text;
begin
  nm := coalesce(nullif(trim(new.raw_user_meta_data ->> 'display_name'), ''), split_part(new.email, '@', 1));
  jt := new.raw_user_meta_data ->> 'join_token';
  if jt ~ '^[0-9a-fA-F-]{36}$' then
    select * into l from join_links where token = jt::uuid and used_at is null and expires_at > now() for update;
  end if;
  if l.token is not null
     or exists (select 1 from invites where email = lower(new.email))
     or exists (select 1 from allowed_emails where lower(email) = lower(new.email)) then
    insert into profiles (user_id, email, display_name, status) values (new.id, new.email, nm, 'approved');
    perform ensure_player(new.id);
    if l.token is not null then update join_links set used_by = new.id, used_at = now() where token = l.token; end if;
    update invites set used_at = now() where email = lower(new.email);
  else
    insert into profiles (user_id, email, display_name, status) values (new.id, new.email, nm, 'pending');
  end if;
  return new;
end $$;

create or replace function admin_approve(p_user uuid, p_group uuid default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  update profiles set status = 'approved' where user_id = p_user;
  perform ensure_player(p_user);
end $$;

create or replace function approval_decide(p_token uuid, p_approve boolean) returns text
language plpgsql security definer set search_path = public as $$
declare uid uuid; st text;
begin
  select t.user_id, p.status into uid, st
  from approval_tokens t join profiles p on p.user_id = t.user_id where t.token = p_token;
  if uid is null then return 'unbekannt'; end if;
  if st <> 'pending' then return st; end if;
  if p_approve then
    update profiles set status = 'approved' where user_id = uid;
    perform ensure_player(uid);
    return 'approved';
  else
    update profiles set status = 'rejected' where user_id = uid;
    return 'rejected';
  end if;
end $$;

-- 8) Highscore und Foto-Chronik ------------------------------------------------------------------------------
create or replace function highscores()
returns table (player text, runde text, games_played int, best_win int, best_round int, mine boolean)
language sql security definer stable set search_path = public as $$
  with fin as (
    select g.id, g.winner, unnest(g.player_names) as player from games g where g.ended_at is not null
  ), tot as (
    select game_id, player, sum(points) as total, max(points) as best from rounds group by game_id, player
  )
  select f.player, case when max(pl.user_id::text) is null then 'Gast' else '' end, count(*)::int,
         coalesce(max(case when f.winner = f.player then t.total end), 0)::int,
         coalesce(max(t.best), 0)::int,
         coalesce(bool_or(pl.user_id = auth.uid()), false)
  from fin f
  left join tot t on t.game_id = f.id and t.player = f.player
  left join players pl on pl.name = f.player
  where is_approved()
  group by f.player
$$;

create or replace function photo_feed(p_limit int default 40, p_before timestamptz default null)
returns table (path text, created_at timestamptz, runde text, player_names text[], winner text, mine boolean)
language sql security definer stable set search_path = public as $$
  select gp.path, gp.created_at, '', g.player_names, g.winner, true
  from game_photos gp join games g on g.id = gp.game_id
  where gp.path is not null and sees_game(g.player_names, g.created_by)
    and (p_before is null or gp.created_at < p_before)
  order by gp.created_at desc limit least(coalesce(p_limit, 40), 100)
$$;

do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'app_notes') then
    alter publication supabase_realtime add table app_notes;
  end if;
end $$;
