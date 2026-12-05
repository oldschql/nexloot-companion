-- =====================================================================
-- NexLoot – Gildenübersicht zurücksetzen (z. B. für einen Neustart auf einem anderen Server)
-- Löscht die Gildenliste und alle Meilensteine. Danach fängt alles neu an:
-- die nächste Gildenliste ist wieder die Grundlage, und der erste 60er ist wieder Platz 1.
-- Historie und Sessions bleiben unberührt (die setzt du im Spiel zurück: Zahnrad -> Daten löschen).
-- Im Supabase "SQL Editor" ausführen (Run).
--
-- English: clears the guild roster and all milestones (e.g. for a fresh start on a new server).
-- Loot, history and sessions are not touched. Run it in the Supabase "SQL Editor".
-- =====================================================================
delete from public.nexloot_milestones;
delete from public.nexloot_members;
