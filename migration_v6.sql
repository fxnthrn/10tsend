-- 10τSEND Update v6 (29.12.2026): mehrere Runden pro Konto, Beitrittslinks, Spiele verschieben,
-- Spielernamen mit Konten verknüpfen. Sicherung vorher: Schema backup_20261229.

-- 1) Mitgliedschaften: ein Konto kann in mehreren Runden sein --------------------------------
create table if not exists memberships (
  user_id uuid not null references profiles(user_id) on delete cascade,
  group_id uuid not null references groups(id) on delete cascade,
  joined_at timestamptz not null default now(),
  primary key (user_id, group_id)
);
alter table memberships enable row level security;   -- ohne Policy: nur über Funktionen
insert into memberships (user_id, group_id)
  select user_id, group_id from profiles where group_id is not null and status = 'approved'
  on conflict do nothing;

create or replace function my_groups() returns setof uuid
language sql security definer stable set search_path = public as $$
  select m.group_id from memberships m join profiles p on p.user_id = m.user_id
  where m.user_id = auth.uid() and p.status = 'approved';
$$;
create or replace function in_my_groups(g uuid) returns boolean
language sql security definer stable set search_path = public as $$
  select exists (select 1 from memberships m join profiles p on p.user_id = m.user_id
                 where m.user_id = auth.uid() and p.status = 'approved' and m.group_id = g);
$$;
grant execute on function my_groups(), in_my_groups(uuid) to authenticated;

-- 2) Zugriff: alle eigenen Runden statt nur einer ------------------------------------------------
drop policy if exists "group all" on players;
drop policy if exists "group all" on games;
drop policy if exists "group all" on rounds;
drop policy if exists "group all" on notes;
drop policy if exists "group all" on game_photos;
create policy "group all" on players     for all to authenticated using (in_my_groups(group_id)) with check (in_my_groups(group_id));
create policy "group all" on games       for all to authenticated using (in_my_groups(group_id)) with check (in_my_groups(group_id));
create policy "group all" on rounds      for all to authenticated using (in_my_groups(group_id)) with check (in_my_groups(group_id));
create policy "group all" on notes       for all to authenticated using (in_my_groups(group_id)) with check (in_my_groups(group_id));
create policy "group all" on game_photos for all to authenticated using (in_my_groups(group_id)) with check (in_my_groups(group_id));

drop policy if exists "photos read"   on storage.objects;
drop policy if exists "photos insert" on storage.objects;
drop policy if exists "photos update" on storage.objects;
drop policy if exists "photos delete" on storage.objects;
create policy "photos read" on storage.objects for select to authenticated
  using (bucket_id = 'game-photos' and exists (select 1 from my_groups()));
create policy "photos insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'game-photos' and (storage.foldername(name))[1] in (select g::text from my_groups() g));
create policy "photos update" on storage.objects for update to authenticated
  using (bucket_id = 'game-photos' and (storage.foldername(name))[1] in (select g::text from my_groups() g))
  with check (bucket_id = 'game-photos' and (storage.foldername(name))[1] in (select g::text from my_groups() g));
create policy "photos delete" on storage.objects for delete to authenticated
  using (bucket_id = 'game-photos' and (storage.foldername(name))[1] in (select g::text from my_groups() g));

-- 3) Beitrittslinks (nur Admin erstellt sie; einmalig, 7 Tage gültig) ---------------------------
create table if not exists join_links (
  token uuid primary key default gen_random_uuid(),
  group_id uuid not null references groups(id) on delete cascade,
  created_by uuid references profiles(user_id) on delete set null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '7 days',
  used_by uuid references profiles(user_id) on delete set null,
  used_at timestamptz
);
alter table join_links enable row level security;   -- ohne Policy: nur über Funktionen

create or replace function admin_join_link(p_group uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare tok uuid;
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  if not exists (select 1 from groups where id = p_group) then raise exception 'Runde nicht gefunden'; end if;
  insert into join_links (group_id, created_by) values (p_group, auth.uid()) returning token into tok;
  return tok;
end $$;

create or replace function join_info(p_token uuid)
returns table (group_name text, valid boolean, expires_at timestamptz)
language sql security definer stable set search_path = public as $$
  select g.name, (l.used_at is null and l.expires_at > now()), l.expires_at
  from join_links l join groups g on g.id = l.group_id where l.token = p_token;
$$;

create or replace function join_group(p_token uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare l join_links%rowtype; st text;
begin
  if auth.uid() is null then raise exception 'Bitte zuerst einloggen'; end if;
  select * into l from join_links where token = p_token for update;
  if not found then raise exception 'Dieser Beitrittslink ist ungültig.'; end if;
  if exists (select 1 from memberships where user_id = auth.uid() and group_id = l.group_id) then return l.group_id; end if;
  if l.used_at is not null or l.expires_at <= now() then raise exception 'Dieser Beitrittslink ist abgelaufen oder wurde schon benutzt.'; end if;
  select status into st from profiles where user_id = auth.uid();
  if st is null then raise exception 'Konto nicht gefunden'; end if;
  if st = 'rejected' then raise exception 'Dieses Konto ist gesperrt.'; end if;
  update profiles set status = 'approved', group_id = coalesce(group_id, l.group_id) where user_id = auth.uid();
  insert into memberships (user_id, group_id) values (auth.uid(), l.group_id) on conflict do nothing;
  update join_links set used_by = auth.uid(), used_at = now() where token = p_token;
  return l.group_id;
end $$;

grant execute on function admin_join_link(uuid), join_group(uuid) to authenticated;
grant execute on function join_info(uuid) to anon, authenticated;

-- 4) Neue Konten: Beitrittslink > Einladung > Vorab-Liste > Warteschlange ------------------------
create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare gid uuid; nm text; inv invites%rowtype; l join_links%rowtype; jt text;
begin
  nm := coalesce(nullif(trim(new.raw_user_meta_data ->> 'display_name'), ''), split_part(new.email, '@', 1));
  jt := new.raw_user_meta_data ->> 'join_token';
  if jt ~ '^[0-9a-fA-F-]{36}$' then
    select * into l from join_links where token = jt::uuid and used_at is null and expires_at > now() for update;
  end if;
  if l.token is not null then
    insert into profiles (user_id, email, display_name, status, group_id) values (new.id, new.email, nm, 'approved', l.group_id);
    insert into memberships (user_id, group_id) values (new.id, l.group_id);
    update join_links set used_by = new.id, used_at = now() where token = l.token;
    return new;
  end if;
  select * into inv from invites where email = lower(new.email);
  if found then
    gid := inv.group_id;
    if gid is null then insert into groups(name) values (nm) returning id into gid; end if;
    insert into profiles (user_id, email, display_name, status, group_id) values (new.id, new.email, nm, 'approved', gid);
    insert into memberships (user_id, group_id) values (new.id, gid);
    update invites set used_at = now() where email = inv.email;
  elsif exists (select 1 from allowed_emails where lower(email) = lower(new.email)) then
    select group_id into gid from profiles where is_admin order by created_at limit 1;
    insert into profiles (user_id, email, display_name, status, group_id) values (new.id, new.email, nm, 'approved', gid);
    if gid is not null then insert into memberships (user_id, group_id) values (new.id, gid); end if;
  else
    insert into profiles (user_id, email, display_name, status) values (new.id, new.email, nm, 'pending');
  end if;
  return new;
end $$;

-- 5) Admin: Runden verwalten ----------------------------------------------------------------------
create or replace function admin_approve(p_user uuid, p_group uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare gid uuid; nm text;
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  gid := p_group;
  if gid is null then
    select coalesce(display_name, email) into nm from profiles where user_id = p_user;
    insert into groups(name) values (nm) returning id into gid;
  end if;
  update profiles set status = 'approved', group_id = coalesce(group_id, gid) where user_id = p_user;
  insert into memberships (user_id, group_id) values (p_user, gid) on conflict do nothing;
end $$;

drop function if exists admin_members();
create function admin_members()
returns table (user_id uuid, email text, display_name text, status text, group_id uuid, group_name text, is_admin boolean, created_at timestamptz)
language plpgsql security definer stable set search_path = public as $$
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  return query
    select p.user_id, p.email, p.display_name, p.status, p.group_id,
           coalesce((select string_agg(g.name, ' · ' order by g.created_at) from memberships m join groups g on g.id = m.group_id where m.user_id = p.user_id), '—'),
           p.is_admin, p.created_at
    from profiles p
    order by (p.status = 'pending') desc, p.created_at;
end $$;

create or replace function admin_groups_full()
returns table (id uuid, name text, members jsonb, games int, created_at timestamptz)
language plpgsql security definer stable set search_path = public as $$
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  return query
    select g.id, g.name,
      coalesce((select jsonb_agg(jsonb_build_object('user_id', p.user_id, 'name', coalesce(p.display_name, p.email), 'email', p.email) order by m.joined_at)
                from memberships m join profiles p on p.user_id = m.user_id where m.group_id = g.id), '[]'::jsonb),
      (select count(*)::int from games x where x.group_id = g.id),
      g.created_at
    from groups g
    where exists (select 1 from memberships m where m.group_id = g.id)
    order by g.created_at;
end $$;

create or replace function admin_create_group(p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare gid uuid;
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  if nullif(trim(p_name), '') is null then raise exception 'Bitte einen Namen eingeben'; end if;
  insert into groups(name) values (trim(p_name)) returning id into gid;
  insert into memberships (user_id, group_id) values (auth.uid(), gid);
  return gid;
end $$;

create or replace function admin_rename_group(p_group uuid, p_name text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  if nullif(trim(p_name), '') is null then raise exception 'Bitte einen Namen eingeben'; end if;
  update groups set name = trim(p_name) where id = p_group;
end $$;

create or replace function admin_add_member(p_user uuid, p_group uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  insert into memberships (user_id, group_id) values (p_user, p_group) on conflict do nothing;
  update profiles set status = 'approved', group_id = coalesce(group_id, p_group) where user_id = p_user and status <> 'rejected';
end $$;

create or replace function admin_remove_member(p_user uuid, p_group uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  delete from memberships where user_id = p_user and group_id = p_group;
  update profiles set group_id = (select group_id from memberships where user_id = p_user order by joined_at limit 1)
    where user_id = p_user and group_id = p_group;
end $$;

grant execute on function admin_groups_full(), admin_create_group(text), admin_rename_group(uuid, text),
  admin_add_member(uuid, uuid), admin_remove_member(uuid, uuid), admin_members(), admin_approve(uuid, uuid) to authenticated;

-- 6) Für den Runden-Umschalter: meine Runden mit Mitgliedern -----------------------------------
create or replace function my_groups_info()
returns table (id uuid, name text, members jsonb)
language sql security definer stable set search_path = public as $$
  select g.id, g.name,
    coalesce((select jsonb_agg(jsonb_build_object('user_id', p.user_id, 'name', coalesce(p.display_name, split_part(p.email, '@', 1))) order by m2.joined_at)
              from memberships m2 join profiles p on p.user_id = m2.user_id where m2.group_id = g.id), '[]'::jsonb)
  from groups g where g.id in (select my_groups()) order by g.created_at;
$$;
grant execute on function my_groups_info() to authenticated;

-- 7) Spiele zwischen eigenen Runden verschieben --------------------------------------------------
create or replace function move_games(p_ids uuid[], p_to uuid) returns int
language plpgsql security definer set search_path = public as $$
declare n int; ids uuid[];
begin
  if not in_my_groups(p_to) then raise exception 'nicht erlaubt'; end if;
  select array_agg(id) into ids from games where id = any(p_ids) and group_id <> p_to and in_my_groups(group_id);
  if ids is null then return 0; end if;
  insert into players (name, group_id)
    select distinct unnest(player_names), p_to from games where id = any(ids)
    on conflict (group_id, name) do nothing;
  update rounds set group_id = p_to where game_id = any(ids);
  update game_photos set group_id = p_to where game_id = any(ids);
  update games set group_id = p_to where id = any(ids);
  get diagnostics n = row_count;
  return n;
end $$;
grant execute on function move_games(uuid[], uuid) to authenticated;

-- 8) Spielernamen mit Konten verknüpfen ---------------------------------------------------------
alter table players add column if not exists user_id uuid references profiles(user_id) on delete set null;
create unique index if not exists players_group_user_key on players (group_id, user_id) where user_id is not null;
create or replace function check_player_link() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.user_id is not null and not exists (select 1 from memberships where user_id = new.user_id and group_id = new.group_id) then
    raise exception 'Nur Mitglieder dieser Runde können verknüpft werden';
  end if;
  return new;
end $$;
drop trigger if exists players_link_check on players;
create trigger players_link_check before insert or update of user_id, group_id on players for each row execute function check_player_link();

-- 9) Highscore: verknüpfte Namen zählen als eine Person über alle Runden ------------------------
create or replace function highscores()
returns table (player text, runde text, games_played int, best_win int, best_round int, mine boolean)
language sql security definer stable set search_path = public as $$
  with fin as (
    select g.id, g.group_id, g.winner, unnest(g.player_names) as player from games g where g.ended_at is not null
  ), tot as (
    select game_id, player, sum(points) as total, max(points) as best from rounds group by game_id, player
  ), x as (
    select f.*, t.total, t.best, coalesce(pl.user_id::text, f.group_id::text || '/' || f.player) as k
    from fin f
    left join tot t on t.game_id = f.id and t.player = f.player
    left join players pl on pl.group_id = f.group_id and pl.name = f.player
  )
  select mode() within group (order by x.player), string_agg(distinct gr.name, ' · '), count(*)::int,
         coalesce(max(case when x.winner = x.player then x.total end), 0)::int,
         coalesce(max(x.best), 0)::int,
         bool_or(in_my_groups(x.group_id))
  from x join groups gr on gr.id = x.group_id
  where exists (select 1 from my_groups())
  group by x.k
$$;

create or replace function photo_feed(p_limit int default 40, p_before timestamptz default null)
returns table (path text, created_at timestamptz, runde text, player_names text[], winner text, mine boolean)
language sql security definer stable set search_path = public as $$
  select gp.path, gp.created_at, gr.name, g.player_names, g.winner, in_my_groups(gp.group_id)
  from game_photos gp join games g on g.id = gp.game_id join groups gr on gr.id = gp.group_id
  where gp.path is not null and exists (select 1 from my_groups())
    and (p_before is null or gp.created_at < p_before)
  order by gp.created_at desc limit least(coalesce(p_limit, 40), 100)
$$;

-- Realtime auch für Fotos (Foto-Pflicht erkennt sich auf dem zweiten Handy)
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'game_photos') then
    alter publication supabase_realtime add table game_photos;
  end if;
end $$;
