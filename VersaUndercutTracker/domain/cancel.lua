-- VUT - cancel plan: which own lots a "cancel undercut" action cancels, in
-- which order, at what cost. Pure policy over the owned lots and the market
-- verdicts - no game API (the caller passes a cost lookup when it wants one).
--
-- Scope mirrors the not-first display policy (status().notFirst): EVERY
-- active lot of a key whose verdict is UNDERCUT or TIED - all lots of the
-- item, not just the cheapest, because the user reposts the whole key. TIED
-- is always in: units or listings ahead at the same price are a queue loss
-- exactly like an undercut. Lots with a cancel already requested are left
-- out until the next owned snapshot confirms them, so a double click never
-- re-requests the same lot.
--
-- Stale verdicts are skipped unless the caller is paused: item keys only
-- re-verdict on the rotation (or while the Auctions tab drives the click
-- path), and an UNDERCUT recorded a minute ago may be FIRST now. While
-- paused the red rows are what the user is acting on, so the gate lifts.

local V = _G.VUT or {}
_G.VUT = V
V.domain = V.domain or {}

local Types = V.domain.Types

local Cancel = {}

--- Verdict for one lot: item lots verdict on their full key, commodity lots
--- on the bare market key (itemID view) while the owned record carries the
--- real ilvl - the same candidate chain the summary painter uses.
---@param verdicts table<string, table>
---@param lot OwnLot
---@return table|nil verdict
---@return string keyString the key the verdict lives under
local function resolve(verdicts, lot)
    local verdict = verdicts[lot.keyString]
    if verdict then
        return verdict, lot.keyString
    end
    local bare = Types.keyString({ itemID = lot.itemID, itemLevel = 0, itemSuffix = 0, battlePetSpeciesID = 0 })
    if bare ~= lot.keyString then
        verdict = verdicts[bare]
        if verdict then
            return verdict, bare
        end
    end
    return nil, lot.keyString
end

--- Verdict freshness bound: eight item rotations, at least 30 seconds.
--- Commodities re-verdict every few seconds, item keys every rotation x
--- owned item count - covers both without trusting ancient verdicts.
---@param settings Settings|{itemRotationSeconds: number|nil} live settings or a partial view
---@return number seconds
function Cancel.maxAge(settings)
    return math.max(30, (settings.itemRotationSeconds or 5) * 8)
end

---@class CancelRank sort key per verdict key
---@field kind number 0 = undercut (first), 1 = tied
---@field mag number undercut depth in copper, or units/listings ahead

---@class CancelEntry one lot to cancel
---@field auctionID number
---@field keyString string
---@field itemID number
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
---@field stale string[] keyStrings skipped for a stale verdict
---@field pending number lots skipped because a cancel is awaiting the house
---@field confirming number lots skipped because the house honored the cancel and the snapshot has not landed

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
---@field plan CancelPlan the plan the batch was cut from

--- Builds the cancel plan.
---@param lots OwnLot[] active lots
---@param verdicts table<string, table> keyString -> verdict {state, at, by, unitsAhead, rowsAhead}
---@param opts CancelOptions
---@return CancelPlan
function Cancel.plan(lots, verdicts, opts)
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
    }
    ---@type table<string, CancelRank>
    local rank = {}
    ---@type table<number, string>
    local rankKeyOf = {} -- auctionID -> key the rank lives under
    ---@type table<string, boolean>
    local stale = {}
    for _, lot in ipairs(lots) do
        local verdict, verdictKey = resolve(verdicts, lot)
        local state = verdict and verdict.state or nil
        if verdict and (state == "UNDERCUT" or state == "TIED") then
            if rank[verdictKey] == nil and not stale[verdictKey] then
                local at = verdict.at
                local fresh = opts.paused or (type(at) == "number" and type(now) == "number" and (now - at) <= maxAge)
                if fresh then
                    rank[verdictKey] = {
                        kind = state == "UNDERCUT" and 0 or 1,
                        mag = state == "UNDERCUT" and (verdict.by or 0)
                            or (verdict.unitsAhead or verdict.rowsAhead or 0),
                    }
                else
                    stale[verdictKey] = true
                end
            end
            if rank[verdictKey] then
                if pending[lot.auctionID] then
                    plan.pending = plan.pending + 1
                elseif confirming[lot.auctionID] then
                    plan.confirming = plan.confirming + 1
                else
                    ---@type CancelEntry
                    local entry = {
                        auctionID = lot.auctionID,
                        keyString = lot.keyString,
                        itemID = lot.itemID,
                        quantity = lot.quantity,
                        unitPrice = lot.unitPrice,
                        state = state,
                        by = verdict.by,
                        unitsAhead = verdict.unitsAhead,
                        rowsAhead = verdict.rowsAhead,
                    }
                    if costFn then
                        entry.cost = costFn(lot.auctionID)
                        if entry.cost then
                            plan.cost = (plan.cost or 0) + entry.cost
                        end
                    end
                    plan.count = plan.count + 1
                    plan.lots[#plan.lots + 1] = entry
                    rankKeyOf[lot.auctionID] = verdictKey
                end
            end
        end
    end
    table.sort(plan.lots, function(a, b)
        local ra, rb = rank[rankKeyOf[a.auctionID]], rank[rankKeyOf[b.auctionID]]
        if ra.kind ~= rb.kind then
            return ra.kind < rb.kind
        end
        if ra.mag ~= rb.mag then
            return ra.mag > rb.mag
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
---@field lots number
---@field quantity number
---@field unitMin number|nil lowest own unit price
---@field state string
---@field by number|nil
---@field unitsAhead number|nil
---@field rowsAhead number|nil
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
                lots = 0,
                quantity = 0,
                unitMin = entry.unitPrice,
                state = entry.state,
                by = entry.by,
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
        reason = "undercut by " .. Types.money(g.by or 0)
    elseif g.rowsAhead ~= nil then
        reason = ("tied, %d listing(s) ahead"):format(g.rowsAhead)
    else
        reason = ("tied, %d unit(s) ahead"):format(g.unitsAhead or 0)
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
    return lines
end

V.domain.Cancel = Cancel
return Cancel
