-- =====================================================================
-- NexLoot – Loot Council (ab Addon 0.50 / Companion-App 1.13 / Webapp 0.50)
-- Einmal komplett im Supabase "SQL Editor" ausführen (Run). Kein Passwort nötig.
-- Das Skript kann gefahrlos noch einmal ausgeführt werden.
-- Braucht die Grundeinrichtung aus nexloot.sql, nexloot_gilde.sql und nexloot_konten.sql.
--
-- Was es macht:
--  1. Schaltet den wöchentlichen Coin-Verfall ab. Die Coins bleiben gespeichert, werden nur nicht mehr weniger.
--  2. Prio-Listen: jeder Spieler bis zu 10 Items. Lesen darf jeder (wie die Webapp), ändern in der Webapp nur
--     die eigenen Charaktere (mit Discord angemeldet und verknüpft) – Offiziere jede. Aus dem Spiel kommen sie
--     über die Companion-App (mit dem Schreib-Passwort).
--  3. Stimmen des Loot Council je Session (kommen über die Companion-App). Sehen können sie nur Offiziere.
--  4. Anwesenheit: wann jemand der Gilde beigetreten ist und welcher alte Charakter für welchen neuen zählt (Reroll),
--     kommt aus dem Spiel über die Companion-App in den Stand der Webapp (data.joined, data.moved). Ändert sonst nichts.
--
-- Prüfen, ob der Verfall aus ist:   select jobname, schedule, active from cron.job;   (kein "nexloot-verfall" mehr)
--
-- English: loot council and priority lists (add-on 0.50, companion app 1.13, website 0.50).
-- Turns off the weekly coin decay, sets up priority lists (up to 10 items per player), council votes,
-- join dates and rerolls for attendance. Run once after nexloot.sql, nexloot_gilde.sql and nexloot_konten.sql.
-- No password needed. Safe to run again.
-- =====================================================================

-- Fehlt die Grundeinrichtung, hier mit einem klaren Hinweis aufhören
do $$
begin
  if to_regclass('public.nexloot_state') is null or to_regclass('public.nexloot_users') is null or to_regclass('public.nexloot_links') is null then
    raise exception 'NexLoot: Zuerst nexloot.sql, nexloot_gilde.sql und nexloot_konten.sql ausführen, dann diese Datei. (English: run nexloot.sql, nexloot_gilde.sql and nexloot_konten.sql first, then this file.)';
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 1. Coin-Verfall aus (Zeitplan entfernen). Zurück zu Coins: "alt - nur fuer Coins\nexloot_verfall.sql" ausführen.
-- ---------------------------------------------------------------------
do $$
begin
  if to_regclass('cron.job') is not null then
    perform cron.unschedule(jobid) from cron.job where jobname = 'nexloot-verfall';
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 2. Prio-Listen
-- ---------------------------------------------------------------------
create table if not exists public.nexloot_prio (
  guild       text        not null,
  char_name   text        not null,                 -- Charakter "Vorname Nachname"
  at          bigint      not null default 0,       -- letzte Änderung (Unix-Zeit, Server); die neuere Liste gewinnt
  by_name     text,                                 -- wer sie geändert hat (Charakter oder Discord-Name)
  l           int[]       not null default '{}',    -- Item-IDs, oben = am dringendsten, höchstens 10
  h           int[]       not null default '{}',    -- "habe ich" von Hand
  updated_at  timestamptz not null default now(),
  primary key (guild, char_name)
);
alter table public.nexloot_prio enable row level security;
revoke all on public.nexloot_prio from anon, authenticated;

-- (intern) Liste bereinigen: nur positive Zahlen, ohne doppelte, Reihenfolge bleibt, höchstens n
create or replace function public.nexloot_prio_clean(p jsonb, n int default 10)
returns int[]
language plpgsql immutable
as $$
declare
  out int[] := '{}';
  e jsonb;
  v bigint;
begin
  if p is null or jsonb_typeof(p) <> 'array' then return out; end if;
  for e in select value from jsonb_array_elements(p) loop
    if jsonb_typeof(e) <> 'number' then continue; end if;
    v := floor((e #>> '{}')::numeric)::bigint;
    if v <= 0 or v > 2147483647 or v::int = any(out) then continue; end if;
    out := out || v::int;
    if coalesce(array_length(out, 1), 0) >= n then exit; end if;
  end loop;
  return out;
end $$;

-- Alle Listen der Gilde: {"Name": {"at": ..., "by": "...", "l": [ids], "h": [ids]}} – lesen darf jeder
create or replace function public.nexloot_prio_list(p_guild text)
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select coalesce(jsonb_object_agg(char_name, jsonb_build_object('at', at, 'by', by_name, 'l', to_jsonb(l), 'h', to_jsonb(h))
                  order by char_name), '{}'::jsonb)
    from public.nexloot_prio where guild = p_guild
$$;

-- Companion-App: Listen aus dem Spiel. Übernommen wird nur, was neuer ist als in der Datenbank.
-- p_lists = {"Name": {"at": ..., "by": "...", "l": [ids], "h": [ids]}, ...}. Antwort: {"ok": true, "n": übernommen}
create or replace function public.nexloot_prio_push(p_guild text, p_lists jsonb, p_secret text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  r record;
  a bigint;
  cnt int := 0;
  l int[];
  h int[];
begin
  perform public.nexloot_check(p_guild, p_secret);
  if p_lists is null or jsonb_typeof(p_lists) <> 'object' then raise exception 'NexLoot: ungültige Daten'; end if;
  for r in select key, value from jsonb_each(p_lists) loop
    if r.key is null or length(r.key) < 2 or length(r.key) > 64 or jsonb_typeof(r.value) <> 'object' then continue; end if;
    a := floor(coalesce((r.value->>'at')::numeric, 0))::bigint;
    if a <= 0 then continue; end if;
    l := public.nexloot_prio_clean(r.value->'l', 10);
    h := array(select x from unnest(public.nexloot_prio_clean(r.value->'h', 10)) x where x = any(l));
    insert into public.nexloot_prio as p (guild, char_name, at, by_name, l, h, updated_at)
      values (p_guild, r.key, a, left(coalesce(r.value->>'by', r.key), 64), l, h, now())
      on conflict (guild, char_name) do update
        set at = excluded.at, by_name = excluded.by_name, l = excluded.l, h = excluded.h, updated_at = now()
        where p.at < excluded.at;
    if found then cnt := cnt + 1; end if;
  end loop;
  return jsonb_build_object('ok', true, 'n', cnt);
end $$;

-- Webapp: eine Liste ändern – die eigenen (verknüpften) Charaktere, Offiziere jede.
-- p_l = Items (oben = am dringendsten), p_h = davon "habe ich". Antwort: die neue Liste.
create or replace function public.nexloot_prio_set(p_guild text, p_char text, p_l jsonb, p_h jsonb)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  u public.nexloot_users;
  own boolean;
  old bigint;
  a bigint;
  l int[];
  h int[];
begin
  u := public.nexloot_touch(p_guild);
  own := exists (select 1 from public.nexloot_links where guild = p_guild and char_name = p_char and discord_id = u.discord_id);
  if not own and u.role <> 'officer' then
    raise exception 'NexLoot: nur für deine eigenen Charaktere (erst unter „Mein Charakter“ verknüpfen)' using errcode = '42501';
  end if;
  if not own and not public.nexloot_known_char(p_guild, p_char) then raise exception 'NexLoot: unbekannter Charakter'; end if;
  if jsonb_typeof(p_l) = 'array' and jsonb_array_length(p_l) > 10 then raise exception 'NexLoot: höchstens 10 Items'; end if;
  l := public.nexloot_prio_clean(p_l, 10);
  h := array(select x from unnest(public.nexloot_prio_clean(p_h, 10)) x where x = any(l));
  select at into old from public.nexloot_prio where guild = p_guild and char_name = p_char for update;
  a := greatest(extract(epoch from now())::bigint, coalesce(old, 0) + 1);
  insert into public.nexloot_prio as p (guild, char_name, at, by_name, l, h, updated_at)
    values (p_guild, p_char, a, left(case when own then p_char else coalesce(u.name, 'Offizier') end, 64), l, h, now())
    on conflict (guild, char_name) do update
      set at = excluded.at, by_name = excluded.by_name, l = excluded.l, h = excluded.h, updated_at = now();
  return jsonb_build_object('char', p_char, 'at', a, 'by', case when own then p_char else u.name end, 'l', to_jsonb(l), 'h', to_jsonb(h));
end $$;

-- ---------------------------------------------------------------------
-- 3. Stimmen des Loot Council (je Session: Item, Gewinner, wer für wen gestimmt hat) – nur für Offiziere
-- ---------------------------------------------------------------------
create table if not exists public.nexloot_votes (
  guild       text        not null,
  host        text        not null,
  sid         bigint      not null,
  items       jsonb       not null default '[]'::jsonb,  -- [{"id": 16813, "w": "Gewinner", "v": {"Council-Mitglied": "Kandidat", ...}}, ...]
  updated_at  timestamptz not null default now(),
  primary key (guild, host, sid)
);
alter table public.nexloot_votes enable row level security;
revoke all on public.nexloot_votes from anon, authenticated;

-- Companion-App: Stimmen aus dem Spiel. p_votes = [{"host": ..., "sid": ..., "items": [...]}, ...]
create or replace function public.nexloot_votes_push(p_guild text, p_votes jsonb, p_secret text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  e jsonb;
  cnt int := 0;
begin
  perform public.nexloot_check(p_guild, p_secret);
  if p_votes is null or jsonb_typeof(p_votes) <> 'array' or jsonb_array_length(p_votes) > 300 then raise exception 'NexLoot: ungültige Daten'; end if;
  for e in select value from jsonb_array_elements(p_votes) loop
    if jsonb_typeof(e) <> 'object' or coalesce(e->>'host', '') = '' or jsonb_typeof(e->'sid') <> 'number'
       or jsonb_typeof(e->'items') <> 'array' or jsonb_array_length(e->'items') > 200 then continue; end if;
    insert into public.nexloot_votes as v (guild, host, sid, items, updated_at)
      values (p_guild, left(e->>'host', 64), floor((e->>'sid')::numeric)::bigint, e->'items', now())
      on conflict (guild, host, sid) do update set items = excluded.items, updated_at = now()
      where v.items is distinct from excluded.items;
    if found then cnt := cnt + 1; end if;
  end loop;
  delete from public.nexloot_votes where guild = p_guild and updated_at < now() - interval '400 days';
  return jsonb_build_object('ok', true, 'n', cnt);
end $$;

-- Webapp (nur Offiziere): alle Stimmen der Gilde
create or replace function public.nexloot_votes(p_guild text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
begin
  perform public.nexloot_need_officer(p_guild);
  return coalesce((select jsonb_agg(jsonb_build_object('host', host, 'sid', sid, 'items', items) order by sid desc)
                     from public.nexloot_votes where guild = p_guild), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- 4. Anwesenheit im Stand der Webapp (nexloot_state), ohne den Stand zu ändern:
--    data.joined = {"Name": Unix-Zeit des Beitritts} – bei zwei Werten gilt der frühere (wie im Spiel)
--    data.moved  = {"Alter Charakter": {"to": "Neuer", "at": Zeit, "by": "wer"}} – Reroll, je Name gilt der neuere ("to": "" = aufgehoben)
--    Beides kommt auch mit jedem neuen Stand (nexloot_push). Antwort: {"ok": true, "n": geänderte Einträge}
-- ---------------------------------------------------------------------
drop function if exists public.nexloot_joined_add(text, jsonb, text); -- (Vorabversion vom 2.12.)
create or replace function public.nexloot_meta_add(p_guild text, p_joined jsonb, p_moved jsonb, p_secret text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  cj jsonb;
  cm jsonb;
  rj jsonb;
  rm jsonb;
  k text;
  v jsonb;
  o jsonb;
  t bigint;
  n int := 0;
begin
  perform public.nexloot_check(p_guild, p_secret);
  if (p_joined is not null and jsonb_typeof(p_joined) <> 'object') or (p_moved is not null and jsonb_typeof(p_moved) <> 'object')
     or (select count(*) from jsonb_object_keys(coalesce(p_joined, '{}'::jsonb))) > 2000
     or (select count(*) from jsonb_object_keys(coalesce(p_moved, '{}'::jsonb))) > 500 then
    raise exception 'NexLoot: ungültige Daten';
  end if;
  select data->'joined', data->'moved' into cj, cm from public.nexloot_state where guild = p_guild for update;
  if not found then return jsonb_build_object('ok', false, 'n', 0); end if;
  if cj is null or jsonb_typeof(cj) <> 'object' then cj := '{}'::jsonb; end if;
  if cm is null or jsonb_typeof(cm) <> 'object' then cm := '{}'::jsonb; end if;
  rj := cj;
  rm := cm;
  for k, v in select key, value from jsonb_each(coalesce(p_joined, '{}'::jsonb)) loop
    if jsonb_typeof(v) <> 'number' or length(k) < 2 or length(k) > 64 then continue; end if;
    t := floor((v #>> '{}')::numeric)::bigint;
    if t is null or t <= 0 then continue; end if;
    if coalesce(jsonb_typeof(rj->k), '') = 'number' and (rj->>k)::numeric <= t then continue; end if;
    rj := rj || jsonb_build_object(k, t);
    n := n + 1;
  end loop;
  for k, v in select key, value from jsonb_each(coalesce(p_moved, '{}'::jsonb)) loop
    if jsonb_typeof(v) <> 'object' or length(k) < 2 or length(k) > 64 or coalesce(jsonb_typeof(v->'at'), '') <> 'number'
       or coalesce(jsonb_typeof(v->'to'), 'string') <> 'string' or length(coalesce(v->>'to', '')) > 64 then continue; end if;
    t := floor((v->>'at')::numeric)::bigint;
    if t is null or t <= 0 then continue; end if;
    o := rm->k;
    if coalesce(jsonb_typeof(o), '') = 'object' and coalesce(jsonb_typeof(o->'at'), '') = 'number'
       and ((o->>'at')::numeric > t or ((o->>'at')::numeric = t and coalesce(o->>'to', '') >= coalesce(v->>'to', '') collate "C")) then continue; end if;
    rm := rm || jsonb_build_object(k, jsonb_strip_nulls(jsonb_build_object('to', coalesce(v->>'to', ''), 'at', t, 'by', left(v->>'by', 64))));
    n := n + 1;
  end loop;
  if n > 0 then
    update public.nexloot_state set data = data || jsonb_build_object('joined', rj, 'moved', rm), updated_at = now() where guild = p_guild;
  end if;
  return jsonb_build_object('ok', true, 'n', n);
end $$;

-- Rechte: lesen (Prio) darf jeder, alles andere nur über die Funktionen
revoke all on function public.nexloot_prio_clean(jsonb, int) from public, anon, authenticated;
revoke all on function public.nexloot_prio_list(text) from public;
revoke all on function public.nexloot_prio_push(text, jsonb, text) from public;
revoke all on function public.nexloot_prio_set(text, text, jsonb, jsonb) from public, anon;
revoke all on function public.nexloot_votes_push(text, jsonb, text) from public;
revoke all on function public.nexloot_votes(text) from public, anon;
revoke all on function public.nexloot_meta_add(text, jsonb, jsonb, text) from public;
grant execute on function public.nexloot_prio_list(text) to anon, authenticated;
grant execute on function public.nexloot_prio_push(text, jsonb, text) to anon, authenticated;
grant execute on function public.nexloot_prio_set(text, text, jsonb, jsonb) to authenticated;
grant execute on function public.nexloot_votes_push(text, jsonb, text) to anon, authenticated;
grant execute on function public.nexloot_votes(text) to authenticated;
grant execute on function public.nexloot_meta_add(text, jsonb, jsonb, text) to anon, authenticated;

-- Fertig: zur Kontrolle
create or replace function pg_temp.nexloot_verfall_status() returns text language plpgsql as $$
begin
  if to_regclass('cron.job') is null then return 'kein Zeitplan vorhanden'; end if;
  if exists (select 1 from cron.job where jobname = 'nexloot-verfall') then return 'LÄUFT NOCH (bitte melden)'; end if;
  return 'aus';
end $$;
select 'NexLoot Loot Council eingerichtet – Coin-Verfall: ' || pg_temp.nexloot_verfall_status() as status;
