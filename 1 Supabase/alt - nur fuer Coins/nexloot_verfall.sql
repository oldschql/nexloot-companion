-- =====================================================================
-- ACHTUNG (ab NexLoot 0.50, Loot Council): NUR ausführen, wenn ihr zu den Nex-Coins zurückwollt!
-- Dieses Skript schaltet den wöchentlichen Coin-Verfall wieder ein. Mit dem Loot Council (0.50) bleibt es liegen.
-- English: ONLY for guilds that stay on Nex-Coins (add-on up to 0.41.2). Turns the weekly coin decay back on.
-- =====================================================================
-- =====================================================================
-- NexLoot – Coin-Verfall in der Datenbank (ab Addon 0.24 / Companion-App 1.4)
-- Einmal komplett im Supabase "SQL Editor" ausführen (Run). Kein Passwort nötig.
-- Danach zieht die Datenbank jeden Mittwoch um 5:30 Uhr (deutsche Zeit) 10 % von allen Coins ab.
-- Das Skript kann gefahrlos noch einmal ausgeführt werden.
--
-- Prüfen, ob der Zeitplan läuft:   select jobname, schedule, active from cron.job;
-- Letzte Läufe ansehen:            select status, start_time, return_message from cron.job_run_details order by start_time desc limit 5;
-- =====================================================================

-- ---------------------------------------------------------------------
-- Wöchentlicher Coin-Verfall (ab Companion 1.4 / Addon 0.24 macht ihn die Datenbank, nicht mehr das Spiel)
-- Jeden Mittwoch um 5:30 Uhr deutscher Zeit: 10 % von allen Coins (abgerundet).
-- Minus-Stände bleiben, wie sie sind. Verpasste Wochen werden nachgeholt.
-- Steht als "Verfall" in der Historie, bekommt eine neue Stand-Nummer und eine Sicherung.
-- ---------------------------------------------------------------------

-- Letzter Stichtag (Mittwoch 5:30 Europe/Berlin) vor p_now, als Unix-Zeit
create or replace function public.nexloot_decay_boundary(p_now timestamptz default now())
returns bigint
language plpgsql stable
as $$
declare loc timestamp; d timestamp;
begin
  loc := p_now at time zone 'Europe/Berlin';
  d := date_trunc('day', loc)
       - ((extract(isodow from loc)::int - 3 + 7) % 7) * interval '1 day'  -- Mittwoch = 3
       + interval '5 hours 30 minutes';
  if d > loc then d := d - interval '7 days'; end if;
  return extract(epoch from (d at time zone 'Europe/Berlin'))::bigint;
end $$;

create or replace function public.nexloot_decay(p_now timestamptz default now())
returns integer
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  pct    constant int := 10;      -- Prozent pro Woche
  r      record;
  e      record;
  b      bigint;
  last   bigint;
  n      int;
  i      int;
  v      bigint;
  d      jsonb;
  c      jsonb;
  why    text;
  newrev bigint;
  cnt    int := 0;
begin
  b := public.nexloot_decay_boundary(p_now);
  for r in select guild, rev, data from public.nexloot_state order by guild for update loop
    d := r.data;
    if jsonb_typeof(d->'coins') is distinct from 'object' then continue; end if;
    last := coalesce(floor((d->>'lastDecay')::numeric), 0)::bigint;
    if last <= 0 then
      -- noch nie ein Verfall: nur den Stichtag merken (wie das Addon beim ersten Start)
      d := d || jsonb_build_object('lastDecay', b);
    else
      if b - last < 302400 then continue; end if;          -- diese Woche schon erledigt
      n := greatest(1, round((b - last) / 604800.0)::int);  -- Wochen seit dem letzten Verfall
      c := '{}'::jsonb;
      for e in select key, value from jsonb_each(d->'coins') loop
        if jsonb_typeof(e.value) <> 'number' then continue; end if;
        v := floor((e.value #>> '{}')::numeric)::bigint;
        if v > 0 then
          for i in 1..n loop v := (v * (100 - pct)) / 100; end loop;
        end if;
        c := c || jsonb_build_object(e.key, v);
      end loop;
      why := '-' || pct || '%' || case when n > 1 then ' (' || n || ' Wochen)' else '' end;
      d := d || jsonb_build_object(
        'coins', c,
        'history', coalesce(d->'history', '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
          't', extract(epoch from p_now)::bigint, 'name', '*', 'id', 0, 'cost', 0, 'key', 'V', 'why', why)),
        'lastDecay', b);
    end if;
    newrev := r.rev + 1;
    d := d || jsonb_build_object('rev', newrev);
    update public.nexloot_state
       set rev = newrev, data = d, updated_at = now(), updated_by = 'Datenbank (Verfall)'
     where guild = r.guild;
    insert into public.nexloot_snapshots (guild, rev, data, created_by) values (r.guild, newrev, d, 'Datenbank (Verfall)');
    delete from public.nexloot_snapshots
      where guild = r.guild and id < (select min(id) from (select id from public.nexloot_snapshots
        where guild = r.guild order by id desc limit 300) k);
    cnt := cnt + 1;
  end loop;
  return cnt;
end $$;

-- Nur die Datenbank selbst (Zeitplan) darf den Verfall auslösen – nicht die Webapp, nicht die Companion-App
revoke all on function public.nexloot_decay(timestamptz) from public, anon, authenticated;
revoke all on function public.nexloot_decay_boundary(timestamptz) from public, anon, authenticated;

-- Zeitplan: alle 15 Minuten nachsehen, ob der Verfall fällig ist (die Funktion macht ihn nur einmal pro Woche).
-- So passt es auch bei Sommer-/Winterzeit, und ein verpasster Lauf wird sofort nachgeholt.
create extension if not exists pg_cron with schema pg_catalog;
select cron.unschedule(jobid) from cron.job where jobname = 'nexloot-verfall';
select cron.schedule('nexloot-verfall', '*/15 * * * *', 'select public.nexloot_decay()');
