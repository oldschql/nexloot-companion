-- =====================================================================
-- NexLoot – Must-have Buffs und Debuffs für den Raid-Planer (Webapp ab 0.39)
-- Einmal im Supabase "SQL Editor" ausführen (Run). Kann gefahrlos noch einmal ausgeführt werden.
-- Braucht nexloot_konten.sql (Discord-Anmeldung, Offiziere, Einstellungen der Gilde).
--
-- Die Gilde legt einmal fest, was in jeden Raid gehört (z. B. Fluch der Elemente, Rudelführer). Der Raid-Planer
-- zeigt es als Leiste über den Gruppen: grau = fehlt, grün = jemand in einer Gruppe kann es. Gespeichert wird nur
-- die Liste der Kennungen (z. B. ["coe", "lotp"]) in nexloot_settings, Schlüssel 'raid_buffs'. Lesen darf jeder,
-- ändern nur Offiziere. Die Zuteilungen (wer welchen Fluch macht) stehen im jeweiligen Setup.
--
-- English: must-have buffs and debuffs for the raid planner (website 0.39). Run once after
-- nexloot_konten.sql. Safe to run again.
-- =====================================================================

-- Fehlen die Konten / Einstellungen, hier mit einem klaren Hinweis aufhören
do $$
begin
  if to_regclass('public.nexloot_settings') is null or to_regprocedure('public.nexloot_need_officer(text)') is null then
    raise exception 'NexLoot: Zuerst nexloot_konten.sql ausführen, dann diese Datei. (English: run nexloot_konten.sql first, then this file.)';
  end if;
end $$;

-- Liste der Gilde: { "ids": ["int", "coe", …] } - noch keine gespeichert: null (die Webapp nimmt dann ihre Standard-Liste)
create or replace function public.nexloot_raid_buffs(p_guild text)
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select (select s.value from public.nexloot_settings s where s.guild = p_guild and s.key = 'raid_buffs')
$$;

-- Liste speichern (nur Offiziere): höchstens 80 Kennungen aus a-z und 0-9, doppelte fallen weg (Reihenfolge bleibt)
create or replace function public.nexloot_raid_buffs_set(p_guild text, p_ids jsonb)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  me public.nexloot_users;
  v jsonb;
begin
  me := public.nexloot_need_officer(p_guild);
  if p_ids is null or jsonb_typeof(p_ids) <> 'array' or jsonb_array_length(p_ids) > 80
     or exists (select 1 from jsonb_array_elements(p_ids) e where jsonb_typeof(e) <> 'string' or (e #>> '{}') !~ '^[a-z0-9]{1,16}$') then
    raise exception 'NexLoot: ungültige Buff-Liste';
  end if;
  select jsonb_build_object('ids', coalesce(jsonb_agg(x.id order by x.pos), '[]'::jsonb)) into v
    from (select t.id, min(t.pos) as pos from jsonb_array_elements_text(p_ids) with ordinality as t(id, pos) group by t.id) x;
  insert into public.nexloot_settings (guild, key, value, updated_by, updated_at)
    values (p_guild, 'raid_buffs', v, me.name, now())
    on conflict (guild, key) do update set value = excluded.value, updated_by = excluded.updated_by, updated_at = now();
  return v;
end $$;

revoke all on function public.nexloot_raid_buffs(text) from public;
grant execute on function public.nexloot_raid_buffs(text) to anon, authenticated;
revoke all on function public.nexloot_raid_buffs_set(text, jsonb) from public, anon;
grant execute on function public.nexloot_raid_buffs_set(text, jsonb) to authenticated;
