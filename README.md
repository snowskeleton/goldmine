# Goldmine

Logs every change to your gold in WoW (Forever / retail-API clients), collects auction house
prices, and turns both into in-game price tooltips, craft and deal reports, and a ledger you can
export to CSV.

```
addon/Goldmine/
  Goldmine.lua    money ledger: every gold change + its source
  Market.lua      records AH prices you browse, your recipes (+ crafting operation info), crafts
                  (+ reagents used), professions, bags/bank/warband contents and warband gold, your own
                  auctions, AH mail (sale invoices), crafting orders
  Advice.lua      price tooltips, /goldmine crafts, /goldmine deals (from Data.lua)
  Data.lua        downloaded from the server by `goldmine.py push` (not in git; the addon works without it)
  TaskQueue.lua   the trader's task queue window, /goldmine tasks (from Tasks.lua)
  Flip.lua        the flip window beside the AH, /goldmine flip (Bindings.xml: its key bindings)
  Browser.lua     the data window (/goldmine): everything above, a tab per kind of data
  Tasks.lua       the active trader plan, downloaded by `goldmine.py push` (not in git; optional like Data.lua)
server/           Goldmine server (Docker): does all the work and stores everything
  goldmine_server/
    app.py        web UI (passkey sign-in) + client API
    collector.py  background AH collection on a timer
    ledger.py     per-user game data: schema, SavedVariables import, text reports, Data.lua
    market.py     Blizzard API client + AH snapshot collector
    store.py      change-based AH storage (listing lifecycles + item states written on change)
    archive.py    finished days of that history packed into compressed per-item weekly chunks
    region.py     region baselines: each item's price across realms, adjusted for realm size
    pricing.py    market value / buy / sell prices, craft + deal reports, Data.lua writer
    marketdata.py read-only market data as JSON (/api/v1/market/*)
    account.py    read-only account state for the trader: balances, inventory, owned auctions,
                  ledger, recipes, crafts, WoW token price, item metadata (MCP only)
    mcp_server.py the same as MCP tools for assistants (/api/v1/mcp)
    tasks.py      trader plans (validation, active plan, Tasks.lua) and task results
    risk.py       trader risk rules (token floors, exposure caps, experiment budget) for publish_plan
    sim.py        market simulator: plan scoring, strategy backtests, conservative inventory value
    lots.py       FIFO cost-basis lots from the AH ledger, realized P&L, scorecard
    journal.py    the trader's journal (hypotheses, decisions, lessons) in the user's game DB
    svparse.py    SavedVariables (Lua table) parser
    releases.py   addon + app updates for clients
    cli.py        admin commands that use the server's API keys (probe, realms)
desktop/          the client, a thin layer over the server's API (Python 3.11+, stdlib only)
  goldmine.py     CLI: sync, watch, push, reports, export, addon install, app updates
  addon.py        installs/updates the addon in WoW's AddOns folders
  remote.py       HTTP client for the server
  mcp_bridge.py   `goldmine.py mcp`: local MCP server (stdio) forwarding the server's tools, plus sync/push
app/              Goldmine.app: macOS menu bar app (SwiftUI) around the client
addon/tests/      offline test harness with a mocked WoW API (runs on lua and luajit)
```

The client does nothing without a server: it has no Blizzard API access and no local database.
Its config is `~/.goldmine/config.toml`, which holds just the server address, your API key, and a few
app toggles.

## How it works

1. **In game**, the addon watches `PLAYER_MONEY`, diffs `GetMoney()`, and figures out *why*
   the money changed using:
   - **hooks** on money-moving calls (`TakeInboxMoney`, `SendMail`, `RepairAllItems`,
     `TakeTaxiNode`, `BuyMerchantItem`, AH posting/buying, guild/warband bank deposits…),
     many of which know the exact amount to expect;
   - **open NPC windows** (vendor, mailbox, AH, trainer, barber, transmog, …) via the
     interaction manager. Unrecognised window types are labeled by their enum name, so
     new ones still get a sensible label;
   - `QUEST_TURNED_IN` (exact reward) and coin-loot messages.

   Anything unexplained is logged as `unknown`; if your balance changed while the addon
   wasn't running, the next login logs a `reconcile` entry. Nothing gets lost.
2. WoW writes the log to `WTF/Account/<ACCOUNT>/SavedVariables/Goldmine.lua` on
   **logout, `/reload`, or exit** (addons can't write files directly).
3. **On your computer**, the client (Goldmine.app, or `goldmine.py watch`) uploads that file to
   your Goldmine server, which parses it and imports it into your ledger. Imports are keyed on
   entry id, so re-uploading is safe.
4. The server collects AH prices on a timer and computes prices, crafts and deals for the realms
   your characters are on; the client downloads them into the addon as `Data.lua`.

Each entry has: id, character, timestamp, delta, balance after, source, zone/subzone,
map id, session id, and a `meta` object with details (item, NPC, buyer, mail sender,
quest name, flight destination, AH cut/deposit, …). AH deposits name what was posted
(`item`, `item_id`, `qty`, and `buyout` or `unit_price`), one entry per auction created, so a
post of several identical items logs one deposit for each.

## Install the addon

Goldmine.app installs and updates it for you (**Updates** tab: pick the game folders). From the
command line:

```bash
python3 desktop/goldmine.py addon status                      # where it's installed, current or not
python3 desktop/goldmine.py addon install --flavor _retail_   # install (or update) into a game folder
python3 desktop/goldmine.py addon install                     # update every installed copy
```

The addon comes from the server (the image ships it), so redeploying the server rolls out addon
changes. Updates are detected by a content hash of the addon's files, so you don't have to bump
`## Version:`. `Data.lua` is kept.

For development, symlink it instead so edits here apply in game; a symlinked copy shows as a
"development link" and is never replaced by updates. Forever's flavor folder is `_forever_`:

```bash
ln -s /Users/snow/bin/goldmine/addon/Goldmine "/Applications/World of Warcraft/_forever_/Interface/AddOns/Goldmine"
```

`Goldmine.toc` lists one `## Interface:` number per client (retail `120105`, Forever `16001`,
from Forever's 1.60.1 build). If the addon shows as "out of date" after a patch, update that
client's number (`/dump select(4, GetBuildInfo())` in game, or the `Version` column for that
product in the install's `.build.info`: `1.60.1` -> `16001`).

### In-game commands

| Command | |
|---|---|
| `/goldmine` | show/hide the data window (below) |
| `/goldmine session` | session summary in chat: net, gold/hr, breakdown by source |
| `/goldmine recent [n]` | last n entries for this character |
| `/goldmine stats` | number of stored entries, oldest entry |
| `/goldmine debug` | print every money change as it happens (good for checking labels) |
| `/goldmine prune <days>` | drop old entries from SavedVariables. **Sync first.** |
| `/goldmine flip [item link] [buy] [qty] [sell]` | show the flip window, optionally adding an item (e.g. `/goldmine flip [Breath of Wind] 8s 40 10s`); see [Flipping in game](#flipping-in-game) |
| `/goldmine tasks` | show/hide the trader's task queue (opens by itself at the AH, mailbox, a merchant or a profession window when it has tasks there) |

**The data window** (`/goldmine`, Esc closes it, drag to move) shows everything the addon has
stored in SavedVariables, read-only, one tab each:

- **Overview**: every character's gold, the warband bank, the total, this session's net and
  gold/hr, and how much of each kind of data is stored. Click a row to open its tab.
- **Ledger**: every money change, newest first: character, amount, balance, source, and details
  (item, NPC, recipient, quest, zone).
- **AH scans**: each search you ran: item, lowest price, quantity listed, price levels.
- **Auctions**: your own auctions, per character, as of the last time the AH reported them.
- **Inventory**: bags, bank and warband bank, sorted by market value (from Data.lua). Items
  waiting in the mailbox are counted too (as of the last time the mailbox was open) and uploaded.
- **Recipes**: every catalogued recipe: profession and skill, yield, crafting skill vs
  difficulty, reagents. Professions not catalogued yet are listed too.
- **Crafts**: every craft result, with quality, procs (multicraft, resourcefulness,
  concentration, ingenuity) and reagents used.
- **AH mail**, **Orders** (crafting orders seen), **Tasks** (task queue results), and
  **Market** (the crafts and deals `goldmine.py push` delivered, and how old they are).

The search box filters the current tab on any column (try a character, item or source name).
Hover a row to see every column in full, with the item's tooltip. Data recorded while the window
is open shows up on Refresh or when you switch tabs.

## Client

```bash
cd /Users/snow/bin/goldmine/desktop
python3 goldmine.py server-check                 # after setting [server] url and key
python3 goldmine.py sync --push                  # upload every Goldmine.lua, then download prices
python3 goldmine.py watch --push                 # keep doing that whenever WoW writes the file
python3 goldmine.py summary --days 7
python3 goldmine.py export gold.csv --since 30d --char Snow
python3 goldmine.py export - --source auction_sale    # CSV to stdout
```

- Generate an API key on the server's **Clients** page and put it in `~/.goldmine/config.toml`:

  ```toml
  [server]
  url = "https://gold.example.com"
  key = "gm_…"
  ```

  `--server URL` and the `GOLDMINE_KEY` environment variable override them (the key stays off the
  command line, where other users could see it in `ps`). Old configs with the key inside the URL
  (`https://gm_…@host`) still work; the app splits them into `url` and `key` when it next saves.
- The WoW folder defaults to standard install locations (override with `--wow-dir` or
  `GOLDMINE_WOW_DIR`). Any flavor folder (`_retail_`, `_forever_`, …) is searched.
- Reports run on the server; `timing` shows hours in your local time.

## Goldmine.app

A menu bar app around the client. Until it's connected to a server it shows only a connect
screen. Once connected, it:

- watches WoW's SavedVariables and uploads them whenever the game writes them (logout, `/reload`),
- downloads fresh prices into the addon's `Data.lua` after each upload,
- keeps itself and the addon up to date from the server,
- window tabs: **Status** (markets, characters, activity log), **Reports** (crafts, deals, timing,
  ledger, item prices), **Updates** (app and addon versions, install the addon per game folder),
  **Settings** (server connection, background work, launch at login).

It shells out to `desktop/goldmine.py` for everything, so the CLI and the app always agree.
The app bundles its own copy of the client, so it's self-contained (it still needs Python 3.11+;
it finds Homebrew/python.org installs, or set the path in Settings).

```bash
app/build.sh --install     # build, copy to ~/Applications, launch
app/build.sh --release     # build and upload to your server; connected apps update to it
```

Rebuild after changing Swift or client code. For development without rebuilding, set Settings →
Paths → Goldmine folder to this checkout; the app then runs the client here instead.

**Updates.** The app checks at launch and every 6 hours. It keeps installed copies of the addon
current and installs new app builds: download, check checksum, bundle id, build number and code
signature, then quit, swap the bundle, relaunch. Both are toggles in the Updates tab
(`[app] auto_update_addon` / `auto_update_app`). The version is `app/VERSION`; the build number
is the UTC build time, so every build is newer than the last. The app has to live somewhere it
can write (e.g. `~/Applications`) to update itself.

## Market data and advice

1. Create an API client at <https://develop.battle.net/access/clients> and enter its ID and
   secret on the server's **Settings** page. Add markets on its **Markets** page (it has a realm
   browser).
2. The server collects AH snapshots on a timer (default every 20 min; unchanged snapshots cost
   one tiny request).
3. In game, open each profession window once (records recipes) and browse the AH as usual
   (records the prices you see). `/reload`; the client uploads it.
4. Reports, in the app's Reports tab, on the server's web UI, or:

   ```bash
   python3 goldmine.py crafts                # profit per craft for every known recipe
   python3 goldmine.py deals                 # listed well below market and actually selling
   python3 goldmine.py price "Linen Cloth"   # price history for one item
   ```
5. After `push` (automatic in the app), `/reload` in game: item tooltips show market value,
   lowest listing, and estimated sales per day, and `/goldmine crafts` and `/goldmine deals`
   show the reports.

**Several game versions at once.** Collect as many markets as you like, from any game version.
Each market has a `game` (derived from its namespace: `retail`, `classic` for Mists, ...;
override with `game = "..."`) and knows which realms it serves. `push` writes one price set per
realm you have characters on, plus one commodity set per game; in game, the addon uses the
set for the realm you're logged into, and only sets of the client's own game (Forever is
recognised by its 16xxx interface number). A client with no data for its game shows no prices,
never another game's. Retail and Classic prices never mix, even though they share item ids. In-game scans are attributed the same way, through the character that ran them.

**Storage: changes, not snapshots** (`server/goldmine_server/store.py`). Nothing is ever condensed or deleted:
- `auctions`: one row per listing for its whole life (first seen, price, quantity at start and
  latest, time-left bucket, when it ended and whether it vanished early or may have expired).
  Any past snapshot can be rebuilt exactly (`store.listings_at`).
- `auction_changes`: a row when a listing's quantity drops: a definite partial purchase.
- `item_states`: per item, a row only when its price/supply summary changes or something
  sold: min, p10, median, units listed, auctions, depth within +5/10/25%, sold, gone. Once per
  UTC day a keyframe writes every item, so windows replay from the nearest keyframe.
  Battle pets and gear also get a separate series per configuration (negative `variant`): one per
  pet breed + quality + level, one per gear bonus set (item level, sockets, tertiaries). The
  item-wide series stays as it was, so tooltips and crafts are unchanged, while deals, flips
  and the price report judge each breed or bonus set on its own.
- Once a UTC day is over, the collector moves that day's item states and ended listings into
  compressed chunks, one per item per week (`server/goldmine_server/archive.py`): every row and
  column kept exactly, at about a seventh of the space. The hot tables hold about a day plus the
  listings still up; readers merge the two. `python -m goldmine_server.cli pack --vacuum` packs
  now and shrinks the file (SQLite otherwise reuses the freed space).
- Measured on retail US (commodities + 2 realms): about 3.2 MB per hour of new data before
  packing, about 0.4 MB per hour once packed. Two days of history went from 140 MB to 53 MB,
  44 MB of which is the listings currently up (a fixed size, not growth).

`goldmine.py timing <item>` (or Reports → Timing) replays item states into an hour-of-week
heatmap of sales and supply, in local time.

How the numbers are defined is documented at the top of `server/goldmine_server/pricing.py`. In short:
**market value** = time-weighted median of the 10th-percentile price over 72h (so a few hours
of troll listings after supply runs dry don't move it); **sold/day** = units that vanished
between snapshots before they could have expired (cancellations count too, so it's an upper
bound); **definite sold/day** = only units bought out of listings that stayed up; your own
in-game scans override API prices when they're fresher. **Historical** = market value over 60
days. **Listing turnover** (7 days, `pricing.turnover`, exact from each listing's lifecycle):
*listed/day* and *posts/day* (units and listings newly posted), *sell-through* (of the units whose
listing ended, the share that left early rather than running out: 50 posted a day with 5 selling
is 0.1) and *avg sold price* (unit price of what left early). Like sold/day, cancelling and
reposting counts as leaving early, so it reads high on items people undercut all day.

**TSM's numbers alongside** (`server/goldmine_server/tsm.py`). Each collection run re-checks
[TSM's public CSVs](https://tradeskillmaster.com/public-data) at most hourly (If-Modified-Since,
so unchanged files cost a tiny request): the region file (and pets on retail) for every game and
region you collect, retail's commodities, and the realm files of realms configured on their own.
TSM's region sale rate, average sale price and sold/day come from its users' real sales, which
the API can't see. Only retail and Forever are mapped to TSM game types. Each file's latest copy is
kept; it also fills item names Forever's item API doesn't have. Off with `[tsm] enabled = false`.

**Crafts.** Reagents are costed at what buying 10 crafts' worth costs right now: walking up
from the cheapest listing (the depth bands, or the full list from your own in-game scan), so a
thin cheap tier under a wall of overpriced listings costs the cheap price, not p10. The output
sells at min(market value, lowest listing) after the 5% cut, and has no price at all when none
is listed now (`listed: false`); an old listing isn't a price. Ranks of one recipe (same name
and output) show once, as the most profitable, with the rest in `other_ranks`. Recipes with a
cooldown say so (`cooldown` seconds, `ready_at` while one runs). `get_crafts` and
`/api/v1/market/crafts` take `profession`, `min_sold` (definite sales/day), `priced_only` and
`offset`, up to 1000 rows per realm. Item names come from Blizzard's item API (the collector
asks for up to 1000 new items per run) and, until then, from what the game client reported.

**Every realm at once.** An `all-realms` market (Markets page → Browse realms → "Collect every
realm in this namespace", or `kind = "all-realms"` with a region and namespace) collects every
connected realm in that namespace as its own market, named after one of its realms
(`us-moon-guard`). Realms you add on their own are skipped, new realms and merges are picked up
from the realm list (re-read every 6 hours), and removing a realm's own entry hands it to the
all-realms entry under the same name. Its pricing switch covers all of its realms; reports only
use realms you have characters on either way. US retail is 83 connected realms, about 2.2M
listings, roughly 50 MB of downloads an hour.

**Region baseline** (`server/goldmine_server/region.py`). Bigger auction houses list much cheaper:
across US retail, doubling a realm's listings takes its prices to ~70%, and FULL realms list at
~0.6x the region median. So after each collection run, every item's price on every realm is
rescaled to a typical realm size and the median taken (`us-retail-region`; the plain median,
TSM's "region price", is `us-retail-region-raw`). For any realm that gives "what other realms
charge, at this realm's size". Deals keep using your realm's own history but each gets a region
verdict: *confirmed* (cheap elsewhere too), *normal* (the usual price elsewhere, so it's your
realm's own history that's off) or *partial*. Price history charts draw the region line and,
with "Compare with", another realm's price rescaled to yours; the axis goes logarithmic when the
lines are far apart. An item's charts (each market, pet breed and gear variant) share one price
and time axis so they compare at a glance. The size effect is re-fitted from the data on every rollup.

**API findings (Oct 2026):** retail (`dynamic-us`) and Mists Classic (`dynamic-classic-us`) both
serve the retail-style layout (per-realm `/auctions`; Mists' region commodities endpoint is
empty). Era (`classic1x`) and Anniversary (`classicann`) list auction houses but every auction
path returns 404, so their AH data isn't published. The collector checks one auction house of
each of these once an hour and says so on the dashboard (and unlocks them on the Markets page)
once Blizzard serves the listings. The addon hears about it too (`ah_live` in Data.lua): logging
in or `/reload`ing in that game on a realm with no market yet puts a raid-warning banner, a sound
and a chat line on screen until you add one. Markets for a different game version should get
`pricing = false` so overlapping item ids don't mix into your prices.

**Forever (Nov 2026)** has no realms in the API (`dynamic-forever-*` answers 404 for the realm
index). It has rulesets instead (`/data/wow/ruleset/index`: PvP, Normal, Roleplay, Roleplay PvP),
and since Nov 6 `/data/wow/ruleset/{id}/auctions/` (the trailing slash matters) lists 15 auction
houses: five each of Alliance, Horde and Blackwater (neutral), ids 110-121 and 123-125, a few of
them empty. Each house has realm-style `/auctions/{id}` and its own `/auctions/{id}/commodities`.
Every ruleset lists the same houses with the same auctions, and nothing says which ruleset a house
belongs to. So:
- Add **Every realm in the region** with game **Forever** (`us-forever-all-realms`). Each house is
  collected once and becomes a market `us-forever-<faction>-<id>` holding both of its lists, like
  a classic realm's faction house; the 12 non-empty ones also make the `us-forever-region` baseline.
  About 590k listings in the US, a few seconds an hour.
- Your characters find their house themselves: a Forever character's in-game AH scans (last 14
  days) are compared with each house of its faction, and the one sharing clearly the most exact
  item + unit price pairs (at least 5) is its house (`pricing.match_houses`). Until a character
  has scanned enough, it has no Forever prices. The house's set in Data.lua carries the realm
  names of its matched characters and its faction, and the addon only uses a house of your faction.
- Forever's item data is missing many Classic-era items, so some names come from the game client.

**Launch day:** on the server, run `python -m goldmine_server.cli probe us` to see which API
namespaces exist (Forever's is `dynamic-forever-us`) and `python -m goldmine_server.cli realms us
<namespace>` to list realms, then add a market on the Markets page. (In Docker, prefix with
`docker compose -f server/docker-compose.yml exec goldmine`.) Until the API serves Forever,
browsing the AH in game is the price source.

## Flipping in game

The **flip window** (`Flip.lua`) sits beside the auction house (it opens with the AH once you have
an item in it, or with `/goldmine flip`; drag it anywhere). It's for flips like: an item normally
goes for 10s, a pile is listed at 8s; buy all the 8s ones, post them back a stack at a time at 10s
until they're gone, and buy anyone else's new 8s listings along the way.

- **Your list**: click the box and shift-click an item (from your bags, the AH or chat), drag an
  item from your bags onto it, or type its id, and press Add; then set
  **Buy at or below** (per unit), **Buy up to** (units, in all), **Sell at** and **Post stacks of**.
  Prices are `8s`, `1g 20s`, `8s50c`, or bare silver (`3.74`). Sell starts at the server's
  market value from Data.lua when it has one. Click a row to select it; the list scrolls (mouse
  wheel or its scroll bar) when it's longer than the window. The list is kept in SavedVariables,
  with how many you've bought and what you paid.
- **Three buttons, one AH call per press.** **Search**, **Buy** and **Sell** each do one job and
  never change; each has a key binding (**Goldmine → Flip: search / buy / sell / search & buy**, under Esc →
  Options → Keybindings). The window shows what each would do next and greys out the ones with
  nothing to do, so a press never does something you didn't mean:
  - **Search** looks at the whole list at once when it has more than one item: one browse query
    returns each item's lowest price and quantity, shown on its row (green at or under your buy
    price), and the first cheap one gets selected. When the selected item is cheap, the next Search
    looks at its own listings, which Buy works from; otherwise it scans the list again. Untick an
    item's box to leave it out of the scan, or untick **Scan list** (next to Add) to turn scanning
    off; with scanning off or fewer than two ticked items, Search just searches the selected item.
    Buy needs listings under 15 seconds old.
  - **Buy** buys the cheapest listing at or under your price that isn't yours, while you still want
    more: one auction per press for item auctions, without searching again in between; for
    commodities a quote for everything at or under your price (up to what you still want), then
    **Buy** again to confirm (Blizzard makes a commodity buy two calls, each its own press). A
    quote is only confirmed on the terms it was asked on: the same quantity, still no more than you
    want, no unit over your buy price, and a total no higher than the listings showed. A quote off
    those terms is ignored the moment it arrives (and said so in chat); search and Buy again.
  - **Sell** posts one stack (your stack size, or what's left in your bags) at your sell price,
    whatever else is listed: no undercutting, no cancelling, no search needed.
  - **Search & Buy** (the wide button above them, with its own key binding) does Buy when Buy has
    something to do and Search otherwise, so you can mash one key to search, buy whatever comes up
    at your price, confirm, and search again. Still one AH call per press.
  Nothing searches, buys, posts or cancels on its own: WoW allows addons one AH action per hardware
  press, and Goldmine never chains them.
- **Listings**: the right half of the window lists the last search like the AH does, cheapest
  first: unit price, quantity, running total of units, and a tag: **> Buy** on the auction Buy
  takes next, **Cheap** on others at or under your buy price, **Yours** on your own. The header
  says how old the search is (red once it's too old to buy from). Scroll with the mouse wheel or
  the scroll bar.
- What you buy arrives by mail; take it out to post it.
- **Log**: every scan (each item's lowest price and quantity), item search (units listed, cheapest
  not yours, units at or under your buy price), quote (asked, quoted, ignored), buy, failure and
  post goes in `GoldmineDB.flipLog` with the item's buy and sell prices at the time. The client
  uploads it after a `/reload` or logout and the server keeps it; assistants read it with
  `get_flip_log`, next to `get_inventory` (bags, bank, mailbox, warband bank),
  `get_owned_auctions` and `get_auction_mail`.

## Flip desk

The web UI's **Flip** page is for planning and keeping score away from the game (the trading itself
happens in the [flip window](#flipping-in-game)): buy the cheap layer of an item, then repost it
one stack at a time just under the next listing up, reposting whenever someone undercuts you.

- **Load an item**: pick the market (your characters' markets come first, marked ★) and paste an
  in-game item link (shift-click the item into chat, select, copy), or type `[Name]`, a name or an
  id. A pasted link loads straight away. The page shows the lowest price, P10, median, units listed,
  TSM's region sold/day and sale rate (Goldmine's own sold/day overcounts, so it isn't used), and
  a daily chart of the lowest listing and P10 over the last two weeks.
- **Plan**: the listings table is the item's open auctions as of the latest snapshot, grouped by
  price and stack size, with the units and cost to buy everything up to each row and the profit
  you'd make. Click a row to buy up to it. The planner buys whole auctions, cheapest first, within
  your budget, and sells just under the cheapest listing it leaves up, but no higher than the
  item's typical daily P10 (type a sell price to plan for a reset). It shows cost, revenue after
  the 5% cut, profit, break-even price, how many units you must sell to get your gold back, how
  many stacks to post, and how long TSM's sales rate says it takes, plus warnings (stale prices,
  no TSM sales, listings below your price that sell first, prices above the two-week high). It
  starts at the row that makes the most profit. Prices you type are silver unless you add g/s/c
  (`3.74` = 3s 74c).
- **Track**: **Start this flip** saves it (server side, so it shows on your phone too). Log each
  buy, then the page walks you through the segments: **Post now** (one stack, at your price),
  then, while it's up, **Sold**, **Undercut, repost** (enter their price; it cancels yours and
  reposts under it, warning below break-even) or **Expired**. It keeps the count of units bought,
  on the AH, in your bags and sold, profit so far, profit if the rest sells, and the break-even
  price for what's left. Deposits you enter per stack count as lost on cancel or expiry. Every
  step can be undone.
- **Reminders**, while the page is open (a background tab works): a beep, a browser
  notification (**Turn on notifications**) and a count in the tab title when a stack should be
  posted (default after 60 s) and every 10 minutes while one is up. When the hourly snapshot
  shows listings below your posted price, it says you've been undercut.
- **Buy in game with one click per listing**: tick **Send the buy to the game** (or use
  **In-game buy** on a tracked flip) to give the addon's task queue a buy order: up to N units at
  or below your price. It's merged into `Tasks.lua` (added to the active real trader plan, or as a
  plan of its own named `flipdesk`), so it arrives with the next push: `/reload` so the app syncs,
  then `/reload` again to load it. At the AH the queue shows it; each click buys one listing, and
  only at or below your price, checked live. What the game bought comes back with the next sync,
  and **Add N to the log** records it on the flip. Re-sending an order starts a new count;
  cancelling or finishing the flip takes it out of the game. Paper flips never go to the game.
  Flip orders skip the trader's risk rules: they're your own orders.

`GET /web/flip/item?market=&item=` is the page's item data and `/web/flips` (GET, POST, and
`/web/flips/{id}/delete`) its storage, signed in with your passkey. Assistants get the listings
from `get_listings` and your flips from `get_flips`.

## Tests

```bash
cd addon && lua tests/test_goldmine.lua                       # addon logic against a mocked API
cd addon && lua tests/test_goldmine.lua ../server/tests/fixtures/Goldmine.lua   # regenerate fixture
cd addon && luajit tests/test_goldmine.lua                    # same, on Lua 5.1 like the game
cd desktop && python3 -m unittest discover -s tests           # client, against a stub server
cd server && .venv/bin/python -m unittest discover -s tests   # server: import, pricing, storage, API
```

## Notes on Forever's economy

- Forever uses **mega-realms per realm type (PvP / PvE / RP / Hardcore) and region**, and the
  AH is shared across each region + type and faction. In the API that's a house per faction
  (above); characters record their `region` and faction, and their scans pick the house.
- Gold is much scarcer than in retail; a single gold is a lot. Amounts are stored in copper
  everywhere, and the summary prints like the game does (`4s 79c`, not `0g 04s 79c`).

## Verify on the beta / at launch

The tests run against a mock, so these need checking in the real client
(`/goldmine debug` makes it easy):

- Forever: `WOW_PROJECT_ID`, and that its tooltips show no Goldmine prices until Forever
  markets exist.
- Which `Enum.PlayerInteractionType` values exist, and whether the hooked functions
  (`SendMail`, `TakeTaxiNode`, `C_AuctionHouse.*`, `C_Bank.*`) exist. Missing ones are
  skipped safely; they just fall back to window-based labels.
- AH deposits: that one `C_AuctionHouse.PostItem` of N identical items charges N separate
  deposits, and that the `ItemLocation` still holds the item when the hook reads its id and link.
- Owned auctions: that `buyoutAmount` is per unit for commodities (the import assumes so), and
  `C_TradeSkillUI.GetCraftingOperationInfo(recipeID, {}, nil, false)` / the
  `TRADE_SKILL_ITEM_CRAFTED_RESULT` payload fields (`multicraft`, `resourcesReturned`,
  `concentrationSpent`) match what Market.lua reads.
- Recipe cooldowns: that `GetSpellBaseCooldown(recipeID)` gives a transmute's cooldown in ms and
  `C_TradeSkillUI.GetRecipeCooldown(recipeID)` returns seconds left and an is-daily flag, and
  whether a daily cooldown that's ready reports anything (if not, it's only seen while running).
- Craft reagents: what `C_TradeSkillUI.CraftRecipe(recipeID, count, craftingReagents, level,
  orderID)` gets from the profession window: whether `craftingReagents` lists basic reagents of
  every quality or only modified/optional ones, whether entries are `{itemID, quantity,
  dataSlotIndex}` or `{reagent = {itemID}, ...}`, and that `quantity` is per craft. Also whether
  `TRADE_SKILL_ITEM_CRAFTED_RESULT`'s `quantity` already includes multicraft extras.
- Crafting orders: that `C_CraftingOrders.GetCrafterOrders()`/`GetCrafterBuckets()` hold the
  orders the tab last requested (read after hooking `RequestCrafterOrders`), and the
  `CRAFTINGORDERS_*` event names.
- Whether `GetRepairAllCost()` still returns the cost immediately after `RepairAllItems()`.
  If not, repairs are still labeled correctly, just matched by sign instead of amount.

Data window: the layout (column widths, the plain `Slider` scroll bar, tab buttons as
`UIPanelButtonTemplate`) has only run against the mock.

Task queue (retail), untested against a live client:

- `SendSearchQuery(MakeItemKey(id))` returns results for gear and other non-commodity items (the
  Blizzard UI browses first to get an item key with item level).
- `COMMODITY_PRICE_UPDATED` arrives after `StartCommoditiesPurchase`, and Confirm still works
  if you wait a while before clicking it. `COMMODITY_PURCHASE_SUCCEEDED/FAILED` arrive after Confirm.
- Item buyouts (`PlaceBid`), posts and cancels are counted when you click. An
  `AUCTION_HOUSE_SHOW_ERROR` within 5 s undoes the count. Is that the only failure signal?
- Retail AH prices are whole silver (posts are rounded down to it). `PostCommodity` takes a
  quantity across several stacks, and `PostItem(loc, duration, 1, nil, buyout)` posts one.
- Owned auctions' `buyoutAmount` is taken as the price per unit.
- `C_TradeSkillUI.OpenRecipe` works with the profession window closed.
  `ProfessionsFrame.CraftingPage.CreateMultipleInputBox:SetValue` fills in the count, and
  `TRADE_SKILL_ITEM_CRAFTED_RESULT` fires once per craft with `recipeID` or `itemID`.
- `C_Container.UseContainerItem` attaches a stack with the Send Mail tab open and sells it at a merchant.
  An attached stack shows as `isLocked` in the bag.
- None of these calls is blocked as protected when it's made from the queue's own buttons.
- Flip window: anchoring beside `AuctionHouseFrame`, shift-click filling the add box (hooked on
  `ChatFrameUtil.InsertLink`, `ChatEdit_InsertLink` and `HandleModifiedItemClick`, whichever the
  client has), dropping a dragged item on it, the key binding (`Bindings.xml`) counting as a hardware press for
  `PlaceBid`/`ConfirmCommoditiesPurchase`/`PostItem`/`CancelAuction`, and `PostItem(loc, 24h, 1, nil,
  unit x stack)` posting a whole stack of a non-commodity item.
- Flip window scan: `C_AuctionHouse.SearchForItemKeys(keys, sorts)` searching every listed item in one
  call from a button press, `AUCTION_HOUSE_BROWSE_RESULTS_UPDATED` / `GetBrowseResults()` giving
  `minPrice` and `totalQuantity` per item (for commodities too), and the list's scroll bar
  (`Slider` with `UI-ScrollBar-Knob`).
- Mailbox inventory: `GetInboxItem(i, attachment)` for attachments 1 to `ATTACHMENTS_MAX_RECEIVE`.
- Forever: that a Flip page buy order (an item-auction buy) searches, lists each auction's
  per-unit price and buys one stack per click with `PlaceBid` on Forever's auction house.

## Server

`server/` does all the work, so your Mac doesn't have to be on: it collects prices, stores
everything, computes reports, serves a web UI, and the clients talk to it.

```bash
docker compose -f server/docker-compose.yml up -d --build      # from the repository root
```

- Set `GOLDMINE_ORIGIN` to the public URL your reverse proxy serves (e.g. `https://gold.example.com`);
  passkeys are bound to it. The proxy must pass `X-Forwarded-Proto`/`Host` (standard). The
  container listens on 8080; the compose file publishes it on 127.0.0.1 only.
- All state is in the `/data` volume: `config.toml` (API credentials, markets), `market.sqlite`
  (shared AH data), `server.sqlite` (users, passkeys, invites, client keys), `users/<id>/`
  (each user's ledger, scans, recipes, inventory).
- **Accounts:** the first visitor creates the admin account with a passkey, so sign up right after
  deploying. Later users need an invite link (Users page, single use, 7 days).
- **Clients:** the Clients page generates API keys (`gm_…`) for the Mac app and CLI: paste the
  server address and the key into the app (Settings → Goldmine server). The key is sent as a
  Bearer token, never in the URL, and only its hash is stored; revoke it any time. The same page
  makes OAuth client IDs and secrets for MCP connectors (below).
- **Releases:** the image ships the addon, and connected apps install/update it from there. Mac
  app builds are uploaded by an admin with `app/build.sh --release` (or `goldmine.py release-app
  Goldmine.app`) and kept in `/data/releases`; the Clients page has download links for both. The
  manifest (`/api/v1/updates`) is keyed by platform, ready for a Windows build.
- **Export:** `GET /api/v1/export.csv` (what `goldmine.py export` uses). Each user's ledger is
  also a plain SQLite file in `/data/users/<id>/game.sqlite`; its `transactions_view` shows
  amounts in gold, handy for Grafana, Metabase, etc.

### Market data for assistants (JSON API and MCP)

Read-only access to the collected AH data, so an assistant (or a script) can pull live and
historical prices straight from the server. It opens `market.sqlite` read-only, so it can't
change anything. Authenticate with an API key from the **Clients** page as
`Authorization: Bearer gm_…` (or an OAuth access token, see below). Prices are copper per unit;
times are unix seconds with an ISO 8601 UTC copy (`*_iso`). Lists are capped and paginated
(`limit`/`offset`, follow `next_offset` until it's `null`).

| `GET /api/v1/market/…` | |
|---|---|
| `markets` | every market: name, kind, region, game, realms, snapshot count, first/last snapshot |
| `items?q=linen` | item search by (partial) name or id; only names the server has cached are searchable (`limit` ≤ 100) |
| `current?market=us-proudmoore&item=2589&item=Wool Cloth` | latest state: min_price, p10, median, quantity, auctions, depth5/10/25 (≤ 100 items; ids or names, comma-separated works too) |
| `history?market=…&item=…&since=&until=&resolution=hourly` | the item's state at every snapshot, rebuilt from change-based storage (a state holds until the item's next row); `raw`, `hourly` or `daily` (UTC buckets: lowest min, mean p10/median/quantity, summed sold/gone, `close_*`). Default window 7 days, at most 90; ≤ 1000 rows per page |
| `values?market=…[&item=…]&hours=72` | the price model: market value, current min/p10, buy, sell, sold/day, definite sold/day, historical (60 days), listing turnover (listed/day, posts/day, sell-through, avg sold price over 7 days) and `tsm` (TSM's region and realm/commodity numbers); without `item`, every item, `sort=sold` (busiest), `listed` or `sell_through` (`min_sold`, `min_listed`, paged) |
| `listings?market=…&item=…` | the item's open listings as of the latest snapshot, cheapest first, grouped by unit price and stack size, with running units and cost (`item` may be a pasted in-game link) |
| `deals?market=…&max_ratio=0.7&min_sold=1` | listed well below market value and actually selling |
| `crafts?hours=72&profession=&min_sold=&priced_only=&limit=&offset=` | your craft report (recipes your characters know), per realm |

`values` and `deals` use API snapshots only (not your in-game scans), over the window ending at
the market's latest snapshot.

The same queries are MCP tools (`list_markets`, `search_items`, `get_current_prices`, `get_listings`,
`get_price_history`, `get_market_values`, `get_deals`, `get_crafts`, plus `get_flips` for the Flip
page's flips) on a streamable-HTTP MCP
endpoint at `/api/v1/mcp`.

**Claude (claude.ai, Claude Desktop, mobile) via Connectors.** Connectors sign in with OAuth:

1. On the Clients page, under **Connectors (MCP)**, generate a client ID and secret.
2. In Claude: Settings → Connectors → Add custom connector. URL `https://gold.example.com/api/v1/mcp`;
   under Advanced settings paste the client ID and secret.
3. Connect: Claude sends you to your server, you sign in with your passkey and press Allow.

The server has to be reachable from the internet over https, with `GOLDMINE_ORIGIN` set to its public
URL (the OAuth metadata is built from it). Connector tokens are read-only: they reach the market data
and MCP tools and nothing else (no uploads, ledger or exports). Access tokens last an hour and refresh
for 30 days; revoking the connector on the Clients page cuts it off immediately. There's no dynamic
client registration, so only connectors you create can ask you to sign in.

**Claude Code.** Run the desktop client as a local MCP server. It uses the client's own
connection (`[server] url` and `key` in `~/.goldmine/config.toml`), forwards every server tool,
and adds the tools only this computer can run: `sync` (upload SavedVariables, then refresh
Data.lua and Tasks.lua), `push` (refresh the addon's Data.lua and Tasks.lua), `addon_status`
(the plan on disk, the plan the addon last loaded, game data not uploaded yet) and
`client_status` (the server, SavedVariables and when WoW last wrote them, installed addon
copies, whether WoW is running). It also keeps the round trip with the addon safe on its own:
before any tool that reads account state it uploads SavedVariables WoW wrote since their last
upload (tracked in `~/.goldmine/uploads.json`), and `publish_plan` pushes Tasks.lua as soon as
the server accepts the plan. When the addon loads a plan it records which one
(`GoldmineDB.tasksLoaded`), and that comes back as `get_plan`'s `loaded_by`. No key goes into
Claude's config:

```bash
claude mcp add --scope user goldmine -- python3 /path/to/goldmine/desktop/goldmine.py mcp
```

The server's HTTP endpoint still works directly (`claude mcp add --transport http ... --header
"Authorization: Bearer gm_…"`), but then there's no sync or push.

Your own account state, as the addon last saw it, is also there (MCP only; every tool is
read-only, see `docs/trader.md`):

| MCP tool | |
|---|---|
| `get_account` | gold per character and in the warband bank, `total_gold`, last-seen times (character, bags, bank, auctions, professions), each character's professions (skill, `needs_catalogue`), latest WoW token price |
| `get_inventory` | items in bags/bank/mailbox/warband: total `count` and `held` by owner and location (`char`, `location`, `items` filters) |
| `get_owned_auctions` | your auctions from each character's latest Auctions-tab list: unit price, quantity, active/sold, time left; `include_ended` adds ones that dropped off the list |
| `get_ledger` | gold changes newest first, with per-source totals (`since`/`until` as unix seconds, `7d`, or a date; `source`, `item`, `char`) |
| `get_recipes` | known recipes, reagents, and crafting operation info (skill vs difficulty, expected quality, multicraft/resourcefulness %, concentration cost), and concentration per profession |
| `get_craft_results` | crafts made (quality, multicraft, resources returned, concentration, the reagents one craft used, crafting order id) and per-recipe proc rates |
| `get_token_price` | WoW token price, latest and history (a row per change, collected with the AH snapshots) |
| `get_flip_log` | the in-game flip window's log: scans, searches (listed units, cheapest other, units at or under the buy price), quotes (asked / quoted / ignored), buys, failures, posts (`since`, `char`, `kind`, `item`) |
| `get_auction_mail` | AH mail seen in the inbox: sale invoices (buyer, bid/buyout, deposit, AH cut, money received), won/outbid/expired/cancelled; `sales_by_item` totals |
| `get_crafting_orders` | crafting orders the crafting orders window showed (public, guild, personal, patron): commission, min quality, reagents provided, patron rewards, expiry; plus the public order board |
| `get_item_info` | vendor sell/buy price, binding (`bound`), stack size, class, expansion: Blizzard's item API (cached by the collector for items you own or craft) plus what the game client reported |

The only request the addon sends itself is for your own auction list, when the AH opens and
a couple of seconds after you post or cancel (debounced). `/run GoldmineDB.settings.queryOwnedAuctions = false`
turns that off. Everything else is read from what the game UI already loaded: the inbox
(mail has no id, so a mail is recognized by its contents and its arrival time estimated
from days left), the crafting orders the orders tab requested, and `GetProfessions()` on
login. On login the addon also prints, once per session, which profession windows to open
because their recipes were never catalogued or are more than a week old.

`C_AuctionHouse.ReplicateItems` (a full realm AH snapshot) is deliberately not used: since
the 9.0.2 hotfix it returns no seller names except your own, so it adds nothing over the hourly
API snapshots. It is also known to disconnect clients on realms with more than ~80k auctions,
which includes Proudmoore.

`claude mcp get goldmine` should say "Connected". `--scope user` makes it available in every
project; leave it out to register it for the current folder only. Keep the key out of shared
`.mcp.json` files.

### Trader task queue

An assistant (the "trader", see `docs/trader.md`) plans AH work and you do every action by
hand. The flow:

1. The trader calls the MCP tool `publish_plan`. The server checks the plan's shape (task kinds
   `buy post cancel craft scan mail vendor`, required fields, prices as copper ints, `expires` in
   the future, total `est_min` ≤ `budget_min`) and stores it as the active plan. Older plans are
   kept for history. Real (non-paper) plans must then pass the risk rules in `risk.py` (token floors, exposure caps, buy exits, experiment budget); `get_risk_status` shows where the account stands.
   Paper plans (`paper: true`) skip the risk rules and never reach the game unless they also say
   `in_game: true`: they're scored after the fact with `evaluate_plan`, and they replace only
   other paper-only plans, so a real plan stays in the addon while the trader paper trades.
   `get_plan` returns the newest plan and names the one the addon gets (`in_game_plan`).
   An optional plan-level `strategy` tag (`flip`, `deals`, `craft:alchemy`, ...) groups plans
   in `get_paper_scorecard`.
2. `goldmine.py push` (the app does this after every sync) writes `Tasks.lua` next to `Data.lua`
   in every installed copy of the addon (`GET /api/v1/addon-tasks`; when no plan is active it writes an empty plan). `/reload` loads it.
   Buy orders from the Flip page (see [Flip desk](#flip-desk)) are added to the plan here.
3. In game, `/goldmine tasks` (or opening the AH, mailbox, a merchant or a profession) shows the
   queue: tasks in order with time estimates and expected profit. Every price is checked live
   before its button turns on:
   - **buy**: Search → Get quote → Confirm. Confirm only turns on when the quote is
     ≤ quantity × `max_unit`. For item auctions, only listings at or under `max_unit` can be bought. Partial fills are fine.
   - **post**: the price is the lowest listing that isn't yours, minus `undercut`, clamped to
     `floor`..`ceil` and rounded to whole silver. If that listing is below `floor`, it doesn't post and records `below_floor`.
   - **cancel**: lists your auctions priced below/above the limit, cheapest first; one cancel per click.
   - **craft**: opens the recipe and fills in the count; you press Create.
   - **scan**: one search, so the server gets a live price. **mail**: attaches one stack per
     click and fills in the recipient; you press Send. **vendor**: sells one stack per click.

   One click is one protected action. The addon never chains AH, craft or mail calls and never
   acts on its own. Paper plans (`paper = true`) show up but their buttons stay off. Expired plans
   are ignored. **Skip…** asks why (too expensive, no time, out of bag space, don't trust it,
   other, plus a note).
4. Each outcome (`done partial skipped blocked below_floor expired`, with the live price seen and
   gold paid) goes to `GoldmineDB.taskResults`. The next sync uploads it and the server imports it by id.
   The trader reads it with `get_task_results` and `get_plan`, the same plan with each task's result.

**Trader realms.** Settings → Trader lists the realms the trader works on (default
Proudmoore; `[trader] realms = [...]` in `config.toml`). The trader prices in the region's retail
commodity AH plus those realms' auction houses, found by kind and realm on the Markets page
(so `us-retail-commodities` and `us-commodities` both work); each realm needs a market there,
its own or from an all-realms entry. The risk floors count the first realm's characters and the
warband bank.

### Trader learning tools (MCP)

For the trader in [docs/trader.md](docs/trader.md): test strategies on history and paper plans
before real gold is used, and keep score afterwards. All read-only except `journal_write`.

| Tool | |
|---|---|
| `backtest` | replay `flip`, `deals` or `craft` over stored history (default: last 30 days): at each decision time (13h and 1h UTC) build the plan the strategy would have published from data up to then, fill it, step on. Realized P&L, ROI, capital used, max drawdown, sell-through, days held, unsold inventory at conservative value, a sample plan, and a `backtest_id` to cite as `bt:<id>` |
| `evaluate_plan` | score a plan in the Tasks.lua format, or a published plan by id, against what happened after `start_ts`: per-task fills, sales, expiries and fees |
| `get_paper_scorecard` | every paper plan in a window (default 30 days) scored with `evaluate_plan` and totalled per strategy tag (the plan's `strategy`): plans, complete, profitable, realized and marked P&L, capital, ROI, sell-through, predicted `ev` vs result |
| `get_lots` | FIFO lots from the AH ledger and your crafts: open lots at cost and conservative value, days held, realized P&L per item, deposit/cancel fees, the last 50 crafts with what each reagent cost (`crafts`, `craft_totals`) |
| `get_scorecard` | per strategy tag: realized P&L, ROI, sell-through (sold or used in crafts), days held, open exposure; weekly AH cash flow; prediction error of journal hypotheses |
| `journal_write` / `journal_read` | hypotheses, decisions, lessons and notes with strategy, items, a prediction, evidence refs (`task:`, `plan:`, `tx:`, `bt:`, `journal:`), expiry and supersession |

The simulator is deliberately pessimistic (assumptions in `sim.py`'s docstring): buys fill only
from listings present at or below `max_unit` in the snapshot after the decision; posts fill only
from later *definite* purchases (units bought out of listings that stayed up) at or above our
price; 5% cut, deposits (vendor price based, else 0.5% of the price per 12h) lost on expiry.
Realm AHs list single items that vanish when bought, which never registers as a definite sale,
so realm-AH items neither fill nor hold value under the default rules (`params.gone_weight`
counts vanished listings as partial sales, for a sensitivity check only). Conservative value is
`min(market value, p25 of definite sale prices over 14 days) x 0.95 - one deposit`, 0 without
sales, halved past `max_hold_days`. Strategy tags arrive with task results; until then
`get_lots`/`get_scorecard` take a `tags` map (buy transaction id or item id -> tag).

Crafting carries cost through the lots. The addon records the reagents each craft used (the ones
the profession window passed to `CraftRecipe`, plus any required slot it left out at its lowest
quality, flagged `reagents_estimated`). Each craft takes those reagents, less what
resourcefulness returned, from the oldest lots, and opens a lot of what it made (tag `craft`, or
the craft id / item id in `tags`) at that cost divided by the units made, so selling a crafted
item shows real profit instead of an unmatched sale. Reagents with no lot (farmed, vendor,
mailed in) are costed at their lowest listing at the time (`estimated_cost`; `unpriced` when
there's none). Crafts from before the addon kept reagents use the recipe's basic reagents
(`reagents_source: "recipe"`). A crafting order's output goes to the customer: it uses up your
reagents but opens no lot, and only reagents you supplied are counted.

Local test run without Docker:

```bash
cd server && python3 -m venv .venv && .venv/bin/pip install -r requirements-dev.txt
GOLDMINE_DATA=$PWD/data GOLDMINE_PORT=8787 GOLDMINE_ORIGIN=http://localhost:8787 .venv/bin/python -m goldmine_server.app
.venv/bin/python -m unittest discover -s tests                  # end-to-end tests (software passkey authenticator)
```
