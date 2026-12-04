-- VUT - core orchestration. Owns POLICY: what to poll, when
-- to alert, how verdicts map to alert kinds. Mechanics (wire sends, UI,
-- timers, persistence) live in adapters; this module is driven through its
-- inbound methods and drives its outbound ports.

local V = _G.VUT or {}
_G.VUT = V
V.domain = V.domain or {}

local Types = V.domain.Types
local Queue = V.domain.Queue
local Alerts = V.domain.Alerts
local OwnList = V.domain.OwnList
local Cancel = V.domain.Cancel
local Pacer = V.domain.Pacer

--- The core: driven beats + transitions over the outbound ports. The
--- method set doubles as the ControlPort contract (ports/inbound.lua).
---@class Core
---@field settings Settings
---@field ownedPort OwnedAuctionsPort
---@field marketPort MarketPort
---@field notify NotifierPort
---@field clock ClockPort
---@field itemInfo ItemInfoPort
---@field persist PersistencePort|nil
---@field cancelPort CancelPort|nil
---@field ownlist OwnList
---@field alerts AlertPolicy
---@field sessionOpen boolean
---@field paused boolean
---@field throttleUntil number
---@field verdicts table<string, table>
---@field lotPositions table<number, table> auctionID -> market position of the lot (Queue.lotPositions + at/keyString/itemID)
---@field keyHadActive table<string, number>
---@field keyItemIDs table<string, number>
---@field commodityCursor number
---@field itemCursor number
---@field itemProbe table
---@field cancelBlocked table|nil {at: number, message: string}: last refused or unconfirmed cancel
---@field throttleDrops number AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED count this session
---@field lastThrottleAt number|nil session-seconds stamp of the last throttle drop
---@field throttleStamps number[] drop stamps inside the display window
---@field lastDropAt number|nil restarts the clean window that decays the slowdown
---@field slowdown number beat multiplier: configured cadence x this (1 = none)
---@field lastOwnedSendAt number|nil stamp of the last owned query, whatever asked for it
---@field lastCancelIssuedAt number|nil pacing floor between issued cancels
---@field lastCancelSkip table|nil {reason: string, at: number}: the last held-click echo
---@field dropSeenSinceCancel boolean a throttle drop landed while a cancel was pending
---@field pacer Pacer the AH message budget: gap, cap, yield
local Core = {}
Core.__index = Core

--- Backoff after a throttle drop: skip channel beats and hold cancels for a
--- short window. The beat CADENCES (configured x slowdown below) are the real
--- limiter - this only covers the burst right after a drop, so it stays short:
--- drops land even at low send rates, and a long window blocked cancels for
--- most of a busy session.
local THROTTLE_BACKOFF_SECONDS = 1
--- Adaptive pacing: every throttle drop DOUBLES the beat cadences up to the
--- configured cap (settings.slowdownMax, this constant as the fallback; 1 =
--- off), a clean window halves them back. A dropped message costs more than a
--- slower beat - it is the owned update that would have confirmed a cancel -
--- but the cap is the user's call: rare drops are cheap to wait out (the
--- post-drop window, then the held beats retry) and the send pacer already
--- bounds VUT's rate.
local SLOWDOWN_MAX = 8
local SLOWDOWN_CLEAN_SECONDS = 20
local THROTTLE_WINDOW_SECONDS = 60
--- One owned channel: the beat, the cancel push, expiry hints and purchase
--- events all file the same request, and no two owned queries go out closer
--- than this whatever asked (the beat is 3 s, so only events ever coalesce).
local OWNED_MIN_SECONDS = 2
--- A cancel "run" - cancels flowing at the click floor - lasts this long past
--- the last issue. Inside it the push confirms the lot and the owned beat
--- lands the truth, so event-driven owned requests would only spend budget
--- (before this rule a 1 s run pushed ~120-140 sends/min).
local CANCEL_RUN_SECONDS = 3
--- How soon a held beat re-checks when nothing better is known (a cancel
--- awaiting the house). At least the pacer's gap so a retry can pass it.
local BEAT_RETRY_SECONDS = 0.6
--- Cancel pacing against the house's rate limit: never issue inside the
--- post-drop backoff, keep this floor between issued cancels. Observed: three
--- of four ~1s-spaced cancels executed, the fourth was dropped under 33
--- drops/min - the one-in-flight hold and the post-drop grace absorb a dropped
--- one, and the 2 s floor felt slow in play (2026-12), so the floor is 1 s.
--- The market beats hold for the whole time a cancel awaits the house plus a
--- quiet window after each issue (Core:marketHeld) so the confirmation push
--- has room; the owned beat keeps running - it is the truth channel that frees
--- a request the house never honored. No owned query rides out right behind
--- the cancel either: two messages in one frame is the burst this fork's
--- limiter drops, and a dropped owned query would read as a dropped cancel
--- (dropSeenSinceCancel).
local CANCEL_MIN_INTERVAL = 1
local CANCEL_PAUSE_SECONDS = 2
--- Click debounce: a double-click is one intent. Clicks this close after an
--- issued cancel are ignored without an echo.
local CANCEL_DEBOUNCE_SECONDS = 0.5
--- A held click (cancel in flight, post-drop window, pacing floor) echoes its
--- reason once per window - spamming the button must not spam the chat.
local CANCEL_SKIP_ECHO_SECONDS = 2
--- AUCTION_CANCELED attribution window: with one request in flight the push
--- confirms that lot (the fork's payload is not an auctionID).
local CANCEL_HINT_WINDOW = 10
--- Confirmation grace before a request counts as never honored; a throttle
--- drop seen since the request shortens it (the cancel itself was dropped).
--- Every pending reader ages requests out (Core:reconcileCancels) - never
--- only the owned snapshot: that channel is what the throttle starves, and
--- nothing ingests while paused, so a hold must not depend on it.
local CANCEL_CONFIRM_SECONDS = 8
local CANCEL_CONFIRM_AFTER_DROP_SECONDS = 3

---@param deps table {settings, ownedPort, marketPort, notify, clock, itemInfo, persist?, cancelPort?}
---@return Core
function Core.new(deps)
    return setmetatable({
        settings = deps.settings,
        ownedPort = deps.ownedPort,
        marketPort = deps.marketPort,
        notify = deps.notify,
        clock = deps.clock,
        itemInfo = deps.itemInfo,
        persist = deps.persist,
        cancelPort = deps.cancelPort,
        ownlist = OwnList.new(),
        alerts = Alerts.new(deps.settings),
        sessionOpen = false,
        paused = false,
        throttleUntil = 0,
        verdicts = {}, ---@type table<string, table> keyString -> last verdict
        lotPositions = {}, ---@type table<number, table> auctionID -> last market position
        keyHadActive = {}, ---@type table<string, number> keyString -> itemID
        keyItemIDs = {}, ---@type table<string, number> keyString -> itemID (labels)
        commodityCursor = 0,
        itemCursor = 0,
        itemProbe = { state = "unknown", at = 0, itemID = nil },
        cancelBlocked = nil,
        throttleDrops = 0,
        lastThrottleAt = nil,
        throttleStamps = {},
        lastDropAt = nil,
        slowdown = 1,
        lastOwnedSendAt = nil,
        lastCancelIssuedAt = nil,
        lastCancelSkip = nil,
        dropSeenSinceCancel = false,
        pacer = deps.pacer or Pacer.new(),
    }, Core)
end

-- ===== helpers ===============================================================

---@param itemID number
---@return string
function Core:itemLabel(itemID)
    local name = self.itemInfo and self.itemInfo:name(itemID)
    if type(name) == "string" and #name > 0 then
        return name
    end
    return "#" .. itemID
end

--- Fires one alert through the policy gate and the notifier bus.
function Core:dispatch(kind, keyString, facts, label, tag)
    if self.alerts:gate(kind, keyString, self.clock:now(), tag) then
        self.notify:dispatch({
            kind = kind,
            severity = Alerts.SEVERITY[kind],
            text = Alerts.text(kind, label, facts),
            routing = self.settings.channels[kind] or {},
        })
    end
end

--- Distinct owned commodity itemIDs and item keys (domain-shaped).
function Core:ownedItemSets()
    local commodityIDs = {}
    local itemKeys = {}
    for _, lot in ipairs(self.ownlist:activeLots()) do
        self.keyItemIDs[lot.keyString] = lot.itemID
        if lot.isCommodity then
            commodityIDs[#commodityIDs + 1] = lot.itemID
        else
            itemKeys[#itemKeys + 1] = {
                keyString = lot.keyString,
                itemID = lot.itemID,
                itemLevel = lot.itemLevel,
                itemSuffix = lot.itemSuffix,
                battlePetSpeciesID = lot.battlePetSpeciesID,
            }
        end
    end
    return commodityIDs, itemKeys
end

-- ===== session (driven by the events adapter) =================================

--- PLAYER_LOGIN: fire the owned query once, early, so the session baseline
--- settles BEFORE the auction house opens - sales landing between login and
--- the first AH visit then diff against a complete baseline instead of racing
--- the AH-open update stream. If the pre-AH query is refused, the AH-open
--- refresh is the fallback baseline moment.
function Core:onStartup()
    self:requestOwned("startup")
end

function Core:onAhOpen()
    self.sessionOpen = true
    self.itemProbe = { state = "unknown", at = 0, itemID = nil }
    self:requestOwned("open")
end

function Core:onAhClose()
    self.sessionOpen = false
end

--- The slowdown cap from settings (1 = the feature is off: a drop only costs
--- the short post-drop window, then the held beats retry at full cadence).
---@return number
function Core:slowdownCap()
    return math.max(1, tonumber(self.settings.slowdownMax) or SLOWDOWN_MAX)
end

function Core:onThrottleDrop()
    local now = self.clock:now()
    self.throttleUntil = now + THROTTLE_BACKOFF_SECONDS
    -- Surfaced through status()/the button tooltip: drops around a cancel
    -- burst mean the confirmation channel (owned updates) starved.
    self.throttleDrops = (self.throttleDrops or 0) + 1
    self.lastThrottleAt = now
    self.lastDropAt = now
    self.throttleStamps[#self.throttleStamps + 1] = now
    -- A drop while a cancel awaits the house most likely WAS that cancel.
    if self:pendingCancelCount() > 0 then
        self.dropSeenSinceCancel = true
    end
    self.slowdown = math.min(self:slowdownCap(), (self.slowdown or 1) * 2)
    -- Operational notice through the bus; the per-kind cooldown keeps a
    -- drop storm to one line.
    self:dispatch(
        "throttle",
        "ah",
        { drops = self:recentThrottleDrops(now), slowdown = self.slowdown, slowdownMax = self:slowdownCap() },
        "Auction House",
        nil
    )
end

--- Drops inside the display window; prunes the stamps it passes.
---@param now number
---@return number
function Core:recentThrottleDrops(now)
    local keep = {}
    local recent = 0
    for _, at in ipairs(self.throttleStamps) do
        if (now - at) <= THROTTLE_WINDOW_SECONDS then
            recent = recent + 1
            keep[#keep + 1] = at
        end
    end
    self.throttleStamps = keep
    return recent
end

--- Effective beat cadences for the timer driver: configured x slowdown.
--- Called before every beat, so the decay check lives here.
---@return table {owned: number, commodity: number, item: number}
function Core:cadence()
    local now = self.clock:now()
    -- a cap lowered live (/vut set) clamps a slowdown already in effect
    self.slowdown = math.min(self.slowdown or 1, self:slowdownCap())
    if self.lastDropAt and (self.slowdown or 1) > 1 and (now - self.lastDropAt) >= SLOWDOWN_CLEAN_SECONDS then
        self.slowdown = math.max(1, self.slowdown / 2)
        self.lastDropAt = now
    end
    local factor = self.slowdown or 1
    return {
        owned = self.settings.ownedPollSeconds * factor,
        commodity = self.settings.commodityPollSeconds * factor,
        item = self.settings.itemRotationSeconds * factor,
    }
end

--- Counts a cancel issued to the house: cancels never ask the pacer (they
--- cannot be delayed) but they spend its budget. Owned/commodity/item sends
--- record themselves where they go out.
function Core:recordCancelSend()
    self.pacer:record("cancel", self.clock:now())
end

--- Messages VUT sent inside the display window (status().throttle.sent).
---@param now number
---@return number
function Core:recentSends(now)
    return self.pacer:recent(now)
end

--- A cancel "run" (cancels flowing at the click floor) is live this long
--- past the last issue.
---@param now number
---@return boolean
function Core:cancelRunActive(now)
    local at = self.lastCancelIssuedAt
    return at ~= nil and (now - at) < CANCEL_RUN_SECONDS
end

--- One owned query channel. `startup`/`open`/`resume`/`scan` are baselines
--- and explicit actions: they send at once. Everything else files a request:
--- inside the owned interval it rides on the next query, inside a cancel run
--- the beat (not the push) carries it, and the send itself asks the pacer.
--- Only the BEAT reports a hold - the timer retries it; events merge into it.
---@param source string startup|open|resume|scan|beat|hint|push|purchase
---@return boolean sent
---@return number? retryAfter
function Core:requestOwned(source)
    local now = self.clock:now()
    local forced = source == "startup" or source == "open" or source == "resume" or source == "scan"
    if not forced then
        local since = self.lastOwnedSendAt and (now - self.lastOwnedSendAt)
        if since and since < OWNED_MIN_SECONDS then
            return false
        end
        if source ~= "beat" and self:cancelRunActive(now) then
            return false
        end
        local ok, retryAfter = self.pacer:allowed("owned", now)
        if not ok then
            if source == "beat" then
                self.pacer:hold("owned")
                return false, retryAfter
            end
            return false
        end
    end
    self.pacer:record("owned", now)
    self.lastOwnedSendAt = now
    return self.ownedPort:refresh() == true
end

-- ===== owned layer ============================================================

--- Beat: refresh the owned list (rows land asynchronously in onOwnedUpdated).
--- Held by the pacer when no slot is free yet - the timer retries sooner.
---@return boolean sent
---@return number? retryAfter
function Core:beatOwned()
    if not self.sessionOpen or self.paused then
        return false
    end
    return self:requestOwned("beat")
end

--- OWNED_AUCTIONS_UPDATED landed: read + diff + evaluate aggregates.
--- Partial snapshots are never ingested: the ledger baseline is only valid
--- when complete, or late-arriving pre-session rows replay as sold alerts.
--- While paused the snapshot is skipped entirely - resume() re-baselines.
function Core:onOwnedUpdated()
    if self.paused then
        return
    end
    if not self.ownedPort:hasFull() then
        return
    end
    local now = self.clock:now()
    local records = self.ownedPort:read()
    -- Seed exact display names from the records' own item links first - free,
    -- authoritative, and usually the only source needed for item lots.
    for _, record in ipairs(records) do
        if record.itemLink then
            self.itemInfo:learnFromLink(record.itemID, record.itemLink)
        end
    end
    local events = self.ownlist:ingest(records, now)
    self:pruneLotPositions()
    local closedKeys = {} ---@type table<string, string> keyString -> close reason this cycle
    for _, event in ipairs(events) do
        local lot = event.lot
        if event.type == "sale" then
            self.keyItemIDs[event.keyString] = event.itemID
            -- Ledger rows born inside the cancel window belong to the canceled
            -- lot (the fork leaves status records for cancels too) - account
            -- them silently; only out-of-window rows are sale alerts.
            if not event.inCancelWindow then
                self:dispatch(
                    "sold",
                    event.keyString,
                    { quantity = event.quantity, gold = event.gold },
                    self:itemLabel(event.itemID),
                    tostring(event.quantity)
                )
            end
        elseif event.type == "partial" then
            self.keyItemIDs[lot.keyString] = lot.itemID
            self:dispatch(
                "sold",
                lot.keyString,
                { quantity = event.soldQty },
                self:itemLabel(lot.itemID),
                tostring(event.soldQty)
            )
        elseif event.type == "closed" then
            self.keyItemIDs[lot.keyString] = lot.itemID
            closedKeys[lot.keyString] = event.reason
            if event.reason == "sold" then
                -- Tag = the closed quantity so the sale-ledger record for the
                -- same full sale (same qty) dedups against this via cooldown,
                -- whichever lands first.
                self:dispatch(
                    "sold",
                    lot.keyString,
                    { quantity = lot.quantity },
                    self:itemLabel(lot.itemID),
                    tostring(lot.quantity)
                )
            elseif event.reason == "expired" then
                self:dispatch("expired", lot.keyString, {}, self:itemLabel(lot.itemID), nil)
            else
                self:dispatch("canceled", lot.keyString, {}, self:itemLabel(lot.itemID), nil)
            end
        end
    end
    self:evaluateAggregates(closedKeys)
    self:reconcileCancels(now)
end

--- Low-quantity and no-active transitions from the per-key aggregate. A key
--- that just closed as canceled/expired skips the noactive alert (the user
--- knows: they acted, or the expiry alert already fired); sold-out keeps it
--- (that is the restock reminder).
function Core:evaluateAggregates(closedKeys)
    local summary = self.ownlist:keySummary()
    for keyString, agg in pairs(summary) do
        self.keyItemIDs[keyString] = agg.itemID
        local pct = 100
        if agg.baseline > 0 then
            pct = math.floor(agg.quantity / agg.baseline * 100 + 0.5)
        end
        if self.settings.lowQuantityPct > 0 and pct <= self.settings.lowQuantityPct and agg.quantity > 0 then
            self:dispatch(
                "lowqty",
                keyString,
                { quantity = agg.quantity, baseline = agg.baseline, pct = pct },
                self:itemLabel(agg.itemID),
                nil
            )
        end
    end
    for keyString, itemID in pairs(self.keyHadActive) do
        if not summary[keyString] then
            local reason = closedKeys[keyString]
            if reason ~= "canceled" and reason ~= "expired" then
                self.keyHadActive[keyString] = nil
                self:dispatch("noactive", keyString, {}, self:itemLabel(itemID), nil)
            else
                self.keyHadActive[keyString] = nil
            end
        end
    end
    for keyString, agg in pairs(summary) do
        self.keyHadActive[keyString] = agg.itemID
    end
end

-- ===== market layer ===========================================================

--- Beat: rotate one commodity query. Returns false with a retry delay
--- when a house rule or the pacer holds it (the timer retries sooner).
---@return boolean sent
---@return number? retryAfter
function Core:beatCommodities()
    if not self.sessionOpen or self.paused then
        return false
    end
    local now = self.clock:now()
    local held, retryAfter = self:marketHeld(now)
    if held then
        return false, retryAfter
    end
    local ids = (self:ownedItemSets())
    if #ids == 0 then
        return false
    end
    local ok, gateAfter = self.pacer:allowed("commodity", now)
    if not ok then
        self.pacer:hold("commodity")
        return false, gateAfter
    end
    self.commodityCursor = (self.commodityCursor % #ids) + 1
    -- Remember WHAT was asked and WHEN: RECEIVED carries no payload on this
    -- fork, so re-verdicting a fresh answer needs the core's own record.
    self.lastCommodityQuery = { itemID = ids[self.commodityCursor], at = now }
    self.pacer:record("commodity", now)
    self.marketPort:queryCommodity(ids[self.commodityCursor])
    return true
end

--- Beat: item channel per settings. "auto" picks the path PER KEY, every
--- beat: a key whose results the client already holds refreshes silently
--- from script (RefreshItemSearchResults answers for held keys - verified
--- in game); a COLD key (fresh session, post-reload cache wipe) is seeded by
--- one summary-row click when the Auctions tab is visible. No session-level
--- probe gate: held-ness is re-evaluated every beat, so a reload or a cache
--- drop self-heals within one rotation. Returns false with a retry delay
--- when held (the timer retries sooner).
---@return boolean sent
---@return number? retryAfter
function Core:beatItems()
    if not self.sessionOpen or self.paused then
        return false
    end
    local channel = self.settings.itemChannel
    if channel == "off" or channel == "passive" then
        return false
    end
    -- Same budget as the commodity beat: throttle drops and an in-flight
    -- cancel pause it too.
    local now = self.clock:now()
    local held, retryAfter = self:marketHeld(now)
    if held then
        return false, retryAfter
    end
    local _, itemKeys = self:ownedItemSets()
    if #itemKeys == 0 then
        return false
    end
    local ok, gateAfter = self.pacer:allowed("item", now)
    if not ok then
        self.pacer:hold("item")
        return false, gateAfter
    end
    self.itemCursor = (self.itemCursor % #itemKeys) + 1
    local key = itemKeys[self.itemCursor]
    if channel == "auto" then
        if self.marketPort.hasItemResults and self.marketPort:hasItemResults(key) then
            self.itemProbe = { state = "ok", at = now, itemID = key.itemID }
            self.pacer:record("item", now)
            self.marketPort:refreshItem(key)
            return true
        elseif self.marketPort.supportsItemClick and self.marketPort:supportsItemClick() then
            self.itemProbe = { state = "seed", at = now, itemID = key.itemID }
            self.pacer:record("item", now)
            self.marketPort:clickItemScan(key.itemID)
            return true
        end
        return false
    end
    if channel == "click" and self.marketPort.supportsItemClick and self.marketPort:supportsItemClick() then
        self.pacer:record("item", now)
        self.marketPort:clickItemScan(key.itemID)
        return true
    end
    return false
end

--- COMMODITY_SEARCH_RESULTS_RECEIVED: a fresh full answer landed. The event
--- carries NO payload on this fork (probe-verified), so re-verdict the item
--- the core itself last asked about. Belt-and-braces alongside UPDATED -
--- whichever event a given flow fires, the answer is re-verdicted exactly
--- once (the state machine and cooldown gate prevent double alerts).
function Core:onCommodityReceived()
    local last = self.lastCommodityQuery
    if last and last.itemID then
        self:onCommodityRows(last.itemID)
    end
end

--- COMMODITY_SEARCH_RESULTS_UPDATED(itemID): read rows, verdict, transitions.
--- Paused: no verdicts - the user's own browsing during a cancel/repost
--- churn must not alert, and mid-churn positions are garbage anyway.
function Core:onCommodityRows(itemID)
    if self.paused then
        return
    end
    local rows = self.marketPort:readCommodityRows(itemID)
    local keyString = Types.keyString({ itemID = itemID, itemLevel = 0, itemSuffix = 0, battlePetSpeciesID = 0 })
    self:applyVerdict(keyString, itemID, Queue.commodity(rows))
    self:applyLotPositions(rows, keyString, itemID)
end

--- ITEM_SEARCH_RESULTS_UPDATED(itemKey): read rows, verdict, transitions.
function Core:onItemRows(itemKey)
    if self.paused then
        return
    end
    if type(itemKey) ~= "table" or not Types.isItemKey(itemKey) then
        return
    end
    local keyString = Types.keyString(itemKey)
    local _, itemKeys = self:ownedItemSets()
    local owned = false
    for _, key in ipairs(itemKeys) do
        if key.keyString == keyString then
            owned = true
            break
        end
    end
    if not owned then
        return
    end
    local rows = self.marketPort:readItemRows(itemKey)
    local verdict = Queue.item(rows)
    -- A grouped read cannot see the order inside its price tier: it never
    -- overturns what a per-listing read saw at the same price.
    if self:groupedKeepsTie(keyString, verdict) then
        return
    end
    self:applyVerdict(keyString, itemKey.itemID, verdict)
    self:applyLotPositions(rows, keyString, itemKey.itemID)
    self:shareItemPositions(rows, keyString)
end

--- True when a GROUPED item read (own listing merged into a shared row, order
--- unknowable) reports FIRST while a per-listing read left a live TIE for this
--- key at the same price. The low-resolution read proves only "not undercut"
--- - it must neither flip the verdict (alert spam on every shape change,
--- observed 2026-12) nor drop the lots from the cancel plan. It stops
--- applying as soon as the tied lot is gone (cancel/repost) or a per-listing
--- read speaks again.
---@param keyString string
---@param verdict table Queue.item result
---@return boolean
function Core:groupedKeepsTie(keyString, verdict)
    if verdict.state ~= "FIRST" or verdict.grouped ~= true then
        return false
    end
    local prev = self.verdicts[keyString]
    if not prev or prev.state ~= "TIED" or prev.ownMin ~= verdict.ownMin then
        return false
    end
    for _, lot in ipairs(self.ownlist:activeLots()) do
        local pos = self.lotPositions[lot.auctionID]
        if lot.keyString == keyString and pos ~= nil and pos.state == "TIED" then
            return true
        end
    end
    return false
end

--- Stores the per-lot market positions of one key, replacing the previous
--- answer for that key: a lot that dropped out of the rows loses its position
--- and the cancel plan skips it until the next answer. Stamped on the verdict
--- clock so the plan's freshness gate applies per lot.
---@param rows table[] sanitized rows in delivered order
---@param keyString string market key (bare for commodities, full for items)
---@param itemID number
function Core:applyLotPositions(rows, keyString, itemID)
    local now = self.clock:now()
    for auctionID, pos in pairs(self.lotPositions) do
        if pos.keyString == keyString then
            self.lotPositions[auctionID] = nil
        end
    end
    for auctionID, pos in pairs(Queue.lotPositions(rows)) do
        pos.at = now
        pos.keyString = keyString
        pos.itemID = itemID
        self.lotPositions[auctionID] = pos
    end
end

--- A grouped item row stands for every own lot at its price but carries one
--- representative auctionID: a lot riding in a row keyed by another id (a
--- foreign co-tenant's, or a sibling lot's) takes that row's position.
---@param rows ItemRow[] sanitized rows in delivered order
---@param keyString string
function Core:shareItemPositions(rows, keyString)
    local byPrice = {}
    for _, row in ipairs(rows) do
        if row.isOwn and row.unitPrice ~= nil then
            local pos = self.lotPositions[row.auctionID]
            if pos then
                byPrice[row.unitPrice] = pos
            end
        end
    end
    for _, lot in ipairs(self.ownlist:activeLots()) do
        if lot.keyString == keyString and self.lotPositions[lot.auctionID] == nil then
            local pos = byPrice[lot.unitPrice]
            if pos then
                local copy = {}
                for k, v in pairs(pos) do
                    copy[k] = v
                end
                self.lotPositions[lot.auctionID] = copy
            end
        end
    end
end

--- Drops positions of keys the own list no longer holds (lots of a live key
--- are replaced by applyLotPositions instead, so a lot the owned snapshot
--- lists late keeps the position its market row already gave it).
function Core:pruneLotPositions()
    local live = {}
    for _, lot in ipairs(self.ownlist:activeLots()) do
        if lot.isCommodity then
            live[Types.keyString({ itemID = lot.itemID, itemLevel = 0, itemSuffix = 0, battlePetSpeciesID = 0 })] = true
        else
            live[lot.keyString] = true
        end
    end
    for auctionID, pos in pairs(self.lotPositions) do
        if not live[pos.keyString] then
            self.lotPositions[auctionID] = nil
        end
    end
end

--- Verdict state machine: alerts fire on transitions, and on WORSENING while
--- a bad state holds (someone else jumped ahead of an existing tie, or the
--- undercut deepened) - a steady TIED must not go silent as more sellers pile
--- in front. Improvements stay quiet; full recovery fires its own alert.
--- Reaching FIRST (or losing own rows) ENDS the degradation cycle: the key's
--- market stamps are cleared so the next undercut/tie after a cancel/repost
--- cycle alerts immediately instead of dying in the previous cycle's
--- cooldown window. Cooldowns still gate repeats within one cycle.
function Core:applyVerdict(keyString, itemID, verdict)
    local now = self.clock:now()
    local prev = self.verdicts[keyString]
    verdict.at = now
    self.verdicts[keyString] = verdict
    -- A grouped item FIRST (own sharing its row, order unknowable) proves only
    -- "not undercut": it ends no degradation cycle and announces no recovery.
    local proven = verdict.grouped ~= true
    if (verdict.state == "FIRST" and proven) or verdict.state == "GONE" then
        self.alerts:resetMarket(keyString)
    end
    local label = self:itemLabel(itemID)
    if prev and prev.state == verdict.state then
        if verdict.state == "TIED" and (verdict.unitsAhead or 0) > (prev.unitsAhead or 0) then
            self:dispatch("tied", keyString, {
                unitsAhead = verdict.unitsAhead,
                rowsAhead = verdict.rowsAhead,
                ownMin = verdict.ownMin,
            }, label, nil)
        elseif verdict.state == "UNDERCUT" and (verdict.by or 0) > (prev.by or 0) then
            self:dispatch(
                "undercut",
                keyString,
                { by = verdict.by, cheapest = verdict.cheapest, ownMin = verdict.ownMin },
                label,
                nil
            )
        end
        return
    end
    if verdict.state == "UNDERCUT" then
        self:dispatch(
            "undercut",
            keyString,
            { by = verdict.by, cheapest = verdict.cheapest, ownMin = verdict.ownMin },
            label,
            nil
        )
    elseif verdict.state == "TIED" then
        self:dispatch("tied", keyString, {
            unitsAhead = verdict.unitsAhead,
            rowsAhead = verdict.rowsAhead,
            ownMin = verdict.ownMin,
        }, label, nil)
    elseif verdict.state == "FIRST" and proven and prev and (prev.state == "UNDERCUT" or prev.state == "TIED") then
        self:dispatch("recovered", keyString, {}, label, nil)
    end
end

-- ===== lifecycle hints (events are hints; the owned diff is the truth) =======

function Core:markCancelRequested(auctionID)
    self.ownlist:markCancelRequested(auctionID, self.clock:now())
    -- The wire argument is not a reliable owned auctionID on this fork - the
    -- window is the primary attribution; the id is a bonus when it matches.
    self.ownlist:openCancelWindow(self.clock:now(), 10)
end

function Core:onExpiredHint(auctionID)
    if self.paused then
        return
    end
    self.ownlist:markExpiredHint(auctionID)
    self:requestOwned("hint")
end

function Core:onCanceledHint()
    local now = self.clock:now()
    -- With one request in flight the push confirms THAT lot: free it for
    -- the next click at once (the owned diff classifies the closure later).
    -- The bookkeeping runs while paused too: cancel-while-paused is a
    -- supported workflow and nothing else would release the request (no
    -- owned ingestion while paused) - the button sat on "waiting" until
    -- resume. Only the owned query is monitoring and stays off.
    self:confirmOldestPendingCancel(now)
    self.ownlist:openCancelWindow(now, 10)
    if self.paused then
        return
    end
    self:requestOwned("push")
end

--- AUCTION_CANCELED carries no usable auctionID on this fork: attribute the
--- push to the oldest unconfirmed request inside the hint window.
---@param now number
function Core:confirmOldestPendingCancel(now)
    local oldestID, oldestAt = nil, nil
    for auctionID, at in pairs(self.ownlist.cancelRequested) do
        if type(at) == "number" and (now - at) <= CANCEL_HINT_WINDOW then
            if not oldestAt or at < oldestAt then
                oldestID, oldestAt = auctionID, at
            end
        end
    end
    if oldestID then
        self.ownlist:markCancelConfirmed(oldestID, now)
    end
end

function Core:onCommodityPurchased(itemID, quantity)
    if self.paused then
        return
    end
    local keyString = Types.keyString({ itemID = itemID, itemLevel = 0, itemSuffix = 0, battlePetSpeciesID = 0 })
    self.keyItemIDs[keyString] = itemID
    self:dispatch("sold", keyString, { quantity = quantity }, self:itemLabel(itemID), tostring(quantity))
    self:requestOwned("purchase")
end

-- ===== cancel port (hardware-driven: see adapters/outbound/ah_cancel.lua) ===

--- Cancels still awaiting the house on lots the own list holds, after aging
--- out requests past the confirmation grace (so no caller can be held by a
--- request the house already failed to honor). Entries for ids the list
--- never had do not count: the fork's cancel payloads are not owned
--- auctionIDs (the post-hook argument is untrustworthy), and such an entry
--- must never hold the beats or the button.
---@return number count
---@return number|nil lastAt stamp of the newest request (the hold's horizon)
function Core:pendingCancelCount()
    self:reconcileCancels(self.clock:now())
    local active = self.ownlist.active
    local count, lastAt = 0, nil
    for auctionID, at in pairs(self.ownlist.cancelRequested) do
        if active[auctionID] then
            count = count + 1
            if type(at) == "number" and (not lastAt or at > lastAt) then
                lastAt = at
            end
        end
    end
    return count, lastAt
end

--- True while the market beats must not send: the post-drop backoff, a
--- cancel awaiting the house, or the quiet window right after an issue.
---@param now number session clock seconds
---@return boolean held
---@return number? retryAfter seconds until the reason lapses (the retry constant when a cancel decides)
function Core:marketHeld(now)
    if now < self.throttleUntil then
        return true, self.throttleUntil - now
    end
    local sinceIssue = self.lastCancelIssuedAt and (now - self.lastCancelIssuedAt)
    if sinceIssue and sinceIssue < CANCEL_PAUSE_SECONDS then
        return true, CANCEL_PAUSE_SECONDS - sinceIssue
    end
    if self:pendingCancelCount() > 0 then
        return true, BEAT_RETRY_SECONDS
    end
    return false
end

--- A held click: records the reason and returns the result. The echo goes out
--- once per CANCEL_SKIP_ECHO_SECONDS per reason; repeats are silent.
---@param result CancelResult
---@param reason string pending|throttled|pacing
---@param message string the echo text
---@param now number session clock seconds
---@return CancelResult
function Core:holdCancel(result, reason, message, now)
    result.message = message
    local last = self.lastCancelSkip
    if last and last.reason == reason and (now - last.at) < CANCEL_SKIP_ECHO_SECONDS then
        result.silent = true
    else
        self.lastCancelSkip = { reason = reason, at = now }
    end
    return result
end

--- The cancel plan for the current state (domain/cancel.lua). Costs are a
--- client read per lot, looked up only when the caller will show them.
---@param withCosts boolean|nil
---@return CancelPlan
function Core:planCancel(withCosts)
    -- Requests past the grace are not pending anymore: back in the plan.
    self:reconcileCancels(self.clock:now())
    local costFn = nil
    local port = self.cancelPort
    if withCosts and port and port.cancelCost then
        costFn = function(auctionID)
            return port:cancelCost(auctionID)
        end
    end
    return Cancel.plan(self.ownlist:activeLots(), self.lotPositions, {
        now = self.clock:now(),
        paused = self.paused,
        maxAge = Cancel.maxAge(self.settings),
        pending = self.ownlist.cancelRequested,
        confirming = self.ownlist.cancelConfirmed,
        cost = costFn,
    })
end

--- Cancels up to settings.cancelBatch planned lots, now. MUST run
--- synchronously inside a hardware event (button OnClick, slash command,
--- /click macro, CLICK keybind): CancelAuction is hardware-restricted on
--- this client and a timer hop on the way gets the call blocked. Works while
--- paused (pause-then-cancel is the manual workflow; verdicts are frozen but
--- the plan trusts them then).
---
--- One request in flight: while a previous cancel awaits the house's
--- confirmation (the AUCTION_CANCELED push) nothing new is issued - a burst
--- outruns the confirmation channel (observed in game: nine rapid cancels
--- sat unconfirmed until the next manual cancel flushed them; the fourth of
--- four ~1s-spaced cancels was dropped by the throttle). Nothing is issued
--- inside the post-drop backoff either, and a floor of CANCEL_MIN_INTERVAL
--- separates issued cancels. A click inside the debounce window is ignored
--- without an echo; a held click echoes its reason once per window (a queue
--- cannot exist here: the restricted call only runs on a hardware-event stack,
--- so the next lot always needs the next click). A request past the
--- confirmation grace is aged out on the click itself - the owned channel
--- must not be the only judge (the throttle starves it; nothing ingests while
--- paused) - so the lot is back in this click's plan and the echo says the
--- cancel was retried. Mode "popup" opens Blizzard's dialog and leaves Accept
--- to the user; "auto" clicks Accept in-stack.
---@return CancelResult
function Core:cancelUndercut()
    local now = self.clock:now()
    -- Age out requests the house never honored BEFORE planning: a freed lot
    -- is back in this click's plan.
    local freed = self:reconcileCancels(now)
    local plan = self:planCancel(true)
    ---@type CancelResult
    local result = {
        requested = 0,
        lots = {},
        opened = 0,
        notCancelable = 0,
        remaining = plan.count,
        cost = 0,
        blocked = false,
        message = nil,
        retried = freed > 0 or nil,
        plan = plan,
    }
    if not self.sessionOpen then
        result.message = "auction house closed"
        return result
    end
    local port = self.cancelPort
    if not port then
        result.message = "cancel port not wired"
        return result
    end
    -- Debounce: a double-click is one intent - no echo, no second request.
    if self.lastCancelIssuedAt and (now - self.lastCancelIssuedAt) < CANCEL_DEBOUNCE_SECONDS then
        result.silent = true
        return result
    end
    local inFlight, lastAt = self:pendingCancelCount()
    if inFlight > 0 then
        -- The hold is bounded: say when a click will be accepted again.
        local notes = { ("%d pending"):format(inFlight) }
        if self.dropSeenSinceCancel then
            notes[#notes + 1] = "throttle drop seen"
        end
        if lastAt then
            local left = math.max(0, math.ceil(self:cancelConfirmLimit() - (now - lastAt)))
            notes[#notes + 1] = ("retry in %ds"):format(left)
        end
        return self:holdCancel(
            result,
            "pending",
            ("waiting for the house to confirm the last cancel (%s)"):format(table.concat(notes, ", ")),
            now
        )
    end
    if now < self.throttleUntil then
        return self:holdCancel(
            result,
            "throttled",
            ("auction house is throttling - try in %ds"):format(math.ceil(self.throttleUntil - now)),
            now
        )
    end
    if self.lastCancelIssuedAt and (now - self.lastCancelIssuedAt) < CANCEL_MIN_INTERVAL then
        return self:holdCancel(
            result,
            "pacing",
            ("wait %ds between cancels"):format(math.ceil(CANCEL_MIN_INTERVAL - (now - self.lastCancelIssuedAt))),
            now
        )
    end
    local mode = self.settings.cancelMode or "direct"
    local batch = math.max(1, math.floor((self.settings.cancelBatch or 1) + 0.5))
    if mode == "popup" then
        batch = 1
    end
    for _, entry in ipairs(plan.lots) do
        if result.requested + result.opened >= batch then
            break
        end
        if port.canCancel and not port:canCancel(entry.auctionID) then
            result.notCancelable = result.notCancelable + 1
        else
            local ok, err = self:issueCancel(port, entry.auctionID, mode)
            if not ok then
                result.blocked = true
                result.message = err or "refused"
                self.cancelBlocked = { at = self.clock:now(), message = result.message }
                break
            end
            result.cost = result.cost + (entry.cost or 0)
            result.lots[#result.lots + 1] = entry
            self.lastCancelSkip = nil
            if mode == "popup" then
                -- Blizzard's Accept issues the call; the post-hook marks it.
                result.opened = result.opened + 1
            else
                result.requested = result.requested + 1
                self.cancelBlocked = nil
                self:recordCancelSend()
                self.lastCancelIssuedAt = now
                self.dropSeenSinceCancel = false
                -- Mark at once: the post-hook does the same, but not when the
                -- call never reached the API, and the owned snapshot lags.
                self:markCancelRequested(entry.auctionID)
            end
        end
    end
    -- No owned query right behind the cancel (see the pacing constants): the
    -- AUCTION_CANCELED push pulls a fresh snapshot; without one the owned beat
    -- lands the truth and reconcileCancels frees the request.
    result.remaining = math.max(0, plan.count - result.requested - result.opened - result.notCancelable)
    return result
end

--- Issues one cancel through the configured mode. Only ever called on a
--- hardware-event stack (see cancelUndercut).
---@param port CancelPort
---@param auctionID number
---@param mode string direct|popup|auto
---@return boolean ok
---@return string|nil message
function Core:issueCancel(port, auctionID, mode)
    if mode == "popup" then
        if port.popup then
            return port:popup(auctionID)
        end
        return false, "dialog path unavailable"
    elseif mode == "auto" then
        if port.popupAccept then
            return port:popupAccept(auctionID)
        end
        return false, "dialog path unavailable"
    end
    return port:cancel(auctionID)
end

--- Diagnostic: one cancel for the given (or first planned) lot through the
--- given mode (direct|popup|auto), reported verbatim. Hardware-sensitive
--- like cancelUndercut - type it in chat.
---@param auctionID number|nil
---@param mode string|nil
---@return table {auctionID: number|nil, ok: boolean, message: string|nil, planned: number, mode: string}
function Core:cancelProbe(auctionID, mode)
    local plan = self:planCancel(false)
    local path = (mode == "popup" or mode == "auto") and mode or "direct"
    local target = type(auctionID) == "number" and auctionID or nil
    if not target and plan.lots[1] then
        target = plan.lots[1].auctionID
    end
    if not target then
        return {
            auctionID = nil,
            ok = false,
            message = "no lot to probe (nothing planned)",
            planned = plan.count,
            mode = path,
        }
    end
    local port = self.cancelPort
    if not port then
        return { auctionID = target, ok = false, message = "cancel port not wired", planned = plan.count, mode = path }
    end
    local ok, err = self:issueCancel(port, target, path)
    if ok and path ~= "popup" then
        self:recordCancelSend()
        self.lastCancelIssuedAt = self.clock:now()
        self:markCancelRequested(target)
    end
    return { auctionID = target, ok = ok, message = err, planned = plan.count, mode = path }
end

--- Confirmation grace for the current state: a throttle drop seen since the
--- request means the cancel itself was most likely dropped.
---@return number seconds
function Core:cancelConfirmLimit()
    return self.dropSeenSinceCancel and CANCEL_CONFIRM_AFTER_DROP_SECONDS or CANCEL_CONFIRM_SECONDS
end

--- Outcome check for issued cancel requests: a lot still ACTIVE this long
--- after its request was never honored (a hardware/taint block pcall may not
--- surface, or the throttle dropped the message). Flags the refusal for the
--- button and drops the pending mark so the next click does not skip the lot
--- forever. A request whose id the own list never held is swept silently -
--- it is not a lot, it is a fork payload quirk, and it must not hold anything.
--- Called by every pending reader (clicks, beats, status), not only on owned
--- snapshots: the owned channel is what the throttle starves, and nothing
--- ingests while paused - the hold must never outlive the grace.
---@param now number session clock seconds
---@return number freed requests dropped for lots still listed (a click re-issues them)
function Core:reconcileCancels(now)
    local pending = self.ownlist.cancelRequested
    local dropped = self.dropSeenSinceCancel
    local limit = self:cancelConfirmLimit()
    local freed = 0
    for auctionID, requestedAt in pairs(pending) do
        if type(requestedAt) == "number" and (now - requestedAt) >= limit then
            pending[auctionID] = nil
            if self.ownlist.active[auctionID] then
                freed = freed + 1
                self.cancelBlocked = {
                    at = now,
                    message = dropped and "cancel dropped by the house throttle - click again"
                        or ("no cancel confirmation %ds after the request"):format(limit),
                }
            end
        end
    end
    -- The drop was attributed to a request that is gone now: a stale flag
    -- must not shorten the grace of the next one.
    if freed > 0 and not next(pending) then
        self.dropSeenSinceCancel = false
    end
    return freed
end

-- ===== control port (slash / console / future GUI) ===========================

function Core:pause()
    self.paused = true
    -- No beat is pending while paused: a stale wait would make lower
    -- channels yield to nothing on resume.
    self.pacer:reset()
end

--- Unpause. Everything that changed while paused (cancels, reposts, sales)
--- must NOT replay as alerts: re-baseline silently, exactly like session
--- start - fresh own-list baseline, no pending no-active keys, no stale
--- verdicts or market stamps. Idempotent: resuming while running is a no-op
--- (and must not wipe live state).
function Core:resume()
    if not self.paused then
        return
    end
    self.paused = false
    for keyString in pairs(self.verdicts) do
        self.alerts:resetMarket(keyString)
    end
    self.verdicts = {}
    self.lotPositions = {}
    self.keyHadActive = {}
    self.ownlist = OwnList.new()
    self.pacer:reset()
    self:requestOwned("resume")
end

--- Immediate full pass (/vut scan): owned refresh + every commodity once +
--- one item beat. An explicit action: it does not wait for the pacer, but
--- every send spends budget (so the beats behind it wait).
function Core:scanNow()
    self:requestOwned("scan")
    local now = self.clock:now()
    for _, itemID in ipairs((self:ownedItemSets())) do
        self.pacer:record("commodity", now)
        self.marketPort:queryCommodity(itemID)
    end
    self:beatItems()
end

--- Dispatches a test alert through the real bus, bypassing the cooldown gate.
function Core:testAlert(kind)
    self.notify:dispatch({
        kind = kind,
        severity = Alerts.SEVERITY[kind],
        text = "[test] " .. Alerts.text(kind, "Copper Bar", {
            by = 12345,
            cheapest = 954,
            ownMin = 13299,
            unitsAhead = 61,
            quantity = 7,
            gold = 6678,
            baseline = 60,
            pct = 12,
        }),
        routing = self.settings.channels[kind] or {},
    })
end

--- Status snapshot for the UI/API. Verdict ages and the last commodity
--- query expose poll freshness (a stale age means beats are not landing).
function Core:status()
    local now = self.clock:now()
    local summary = self.ownlist:keySummary()
    local activeKeys = 0
    for _ in pairs(summary) do
        activeKeys = activeKeys + 1
    end
    local verdictStates = {}
    local verdictAges = {}
    local notFirst = {}
    for keyString, verdict in pairs(self.verdicts) do
        verdictStates[keyString] = verdict.state
        verdictAges[keyString] = math.max(0, math.floor(now - (verdict.at or now) + 0.5))
        -- UNDERCUT/TIED mean foreign competition sits ahead of the own lot:
        -- the summary-row painter consumes this set (display policy stays
        -- domain-side; the adapter only renders).
        if verdict.state == "UNDERCUT" or verdict.state == "TIED" then
            notFirst[keyString] = true
        end
    end
    -- Per-lot positions. A key is not-first when ANY of its lots sits behind
    -- foreign competition - even when its best lot is first - so the red
    -- summary rows are exactly what the cancel plan has work for. Both the
    -- market key and the owned record's key are marked: the painter checks
    -- the row's full key and its bare form.
    local lots = {}
    for _, lot in ipairs(self.ownlist:activeLots()) do
        local pos = self.lotPositions[lot.auctionID]
        if pos and (pos.state == "UNDERCUT" or pos.state == "TIED") then
            notFirst[pos.keyString] = true
            notFirst[lot.keyString] = true
        end
        lots[#lots + 1] = {
            auctionID = lot.auctionID,
            itemID = lot.itemID,
            keyString = lot.keyString,
            isCommodity = lot.isCommodity == true,
            state = pos and pos.state or "UNKNOWN",
            unitPrice = (pos and pos.unitPrice) or lot.unitPrice,
            by = pos and pos.by or nil,
            unitsAhead = pos and pos.unitsAhead or nil,
            rowsAhead = pos and pos.rowsAhead or nil,
            age = pos and math.max(0, math.floor(now - (pos.at or now) + 0.5)) or nil,
        }
    end
    table.sort(lots, function(a, b)
        return a.auctionID < b.auctionID
    end)
    local lastQuery = nil
    if self.lastCommodityQuery then
        lastQuery = {
            itemID = self.lastCommodityQuery.itemID,
            age = math.max(0, math.floor(now - self.lastCommodityQuery.at + 0.5)),
        }
    end
    -- Cancel button state: planned lot count (no cost reads), stale keys,
    -- cancels awaiting the house and the last refusal (display policy is
    -- domain-side; the button only renders).
    local cancelPlan = self:planCancel(false)
    return {
        session = self.sessionOpen,
        paused = self.paused,
        ownedBaseline = self.ownlist.baselined,
        activeLots = #self.ownlist:activeLots(),
        activeKeys = activeKeys,
        verdicts = verdictStates,
        verdictAges = verdictAges,
        notFirst = notFirst,
        lots = lots,
        lastCommodityQuery = lastQuery,
        itemChannel = self.settings.itemChannel,
        itemProbe = self.itemProbe.state,
        cancel = {
            count = cancelPlan.count,
            stale = #cancelPlan.stale,
            pending = self:pendingCancelCount(),
            unknown = cancelPlan.unknown or 0,
            blocked = self.cancelBlocked and self.cancelBlocked.message or nil,
        },
        cancelMode = self.settings.cancelMode,
        throttle = {
            drops = self.throttleDrops,
            recent = self:recentThrottleDrops(now),
            sent = self:recentSends(now),
            age = self.lastThrottleAt and math.max(0, math.floor(now - self.lastThrottleAt + 0.5)) or nil,
            slowdown = self.slowdown,
            slowdownMax = self:slowdownCap(),
        },
    }
end

V.domain.Core = Core
return Core
