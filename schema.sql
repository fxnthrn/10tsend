-- 10.000 Würfel-App: Datenbank-Schema für Supabase
-- Im Supabase-Dashboard unter "SQL Editor" einfügen und auf "Run" klicken.

create table players (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  created_at timestamptz not null default now()
);

create table games (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  ended_at timestamptz,
  target int not null default 10000,
  winner text,
  player_names text[] not null
);

create table rounds (
  id uuid primary key default gen_random_uuid(),
  game_id uuid not null references games(id) on delete cascade,
  player text not null,
  points int not null check (points >= 0),
  created_at timestamptz not null default now()
);

create table notes (
  key text primary key,
  value text not null default ''
);

-- Nur eingeloggte Nutzer dürfen lesen und schreiben
alter table players enable row level security;
alter table games   enable row level security;
alter table rounds  enable row level security;
alter table notes   enable row level security;

create policy "auth all" on players for all to authenticated using (true) with check (true);
create policy "auth all" on games   for all to authenticated using (true) with check (true);
create policy "auth all" on rounds  for all to authenticated using (true) with check (true);
create policy "auth all" on notes   for all to authenticated using (true) with check (true);

-- Live-Updates: Einträge erscheinen sofort auf dem anderen Handy
alter publication supabase_realtime add table players, games, rounds, notes;
