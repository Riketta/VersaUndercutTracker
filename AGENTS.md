# VUT - agent rules

Own-auction queue tracker for the Classic Era (Camelot 1.60.1) auction house:
undercut / tied / sold-out / low-quantity alerts through chat, sound, flash
and toast channels. Hexagonal core, strict type gates, zero taint surface.

## Verified wire facts (do not re-litigate - pinned by specs or probes)

All verified in game on the target client (2026-11, VUTProbe dumps +
AuctiMogger's fork evidence on the same build):

1. **Own listings are self-marked** in search results: `owners` contains the
   literal `"player"`, plus `containsOwnerItem` / `containsAccountItem` /
   `numOwnerItems`. No name matching anywhere.
2. **Commodity match order**: `unitPrice` ASC, and within a price tier the
   NEWEST listing sells first ("last placed sells first" - the delivered row
   order IS the buy order; no reversal). This is the cancel/repost-
   jump-the-queue behavior. Row shape depends on the query's
   `separateOwnerItems` flag (3rd arg of SendSearchQuery): `false` MERGES
   same-price owners into tier rows (own units ride inside via
   `numOwnerItems` - the UI "grouped" first-click view of cached results);
   `true` (what the Auctions tab sends - AuctionsItems/AuctionsCommodities
   contexts) returns per-listing rows with the own listing separate at its
   queue position (the UI "detailed" second-click view; observed in game:
   first click refreshes the cached shape in place via HasSearchResults ->
   RefreshItemSearchResults, second click re-queries). VUT queries with
   `true`; positions are row-granular in that shape. VERIFIED in game
   (2026-11): `separate=true` from script passes the gate; own lots return as
   individual rows in post-time position within the tier (newest first,
   auctionID-descending), while foreign same-price listings may still merge
   among themselves - rows above the first own row are the unitsAhead. Own
   rows carry the REAL auctionID (observed 2026-12: commodity own rows
   195691811/195671650 = the OWNED active rows), and Blizzard's own
   Auctions-tab cancel path reads `itemSearchResultInfo.auctionID` for own
   ITEM rows too (`Blizzard_AuctionHouseAuctionsFrame.lua`,
   OnItemSearchResultSelected -> SelectAuction) - per-lot verdicts
   (`Queue.lotPositions`) match market rows to owned lots by auctionID in the
   per-listing shape (grouped item rows expand by price instead - fact 10).
3. **Owned list** (`GetOwnedAuctionInfo`): `status 0=Active, 1=Sold`; the
   status-1 rows are a per-sale LEDGER (qty + gold; `buyoutAmount = qty x
   unit price` there), can repeat an auctionID, and vanish eventually.
   ACTIVE commodity rows carry the UNIT price in `buyoutAmount` (verified:
   60-lot at 954); ACTIVE item rows carry the LISTING price there too - an
   item auction is one unit (fact 10), never a stack total. Row order is
   unstable between queries. `GetOwnedAuctionTypes`
   ACTIVE keys only. The ledger SURVIVES reloads server-side: the first
   FULL owned snapshot (`HasFullOwnedAuctionResults`) of a session baselines it
   silently (no replay of pre-session sales as alerts; only growth after the
   baseline is a sale). Partial `OWNED_AUCTIONS_UPDATED` payloads are NEVER
   ingested - a partial baseline replayed late-arriving rows as sold alerts
   (observed in game). `PLAYER_LOGIN` fires an early script-side owned query so
   the baseline settles before the AH opens; the AH-open refresh is the
   fallback.
4. **Gates** (script-context): `QueryOwnedAuctions` PASSES (~0.1s answer).
   Commodity `SendSearchQuery` PASSES (wire doc: 100 searches/min cap).
   Item `SendSearchQuery`/`QueryItem` are REFUSED (empty result sets).
   Blizzard-handler clicks (`button:Click()`) answer for items. A commodity
   answer fires BOTH `COMMODITY_SEARCH_RESULTS_RECEIVED` (payload-LESS) and
   `COMMODITY_SEARCH_RESULTS_UPDATED` (itemID); the core re-verdicts on both
   (RECEIVED re-reads the core's own last query).
5. **Event quirks**: `AUCTION_CANCELED`'s payload is NOT an auctionID
   (garbage value observed); the `CancelAuction` post-hook argument is
   equally untrustworthy; `AUCTION_HOUSE_AUCTION_CREATED` did not fire on
   a commodity post; `AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED` fires around
   UI actions too. Consequence: the owned-snapshot DIFF is the lifecycle
   source of truth; events are hints only. Cancels are attributed by a
   TIME WINDOW (closures and new ledger rows within ~10s of a cancel
   request classify as canceled, and in-window ledger rows never alert as
   sold) - id matching is only a bonus. Ledger dedup counts SIGNATURE
   OCCURRENCES: identical (auctionID, qty, gold) rows coexist for repeat
   partial sales of one listing; growth, not presence, is the sale signal.
6. **Browse full read** (empty `SendBrowseQuery`) works from script but paging
   stalled at page 1 in our probe; the channel is NOT used. Favorites are
   untouched by policy.
7. **ItemKeyInfo field names**: this fork returns `itemName` (retail spells
   it `name`) - the name chain reads both. Display names resolve: own-lot
   itemLink seeds first (free, exact), then GetItemKeyInfo, then
   C_Item.GetItemInfo; cold misses queue a server request and re-resolve on
   ITEM_KEY_ITEM_INFO_RECEIVED (unpaced re-probes are a request flood).
   Own ITEM lots carry the full hyperlink; commodity records do not.
8. **CancelAuction is hardware-event restricted**: the 1.60.1.70790 dump
   flags `C_AuctionHouse.CancelAuction` with `HasRestrictions = true` - the
   same flag as `PostItem`/`PlaceBid`/`StartCommoditiesPurchase` and, across
   the dump, `SendChatMessage`/`C_Item.DeleteItem`/pings; taint-protected
   functions (`C_Spell.CastSpell`) carry NO such flag, and neither do the
   search/query APIs. Blizzard's own path: row select -> `CancelAuctionButton`
   -> `CANCEL_AUCTION` StaticPopup (cost via `GetCancelCost`) -> Accept ->
   `CancelAuction`. Consequence: every cancel runs synchronously inside a
   real click/keypress (Cancel button OnClick, slash command,
   `/click VUTCancelUndercutButton`, CLICK keybind) - a timer/event hop or
   `button:Click()` gets `ADDON_ACTION_BLOCKED`. `CanCancelAuction` and
   `GetCancelCost` are unrestricted reads. TSM's retail cancel thread calls
   the API without hardware events (retail has no flag); on this client only
   its named-button + `/click` macro pattern applies. OBSERVED in game
   (2026-12): nine rapid DIRECT cancels from the button were all accepted
   (pcall ok, no block) yet stayed unconfirmed - the owned snapshots kept
   all nine lots - until the next manual Blizzard-UI cancel, which flushed
   all nine at once. VERIFIED right after (2026-12): a single DIRECT cancel
   typed as `/vut cancel probe` executes promptly ("Auction canceled." at
   once), and the POPUP path (Blizzard's dialog, manual Accept) works too;
   the session showed 23 `AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED` events
   with the commodity rotation stalled for 16 s, so the nine-lot burst was
   the house rate-limiting VUT and starving the owned updates that confirm
   cancels. A second run with one request in flight: three of four cancels
   executed within ~1 s each ("Auction canceled." after each), the fourth
   was issued but never honored - 33 drops in that minute - i.e. a cancel
   can itself be dropped by the throttle. Consequences: the core issues
   ONE request in flight (holds while any cancel is pending), beats slow
   down adaptively on drops, nothing is issued inside the post-drop window
   or within 1 s of the last cancel, the AUCTION_CANCELED push confirms the
   pending lot (no owned round-trip needed), and `cancelMode` = popup/auto
   routes through Blizzard's own `CANCEL_AUCTION` dialog (its OnAccept is
   the same API call) as the diagnostic/fallback path
   (`/vut cancel probe direct|popup|auto [id]`).

9. **Budget** (user experience, 2026-12 - not probe-pinned): 60-100 AH
   actions per minute run without throttling (assumed: every AH message
   counts - search, owned query, cancel). VUT's own sends at the default
   cadences: idle = owned 20 + commodity 30 + item 12 = 62/min; a cancel run
   at the 1 s floor = 60 cancels + 20 owned = 80/min, the market beats held
   for the whole run (`CANCEL_PAUSE_SECONDS` outlives the cadence) and the
   push-driven owned query coalescing into the beat (before the pacer it
   pushed the run to ~120-140/min). The
   remainder is the UI's and co-resident addons'. Drops seen while VUT itself
   sent only 17/min (in game, 2026-12) therefore mean the budget is SHARED
   or that same-frame bursts trip the limiter regardless of rate - the
   adaptive slowdown stays the safety valve either way.

10. **Item prices and row shapes** (pinned 2026-12 from the client's own UI
    code in the 1.60.1.70790 dump plus the in-game Shifting Cloak case): every
    ITEM auction is ONE unit. Blizzard's item sell frame posts a quantity as
    one auction per unit (`AUCTION_MULTISELL_UPDATE`; `GetTotalPrice =
    quantity x price`, its price inputs are per item) and the Auctions summary
    prints `x N` only for quantity > 1. Hence `ItemSearchResultInfo.buyoutAmount`
    IS the listing price (= per-unit price: the Buyout column prints it raw,
    the Sell frame's cheapest-entry comparison uses it raw) and an owned ITEM
    lot's `buyoutAmount` is its price. A search row's `quantity` counts the
    same-price LISTINGS merged into the row (the UI prints it only when > 1):
    1 in the per-listing shape, several sellers' listings in the GROUPED shape
    (separateOwnerItems=false). The held results VUT refreshes can be in
    either shape - the Sell tab's price lookup creates the cache grouped, the
    Auctions tab's own query per-listing - and the script-side
    `RefreshItemSearchResults` evidently answers GROUPED even after the tab's
    per-listing query (observed 2026-12: the tab showed the own lot as a
    separate "You" row on top while VUT's refresh read it merged with the two
    foreign listings, flipping TIED/FIRST on consecutive beats and alerting
    "tied ... order unknown" three times; the mechanism is inferred from that
    flip-flop). In the grouped shape the own listing rides INSIDE a merged row
    (`containsOwnerItem`, `totalNumberOfOwners` > 1; item rows have no
    `numOwnerItems`) and the order inside the row is UNKNOWABLE: such a read
    proves only "not undercut" - `Queue.item` returns FIRST with
    `grouped = true`, which never alerts, never resets cooldown stamps and
    never overturns a live per-listing TIE at the same price
    (`Core:groupedKeepsTie`; it stops applying once the tied lot is gone).
    Item TIE alerts therefore come only from per-listing reads (the Auctions
    tab's summary-row click in item view). The row's auctionID is only a
    representative, so the position is handed to every own lot at that price
    (`Core:shareItemPositions`) - undercuts cancel from either shape. Before
    this was pinned VUT divided
    `buyoutAmount` by `quantity`: a 29g 98s lot in a 3-seller row read as
    "yours 9g 99s 33c" against a 7-listing 29g 99s row read as "market 4g 28s
    43c" - a phantom undercut.

Still to verify in game: whether the `auto` cancel path (dialog + scripted
Accept inside one click) executes like the manual Accept; several
`CancelAuction` calls inside ONE hardware event (`/vut set cancelbatch N`
then one click - server throttle unknown; whether a blocked cancel surfaces
as a pcall error - the core also flags unconfirmed requests after 8 s);
what trips the limiter at low send rates (drops seen while VUT sent 17/min:
the shared budget or same-frame bursts - fact 9); whether the script-side
`RefreshItemSearchResults` really regroups after the Auctions tab's per-listing
query (inferred in fact 10: run `/vp queuei` right after a VUT item beat while
the tab shows "You" as a separate row); whether a grouped item row's
`auctionID` is the own lot's or a foreign co-tenant's (handled either way -
fact 10); `SendSellSearchQuery` from script (the Sell tab's variant, no
`HasRestrictions` flag in the dump) as a per-listing item channel without
clicks - never tried; `COMMODITY_PURCHASED` seller-side payload (the ledger already
covers sales). VERIFIED 2026-11: `RefreshItemSearchResults` from script
answers for HELD keys only (the held-results cache is wiped on reload; the
core picks the path per beat).

## Structure

```
VersaUndercutTracker/          the addon folder (full name; TOC title is VUT)
  domain/                      pure Lua, NO game API (luacheck-enforced)
    types.lua                  boundary validators, key identity, money
    config.lua                 settings defaults/clamps, untrusted coercion
    ownlist.lua                owned-snapshot diff state machine + ledger
    queue.lua                  match-order verdicts (commodity/item) + per-lot positions
    cancel.lua                 cancel plan: every lot not first -> ordered lots, cost, echo text
    alerts.lua                 severity map, cooldown gate, message text
    pacer.lua                  AH send budget: gap, cap, yield (pure; cancels record, never ask)
    core.lua                   orchestration (driven beats, transitions)
  ports/                       @meta contract docs only (inbound/outbound)
  adapters/outbound/           ah_owned, ah_market, ah_cancel (pcall wraps of
                              the hardware-restricted CancelAuction),
                              notify_* (chat/sound/flash/toast/bus), savedvars,
                              clock, item_info
  adapters/inbound/           events (sole AH event registrar + cancel
                              post-hook), timer driver, console API, slash
  ui/                         own frames parented into Blizzard chrome
                              (AH-frame pause + Cancel buttons - the Cancel
                              button is the hardware-event host for cancels;
                              red summary rows for undercut items via
                              ScrollUtil callback)
  bootstrap.lua               composition root (ADDON_LOADED; only place
                              that instantiates adapters and injects ports)
VUTProbe/                      dev-only dump probe (packaged separately)
spec/                          busted specs (pure domain; run via shim)
scripts/                       gates: run_tests.lua (busted shim),
                              check_toc.lua, assert_lls_clean.lua,
                              bootstrap-tools.sh, ci_local.sh
```

Naming: the addon is `VUT` everywhere - TOC title, `_G.VUT` namespace,
`VUTDB` SavedVariables, `/vut` slash, `/run VUT.*` machine API, `VUTProbe`
dev addon. The FOLDER (and TOC filename, and the ADDON_LOADED name) keep the
full name `VersaUndercutTracker`. Never use the old `Versa` prefix
elsewhere.

Hexagonal rules (CI-enforced via `.luacheckrc` file rules):
- `domain/` and `ports/` get NO game globals beyond the `VUT` namespace.
- Adapters validate raw game payloads into domain types at the boundary
  (`Types.sanitize*`); malformed input is dropped, never repaired inside.
- The core owns POLICY (what to poll, when to alert, verdict transitions);
  adapters own MECHANICS (wire sends, frames, timers, persistence).
- Alert wording lives in `domain/alerts.lua`; channel adapters only render
  what `alert.routing` enables.
- Everything notified/alerted flows through the NotifierBus with routing
  decided by the domain config - channels never re-decide.

## Taint posture

Read-only plus cosmetic writes on OWN frames only. The only interactions with
Blizzard objects: event registration, `hooksecurefunc` POST-hooks
(`C_AuctionHouse.CancelAuction`), reading `AuctionHouseFrame` data APIs, and
`button:Click()` on rendered Auctions summary rows (runs Blizzard's own
handler - the proven gate-clean path; never call frame mixin methods from
addon context, the search gate refuses those queries). Flash/toast frames are
ours; nothing touches shared fade/flash tables or Blizzard containers. The
pause button is our own `CreateFrame` child of `AuctionHouseFrame` in the
title-strip chrome (verified empty in the 1.60.1.70790 dump: between the
centered title and CloseButton) - parenting/anchoring only. The Auctions
summary-row paint hooks through the official
`ScrollUtil.AddInitializedFrameCallback` (post-init addon access point) and
writes only `SetTextColor` on the row's own Text, restoring the captured
original color; verdict-driven display policy (which states count as
not-first) lives in the domain (`status().notFirst` - a key is not-first
when any of its lots sits behind foreign competition).

The ONE write to game state is `C_AuctionHouse.CancelAuction` through the
CancelPort (`adapters/outbound/ah_cancel.lua`, pcall-wrapped), issued only
by `Core:cancelUndercut`/`cancelProbe` synchronously from the Cancel button's
OnClick, a slash command, a `/click` macro or a CLICK keybind - the API is
hardware-event restricted (wire fact 8). No timer, event handler or
`button:Click()` ever reaches it; the owned-snapshot diff confirms the
outcome (`reconcileCancels` flags requests the house never honored). The
keybinding (`/vut set cancelkey`) is a plain `SetBinding` + `SaveBindings`
out of combat, targeting our own named frame.

## Gates (every change, before commit)

```
bash scripts/bootstrap-tools.sh   # once: StyLua 2.6.0 + LuaLS 3.19.1
bash scripts/ci_local.sh          # stylua --check, tests, TOC, LLS
```

- StyLua formatting is canonical (spaces, indent 4, double quotes, col 120,
  Unix line endings) - never hand-format.
- LuaLS `--checklevel=Warning`: ZERO reported problems.
- luacheck clean; a new game global goes into BOTH `.luacheckrc` and
  `.luarc.json` allowlists in the same change.
- Every pure-logic change ships specs; the full local gate must pass.
- `## Interface:` in the TOC matches the target client (`16001, 120100`).
- In-game validation with `/console scriptErrors 1` after touching anything
  near Blizzard frames; taint errors surface late and silently.

## Conventions

- Lua 5.1 (no `goto`, `unpack` not `table.unpack`).
- Session clock via `ClockPort:now()` (GetTime); baselines, cooldown stamps
  and verdicts are SESSION state by design - only settings persist
  (account-wide `VUTDB`, settings only, coerced on load).
- Poll cadences: owned 3 s, commodity rotation 2 s, item rotation 5 s
  (clamps 2..120 / 1..300 / 5..600).
  Rotation cost is 60/beat searches per minute TOTAL (constant in item
  count; per-item latency = beat x owned items) against the 60-100/min
  budget (fact 9) shared with the UI and co-resident addons; the
  throttle-drop backoff is the safety valve.
- Send pacer (`domain/pacer.lua`): every non-cancel send asks first. GAP -
  no two sends closer than 0.5 s (same-frame pairs are the burst the fork
  drops); BUDGET - at most 80 sends per rolling 60 s, cancels INCLUDED (the
  top of the "60-80 definitely OK" room; over it a send WAITS for a slot,
  it never drops); YIELD - owned > commodity > item while a higher channel
  is waiting for a slot. Cancels never ask (hardware-event bound, cannot be
  delayed) but they record, so beats yield to them and never the reverse. A
  held beat returns `false, retryAfter` and the timer driver reschedules it
  at `min(retryAfter, cadence)` (floor 0.05 s) - delayed, not dropped. Idle
  demand (62/min) never meets the cap; a 1 s cancel run sits exactly on it
  (60 + 20). Phase 2 if ever needed: a poll loop inside the pacer with
  priority ordering replaces the per-beat timers.
- Adaptive pacing: every `AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED` skips
  channel beats and holds cancels for 1 s AND doubles all three beats
  (`Core:cadence()` = configured x slowdown) up to `slowdownMax`
  (`/vut set slowdown N`, 1..64, default 8; 1 = OFF - a drop then costs only
  the post-drop window, after which the held beats retry at full cadence:
  rare drops are cheap to wait out and the send pacer already bounds the
  rate); a clean window of 20 s halves the factor back. The skip only covers
  the burst right after a drop - the slowed cadence is the real limiter when
  the feature is on, and drops land even at low send rates, so a longer
  window just blocked cancels. The cap is read live: lowering it clamps a
  slowdown already in effect.
  The timer driver self-reschedules and reads the effective cadence before
  every beat, so no restart is needed. Drops are counted in
  `status().throttle` (total, last-minute, VUT's own sends last-minute, age,
  slowdown, slowdownMax) and announced through the bus as the `throttle`
  kind (chat, 30 s cooldown). The slowdown clause of the alert, `/vut status`
  and the button tooltip is `Alerts.slowdownText`: "scans slowed xN" while
  slowed, "slowdown up to xN" while on but idle, "slowdown off" at cap 1.
- One owned channel (`Core:requestOwned(source)`): `startup`/`open`/`resume`/
  `scan` are baselines and explicit actions and send at once; the beat asks
  the pacer and reports holds; pushes, expiry hints and purchases coalesce
  into a 2 s owned interval and, inside a cancel run (3 s past the last
  issue), into the beat - the push confirms the lot, the beat lands the
  truth. Before this rule a 1 s run pushed ~120-140 sends/min (every push
  sent its own owned query past a 0.5 s coalesce).
- The `/run VUT.*` machine API and `/vut` slash share the console adapter;
  every settings write goes through `Config.coerce` on a candidate copy,
  mutates the shared table in place, persists, then restarts timers. Known
  keys come from `Config.SETTABLE` (nil-defaulted fields such as
  `cancelKey`/`soundFile` are settings too) and the coerced field is assigned
  explicitly so a value coerced back to nil clears in place.
- Pause (slash or AH-frame button) is a FULL monitoring freeze: no beats, no
  owned ingestion, no verdicts, no alerts. Resume re-baselines silently
  (fresh own-list baseline, no pending noactive keys, no stale verdicts or
  market stamps) so cancel/repost churn during the pause never replays as
  alerts; resuming while running is a no-op.
- Cancel button (`VUTCancelUndercutButton`, left of the pause toggle):
  `Core:cancelUndercut` cancels up to `cancelBatch` (default 1) planned lots
  per hardware event - every active lot whose OWN market position is not
  first (`Queue.lotPositions`: UNDERCUT when a foreign row is cheaper, TIED
  when foreign units/listings at the same price sit above the lot - per-listing
  reads only, a grouped item row proves no order, fact 10; the
  seller's own lots never count as competition, so a lot behind a newer own
  lot or priced above a cheaper own lot stays). A key whose best lot is not
  first has no first lot at all; a FIRST key can still hide lots that fell
  behind - those are the per-lot win. Lots with no position from the last
  market answer are skipped and named ("no market position yet"); positions
  are stamped with the key verdict and age under the same `maxAge` gate.
  `status().notFirst` marks a key when ANY of its lots is behind (red = the
  plan has work), `status().lots` / `/vut status` list the per-lot positions.
  Deepest undercut first. ONE request in flight: while any cancel awaits the
  house's confirmation the next click holds - the AUCTION_CANCELED push
  confirms the pending lot (one candidate, payload-less on this fork), so a
  click cadence of ~1 s works; nothing is issued inside the 1 s post-drop
  window or within 1 s of the last issued cancel (2 s until 2026-12, too
  slow in play - the in-flight hold and the post-drop grace cover a dropped
  cancel), and a drop seen while a
  cancel is pending shortens the confirmation grace from 8 s to 3 s
  ("cancel dropped by the house throttle - click again"; the hold line names a
  drop seen meanwhile and counts down to the retry). The grace is evaluated by
  EVERY pending reader - the click itself, `planCancel`, `pendingCancelCount`
  (hence the beats and the 1 Hz button refresh) - never only by an owned
  snapshot, which is the channel the throttle starves and which nothing
  ingests while paused. A request past it is dropped, the lot returns to the
  plan and the next click re-issues it ("retried" in the echo); the
  AUCTION_CANCELED push confirms the pending lot while paused too (bookkeeping
  only, no owned query). Root cause of the endless "waiting" reported in game
  (2026-12): the grace only ran inside `onOwnedUpdated`, so the hold outlived
  it whenever owned snapshots were slowed/dropped or paused. Spam control: a
  click within 0.5 s of an issued cancel
  is ignored without an echo, and a held click echoes its reason once per 2 s
  per reason - a queue cannot exist here, the restricted call only runs on a
  hardware-event stack, so the next lot always needs the next click (the
  label reads `Cancel (waiting)` while in flight). Market beats
  (`Core:marketHeld`) hold for the whole in-flight window plus 2 s after each
  issue; the owned beat keeps running (it frees a request the house never
  honored) and NO owned query rides out beside the cancel - two messages in
  one frame is the burst the fork drops, and a dropped owned query would read
  as a dropped cancel. In-flight = a requested lot the own list still holds;
  foreign ids (the post-hook's untrustworthy payload) neither hold nor block.
  `cancelMode` picks the path:
  `direct` calls the API from the button's OnClick; `popup` opens Blizzard's
  `CANCEL_AUCTION` dialog and the user clicks Accept; `auto` opens it and
  clicks Accept inside the same OnClick - all three keep the restricted
  call on a hardware-event stack. Positions older than `Cancel.maxAge`
  (8 item rotations, min 30 s) are skipped with a stale hint unless paused;
  lots the client refuses (`CanCancelAuction` false) are counted, not
  issued. A refused call flags `blocked` (button label + `/vut cancel probe`)
  and the next confirmed cancel clears it; outcome feedback is a direct chat
  echo, not an alert (the owned diff still classifies the closure as a quiet
  `canceled` event). Throttle drops (`AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED`)
  are counted in `status().throttle` and shown while recent.
- Alert kinds: undercut, tied, sold, expired, canceled, lowqty, noactive,
  recovered, throttle (operational: the house rate-limited VUT and the
  beats slowed - chat only, 30 s cooldown). Market alerts are transition-only plus worsening (a deeper
  undercut or more units/listings ahead of an existing tie re-alerts,
  cooldown-gated; improvements stay quiet); reaching a PROVEN FIRST (or
  losing own rows) ends the cycle and clears that key's undercut/tied cooldown
  stamps, so a fresh tie/undercut after a cancel/repost cycle alerts
  immediately; a grouped item FIRST (own row shared, order unknowable -
  fact 10) is stored quietly: no recovered alert, no stamp reset, and it
  never overturns a live per-listing tie;
  sold alerts dedup closure-vs-ledger by quantity tag.
