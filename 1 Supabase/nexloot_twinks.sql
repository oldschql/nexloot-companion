-- =====================================================================
-- NexLoot – Twinks: verknüpfte Charaktere gemeinsam online (Webapp ab 0.33)
-- Einmal im Supabase "SQL Editor" ausführen (Run). Kann gefahrlos noch einmal ausgeführt werden.
-- Braucht nexloot_gilde.sql (Gildenliste) und nexloot_konten.sql (Verknüpfung mit Discord).
--
-- Die Webapp fragt damit, welche Charaktere zum selben Discord-Konto gehören. Ist einer davon online,
-- zeigt sie die anderen als „online als <Name>“ (Reiter „Berufe“ und „Gilde“).
-- Heraus kommen nur Charakternamen in Gruppen – keine Discord-Namen oder -Kennungen – und nur
-- Charaktere, die laut Gildenliste noch in der Gilde sind.
--
-- English: alts that belong to the same Discord account count as online together on the website
-- (professions and guild tabs). Run once after nexloot_gilde.sql and nexloot_konten.sql. Safe to run again.
-- =====================================================================

-- Fehlt die Gildenliste oder die Discord-Verknüpfung, hier mit einem klaren Hinweis aufhören
do $$
begin
  if to_regclass('public.nexloot_members') is null or to_regclass('public.nexloot_links') is null then
    raise exception 'NexLoot: Zuerst nexloot_gilde.sql und nexloot_konten.sql ausführen, dann diese Datei. (English: run nexloot_gilde.sql and nexloot_konten.sql first, then this file.)';
  end if;
end $$;

-- Antwort: [["Main", "Twink", ...], ...] – pro Discord-Konto eine Gruppe (nur ab zwei Charakteren),
-- der Lieblings-Charakter zuerst
create or replace function public.nexloot_twinks(p_guild text)
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(g.names order by g.names->>0), '[]'::jsonb)
    from (
      select jsonb_agg(l.char_name order by l.fav desc, l.char_name) as names
        from public.nexloot_links l
        join public.nexloot_members m on m.guild = l.guild and m.name = l.char_name and m.in_guild
       where l.guild = p_guild
       group by l.discord_id
      having count(*) > 1
    ) g;
$$;

revoke all on function public.nexloot_twinks(text) from public;
grant execute on function public.nexloot_twinks(text) to anon, authenticated;
