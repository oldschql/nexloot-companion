-- =====================================================================
-- NexLoot – Berufe und Rezepte (Addon 0.31, Companion-App 1.9)
-- Einmal im Supabase "SQL Editor" ausführen (Run). Kann gefahrlos noch einmal ausgeführt werden.
-- Braucht die Grundeinrichtung aus nexloot.sql (Schreib-Passwort) und nexloot_gilde.sql (Gildenliste).
--
-- Das Addon merkt sich die Rezepte der Spieler (Berufsfenster einmal öffnen), die Offiziere sammeln sie.
-- Die Companion-App eines Offiziers lädt sie hoch: pro Spieler und Beruf eine Liste von Kennungen
-- ("i123" = hergestelltes Item, "s456" = Verzauberung/Zauber), dazu die Namen in der Spielsprache.
-- Die Webapp liest beides über nexloot_recipes (Rezeptsuche und Rezeptliste im Reiter "Gilde").
--
-- English: professions and recipes for the website (add-on 0.31, companion app 1.9).
-- Run once after nexloot.sql and nexloot_gilde.sql. Safe to run again.
-- =====================================================================

create table if not exists public.nexloot_recipes (
  guild  text   not null,
  name   text   not null,          -- Charakter
  prof   text   not null,          -- ALC, BS, ENC, ENG, LW, TAI, JC, INS, COO, FA, MIN
  skill  int,                      -- Stufe im Beruf
  at     bigint not null,          -- Stand des Spielers (wann sich seine Liste zuletzt geändert hat)
  h      text   not null default '', -- Prüfsumme der Liste (wie im Addon)
  ids    text   not null default '', -- "i123,s456,..." (leer = Beruf abgelegt)
  up_by  text,                     -- wer zuletzt hochgeladen hat
  up_at  bigint not null default (extract(epoch from now()))::bigint,
  primary key (guild, name, prof)
);

create table if not exists public.nexloot_recipe_names (
  guild  text not null,
  id     text not null,            -- i123 / s456
  lang   text not null,            -- Spielsprache des Offiziers (deDE, enUS, ...)
  name   text not null,
  primary key (guild, id, lang)
);

-- lesen darf jeder (Webapp), schreiben nur über die Funktion unten
alter table public.nexloot_recipes      enable row level security;
alter table public.nexloot_recipe_names enable row level security;
drop policy if exists "nexloot lesen" on public.nexloot_recipes;
create policy "nexloot lesen" on public.nexloot_recipes for select to anon, authenticated using (true);
drop policy if exists "nexloot lesen" on public.nexloot_recipe_names;
create policy "nexloot lesen" on public.nexloot_recipe_names for select to anon, authenticated using (true);
grant select on public.nexloot_recipes, public.nexloot_recipe_names to anon, authenticated;
revoke insert, update, delete on public.nexloot_recipes, public.nexloot_recipe_names from anon, authenticated;

-- ---------------------------------------------------------------------
-- Rezepte hochladen (Companion-App).
-- p_items: [{"n": Name, "p": "ENC", "s": 300, "at": Zeit, "h": Prüfsumme, "l": "i123,s456"}, ...]
--          {"n": Name, "p": "TAI", "at": Zeit, "del": true} = Beruf abgelegt (bleibt als leere Zeile stehen,
--          damit ein älterer Stand eines anderen Offiziers ihn nicht zurückbringt)
--          Eine Liste ersetzt die gespeicherte nur, wenn sie nicht älter ist ("at").
-- p_names: {"i123": "Name", ...}, p_lang: Sprache der Namen
-- Antwort: {"ok": true, "items": geändert, "names": Anzahl}
-- ---------------------------------------------------------------------
create or replace function public.nexloot_recipes_put(p_guild text, p_items jsonb, p_names jsonb, p_lang text, p_by text, p_secret text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  x    jsonb;
  nm   text;
  pr   text;
  sk   int;
  t    bigint;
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
    if jsonb_array_length(p_items) > 3000 then raise exception 'NexLoot: zu viele Rezeptlisten auf einmal'; end if;
    for x in select value from jsonb_array_elements(p_items) loop
      if jsonb_typeof(x) <> 'object' then continue; end if;
      nm := btrim(coalesce(x->>'n', ''));
      pr := coalesce(x->>'p', '');
      t  := case when (x->>'at') ~ '^\d{1,12}$' then (x->>'at')::bigint end;
      if nm = '' or length(nm) > 64 or pr !~ '^[A-Z]{2,3}$' or t is null or t < 1 then continue; end if;
      if coalesce(x->>'del', '') in ('true', '1') then
        l := ''; hh := ''; sk := null;
      else
        l  := coalesce(x->>'l', '');
        if l = '' or length(l) > 60000 or l !~ '^[is][0-9]{1,9}(,[is][0-9]{1,9})*$' then continue; end if;
        hh := left(coalesce(x->>'h', ''), 16);
        sk := case when (x->>'s') ~ '^\d{1,4}$' then least((x->>'s')::int, 1000) end;
      end if;
      insert into public.nexloot_recipes as r (guild, name, prof, skill, at, h, ids, up_by, up_at)
        values (p_guild, nm, pr, sk, t, hh, l, upby, (extract(epoch from now()))::bigint)
      on conflict (guild, name, prof) do update
        set skill = excluded.skill, at = excluded.at, h = excluded.h, ids = excluded.ids,
            up_by = excluded.up_by, up_at = excluded.up_at
        where excluded.at >= r.at and (excluded.ids <> r.ids or excluded.skill is distinct from r.skill or excluded.at > r.at);
      get diagnostics c = row_count;
      n := n + c;
    end loop;
  end if;
  lg := coalesce(nullif(btrim(coalesce(p_lang, '')), ''), 'enUS');
  if lg !~ '^[a-z]{2}[A-Z]{2}$' then lg := 'enUS'; end if;
  if p_names is not null and jsonb_typeof(p_names) = 'object' then
    with v as (
      select e.key as id, left(btrim(e.value #>> '{}'), 120) as nm
        from jsonb_each(p_names) e
       where e.key ~ '^[is][0-9]{1,9}$' and jsonb_typeof(e.value) = 'string' and btrim(e.value #>> '{}') <> ''
       limit 20000
    ), u as (
      insert into public.nexloot_recipe_names as r (guild, id, lang, name)
        select p_guild, v.id, lg, v.nm from v
      on conflict (guild, id, lang) do update set name = excluded.name where r.name <> excluded.name
      returning 1
    )
    select count(*) into k from u;
  end if;
  return jsonb_build_object('ok', true, 'items', n, 'names', k);
end $$;

revoke all on function public.nexloot_recipes_put(text, jsonb, jsonb, text, text, text) from public;
grant execute on function public.nexloot_recipes_put(text, jsonb, jsonb, text, text, text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- Für die Webapp: alle Rezepte einer Gilde in einem Stück (die Tabellen haben schnell mehr als 1000 Zeilen)
-- Antwort: {"r": [{"n": Name, "p": "ENC", "s": 300, "at": Zeit, "l": "i123,s456"}, ...],
--           "names": {"deDE": {"i123": "Name", ...}, "enUS": {...}}}
-- Nur Spieler, die laut Gildenliste noch in der Gilde sind.
-- ---------------------------------------------------------------------
create or replace function public.nexloot_recipes(p_guild text)
returns jsonb
language sql stable security definer
set search_path = public, extensions
as $$
  select jsonb_build_object(
    'r', coalesce((
      select jsonb_agg(jsonb_build_object('n', r.name, 'p', r.prof, 's', r.skill, 'at', r.at, 'l', r.ids) order by r.name, r.prof)
        from public.nexloot_recipes r
       where r.guild = p_guild and r.ids <> ''
         and not exists (select 1 from public.nexloot_members m where m.guild = r.guild and m.name = r.name and not m.in_guild)
    ), '[]'::jsonb),
    'names', coalesce((
      select jsonb_object_agg(g.lang, g.m) from (
        select n.lang, jsonb_object_agg(n.id, n.name) as m
          from public.nexloot_recipe_names n where n.guild = p_guild group by n.lang
      ) g
    ), '{}'::jsonb)
  );
$$;

revoke all on function public.nexloot_recipes(text) from public;
grant execute on function public.nexloot_recipes(text) to anon, authenticated;
