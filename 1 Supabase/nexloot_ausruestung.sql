-- =====================================================================
-- NexLoot – Ausrüstung (Addon 0.35, Companion-App 1.10)
-- Einmal im Supabase "SQL Editor" ausführen (Run). Kann gefahrlos noch einmal ausgeführt werden.
-- Braucht die Grundeinrichtung aus nexloot.sql (Schreib-Passwort) und nexloot_gilde.sql (Gildenliste).
--
-- Das Addon liest die angelegte Ausrüstung jedes Spielers (Items mit Itemlevel, Seltenheit und Verzauberung),
-- die Offiziere sammeln sie, die Companion-App eines Offiziers lädt sie hoch. Die Webapp zeigt sie im Reiter
-- "Gilde" (Ausrüstung zum Aufklappen) und im Raid-Planer (Itemlevel und fehlende Verzauberungen auf jeder Karte).
-- Lesen darf jeder, der die Webapp öffnet (wie die Gildenliste) - im Spiel kann sie sich ohnehin jeder ansehen.
--
-- English: equipped gear for the guild tab and the raid planner (add-on 0.35, companion app 1.10).
-- Run once after nexloot.sql and nexloot_gilde.sql. Safe to run again.
-- =====================================================================

create table if not exists public.nexloot_gear (
  guild  text   not null,
  name   text   not null,              -- Charakter
  at     bigint not null,              -- wann sich die Ausrüstung zuletzt geändert hat
  seen   bigint not null default 0,    -- wann ein Offizier sie zuletzt so gesehen hat (bestätigt)
  h      text   not null default '',   -- Prüfsumme (wie im Addon)
  items  text   not null default '',   -- "Platz:Item:Verzauberung:Itemlevel:Seltenheit[:Zufallswert],..."
  up_by  text,                         -- wer zuletzt hochgeladen hat
  up_at  bigint not null default (extract(epoch from now()))::bigint,
  primary key (guild, name)
);

create table if not exists public.nexloot_gear_names (
  guild  text not null,
  id     text not null,                -- i123 = Item, e456 = Verzauberung
  lang   text not null,                -- Spielsprache des Offiziers (deDE, enUS, ...)
  name   text not null,
  primary key (guild, id, lang)
);

-- lesen darf jeder (Webapp), schreiben nur über die Funktion unten
alter table public.nexloot_gear       enable row level security;
alter table public.nexloot_gear_names enable row level security;
drop policy if exists "nexloot lesen" on public.nexloot_gear;
create policy "nexloot lesen" on public.nexloot_gear for select to anon, authenticated using (true);
drop policy if exists "nexloot lesen" on public.nexloot_gear_names;
create policy "nexloot lesen" on public.nexloot_gear_names for select to anon, authenticated using (true);
grant select on public.nexloot_gear, public.nexloot_gear_names to anon, authenticated;
revoke insert, update, delete on public.nexloot_gear, public.nexloot_gear_names from anon, authenticated;

-- ---------------------------------------------------------------------
-- Ausrüstung hochladen (Companion-App).
-- p_items: [{"n": Name, "at": Zeit, "v": zuletzt bestätigt, "h": Prüfsumme, "l": "1:16866:0:66:4,16:18832:1900:70:4"}, ...]
--          Eine Liste ersetzt die gespeicherte nur, wenn sie nicht älter ist ("at"); "v" rückt nur vor.
-- p_names: {"i16866": "Helm der Macht", "e1900": "Kreuzfahrer", ...}, p_lang: Sprache der Namen
-- Antwort: {"ok": true, "items": geändert, "names": Anzahl}
-- ---------------------------------------------------------------------
create or replace function public.nexloot_gear_put(p_guild text, p_items jsonb, p_names jsonb, p_lang text, p_by text, p_secret text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  x    jsonb;
  nm   text;
  t    bigint;
  v    bigint;
  l    text;
  hh   text;
  lg   text;
  n    int := 0;
  k    int := 0;
  c    int;
  upby text := left(coalesce(p_by, ''), 64);
begin
  perform public.nexloot_check(p_guild, p_secret);
  if p_items is not null and jsonb_typeof(p_items) = 'array' then
    if jsonb_array_length(p_items) > 2000 then raise exception 'NexLoot: zu viele Listen auf einmal'; end if;
    for x in select value from jsonb_array_elements(p_items) loop
      if jsonb_typeof(x) <> 'object' then continue; end if;
      nm := btrim(coalesce(x->>'n', ''));
      t  := case when (x->>'at') ~ '^\d{1,12}$' then (x->>'at')::bigint end;
      v  := case when (x->>'v') ~ '^\d{1,12}$' then (x->>'v')::bigint else 0 end;
      l  := coalesce(x->>'l', '');
      if nm = '' or length(nm) > 64 or t is null or t < 1 then continue; end if;
      if length(l) > 2000 or l !~ '^\d{1,2}:\d{1,9}:\d{1,7}:\d{1,4}:\d(:-?\d{1,7})?(,\d{1,2}:\d{1,9}:\d{1,7}:\d{1,4}:\d(:-?\d{1,7})?){0,18}$' then continue; end if;
      hh := left(coalesce(x->>'h', ''), 16);
      insert into public.nexloot_gear as r (guild, name, at, seen, h, items, up_by, up_at)
        values (p_guild, nm, t, greatest(v, 0), hh, l, upby, (extract(epoch from now()))::bigint)
      on conflict (guild, name) do update
        set at = excluded.at, h = excluded.h, items = excluded.items, seen = greatest(r.seen, excluded.seen),
            up_by = excluded.up_by, up_at = excluded.up_at
        where excluded.at > r.at or (excluded.at = r.at and (excluded.items <> r.items or excluded.seen > r.seen));
      get diagnostics c = row_count;
      n := n + c;
    end loop;
  end if;
  lg := coalesce(nullif(btrim(coalesce(p_lang, '')), ''), 'enUS');
  if lg !~ '^[a-z]{2}[A-Z]{2}$' then lg := 'enUS'; end if;
  if p_names is not null and jsonb_typeof(p_names) = 'object' then
    with w as (
      select e.key as id, left(btrim(e.value #>> '{}'), 120) as nm
        from jsonb_each(p_names) e
       where e.key ~ '^[ie][0-9]{1,9}$' and jsonb_typeof(e.value) = 'string' and btrim(e.value #>> '{}') <> ''
       limit 20000
    ), u as (
      insert into public.nexloot_gear_names as r (guild, id, lang, name)
        select p_guild, w.id, lg, w.nm from w
      on conflict (guild, id, lang) do update set name = excluded.name where r.name <> excluded.name
      returning 1
    )
    select count(*) into k from u;
  end if;
  return jsonb_build_object('ok', true, 'items', n, 'names', k);
end $$;

revoke all on function public.nexloot_gear_put(text, jsonb, jsonb, text, text, text) from public;
grant execute on function public.nexloot_gear_put(text, jsonb, jsonb, text, text, text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- Für die Webapp: die Ausrüstung einer Gilde in einem Stück
-- Antwort: {"g": [{"n": Name, "at": Zeit, "v": bestätigt, "l": "1:16866:0:66:4,..."}, ...],
--           "names": {"deDE": {"i16866": "Helm der Macht", "e1900": "Kreuzfahrer", ...}, "enUS": {...}}}
-- Nur Spieler, die laut Gildenliste noch in der Gilde sind.
-- ---------------------------------------------------------------------
create or replace function public.nexloot_gear(p_guild text)
returns jsonb
language sql stable security definer
set search_path = public, extensions
as $$
  select jsonb_build_object(
    'g', coalesce((
      select jsonb_agg(jsonb_build_object('n', g.name, 'at', g.at, 'v', g.seen, 'l', g.items) order by g.name)
        from public.nexloot_gear g
       where g.guild = p_guild and g.items <> ''
         and not exists (select 1 from public.nexloot_members m where m.guild = g.guild and m.name = g.name and not m.in_guild)
    ), '[]'::jsonb),
    'names', coalesce((
      select jsonb_object_agg(x.lang, x.m) from (
        select n.lang, jsonb_object_agg(n.id, n.name) as m
          from public.nexloot_gear_names n where n.guild = p_guild group by n.lang
      ) x
    ), '{}'::jsonb)
  );
$$;

revoke all on function public.nexloot_gear(text) from public;
grant execute on function public.nexloot_gear(text) to anon, authenticated;
