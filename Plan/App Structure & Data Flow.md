# App Structure & Data Flow

*Sub-plan of [Global Plan](Global%20Plan.md). Scope: how the app is organised on screen, how and when it calls external APIs (rate limits), settings, and how optional features behave when not configured. Planning started 2026-10-11.*

## API budgets

| API | Limit | What we need |
|---|---|---|
| YouTube Data API v3 | 10,000 units/day per user's key | Uploads-playlist scan: 1 unit per 50 videos. ~7 channels × a few pages ≈ 20–40 units per full refresh |
| football-data.org (free) | **10 requests/minute** per user's key | `/competitions/{code}/matches?season=YYYY` returns **a whole season's fixtures + results in one request**. Standings for a past date/round: 1 request each (future table feature) |

- The 10/minute limit counts **requests**, not keys. A full refresh of all core competitions is ~6–7 requests (one per competition), so it fits within a single minute.
- The old app's real problem was refetching *every* competition on every page load with no cache. The rules below avoid that.

### Rules

- [DECIDED] **Local cache first.** The UI always renders from a local store and never waits on the network. Refreshes update the store in the background.
- [DECIDED] **Refresh policy:** on launch, and on a manual "Refresh" button, only if the last refresh is older than N minutes (e.g. 15). Fixtures change rarely, so refresh them at most daily, plus around match days.
- [DECIDED] **One football-data request per competition per refresh** (the season endpoint). Never one request per match.
- [DECIDED] **Client-side throttle:** a small request queue that never exceeds 10 requests/min. **football-data's maintainer explicitly asks LLM-written clients to throttle from the response headers** (welcome email, 2026-10-11), so this is mandatory.
  - Headers actually returned (verified 2026-10-11): `x-requests-available-minute` (requests left in the current window) and `X-RequestCounter-Reset` (seconds until the window resets). The docs' lookup table names them `X-RequestsAvailable` / `X-RequestCounter-Reset`, so read both spellings, case-insensitively.
  - Before each request: if requests available is 0 (or unknown and the local count is at 10), wait `X-RequestCounter-Reset` seconds.
  - On HTTP 429, wait the reset time and retry once. Never retry in a tight loop.
  - Requests are serialised through one queue, never fired in parallel.
- [DECIDED] **Standings (future table feature):** fetched once per (competition, round) and cached permanently, since past tables don't change (apart from point deductions).
- [DECIDED] YouTube data is cached and refreshed within 30 days (ToS DP III.E.4.c), which happens automatically through normal use.
- [DECIDED] [BUILT 2026-10-21] **"Loading highlights…" banner whenever a refresh runs** (on launch and on manual Refresh) *(user, 2026-10-21)*. Non-blocking: the cached list stays usable underneath; it disappears when the refresh finishes. **No progress steps**, just the one message. Previously the only sign was a small toolbar spinner.

### Per-league refresh (requested 2026-12-10, built 2026-12-10)

*User request 2026-12-10: refreshing is slow. Keep the global Refresh button, but give each league tile its own refresh button that fetches only that league, show "Last updated: <time if today, date if not>" in the bottom-left of each tile, and make the Refresh button on a league's own page refresh only that league. Open: what to do on launch.*

- [DECIDED] [BUILT 2026-12-10] **Per-league refresh button on each home tile**; the global Refresh stays in the toolbar. *(user, 2026-12-10)*
- [DECIDED] [BUILT 2026-12-10] **"Last updated" in each tile's bottom-left**: the time if today, the date if not. It's the last time the league was checked, even if nothing new turned up. *(user, 2026-12-10)*
- [DECIDED] [BUILT 2026-12-10] **Inside a league** (its rounds and round screens) the toolbar Refresh (and ⌘R, "Refresh This League") refreshes only that league. *(user, 2026-12-10)*
- [DECIDED] [BUILT 2026-12-10] **Leagues are linked by channel in the backend; buttons stay per league.** *(user, 2026-12-10)* A league refresh scans its channels, which also stores new videos for the other leagues on those channels ("pre-loading"), but fetches fixtures/table only for the requested league. A league shows as updated only when **both** its videos and its fixtures/table were updated, so a later press on a pre-loaded league only needs its fixtures (quick). Leagues without fixture data count as updated when their videos are.
- [DECIDED] [BUILT 2026-12-10] **Pressing a league's button skips the 15-minute rule.** *(user, 2026-12-10)* Its fixtures are still fetched only when due (daily, or a match that should be over isn't final yet), now without the 15-minute wait.
- [DECIDED] [BUILT 2026-12-10] **A refresh started while another is running waits its turn.** *(user, 2026-12-10)*
- [DECIDED] [BUILT 2026-12-10] **A league refresh shows both loading signs**: the tile's spinner and the "Loading highlights…" banner. *(user, 2026-12-10)*
- [DECIDED] **YouTube and football-data are fetched at the same time**, not one after the other. *(user, 2026-12-10)* [BUILT 2026-12-10]
- [DECIDED] [BUILT 2026-12-10] **"Check for updates on launch" setting** *(user, 2026-12-10)* in Settings → Leagues: pick up to ten leagues to refresh on launch. Default: every followed league while there are at most ten; above ten, the first ten in home-page order (agent's choice, DEVIATIONS D104). Launch skips a league updated in the last 15 minutes. The toolbar's Refresh on the home page still covers every followed league.
- **Measured 2026-12-10** (footy-cli `--only`, cold): Serie A alone 8 s (~45 YouTube units, 2 football-data requests), versus 76 s for every league. That scan also left the Carabao Cup updated (same channel, no fixture source); the Championship and Champions League, pre-loaded by it, then took 1.3 s and 0.4 s.

**Agent's notes on the design (2026-12-10):**
- **Cost is per YouTube channel, not per league.** CBS Sports Golazo feeds the Champions League, Serie A, Carabao Cup and Championship; ESPN FC + ESPN Deportes feed La Liga. Refreshing "just Serie A" still scans CBS, which also brings in new UCL / Carabao / Championship videos. Proposal: a league refresh fetches its channels and its football-data competition, and every league whose data was fully refreshed by that (all its channels + its fixtures) gets its "Last updated" moved too. Otherwise the shared leagues would show an older time than their data really has.
- **Per-league refresh saves little YouTube quota.** An incremental channel scan is ~1 unit (one page of 50 uploads); a full refresh of every league is ~10–20 units on a normal day out of 10,000. The real savings are **time** and **football-data requests**.
- **Likely causes of the slowness (to confirm by timing the app before building):**
  1. football-data's 10 requests/minute: once a day every league with fixture data needs its season fixtures plus its current standings, i.e. 7 + 6 = **13 requests, so the throttle has to wait out a full minute** partway through. Adding the Championship pushed this further over.
  2. Every ~25 days each channel is rescanned back to 1 August (the 30-day data rule). [DECIDED] [BUILT 2026-12-10] *(user, 2026-12-10)* Cheaper way to meet the same rule: re-check only the stored highlight videos by ID (`videos.list`, 50 per request; also spots deleted or private videos) instead of re-reading the whole channel. For ESPN FC that's ~2–3 requests instead of dozens of pages. As built: each refresh looks up the stored highlights not seen for 20+ days (plus any without a length) by ID, which spreads the work over days; deleted, private or retitled-away videos are dropped. Full channel scans now happen only the first time, at the season rollover, or when that channel's title rules in `competitions.json` change (so a new league on an existing channel still gets its older videos). On busy channels (ESPN FC, ESPN Deportes, CBS) that's dozens of sequential pages, so that day's refresh takes much longer.
  3. All requests run one after another: YouTube waits for football-data to finish first.
  - Measured 2026-12-10 (footy-cli, cold full refresh of every league): **139 s, 13 football-data requests, ~373 YouTube units**. With YouTube and football-data fetched at the same time: **63 s**, nearly all of it the football-data one-minute wait. A normal-day app refresh is incremental and much cheaper on YouTube, but still hits the 13-request football-data wait once a day.
  - Technical fixes that need no design decision: run YouTube and football-data at the same time; fetch the standings (used only for point deductions) less often or after the fixtures of all leagues; spread the 25-day rescans so channels don't all fall due on the same day. These would speed up the global refresh too, with or without per-league buttons.
- **The 15-minute rule** becomes per league: a league refreshed 2 minutes ago is skipped by the global refresh. [OPEN] Should a press of a league's own button always fetch (ignoring the 15 minutes)? Proposal: yes, a deliberate press always fetches (still throttled for football-data).
- **Two refreshes at once:** a league refresh while the global one is running (or two leagues pressed quickly) should queue behind it rather than run in parallel, because football-data requests must go through one throttle. Proposal: a league's button shows a spinner while it is running or queued; the global button is disabled while anything runs.
- **The "Loading highlights…" banner** [DECIDED 2026-10-21] was for the global refresh. [OPEN] For a single league, just the tile's spinner (proposal) or the banner too?
- **"Last updated" isn't a spoiler** (it says nothing about results), so it can show on every tile.

**Launch setting: open details (2026-12-10).**
- The table you see is **built from the fixture results**, so it updates with every fixtures fetch. The separate "current standings" request is used **only to spot point deductions**. Fetching it less often (e.g. weekly) would never make the table stale; it would only delay a new deduction. [DECIDED] [BUILT 2026-12-10] **Check deductions weekly** *(user, 2026-12-10: deductions are rare)*. Each league is 1 request on most days, so up to ~10 fixture-data leagues fit within one minute.
- Ten leagues on launch: leagues without fixture data (Carabao Cup, Nations League, NWSL, WSL) cost no football-data requests at all; each fixture-data league costs 1–2 a day. Today's 7 fixture-data leagues need 13 on the first launch of the day, so one wait; later launches need fewer. If leagues refresh one at a time in home-page order, each tile updates as soon as its league is done, so the wait only affects the last tiles.
- [DECIDED] [BUILT 2026-12-10] Launch still skips a league refreshed less than 15 minutes ago.

**Earlier launch options (before the user's setting idea).** Options:
- (a) Refresh every followed league, as now (when older than 15 minutes). Simple and always current, but it's the slow path this request is about.
- (b) Nothing on launch; the user presses Refresh. Instant, but stale data and easy to forget; new highlights would not just appear.
- (c) **Smart launch refresh (agent's recommendation):** on launch, refresh only the leagues that are likely to have something new, one league at a time in home-page order so the top tiles update first:
  - a league with fixture data: if any of its matches has kicked off since its last update (+ ~2.5 h for the highlight to be posted), or its data is over a day old;
  - a league without fixture data (Carabao Cup, Nations League, NWSL, WSL): if its last update is over ~6 h old.
  Most launches would then fetch 0–3 leagues instead of all of them; the global button still forces everything.
- (d) A setting choosing between (a), (b) and (c). More to build and explain; probably not needed.

### Effect on UI organisation

- With caching and the season endpoint, **the rate limit doesn't constrain the organisation choice**. Both "all leagues at once" and "one league at a time" cost the same ~7 requests per refresh. The choice below is a UX decision.

## Organisation (UI)

- [DECIDED] **Per-league drill-down, three screens.** *(user, 2026-10-11; the unified inbox and Mail-style sidebar options were rejected)*
  1. **Competition selector (landing page):** all configured competitions, each clickable.
  2. **Rounds screen** (inside a competition): the **most recent round at the top as the largest panel**; earlier rounds below, reachable by scrolling. **No table on this screen.**
  3. **Round screen** (after clicking a round): **fixtures on one side, league table on the other.**
- [DECIDED] Implemented as a navigation stack (`NavigationStack`) with a back button / breadcrumbs. This works the same on Mac and iPad.

- [DECIDED] **Choose which leagues appear on the home page** *(user, 2026-10-12)*: as leagues are added, the landing page gets crowded, so it gets an **"Add/remove leagues"** button that opens a list of every supported league with an on/off toggle each. Only enabled leagues show on the home page. Built 2026-10-14.
  - [DECIDED] **Defaults: ask on first launch.** A new user picks their leagues before seeing the home page. *(user, 2026-10-14)*
  - [DECIDED] **Turning a league off stops fetching its data** (saves YouTube quota and football-data requests); turning it back on fetches it straight away. *(user, 2026-10-14)*
  - [DECIDED] **Toggles live on the home page and in Settings**: an "Add/remove leagues" button on the home page plus a Leagues tab in Settings. *(user, 2026-10-14)*

### Open details for these screens

- [DECIDED] **Unwatched counts** on competition tiles and on each round panel. *(user, 2026-10-11)* "Unwatched" counts highlight videos available but not yet watched; "No highlights available" rows don't count.
- [DECIDED] **"Mark all as watched"** on all three screens *(user, 2026-10-11)*:
  - Competition screen: per competition, marks the whole competition.
  - Rounds screen: per round panel.
  - Round screen: the current round.
  - [DECIDED] Provide undo (or a confirmation for the competition-wide action), since it can touch dozens of matches.
- [DECIDED] **Competition order** *(user, 2026-10-11)*:
  - Two sections: **"New stuff to watch"** (≥ 1 unwatched highlight) first, then **"Nothing new"**.
  - Within each section: Champions League, Premier League, La Liga, Bundesliga, Serie A, Ligue 1, then any others (order unimportant; e.g. Carabao Cup).
- [DECIDED] **Two-legged ties: each leg is its own round** (e.g. "Round of 16 · 1st leg", "Round of 16 · 2nd leg"). **The second-leg round shows the first-leg score** for each tie. *(user, 2026-10-11)*
  - [DECIDED] Spoiler rule *(user, 2026-10-11)*: show the first-leg score automatically if the user has **watched or revealed** that first-leg match; otherwise show "1st leg: hidden · Reveal". This is needed because a user can open the 2nd-leg round without having watched the 1st leg.
- [DECIDED] **Round panels** show the round name ("Matchweek 7" / "League Phase MD 2"), date range, and the unwatched count / mark-all button.
- [DECIDED] **Flow without a football-data key: option (b), date-based "rounds"** (weekend / midweek windows), so it works the same as with a key. *(user, 2026-10-11)* Options that were considered:
  - (a) Skip the rounds screen: competition → one list of all its videos. The user's suggestion.
  - (b) Keep the same three screens, but build "rounds" from upload dates: a weekend or midweek window, e.g. "Weekend of 10–11 Oct".
  - Agent's view: (a) isn't hard to build, but (b) is the better design. It keeps one navigation flow and one set of screens to test, keeps long competitions scrollable by week instead of one ever-growing list, and keeps per-round "mark all as watched" working. Its weakness is that a postponed midweek game lands in the wrong group, which is acceptable in the degraded mode.
- [DECIDED] **Where the video plays:** a dedicated **player screen** (back returns to the round), with a **full-screen button** like YouTube's. *(user, 2026-10-11)*
  - [DECIDED] (2026-10-12) Full screen, play/pause, seeking, subtitles and keyboard shortcuts come from **YouTube's own player controls** (see [In-App Player](In-App%20Player.md)). Any app controls stay in a bar **below** the video, never on top of it (ToS).

## Queue

- [DECIDED] **Queue** *(user, 2026-10-12)*: while browsing the normal screens, the user can add any number of highlights to a queue, then press a button to start it. The queue plays in order on the player screen.
  - [DECIDED] A video is marked watched only when the player **reaches** it, not when it's added to the queue.
  - [DECIDED] [BUILT 2026-10-25] **Watching a queued match outside the queue removes it from the queue** (opening it with Play from a row). *(user, 2026-10-25)*
  - [DECIDED] The queue can be opened, **reordered by dragging**, and emptied with a **Clear queue** button.
  - [DECIDED] **Start queue button on screen** *(user, 2026-10-12)*: whenever the queue has videos, a "Start queue" button floats in the bottom-right of the browsing screens (in addition to the one in the queue popover).
  - [DECIDED] **"Queue all unwatched"** on each round (matchweek): queues that round's unwatched highlights in chronological order (the order rows are listed in). *(user, 2026-10-12)*
  - [DECIDED] [BUILT 2026-11-04] **Restore queue** *(user, 2026-11-04; for dozing off mid-queue)*: the "Queue finished" screen has a **Restore queue…** button. It shows the queue as it was when **Start queue** was pressed (the checkpoint); clicking a match puts it and everything after it back in the queue, marks them unwatched, and plays from there. Restored matches go ahead of anything queued since. The checkpoint stays, so it can be restored again.
  - [OPEN] **Recently watched list** (last ~25 watched, requeue a subset): proposed alongside Restore queue as a general version (e.g. dozing during a single video, or noticing the next day). Not yet confirmed; size and placement undecided.

## Table in the player

- [DECIDED] **"Show table" button inside the player screen** opens the round's pre-round table on the right of the video, to check the table during the game; it can be closed again. *(user, 2026-10-12)*

## Match rows

- [DECIDED] Each match shows a neutral title (teams + competition + round where known), a watched checkbox and a play action. *(earlier decisions)*
- [DECIDED] **Missing highlights:** if a fixture has been played but no in-app highlight exists (e.g. ESPN FC skipped it), show the match as **"No highlights available"**. *(user, 2026-10-11)*
- [DECIDED] **Fallback to YouTube in the browser where possible**: e.g. a La Liga match ESPN FC skipped could link to the official LALIGA video, which can't be embedded. *(user, 2026-10-11)*
  - [DECIDED] The button is labelled **"Open on YouTube (may show score)"**. *(user, 2026-10-11)*
  - Note: knowing a match was played but has no highlight requires **fixture data**. Without a football-data key, the app only knows about matches that have videos, so "no highlights" rows can't appear.
- [DECIDED] **Video length shown by default**, with a toggle in **Advanced Settings** to hide durations. *(user, 2026-10-11)*
- [DECIDED] **Fallback label for an unmatched video** *(user, 2026-10-11)*. Normally each video is matched to a fixture in football-data (by competition, date and team names) to get the round number and official team names. Matching can fail:
  - an unusual team spelling ("Wolves" vs "Wolverhampton Wanderers FC");
  - a changed title format;
  - a competition not covered by the free tier (Carabao Cup);
  - no football-data key configured.

  Rule:
  - (1) Show the teams parsed from the video title, without a round: "Arsenal v Leeds United · Premier League".
  - (2) If even the teams can't be parsed: "Premier League highlight · Sat 10 Oct".
  - Always shown, never hidden (per "show every video").

## Settings

- [DECIDED] **No sync of watched status** (iCloud etc.) for now. *(user, 2026-10-11)* Watched state is stored locally.
- [DECIDED] Advanced Settings includes "Hide video durations" (default off).
- [DECIDED] **API keys are entered and edited in the app's Settings.** *(user, 2026-10-11)* Settings links to where each key is obtained: [Google Cloud Console → Credentials](https://console.cloud.google.com/apis/credentials) / the YouTube Data API v3 page for the YouTube key, and [football-data.org registration](https://www.football-data.org/client/register) for the fixture key. Ideally also a link to the README's step-by-step guide.
- [DECIDED] [BUILT 2026-11-01] **Keys are stored in a private file** (Application Support, readable only by the user's account), **not the Keychain**. *(user, 2026-11-01: the keys don't need strong protection, and it spares every user the Keychain password prompts.)* Keys saved in the Keychain by older versions are moved to the file once (macOS may prompt one last time), then removed from the Keychain.
- ~~[DECIDED] Keys are stored in the macOS/iPadOS Keychain.~~ Superseded 2026-11-01 (above). `.env` is only a developer convenience: a user who downloads the app has no project folder, and an iPad has no `.env`. The README key guides will point to Settings once the app exists.
  - [DECIDED] Developer builds also read `.env`, for convenience.
- [DECIDED] **Validate keys when they're entered** *(user, 2026-10-13; not built yet)*. Today keys are saved unchecked, and a bad key only shows up later as a small ⚠️ in the toolbar.
  - On Save (Settings) or Continue (first-launch setup), test the key with one cheap request: YouTube, a 1-unit Data API call; football-data, 1 request through the normal throttle.
  - Show the result right under the field:
    - ✓ "Key works"
    - ✗ "Key not recognised (check for extra spaces)"
    - ✗ "YouTube Data API v3 isn't enabled for this key's project", with a link to enable it (`accessNotConfigured`)
    - ✗ "Quota used up for today"
    - ✗ "football-data rejected this token"
    - "Couldn't reach YouTube / football-data", in which case the key is saved and checked again on the next refresh
  - A rejected key isn't saved. The setup screen won't continue until the YouTube key passes (or the check couldn't run because of the network).
  - Later refresh errors keep using the same plain-language messages, including `accessNotConfigured`, which currently shows as a raw "request failed (403, …)".

## First-launch setup flow (requested 2026-12-10, not scheduled)

- [PROPOSED] **One guided setup flow on first launch** *(user idea, 2026-12-10; not for now)*: a screen for the API keys, then the league selector, then a loading screen while the first refresh runs.
  - What exists today: a welcome screen that takes the YouTube key (required) and the football-data key (optional), and, separately, the league picker shown on first launch (`needsLeagueChoice`). There's no loading screen: the home page opens with the "Loading highlights…" banner.
  - [OPEN] To decide when it's planned: step order and back/next navigation; whether the [DECIDED] key validation is built into the key step; whether a Bzzoiro key (if adopted) is a third optional field; whether the "check for updates on launch" choice is a step; what the loading screen shows (no progress steps, per the banner decision?).

## Optional features when not configured

- [DECIDED] Fixture data (football-data key) is **optional**. *(user, 2026-10-11)*
- [DECIDED] (direction) Where a key-dependent feature would appear, show it **greyed out with a message**, e.g. in the table panel: *"Add a football-data.org key in Settings to see league tables and round numbers."*, with a button that opens Settings. *(user, 2026-10-11)*
- [DECIDED] Other things that degrade without the key: no round numbers in titles, no "no highlights available" rows, team names come from video titles.
- [DECIDED] A YouTube key is **required**. Without it, the first launch shows a setup screen that links to the guide.
