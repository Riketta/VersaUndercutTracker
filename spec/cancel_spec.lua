require("VersaUndercutTracker.domain.types")
require("VersaUndercutTracker.domain.config")
local Cancel = require("VersaUndercutTracker.domain.cancel")

local function lot(id, itemID, quantity, unit, itemLevel)
    return {
        auctionID = id,
        keyString = ("i:%d:%d:0:0"):format(itemID, itemLevel or 0),
        itemID = itemID,
        -- fixture convention: a lot with an explicit ilvl is an item listing
        isCommodity = itemLevel == nil,
        quantity = quantity,
        unitPrice = unit,
    }
end

local function label(itemID)
    if itemID == 852 then
        return "Mace"
    end
    return "Fish" .. itemID
end

-- Per-lot positions (Queue.lotPositions + the core's stamp): lots 1 and 2 of
-- 13935 tied (3 units ahead), lot 3 (852) undercut by 1s, lot 4 first, lot 5
-- has no position (not in the last market answer).
local POSITIONS = {
    [1] = { state = "TIED", at = 100, unitsAhead = 3, rowsAhead = 1 },
    [2] = { state = "TIED", at = 100, unitsAhead = 3, rowsAhead = 1 },
    [3] = { state = "UNDERCUT", at = 100, by = 100 },
    [4] = { state = "FIRST", at = 100 },
}

local LOTS = {
    lot(1, 13935, 40, 954),
    lot(2, 13935, 40, 955),
    lot(3, 852, 1, 2000, 14),
    lot(4, 13932, 20, 445),
    lot(5, 999, 1, 1),
}

local function opts(extra)
    local o = { now = 105, maxAge = 30 }
    for k, v in pairs(extra or {}) do
        o[k] = v
    end
    return o
end

local function ids(plan)
    local out = {}
    for _, entry in ipairs(plan.lots) do
        out[#out + 1] = entry.auctionID
    end
    return out
end

describe("domain cancel plan", function()
    it("plans every not-first lot, none of the first or unknown ones", function()
        local plan = Cancel.plan(LOTS, POSITIONS, opts())
        assert.equals(3, plan.count)
        -- undercut first, then the tie's lots by auctionID
        assert.equals("3", tostring(ids(plan)[1]))
        assert.equals("3,1,2", table.concat(ids(plan), ","))
        assert.is_nil(plan.cost)
        assert.equals(0, plan.pending)
        assert.equals(0, #plan.stale)
        assert.equals(1, plan.unknown)
    end)

    it("orders deepest undercut first, then the tie with more units ahead", function()
        local positions = {
            [1] = { state = "TIED", at = 100, unitsAhead = 61 },
            [2] = { state = "UNDERCUT", at = 100, by = 100 },
            [3] = { state = "TIED", at = 100, unitsAhead = 10 },
            [4] = { state = "UNDERCUT", at = 100, by = 500 },
        }
        local lots = {
            lot(1, 13935, 40, 954),
            lot(2, 852, 1, 2000, 14),
            lot(3, 13936, 40, 954),
            lot(4, 853, 1, 500),
        }
        local plan = Cancel.plan(lots, positions, opts())
        assert.equals("4,2,1,3", table.concat(ids(plan), ","))
    end)

    it("keeps a first lot of a key with lots behind, and takes the lot behind under a first key", function()
        -- the old per-key plan cancelled nothing for a FIRST key and everything
        -- for a TIED one; per lot, only the lots that actually fell behind go
        local lots = {
            lot(1, 13935, 40, 954),
            lot(2, 13935, 40, 955),
            lot(3, 13935, 40, 954, 55),
        }
        local positions = {
            [1] = { state = "FIRST", at = 100 },
            [2] = { state = "UNDERCUT", at = 100, by = 1 },
            [3] = { state = "TIED", at = 100, unitsAhead = 20 },
        }
        local plan = Cancel.plan(lots, positions, opts())
        assert.equals("2,3", table.concat(ids(plan), ","))
        -- entries carry the OWNED record's key (real ilvl), not the market key
        assert.equals("i:13935:55:0:0", plan.lots[2].keyString)
        assert.equals(0, #plan.stale)
    end)

    it("skips lots without a position and counts them", function()
        local lots = {
            lot(1, 13935, 40, 954),
            lot(2, 13932, 20, 445),
            lot(3, 852, 1, 2000, 14),
        }
        local plan = Cancel.plan(lots, { [1] = { state = "TIED", at = 100, unitsAhead = 3 } }, opts())
        assert.equals(1, plan.count)
        assert.equals(2, plan.unknown)
        local lines = Cancel.describe(plan, label)
        assert.equals("[Fish13935] 1 lot(s), 40 unit(s) @ 9s 54c - tied, 3 unit(s) ahead #1", lines[1])
        assert.equals("2 lot(s) have no market position yet - /vut scan or wait for the rotation", lines[2])
        -- nothing known at all: never claims every lot is first
        local blind = Cancel.plan(lots, {}, opts())
        assert.equals(0, blind.count)
        assert.equals(3, blind.unknown)
        lines = Cancel.describe(blind, label)
        assert.equals(1, #lines)
        assert.equals("3 lot(s) have no market position yet - /vut scan or wait for the rotation", lines[1])
    end)

    it("leaves pending lots out and counts them", function()
        local plan = Cancel.plan(LOTS, POSITIONS, opts({ pending = { [1] = 99, [3] = 99 } }))
        assert.equals(1, plan.count)
        assert.equals("2", table.concat(ids(plan), ","))
        assert.equals(2, plan.pending)
        assert.equals(0, plan.confirming)
        -- lots the house already confirmed stay out of the plan too, but
        -- they do not block the next click (only unconfirmed ones do)
        plan = Cancel.plan(LOTS, POSITIONS, opts({ confirming = { [3] = 99 } }))
        assert.equals(2, plan.count)
        assert.equals("1,2", table.concat(ids(plan), ","))
        assert.equals(0, plan.pending)
        assert.equals(1, plan.confirming)
        assert.equals("1 lot(s) canceled, awaiting the auction list", Cancel.describe(plan, label)[2])
    end)

    it("skips stale verdicts while running and honors them while paused", function()
        local stale = Cancel.plan(LOTS, POSITIONS, opts({ now = 200 }))
        assert.equals(0, stale.count)
        assert.equals("i:13935:0:0:0,i:852:14:0:0", table.concat(stale.stale, ","))
        local paused = Cancel.plan(LOTS, POSITIONS, opts({ now = 200, paused = true }))
        assert.equals(3, paused.count)
        assert.equals(0, #paused.stale)
        -- exactly at the bound is still fresh
        local edge = Cancel.plan(LOTS, POSITIONS, opts({ now = 130 }))
        assert.equals(3, edge.count)
    end)

    it("sums the cost lookup when given, stays nil otherwise", function()
        local plan = Cancel.plan(
            LOTS,
            POSITIONS,
            opts({
                cost = function(auctionID)
                    if auctionID == 1 then
                        return nil
                    end
                    return 50
                end,
            })
        )
        assert.equals(100, plan.cost)
        assert.equals(50, plan.lots[1].cost)
        -- the lookup may not know a lot: nil, not zero
        assert.is_nil(plan.lots[2].cost)
    end)

    it("maxAge scales with the item rotation, floor 30s", function()
        assert.equals(40, Cancel.maxAge({ itemRotationSeconds = 5 }))
        assert.equals(80, Cancel.maxAge({ itemRotationSeconds = 10 }))
        -- the floor binds for fast rotations; a missing rotation means default
        assert.equals(30, Cancel.maxAge({ itemRotationSeconds = 1 }))
        assert.equals(40, Cancel.maxAge({}))
    end)

    it("resolves nothing: positions are keyed by auctionID", function()
        -- owned commodity rows carry the real ilvl while the market verdicts on
        -- the bare key; per-lot positions never need that bridge
        local lots = {
            lot(1, 13935, 40, 954, 55),
            lot(2, 852, 1, 2000, 14),
        }
        local positions = {
            [1] = { state = "TIED", at = 100, unitsAhead = 3 },
            [2] = { state = "UNDERCUT", at = 100, by = 100 },
        }
        local plan = Cancel.plan(lots, positions, opts())
        assert.equals("2,1", table.concat(ids(plan), ","))
        assert.equals("TIED", plan.lots[2].state)
        local stale = Cancel.plan(lots, positions, opts({ now = 200 }))
        assert.equals("i:13935:55:0:0,i:852:14:0:0", table.concat(stale.stale, ","))
    end)

    it("groups per key keeping plan order", function()
        local groups = Cancel.group(Cancel.plan(LOTS, POSITIONS, opts()))
        assert.equals(2, #groups)
        assert.equals("i:852:14:0:0", groups[1].keyString)
        assert.equals("UNDERCUT", groups[1].state)
        assert.equals(1, groups[1].lots)
        assert.equals("i:13935:0:0:0", groups[2].keyString)
        assert.equals(2, groups[2].lots)
        assert.equals(80, groups[2].quantity)
        assert.equals(954, groups[2].unitMin)
        assert.equals("1,2", table.concat(groups[2].ids, ","))
    end)

    it("words group lines per verdict shape", function()
        local plan = Cancel.plan(LOTS, POSITIONS, opts())
        local groups = Cancel.group(plan)
        assert.equals("[Mace] 1 lot(s), 1 unit(s) @ 20s - undercut by 1s", Cancel.groupLine(groups[1], "Mace", false))
        assert.equals(
            "[Fish13935] 2 lot(s), 80 unit(s) @ 9s 54c - tied, 3 unit(s) ahead #1,#2",
            Cancel.groupLine(groups[2], "Fish13935", true)
        )
        local itemTie = {
            keyString = "k",
            itemID = 852,
            lots = 1,
            quantity = 1,
            unitMin = nil,
            state = "TIED",
            rowsAhead = 2,
            ids = { 9 },
        }
        assert.equals("[Mace] 1 lot(s), 1 unit(s) - tied, 2 listing(s) ahead", Cancel.groupLine(itemTie, "Mace", false))
        -- lots of one key at several prices read as a depth range
        local ranged = {
            keyString = "k",
            itemID = 852,
            lots = 2,
            quantity = 2,
            unitMin = 955,
            state = "UNDERCUT",
            by = 10,
            byMin = 6,
            ids = { 1, 2 },
        }
        assert.equals(
            "[Mace] 2 lot(s), 2 unit(s) @ 9s 55c - undercut by 6c-10c",
            Cancel.groupLine(ranged, "Mace", false)
        )
    end)

    it("describes the plan, stale hints and cost; empty plan says so", function()
        local lines = Cancel.describe(
            Cancel.plan(
                LOTS,
                POSITIONS,
                opts({
                    cost = function()
                        return 25
                    end,
                })
            ),
            label
        )
        assert.equals("[Mace] 1 lot(s), 1 unit(s) @ 20s - undercut by 1s, cancel cost 25c #3", lines[1])
        assert.equals(
            "[Fish13935] 2 lot(s), 80 unit(s) @ 9s 54c - tied, 3 unit(s) ahead, cancel cost 50c #1,#2",
            lines[2]
        )
        -- lot 5 has no position: noted before the cost summary
        assert.equals("1 lot(s) have no market position yet - /vut scan or wait for the rotation", lines[3])
        assert.equals("cancel cost: 75c", lines[4])
        local stale = Cancel.describe(Cancel.plan(LOTS, POSITIONS, opts({ now = 200 })), label)
        assert.equals(3, #stale)
        assert.equals("[Fish13935] skipped: stale verdict - /vut scan or open the Auctions tab", stale[1])
        assert.equals("1 lot(s) have no market position yet - /vut scan or wait for the rotation", stale[3])
        local empty = Cancel.describe(Cancel.plan({}, {}, opts()), label)
        assert.equals(1, #empty)
        assert.equals("nothing to cancel - every own lot is first in queue", empty[1])
    end)

    it("echoes a batch with item names once, cost and remaining", function()
        local plan = Cancel.plan(
            LOTS,
            POSITIONS,
            opts({
                cost = function()
                    return 50
                end,
            })
        )
        local lines = Cancel.echo({
            requested = 2,
            opened = 0,
            lots = { plan.lots[1], plan.lots[2] },
            notCancelable = 0,
            remaining = 1,
            cost = 100,
            blocked = false,
            message = nil,
            plan = plan,
        }, label)
        assert.equals(2, #lines)
        assert.equals("canceled 2 lot(s): [Mace], [Fish13935] (cost 1s) - 1 left", lines[1])
        -- lot 5 has no position: named, not silently left out
        assert.equals("1 lot(s) have no market position yet - /vut scan", lines[2])
        local sameKey = Cancel.echo({
            requested = 2,
            opened = 0,
            lots = { plan.lots[2], plan.lots[3] },
            notCancelable = 0,
            remaining = 1,
            cost = 0,
            blocked = false,
            message = nil,
            plan = plan,
        }, label)
        assert.equals("canceled 2 lot(s): [Fish13935] - 1 left", sameKey[1])
    end)

    it("echoes refusals, skip notes and dry lines", function()
        local plan = Cancel.plan(LOTS, POSITIONS, opts())
        local blocked = Cancel.echo({
            requested = 0,
            opened = 0,
            lots = {},
            notCancelable = 0,
            remaining = 3,
            cost = 0,
            blocked = true,
            message = "ADDON_ACTION_BLOCKED",
            plan = plan,
        }, label)
        assert.equals("cancel refused: ADDON_ACTION_BLOCKED - type /vut cancel probe in chat", blocked[1])
        local skipped = Cancel.echo({
            requested = 1,
            opened = 0,
            lots = { plan.lots[1] },
            notCancelable = 1,
            remaining = 1,
            cost = 0,
            blocked = false,
            message = nil,
            plan = plan,
        }, label)
        assert.equals("canceled 1 lot(s): [Mace] - 1 left", skipped[1])
        assert.equals("1 lot(s) skipped: not cancelable (bid received?)", skipped[2])
        local closed = Cancel.echo({
            requested = 0,
            opened = 0,
            lots = {},
            notCancelable = 0,
            remaining = 0,
            cost = 0,
            blocked = false,
            message = "auction house closed",
            plan = plan,
        }, label)
        assert.equals("cancel skipped: auction house closed", closed[1])
        local nothing = Cancel.echo({
            requested = 0,
            opened = 0,
            lots = {},
            notCancelable = 0,
            remaining = 0,
            cost = 0,
            blocked = false,
            message = nil,
            plan = Cancel.plan({}, {}, opts()),
        }, label)
        assert.equals("nothing to cancel - every own lot is first in queue", nothing[1])
    end)

    it("echoes the dialog path and the one-in-flight hold", function()
        local plan = Cancel.plan(
            LOTS,
            POSITIONS,
            opts({
                cost = function()
                    return 25
                end,
            })
        )
        local opened = Cancel.echo({
            requested = 0,
            opened = 1,
            lots = { plan.lots[1] },
            notCancelable = 0,
            remaining = 2,
            cost = 25,
            blocked = false,
            message = nil,
            plan = plan,
        }, label)
        assert.equals("cancel dialog opened for [Mace] (cost 25c) - click Accept", opened[1])
        local held = Cancel.echo({
            requested = 0,
            opened = 0,
            lots = {},
            notCancelable = 0,
            remaining = 3,
            cost = 0,
            blocked = false,
            message = "waiting for the house to confirm the last cancel (9 pending)",
            plan = plan,
        }, label)
        assert.equals("cancel skipped: waiting for the house to confirm the last cancel (9 pending)", held[1])
    end)

    it("echoes nothing for a debounced click or a repeated hold", function()
        local plan = Cancel.plan(LOTS, POSITIONS, opts())
        local lines = Cancel.echo({
            requested = 0,
            opened = 0,
            lots = {},
            notCancelable = 0,
            remaining = 3,
            cost = 0,
            blocked = false,
            message = "waiting for the house to confirm the last cancel (1 pending)",
            silent = true,
            plan = plan,
        }, label)
        assert.equals(0, #lines)
        lines = Cancel.echo({
            requested = 0,
            opened = 0,
            lots = {},
            notCancelable = 0,
            remaining = 3,
            cost = 0,
            blocked = false,
            message = nil,
            silent = true,
            plan = plan,
        }, label)
        assert.equals(0, #lines)
    end)

    it("names the lots without a position after an issued batch", function()
        local plan = Cancel.plan(LOTS, POSITIONS, opts())
        local lines = Cancel.echo({
            requested = 1,
            opened = 0,
            lots = { plan.lots[1] },
            notCancelable = 0,
            remaining = 2,
            cost = 0,
            blocked = false,
            message = nil,
            plan = plan,
        }, label)
        assert.equals("canceled 1 lot(s): [Mace] - 2 left", lines[1])
        assert.equals("1 lot(s) have no market position yet - /vut scan", lines[2])
    end)
end)
