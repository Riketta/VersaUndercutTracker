-- VUT - cancel plan: which own lots a "cancel undercut" action cancels, in
-- which order, at what cost. Pure policy over the owned lots and the market
-- positions - no game API (the caller passes a cost lookup when it wants one).
--
-- Scope is PER LOT: every active lot whose own market position is not first
-- (Queue.lotPositions: UNDERCUT, or TIED - foreign units/listings at the same
-- price sit ahead of it). A lot that is first stays, even when other lots of
-- the same item are behind - the user adds lots to counter an undercut and
-- cancels the ones that fell behind. Only foreign competition counts: a lot
-- behind the seller's own newer lot is not cancelable. Lots with no position
-- from the last market answer are skipped (never cancel a lot whose place in
-- the queue is unknown); lots with a cancel already requested are left out
-- until the house confirms it or the confirmation grace passes (the core ages
-- requests out on every read), so a double click never re-requests the same
-- lot and a dropped request never blocks the lot forever.
--
-- Stale positions are skipped unless the caller is paused: item keys only
-- re-verdict on the rotation (or while the Auctions tab drives the click
-- path), and an UNDERCUT recorded a minute ago may be FIRST now. While
-- paused the red rows are what the user is acting on, so the gate lifts.

local V = _G.VUT or {}
_G.VUT = V
V.domain = V.domain or {}

local Types = V.domain.Types

local Cancel = {}

--- Verdict freshness bound: eight item rotations, at least 30 seconds.
--- Commodities re-verdict every few seconds, item keys every rotation x
--- owned item count - covers both without trusting ancient verdicts.
---@param settings Settings|{itemRotationSeconds: number|nil} live settings or a partial view
---@return number seconds
function Cancel.maxAge(settings)
    return math.max(30, (settings.itemRotationSeconds or 5) * 8)
end

---@class CancelEntry one lot to cancel
---@field auctionID number
---@field keyString string
---@field itemID number
---@field isCommodity boolean|nil the owned record's commodity flag (units vs listings wording)
---@field quantity number
---@field unitPrice number|nil
---@field state string UNDERCUT|TIED
---@field by number|nil copper behind the market (UNDERCUT)
---@field unitsAhead number|nil commodity ties
---@field rowsAhead number|nil item-listing ties
---@field cost number|nil cancel cost in copper (nil = unknown)

---@class CancelPlan
---@field lots CancelEntry[] deepest undercut first, then ties by units ahead
---@field count number planned lot count
---@field cost number|nil total known cost; nil when no cost lookup was given
---@field stale string[] keyStrings skipped for a stale position
---@field pending number lots skipped because a cancel is awaiting the house
---@field confirming number lots skipped because the house honored the cancel and the snapshot has not landed
---@field unknown number active lots with no position from the last market answer

---@class CancelOptions
---@field now number session clock seconds
---@field paused boolean|nil skip the freshness gate
---@field maxAge number|nil verdict age bound (default 30)
---@field pending table<number, number|boolean>|nil auctionID -> request stamp (unconfirmed)
---@field confirming table<number, number|boolean>|nil auctionID -> confirmation stamp
---@field cost (fun(auctionID: number): number|nil)|nil

---@class CancelResult outcome of Core:cancelUndercut
---@field requested number lots whose cancel call was issued
---@field lots CancelEntry[] the issued entries
---@field opened number lots whose Blizzard cancel dialog was opened (popup mode)
---@field notCancelable number skipped because the client said they cannot be canceled
---@field remaining number planned lots left after this batch
---@field cost number known cost of the issued lots
---@field blocked boolean the client refused a call
---@field message string|nil refusal or skip reason
---@field silent boolean|nil nothing to echo: a debounced click or a repeated hold
---@field retried boolean|nil this click first freed a request the house never confirmed (echoed: explains the wait)
---@field plan CancelPlan the plan the batch was cut from

--- Builds the cancel plan: every active lot whose own position is not first.
---@param lots OwnLot[] active lots
---@param positions table<number, table> auctionID -> position {state, at, by, unitsAhead, rowsAhead} (Queue.lotPositions, stamped by the core)
---@param opts CancelOptions
---@return CancelPlan
function Cancel.plan(lots, positions, opts)
    positions = positions or {}
    local costFn = opts.cost
    local now = opts.now
    local maxAge = opts.maxAge or 30
    local pending = opts.pending or {}
    local confirming = opts.confirming or {}
    ---@type CancelPlan
    local plan = {
        lots = {},
        count = 0,
        cost = costFn and 0 or nil,
        stale = {},
        pending = 0,
        confirming = 0,
        unknown = 0,
    }
    ---@type table<string, boolean>
    local stale = {}
    for _, lot in ipairs(lots) do
        local pos = positions[lot.auctionID]
        if pos == nil then
            plan.unknown = plan.unknown + 1
        elseif pos.state == "UNDERCUT" or pos.state == "TIED" then
            local at = pos.at
            local fresh = opts.paused or (type(at) == "number" and type(now) == "number" and (now - at) <= maxAge)
            if not fresh then
                stale[lot.keyString] = true
            elseif pending[lot.auctionID] then
                plan.pending = plan.pending + 1
            elseif confirming[lot.auctionID] then
                plan.confirming = plan.confirming + 1
            else
                ---@type CancelEntry
                local entry = {
                    auctionID = lot.auctionID,
                    keyString = lot.keyString,
                    itemID = lot.itemID,
                    isCommodity = lot.isCommodity == true,
                    quantity = lot.quantity,
                    unitPrice = lot.unitPrice or pos.unitPrice,
                    state = pos.state,
                    by = pos.by,
                    unitsAhead = pos.unitsAhead,
                    rowsAhead = pos.rowsAhead,
                }
                if costFn then
                    entry.cost = costFn(lot.auctionID)
                    if entry.cost then
                        plan.cost = (plan.cost or 0) + entry.cost
                    end
                end
                plan.count = plan.count + 1
                plan.lots[#plan.lots + 1] = entry
            end
        end
    end
    table.sort(plan.lots, function(a, b)
        local undercutA = a.state == "UNDERCUT"
        local undercutB = b.state == "UNDERCUT"
        if undercutA ~= undercutB then
            return undercutA
        end
        local magA = undercutA and (a.by or 0) or (a.unitsAhead or a.rowsAhead or 0)
        local magB = undercutB and (b.by or 0) or (b.unitsAhead or b.rowsAhead or 0)
        if magA ~= magB then
            return magA > magB
        end
        if a.keyString ~= b.keyString then
            return a.keyString < b.keyString
        end
        return a.auctionID < b.auctionID
    end)
    for keyString in pairs(stale) do
        plan.stale[#plan.stale + 1] = keyString
    end
    table.sort(plan.stale)
    return plan
end

---@class CancelGroup per-key aggregate of a plan
---@field keyString string
---@field itemID number
---@field isCommodity boolean|nil commodity keys word ties in units, item keys in listings
---@field lots number
---@field quantity number
---@field unitMin number|nil lowest own unit price
---@field state string the worst lot's state (plan order: undercut before tied)
---@field by number|nil deepest undercut in the group
---@field byMin number|nil shallowest undercut in the group (differs when lots sit at different prices)
---@field unitsAhead number|nil commodity ties of the worst lot
---@field rowsAhead number|nil item-listing ties of the worst lot
---@field cost number|nil
---@field ids number[] auctionIDs in plan order

--- Collapses a plan to one row per item key, keeping plan order.
---@param plan CancelPlan
---@return CancelGroup[]
function Cancel.group(plan)
    ---@type table<string, CancelGroup>
    local byKey = {}
    ---@type CancelGroup[]
    local order = {}
    for _, entry in ipairs(plan.lots) do
        ---@type CancelGroup|nil
        local g = byKey[entry.keyString]
        if not g then
            g = {
                keyString = entry.keyString,
                itemID = entry.itemID,
                isCommodity = entry.isCommodity,
                lots = 0,
                quantity = 0,
                unitMin = entry.unitPrice,
                state = entry.state,
                by = entry.by,
                byMin = entry.by,
                unitsAhead = entry.unitsAhead,
                rowsAhead = entry.rowsAhead,
                cost = nil,
                ids = {},
            }
            byKey[entry.keyString] = g
            order[#order + 1] = g
        end
        g.lots = g.lots + 1
        g.quantity = g.quantity + entry.quantity
        g.ids[#g.ids + 1] = entry.auctionID
        if entry.unitPrice and (not g.unitMin or entry.unitPrice < g.unitMin) then
            g.unitMin = entry.unitPrice
        end
        -- Plan order is deepest undercut first; the group keeps the depth
        -- range so a key with lots at several prices reads true.
        local by = entry.by
        if by then
            g.by = math.max(g.by or by, by)
            g.byMin = math.min(g.byMin or by, by)
        end
        if entry.cost then
            g.cost = (g.cost or 0) + entry.cost
        end
    end
    return order
end

--- itemID encoded in a keyString ("i:<id>:<ilvl>:<suffix>:<species>").
---@param keyString string
---@return number|nil
function Cancel.itemIDOf(keyString)
    return tonumber(keyString:match("^i:(%d+):"))
end

--- One chat/tooltip line for a group.
---@param g CancelGroup
---@param name string item label
---@param withIds boolean|nil append the auctionIDs (dry runs)
---@return string
function Cancel.groupLine(g, name, withIds)
    local reason
    if g.state == "UNDERCUT" then
        local depth = Types.money(g.by or 0)
        if g.byMin and g.byMin ~= g.by then
            depth = Types.money(g.byMin) .. "-" .. depth
        end
        reason = "undercut by " .. depth
    elseif g.isCommodity then
        reason = ("tied, %d unit(s) ahead"):format(g.unitsAhead or 0)
    else
        reason = ("tied, %d listing(s) ahead"):format(g.rowsAhead or 0)
    end
    local price = g.unitMin and (" @ " .. Types.money(g.unitMin)) or ""
    local cost = (g.cost and g.cost > 0) and (", cancel cost " .. Types.money(g.cost)) or ""
    local ids = ""
    if withIds then
        local parts = {}
        for _, id in ipairs(g.ids) do
            parts[#parts + 1] = tostring(id)
        end
        ids = " #" .. table.concat(parts, ",#")
    end
    return ("[%s] %d lot(s), %d unit(s)%s - %s%s%s"):format(name, g.lots, g.quantity, price, reason, cost, ids)
end

--- Chat lines for a dry run (/vut cancel list, the button tooltip).
---@param plan CancelPlan
---@param label fun(itemID: number): string
---@return string[] lines
function Cancel.describe(plan, label)
    local lines = {}
    for _, g in ipairs(Cancel.group(plan)) do
        lines[#lines + 1] = Cancel.groupLine(g, label(g.itemID), true)
    end
    for _, keyString in ipairs(plan.stale) do
        local itemID = Cancel.itemIDOf(keyString) or 0
        lines[#lines + 1] = ("[%s] skipped: stale verdict - /vut scan or open the Auctions tab"):format(label(itemID))
    end
    if plan.pending > 0 then
        lines[#lines + 1] = ("%d lot(s) waiting for cancel confirmation"):format(plan.pending)
    end
    if plan.confirming > 0 then
        lines[#lines + 1] = ("%d lot(s) canceled, awaiting the auction list"):format(plan.confirming)
    end
    if (plan.unknown or 0) > 0 then
        lines[#lines + 1] = ("%d lot(s) have no market position yet - /vut scan or wait for the rotation"):format(
            plan.unknown
        )
    end
    if plan.cost and plan.cost > 0 then
        lines[#lines + 1] = ("cancel cost: %s"):format(Types.money(plan.cost))
    end
    if #lines == 0 then
        lines[1] = "nothing to cancel - every own lot is first in queue"
    end
    return lines
end

--- Chat lines after a cancel action (Core:cancelUndercut result).
---@param result CancelResult
---@param label fun(itemID: number): string
---@return string[] lines
function Cancel.echo(result, label)
    local lines = {}
    if result.silent then
        return lines
    end
    if result.blocked then
        lines[1] = ("cancel refused: %s - type /vut cancel probe in chat"):format(tostring(result.message or "blocked"))
    elseif result.requested > 0 then
        local names, seen = {}, {}
        for _, entry in ipairs(result.lots) do
            if not seen[entry.keyString] then
                seen[entry.keyString] = true
                names[#names + 1] = "[" .. label(entry.itemID) .. "]"
            end
        end
        local line = ("canceled %d lot(s): %s"):format(result.requested, table.concat(names, ", "))
        if result.retried then
            line = line .. " (retried: the house did not confirm the last request)"
        end
        if result.cost and result.cost > 0 then
            line = line .. (" (cost %s)"):format(Types.money(result.cost))
        end
        if result.remaining > 0 then
            line = line .. (" - %d left"):format(result.remaining)
        end
        lines[1] = line
    elseif (result.opened or 0) > 0 then
        local entry = result.lots[1]
        local cost = (result.cost and result.cost > 0) and (" (cost " .. Types.money(result.cost) .. ")") or ""
        lines[1] = ("cancel dialog opened for [%s]%s - click Accept"):format(label(entry.itemID), cost)
    elseif result.message then
        lines[1] = "cancel skipped: " .. result.message
    else
        lines = Cancel.describe(result.plan, label)
    end
    if (result.notCancelable or 0) > 0 then
        lines[#lines + 1] = ("%d lot(s) skipped: not cancelable (bid received?)"):format(result.notCancelable)
    end
    -- A batch went out but some lots have no position: name them, the dry
    -- lines that would have are not shown in this branch.
    if (result.requested > 0 or (result.opened or 0) > 0) and result.plan and (result.plan.unknown or 0) > 0 then
        lines[#lines + 1] = ("%d lot(s) have no market position yet - /vut scan"):format(result.plan.unknown)
    end
    return lines
end

V.domain.Cancel = Cancel
return Cancel
