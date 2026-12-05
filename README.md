# NexLoot Companion & Webapp

A companion app and a website for the **NexLoot** raid loot add-on for World of Warcraft.

![Everything stays in sync](images/sync.png)

From version 0.50 the NexLoot add-on runs a **loot council** in the game: everyone answers BiS,
Upgrade, Off-spec, Transmog or Pass, the council votes and the master looter assigns. Every player
also keeps a **priority list** of up to 10 items. The add-on works fine on its own.
This kit connects it to the web:

- **Companion app** (Windows, system tray) for officers. After every logout or `/reload` it uploads
  the add-on's saved data and brings newer data back into the game, including the priority lists
  changed on the website and the published raid setups.
- **Website** for the whole guild: loot overview with attendance, priority lists ("who wants what?"),
  history with filters, sessions with every answer, statistics, guild, professions, raids and rules.
  English and German, works on phones. Loot stays read-only – it only changes in the game.
- **Database** on Supabase: the current state and the last 300 versions, plus priority lists, council
  votes, roster, recipes, gear and raid setups.
- Optional: **log in with Discord**. Players link their character, keep their priority list on the
  website and see their items, attendance and group for the next raid on the start page.
- Optional: **raid setups**. Officers plan the groups on the website (drag and drop, roles, classes,
  gear, must-have buffs and who casts what). "Show item" marks who has an item on their priority list.
  Published setups show up in the game and on Discord in Raid-Helper style with @mentions and class
  icons. Past raids show who actually came.
- Optional: **Raid-Helper**. Pick the Raid-Helper event in the setup editor to see everyone's sign-up,
  send the groups to Raid-Helper's comp tool and let Raid-Helper post them – or import a line-up from
  the comp tool.
- Optional: a **guild overview** with professions, recipes, gear and level milestones, a **Discord**
  post after every raid (who got what, with the council's decision) and a nightly **email backup**.

Every guild runs its own copy on free Supabase and Netlify accounts. There is no shared server,
and nobody else can reach your data.

## What you need

- The NexLoot add-on **0.50.0** for all players (loot council and priority lists). Older versions
  from 0.26.0 still sync, they just don't have the council.
- **Windows 10 or 11** for officers who run the companion app (nothing to install, it uses the
  built-in Windows PowerShell)
- Free accounts at [Supabase](https://supabase.com) and [Netlify](https://www.netlify.com)
- Optional: a Discord application for the login, a Discord channel webhook, a Gmail app password for
  the backup, Raid-Helper (Premium recommended)

## Setup in short

1. **Database:** open `1 Supabase/nexloot.sql`, set your guild ID and a write password at the
   bottom, and run the file in the Supabase SQL Editor. Then run the other files the same way, in
   this order: `nexloot_gilde.sql`, `nexloot_konten.sql`, `nexloot_twinks.sql`, `nexloot_rezepte.sql`,
   `nexloot_ausruestung.sql`, `nexloot_buffs.sql` and last `nexloot_council.sql`.
2. **Website:** fill in `2 Website/config.js` and drag the folder onto
   [Netlify Drop](https://app.netlify.com/drop).
3. **Companion app:** unblock the ZIP, start `3 Companion/NexLoot Companion.bat` and fill in the
   setup. Other officers just paste the connection code you send them.
4. **Loot council:** in the game, gear icon → Permissions → tick "Loot council" for those players.
5. Optional: turn on the Discord login in Supabase (step 8 of the guide) and connect Raid-Helper
   (step 10: two Vault secrets, `nexloot_raidhelper.sql` and the edge function
   `nexloot-raidhelper.ts`).

Step by step: [GUIDE.txt](GUIDE.txt) (English) · [ANLEITUNG.txt](ANLEITUNG.txt) (Deutsch)

### Updating from an older kit (e.g. 1.8.2)

1. In the Supabase SQL Editor run, one after the other: `nexloot_gilde.sql`, `nexloot_konten.sql`,
   `nexloot_twinks.sql`, `nexloot_rezepte.sql`, `nexloot_ausruestung.sql`, `nexloot_buffs.sql` and
   last `nexloot_council.sql` (with Raid-Helper also `nexloot_raidhelper.sql`). Not `nexloot.sql` –
   it would set the write password from its last lines again. `nexloot_council.sql` also turns off
   the weekly coin decay.
2. Upload the new `2 Website/index.html` together with your filled-in `config.js`.
3. Every officer: quit the companion app, copy the new files from `3 Companion` over the old ones and
   start it again – before logging in with add-on 0.50.
4. All players: add-on 0.50.0. Then choose the council in the game.

Details: step 14 of the guide. Still playing with Nex-Coins (add-on up to 0.41.2)? Kit 1.8.2
(release v1.8.2) is made for that.

## Screenshots

![Website: loot overview, start page after the Discord login and priority list on a phone](images/webapp.png)

![Website: every answer and the council's votes per item](images/sessions.png)

![Website: guild overview with roles, talents, professions and gear](images/guild.png)

![Website: raid planner showing who has an item on their priority list](images/raids.png)

## Security

- The website and the public (publishable) Supabase key can only read loot, history and priority
  lists. After logging in with Discord, players can change only their own priority list (officers
  any). Only officers see the council's votes.
- Writing needs the guild's write password. The database stores it only as a bcrypt hash.
- Discord login: players can only link their own characters. Only officers plan setups and assign
  accounts, and only the write password makes someone an officer. The Discord client secret stays
  in Supabase.
- The companion app stores the write password, the Discord webhooks and the mail app password
  encrypted with Windows (DPAPI), readable only by your Windows user. They never appear in the log.
- Raid-Helper: the API key stays in the Supabase Vault. The website, the add-on and the companion app
  never see it. The edge function gets it from the database for a single call and stores nothing.
- The secret / service_role key of Supabase is not used anywhere. Never put it into any file.
- The connection code contains the write password. Send it to officers privately only.

## Language

The add-on and the website have English and German. The companion app and its Discord posts are in
German; the guide explains every German label in English.

## Contents

```
1 Supabase/nexloot.sql              database setup (run once in the SQL Editor)
1 Supabase/nexloot_gilde.sql        guild overview and milestones
1 Supabase/nexloot_konten.sql       Discord login, characters and raid setups
1 Supabase/nexloot_twinks.sql       alts on the same account
1 Supabase/nexloot_rezepte.sql      professions and recipes
1 Supabase/nexloot_ausruestung.sql  gear
1 Supabase/nexloot_buffs.sql        must-have buffs for raid setups
1 Supabase/nexloot_council.sql      loot council votes and priority lists
1 Supabase/nexloot_raidhelper.sql   Raid-Helper connection (optional)
1 Supabase/nexloot-raidhelper.ts    edge function for Raid-Helper (optional)
1 Supabase/nexloot_gilde_reset.sql  clears roster and milestones (fresh start)
1 Supabase/alt - nur fuer Coins/    weekly coin decay, only for add-on up to 0.41.2
2 Website/index.html                the website
2 Website/config.js                 your Supabase address, public key and guild ID
3 Companion/                        the companion app (PowerShell) and two start files
GUIDE.txt / ANLEITUNG.txt           full setup guide in English / German
```

## License

MIT, see [LICENSE](LICENSE). Free and without warranty.
Not affiliated with or endorsed by Blizzard Entertainment. World of Warcraft is a trademark of
Blizzard Entertainment, Inc. Raid-Helper is an independent service and not affiliated with NexLoot.

---

**Deutsch:** Begleit-App und Webseite für das WoW-Addon NexLoot (ab 0.50 mit Loot Council und
Prio-Listen). Die Companion-App läuft bei den Offizieren unter Windows und gleicht den Stand aus dem
Spiel mit einer eigenen, kostenlosen Supabase-Datenbank ab. Die Webseite zeigt ihn allen an:
Loot-Übersicht mit Anwesenheit, Prio-Listen, Sessions mit allen Antworten. Wer sich mit Discord
anmeldet, verknüpft seinen Charakter und pflegt seine Prio-Liste; Offiziere planen dort die
Raid-Setups, die ins Spiel und nach Discord kommen – auf Wunsch über Raid-Helper. Jede Gilde richtet
ihr eigenes System ein. Die komplette Anleitung steht in [ANLEITUNG.txt](ANLEITUNG.txt).
