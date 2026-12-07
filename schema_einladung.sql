-- 10τSEND: Einladungs-Liste (nach schema.sql ausführen)
-- Nur E-Mail-Adressen auf dieser Liste kommen an die Daten.
-- Konten dürfen sich zwar alle anlegen, sehen aber ohne Freigabe nichts.

create table allowed_emails (
  email text primary key
);
-- Absichtlich keine Policy: über die App ist die Liste unsichtbar.
alter table allowed_emails enable row level security;

create or replace function is_allowed()
returns boolean
language sql
security definer
stable
set search_path = public
as $$
  select exists (
    select 1 from allowed_emails
    where lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
  );
$$;

-- Alte "alle eingeloggten" Regeln durch "nur Freigegebene" ersetzen
drop policy "auth all" on players;
drop policy "auth all" on games;
drop policy "auth all" on rounds;
drop policy "auth all" on notes;

create policy "allowed all" on players for all to authenticated using (is_allowed()) with check (is_allowed());
create policy "allowed all" on games   for all to authenticated using (is_allowed()) with check (is_allowed());
create policy "allowed all" on rounds  for all to authenticated using (is_allowed()) with check (is_allowed());
create policy "allowed all" on notes   for all to authenticated using (is_allowed()) with check (is_allowed());

-- ▼▼▼ HIER eure beiden E-Mail-Adressen eintragen (Anführungszeichen behalten) ▼▼▼
insert into allowed_emails (email) values
  ('alexanderschliephake@googlemail.com'),
  ('carolinafriedrich@icloud.com');
