# VUT (VersaUndercutTracker)

Own-auction queue tracker for the Classic Era (Camelot 1.60.1) auction house.
Watches your active listings and tells you the moment you are no longer first
in the commodity buyout queue - undercut, tied with newer sellers ahead of
you, sold out, running low, or expired - through chat, sound, screen flash
and toast channels.

## How it works

- **Owned polling** (`C_AuctionHouse.QueryOwnedAuctions`, ~10 s cadence):
  the owned snapshot diff is the lifecycle source of truth - new lots,
  partial sales (with gold, from the status-1 sale ledger), expiries,
  cancels, low-quantity percentages.
- **Commodity rotation** (`SendSearchQuery`, one query per ~8 s beat,
  rotating across owned items - the channel cost is constant regardless of
  inventory size; each item's latency is beat x item count): competitor rows
  in match order (price ASC, newest-first within a tier) produce the
  verdict: FIRST / TIED (N units ahead of you) / UNDERCUT (by X).
- **Item channel** (script item queries are gate-refused on this client):
  a per-session probe tries `RefreshItemSearchResults`; if the gate refuses,
  items degrade to passive reads of whatever results the client holds (the
  summary-click rotation is an explicit opt-in).
- **Alerts** are transition-only: entering a bad state alerts once (with a
  per-kind cooldown); recovering to first-in-queue gets a quiet notice.
- **Adaptive pacing**: the auction house rate-limits messages shared with
  the Blizzard UI and other addons. Every throttle drop skips channel beats
  for 1 s and doubles all poll cadences (cap x8); 20 s without drops halves
  them back. If rare drops are fine for you, `/vut set slowdown 1` turns the
  slowing off - a drop then only costs the 1 s window before the scans retry.
  Drops are announced in chat (`[Auction House] throttled VUT -
  N drop(s) in the last minute, scans slowed xM`; `/vut channel throttle.chat
  off` silences) and shown in `/vut status`.
- **Send budget**: the house takes roughly 60-80 actions a minute (cancels
  included). VUT keeps its own traffic inside that room: never two messages
  in the same frame, at most 80 a minute, and a scan that has no slot waits
  its turn instead of competing with your clicks - cancels always go first.
- **Cancel button** (left of the pause toggle in the auction house title
  strip): cancels every own lot that is not first in queue - judged per lot:
  undercut by a foreign row, or tied behind foreign units/listings at the
  same price - without the per-lot Blizzard dialog, deepest undercut first.
  Your own lots never count as competition, so a lot behind your own newer
  lot (or priced above your own cheaper lot) stays; lots the last scan did
  not see are skipped and named. `CancelAuction` is hardware-event restricted on this
  client, so the call runs inside the button's own OnClick: one click (or a
  keypress bound to `/click VUTCancelUndercutButton`) cancels one batch.
  One request is in flight at a time: the next click holds until the house
  confirms the previous one (~1 s per lot); market scans pause meanwhile.
  Clicks within 0.5 s of an issued cancel are ignored, and a held click
  explains itself once per 2 s. Nothing is issued while the house is
  throttling; a cancel the throttle dropped is reported as
  "cancel dropped by the house throttle - click again".
  `cancelmode popup`/`auto` route through Blizzard's own cancel dialog
  instead of the direct API call.

## Quick start

1. Copy `VersaUndercutTracker/` into `Interface/AddOns`, enable, reload.
2. Open the auction house - monitoring runs only while it is open.
3. `/vut help` - status, manual scan, pause, cancel, settings, test alerts.

## Commands

```
/vut status                      session, lots, verdicts, channel state
/vut scan                        refresh owned + poll every commodity now
/vut pause | resume
/vut probe                       re-run the item refresh gate probe
/vut cancel                      cancel the lots that are not first (one batch per call)
/vut cancel list                 dry run: what would be canceled + cost
/vut cancel probe [mode] [id]    raw cancel probe: direct|popup|auto (type it)
/vut set owned 3                 owned poll seconds (2..120, default 3)
/vut set commodity 2             per-item commodity beat (1..300, default 2)
/vut set rotation 5              item beat (5..600, default 5)
/vut set lowpct 25               low-quantity % threshold (0 = off)
/vut set items auto|passive|click|off
/vut set cancelbatch 1           lots canceled per click (1..10)
/vut set cancelkey CTRL-F1       bind a key to the Cancel button (off clears)
/vut set cancelmode direct|popup|auto   how the button reaches the cancel call
/vut set slowdown 8             max scan slowdown after throttle drops (1 = off)
/vut set sound AUCTION_WINDOW_OPEN   SOUNDKIT symbolic name
/vut set soundfile Interface\\AddOns\\Mine\\ding.mp3   (or empty)
/vut set flash 1.5               flash seconds
/vut set toast 6                 toast seconds
/vut cooldown undercut 120       per-kind alert cooldown
/vut channel undercut.sound off  per-kind channel toggles
/vut test undercut               dispatch a test alert
```

The same surface is the `/run VUT.*` machine API (`VUT.Set`, `VUT.Status`,
`VUT.Test`, ...). Settings persist account-wide; quantity baselines and
verdicts are per-session (a fresh login re-anchors the low-quantity baseline
at whatever remains).

## Development

Hexagonal architecture (pure domain, ports as contracts, thin adapters,
single composition root). Gates: StyLua, luacheck (with boundary rules),
busted specs, TOC coverage, LuaLS strict - see `AGENTS.md` and `scripts/`.
`VUTProbe/` is the raw-payload dump probe used to pin the client's wire
behavior (see its README for the verified-facts log). The addon folder keeps
the full name `VersaUndercutTracker`; the addon itself is `VUT` (title,
`/vut`, `/run VUT.*`, `VUTDB`).
