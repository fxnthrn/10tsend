-- 10τSEND Update v5: Einladungen per E-Mail aus dem Admin-Bereich
-- Admin gibt E-Mail (+ optional Name und Runde) ein -> Einladung wird gespeichert und
-- per Resend verschickt. Wer sich mit dieser Adresse registriert, ist sofort freigegeben.
-- Hinweis: Mit dem Resend-Testabsender (onboarding@resend.dev) darf Resend nur an die eigene
-- Adresse senden. Dann öffnet die App ersatzweise die Mail-App mit fertiger Einladung.
-- Mit eigener, in Resend bestätigter Domain: app_config 'mail_from' setzen, z. B.
--   insert into app_config values ('mail_from','10τSEND <einladung@deine-domain.de>')
--   on conflict (key) do update set value = excluded.value;

create table if not exists invites (
  email text primary key,                                   -- immer klein geschrieben
  name text,
  group_id uuid references groups(id) on delete set null,   -- null = eigene neue Runde
  token uuid not null unique default gen_random_uuid(),
  invited_by uuid references profiles(user_id) on delete set null,
  invited_at timestamptz not null default now(),
  mail_request bigint,
  used_at timestamptz
);
alter table invites enable row level security;   -- ohne Policy: nur über Funktionen

-- Einladung anlegen/erneuern und Mail anstoßen
create or replace function admin_invite(p_email text, p_name text default null, p_group uuid default null)
returns table (token uuid, request_id bigint)
language plpgsql security definer set search_path = public, extensions as $$
declare em text; nm text; tok uuid; k text; adm text; base text; frm text; who text; req bigint; link text;
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  em := lower(trim(p_email));
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Bitte eine gültige E-Mail-Adresse eingeben'; end if;
  if exists (select 1 from profiles where lower(email) = em) then raise exception 'Diese Adresse hat schon ein Konto'; end if;
  nm := nullif(trim(coalesce(p_name, '')), '');

  insert into invites (email, name, group_id, invited_by, invited_at, used_at)
  values (em, nm, p_group, auth.uid(), now(), null)
  on conflict (email) do update set name = excluded.name, group_id = excluded.group_id,
    invited_by = excluded.invited_by, invited_at = now(), used_at = null
  returning invites.token into tok;

  select value into k    from app_config where key = 'resend_key';
  select value into adm  from app_config where key = 'admin_email';
  select value into base from app_config where key = 'app_url';
  select value into frm  from app_config where key = 'mail_from';
  select coalesce(display_name, 'Alex') into who from profiles where user_id = auth.uid();
  base := coalesce(base, 'https://fxnthrn.github.io/10tsend/');
  link := base || '?einladung=' || tok;

  if k is not null then
    begin
      req := net.http_post(
        url := 'https://api.resend.com/emails',
        headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
        body := jsonb_build_object(
          'from', coalesce(frm, '10τSEND <onboarding@resend.dev>'),
          'to', jsonb_build_array(em),
          'reply_to', adm,
          'subject', who || ' lädt dich zu 10τSEND ein 🎲',
          'html', '<div style="font-family:-apple-system,Helvetica,Arial,sans-serif;font-size:16px;line-height:1.5;color:#241c52">'
            || '<p>Hallo' || coalesce(' ' || replace(replace(nm, '<', ''), '>', ''), '') || ',</p>'
            || '<p><b>' || replace(replace(who, '<', ''), '>', '') || '</b> lädt dich zu <b>10τSEND</b> ein, der App für unser Würfelspiel 10.000.</p>'
            || '<p><a href="' || link || '" style="display:inline-block;background:#ff8fc0;color:#2a1030;padding:12px 18px;border-radius:12px;text-decoration:none;font-weight:bold">Einladung annehmen</a></p>'
            || '<ol><li>Link öffnen und mit dieser E-Mail-Adresse ein Konto erstellen.</li>'
            || '<li>iPhone: in Safari auf Teilen tippen, dann „Zum Home-Bildschirm“.</li></ol>'
            || '<p style="color:#6a5cb5;font-size:13px">Falls der Knopf nicht geht: ' || link || '</p></div>'
        ));
    exception when others then req := null;
    end;
  end if;
  update invites set mail_request = req where email = em;
  return query select tok, req;
end $$;

-- Ergebnis des Mailversands: 'pending' | 'sent' | 'failed: …' | 'none'
create or replace function admin_invite_status(p_req bigint) returns text
language plpgsql security definer stable set search_path = public, extensions as $$
declare sc int; body text; err text;
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  if p_req is null then return 'none'; end if;
  select status_code, content, error_msg into sc, body, err from net._http_response where id = p_req;
  if not found then return 'pending'; end if;
  if sc between 200 and 299 then return 'sent'; end if;
  return 'failed: ' || coalesce(left(body, 300), err, sc::text);
end $$;

create or replace function admin_invites()
returns table (email text, name text, group_name text, token uuid, invited_at timestamptz)
language plpgsql security definer stable set search_path = public as $$
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  return query select i.email, i.name, coalesce(g.name, 'Eigene neue Runde'), i.token, i.invited_at
    from invites i left join groups g on g.id = i.group_id
    where i.used_at is null order by i.invited_at desc;
end $$;

create or replace function admin_invite_delete(p_email text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'nicht erlaubt'; end if;
  delete from invites where email = lower(trim(p_email));
end $$;

-- Für die Registrierungsseite (ohne Login): E-Mail und Name zum Link vorausfüllen
create or replace function invite_info(p_token uuid)
returns table (email text, name text, used boolean)
language sql security definer stable set search_path = public as $$
  select i.email, i.name, i.used_at is not null from invites i where i.token = p_token;
$$;

grant execute on function admin_invite(text, text, uuid), admin_invite_status(bigint), admin_invites(),
  admin_invite_delete(text) to authenticated;
grant execute on function invite_info(uuid) to anon, authenticated;

-- Neue Konten: Eingeladene sofort freigeben (gewählte Runde oder eigene neue)
create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare gid uuid; nm text; inv invites%rowtype;
begin
  nm := coalesce(nullif(trim(new.raw_user_meta_data ->> 'display_name'), ''), split_part(new.email, '@', 1));
  select * into inv from invites where email = lower(new.email);
  if found then
    gid := inv.group_id;
    if gid is null then insert into groups(name) values (nm) returning id into gid; end if;
    insert into profiles (user_id, email, display_name, status, group_id) values (new.id, new.email, nm, 'approved', gid);
    update invites set used_at = now() where email = inv.email;
  elsif exists (select 1 from allowed_emails where lower(email) = lower(new.email)) then
    select group_id into gid from profiles where is_admin order by created_at limit 1;
    insert into profiles (user_id, email, display_name, status, group_id) values (new.id, new.email, nm, 'approved', gid);
  else
    insert into profiles (user_id, email, display_name, status) values (new.id, new.email, nm, 'pending');
  end if;
  return new;
end $$;
