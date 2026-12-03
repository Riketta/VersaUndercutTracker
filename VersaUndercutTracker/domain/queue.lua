-- VUT - match-order verdicts from market rows.
--
-- Commodity rows arrive in MATCH order (verified in game): unitPrice ASC, and
-- within a price tier the NEWEST listing sells first - the delivered row order
-- IS the buy order, no reversal. Rows can merge several owners into one row
-- (own units ride inside via numOwnerItems), so positions are row-granular:
-- "FIRST" means the first row containing own units is the very first row.
-- Items have no server-side queue: buyers pick a listing; the verdict reduces
-- to cheapest-price comparison over single-unit listings (buyoutAmount IS the
-- listing price). Item rows come in two shapes: per-listing (the Auctions
-- tab's own query, separateOwnerItems=true) or grouped (the cached shape a
-- separateOwnerItems=false query left behind, e.g. the Sell tab's price
-- lookup): a grouped row merges same-price listings of several sellers, and
-- the seller's own listing can ride inside it with foreign co-tenants whose
-- order is unknowable - those count as ties ahead, never as a clean FIRST.

local V = _G.VUT or {}
_G.VUT = V
V.domain = V.domain or {}

local Queue = {}

--- Foreign units of a row. Commodity rows carry their own units (the
--- sanitizer always sets ownUnits). Item rows never do: a listing is one
--- unit, so an own row without a foreign seller is all the seller's, while a
--- merged own row's own share is what the owned lots say (ownAtPrice: unit
--- price -> own lot count) or one listing when the caller cannot tell.
---@param row MarketRow|ItemRow
---@param ownAtPrice table<number, number>|nil
---@return number
local function foreignPart(row, ownAtPrice)
    local quantity = row.quantity or 0
    if not row.isOwn then
        return quantity
    end
    local own = row.ownUnits
    if own == nil then
        local owners = row.ownersCount or 1
        if owners <= 1 then
            own = quantity
        elseif ownAtPrice ~= nil then
            own = math.max(1, math.min(ownAtPrice[row.unitPrice] or 1, quantity - (owners - 1)))
        else
            own = 1
        end
    end
    return math.max(0, quantity - own)
end

--- Commodity verdict for one owned itemID.
--- Returned states: "FIRST" (own units sit in the first row), "TIED" (own
--- price is the market min but other units are ahead), "UNDERCUT" (cheaper
--- competitor rows exist), "GONE" (no rows or no own rows - stale view or the
--- lot closed; the owned layer owns that classification).
---@param rows MarketRow[] sanitized rows in delivered (match) order
---@return table verdict {state: string, cheapest?: number, ownMin?: number, by?: number, unitsAhead?: number, tierUnits?: number}
function Queue.commodity(rows)
    if type(rows) ~= "table" or #rows == 0 then
        return { state = "GONE" }
    end
    local cheapest = rows[1].unitPrice
    local ownMin = nil
    local firstOwnIdx = nil
    for i, row in ipairs(rows) do
        if row.isOwn then
            firstOwnIdx = firstOwnIdx or i
            if ownMin == nil or row.unitPrice < ownMin then
                ownMin = row.unitPrice
            end
        end
    end
    if ownMin == nil then
        return { state = "GONE", cheapest = cheapest }
    end
    if cheapest < ownMin then
        return { state = "UNDERCUT", cheapest = cheapest, ownMin = ownMin, by = ownMin - cheapest }
    end
    local unitsAhead = 0
    for i = 1, firstOwnIdx - 1 do
        unitsAhead = unitsAhead + rows[i].quantity
    end
    local tierUnits = 0
    for _, row in ipairs(rows) do
        if row.unitPrice == ownMin then
            tierUnits = tierUnits + row.quantity
        end
    end
    if unitsAhead == 0 then
        return { state = "FIRST", cheapest = cheapest, ownMin = ownMin, tierUnits = tierUnits }
    end
    return { state = "TIED", cheapest = cheapest, ownMin = ownMin, unitsAhead = unitsAhead, tierUnits = tierUnits }
end

--- Item verdict for one owned item key.
--- States: "FIRST" (own listing is the unique cheapest, or sits at the TOP of
--- the cheapest tier in display order with no foreign co-tenants), "TIED"
--- (foreign listings at the cheapest price are ahead of own: rows displayed
--- above it, or co-tenants of the merged row it rides in), "UNDERCUT",
--- "GONE". Items have no server-side match queue - buyers pick a listing - so
--- position uses the DELIVERED row order (the same order the UI displays;
--- buyers practically buy top-down). Counts are LISTINGS: a merged row
--- contributes its whole quantity.
---@param rows ItemRow[] sanitized rows in delivered (display) order
---@param ownAtPrice table<number, number>|nil unit price -> own lot count (this key's owned lots)
---@return table verdict {state: string, cheapest?: number, ownMin?: number,
---by?: number, cheaperCount?: number, tiedCount?: number, rowsAhead?: number,
---unitsAhead?: number, merged?: boolean}
function Queue.item(rows, ownAtPrice)
    if type(rows) ~= "table" or #rows == 0 then
        return { state = "GONE" }
    end
    local cheapest = nil
    local ownMin = nil
    for _, row in ipairs(rows) do
        local unit = row.unitPrice
        if unit ~= nil then
            if cheapest == nil or unit < cheapest then
                cheapest = unit
            end
            if row.isOwn and (ownMin == nil or unit < ownMin) then
                ownMin = unit
            end
        end
    end
    if ownMin == nil or cheapest == nil then
        return { state = "GONE", cheapest = cheapest }
    end
    if cheapest < ownMin then
        local cheaperCount = 0
        for _, row in ipairs(rows) do
            if row.unitPrice ~= nil and row.unitPrice < ownMin then
                cheaperCount = cheaperCount + row.quantity
            end
        end
        return {
            state = "UNDERCUT",
            cheapest = cheapest,
            ownMin = ownMin,
            by = ownMin - cheapest,
            cheaperCount = cheaperCount,
        }
    end
    -- Position inside the tied tier: the first own row at the market min.
    -- Only equal-price foreign rows above it count - the display order is not
    -- guaranteed sorted, so higher-priced rows above own are not competition.
    local firstOwnIdx = nil
    for i, row in ipairs(rows) do
        if row.isOwn and row.unitPrice == ownMin then
            firstOwnIdx = i
            break
        end
    end
    local tiedCount, rowsAhead, unitsAhead, merged = 0, 0, 0, false
    for i, row in ipairs(rows) do
        if row.unitPrice == ownMin then
            local foreign = foreignPart(row, ownAtPrice)
            if foreign > 0 then
                tiedCount = tiedCount + foreign
                -- Co-tenants of the own row itself count as ahead: their order
                -- against the seller's listing is unknowable, and a row shared
                -- with competitors is never a clean first.
                if i < firstOwnIdx or row.isOwn then
                    rowsAhead = rowsAhead + foreign
                    unitsAhead = unitsAhead + foreign
                    merged = merged or row.isOwn
                end
            end
        end
    end
    if rowsAhead > 0 then
        return {
            state = "TIED",
            cheapest = cheapest,
            ownMin = ownMin,
            tiedCount = tiedCount,
            rowsAhead = rowsAhead,
            unitsAhead = unitsAhead,
            merged = merged,
        }
    end
    return { state = "FIRST", cheapest = cheapest, ownMin = ownMin }
end

--- Per-lot positions inside one key's rows. Every own row IS one lot: the
--- queries run with separateOwnerItems=true, so own lots return as individual
--- rows carrying their real auctionID (Blizzard's own Auctions-tab cancel path
--- reads it off the same row - AuctionHouseAuctionsFrame.lua). Each lot gets its
--- own verdict: UNDERCUT when a FOREIGN row is cheaper (by = price - cheapest
--- foreign), TIED when foreign quantity/listings at the same price sit ABOVE it
--- in delivered order, FIRST otherwise. Only foreign parts count everywhere -
--- the seller's own lots are never competition (policy: adding lots to counter
--- an undercut must not flag the lots behind them, nor a lot priced above a
--- cheaper own lot), and higher-priced rows above (item display order is not
--- guaranteed sorted) are not competition either. Consequence: a key whose
--- best lot is not first has no first lot at all; a FIRST key can still hide
--- lots that fell behind - exactly the lots the old per-key plan missed.
--- Grouped item rows are the exception to "every own row is one lot": a
--- merged own row stands for every own lot at its price (co-tenants count as
--- ahead) and its auctionID is only a representative - the core hands the
--- position to each own lot at that price.
---@param rows (MarketRow|ItemRow)[]|nil sanitized rows in delivered order (nil/empty = no positions)
---@param ownAtPrice table<number, number>|nil item keys: unit price -> own lot count
---@return table<number, table> auctionID -> {state, unitPrice, by?, unitsAhead?, rowsAhead?, merged?}
function Queue.lotPositions(rows, ownAtPrice)
    ---@type table<number, table>
    local out = {}
    if type(rows) ~= "table" then
        return out
    end
    local foreignMin = nil
    for _, row in ipairs(rows) do
        local price = row.unitPrice
        if price ~= nil and foreignPart(row, ownAtPrice) > 0 and (foreignMin == nil or price < foreignMin) then
            foreignMin = price
        end
    end
    for i, row in ipairs(rows) do
        local price = row.unitPrice
        if row.isOwn and price ~= nil then
            local itemRow = row.ownUnits == nil
            ---@type table
            local pos = { unitPrice = price }
            if foreignMin ~= nil and foreignMin < price then
                pos.state = "UNDERCUT"
                pos.by = price - foreignMin
            else
                local unitsAhead, rowsAhead = 0, 0
                for j = 1, i - 1 do
                    local above = rows[j]
                    if above.unitPrice == price then
                        local foreign = foreignPart(above, ownAtPrice)
                        if foreign > 0 then
                            rowsAhead = rowsAhead + (itemRow and foreign or 1)
                            unitsAhead = unitsAhead + foreign
                        end
                    end
                end
                if itemRow then
                    local inside = foreignPart(row, ownAtPrice)
                    if inside > 0 then
                        rowsAhead = rowsAhead + inside
                        unitsAhead = unitsAhead + inside
                        pos.merged = true
                    end
                end
                pos.unitsAhead = unitsAhead
                pos.rowsAhead = rowsAhead
                pos.state = unitsAhead > 0 and "TIED" or "FIRST"
            end
            out[row.auctionID] = pos
        end
    end
    return out
end

V.domain.Queue = Queue
return Queue
