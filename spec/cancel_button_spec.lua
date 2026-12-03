require("VersaUndercutTracker.domain.types")
require("VersaUndercutTracker.domain.config")
require("VersaUndercutTracker.domain.cancel")
require("VersaUndercutTracker.domain.alerts")
local CancelButton = require("VersaUndercutTracker.ui.cancel_button")

local function label(itemID)
    if itemID == 852 then
        return "Mace"
    end
    return "Fish" .. itemID
end

local function texts(lines)
    local out = {}
    for i, line in ipairs(lines) do
        out[i] = (line.red and "!" or "") .. line.text
    end
    return out
end

describe("ui cancel button (pure helpers)", function()
    it("names the frame for /click and keybindings", function()
        assert.equals("VUTCancelUndercutButton", CancelButton.NAME)
        assert.equals("CLICK VUTCancelUndercutButton:LeftButton", CancelButton.clickCommand)
    end)

    it("labels by state: gold count, grey zero, red blocked, waiting in flight", function()
        assert.equals("|cffffd100Cancel (3)|r", CancelButton.label(3, nil))
        assert.equals("|cff888888Cancel (0)|r", CancelButton.label(0, nil))
        assert.equals("|cffff4444Cancel (blocked)|r", CancelButton.label(0, "ADDON_ACTION_BLOCKED"))
        -- a cancel awaits the house: the click is held, so no count to click on
        assert.equals("|cffffd100Cancel (waiting)|r", CancelButton.label(0, nil, 1))
        assert.equals("|cffffd100Cancel (waiting)|r", CancelButton.label(2, nil, 1))
        assert.equals("|cff888888Cancel (0)|r", CancelButton.label(0, nil, 0))
        assert.equals("|cffff4444Cancel (blocked)|r", CancelButton.label(2, "ADDON_ACTION_BLOCKED", 1))
    end)

    it("tooltip lists the plan per item, cost and keybind hint", function()
        local plan = {
            lots = {
                {
                    auctionID = 3,
                    keyString = "i:852:14:0:0",
                    itemID = 852,
                    quantity = 1,
                    unitPrice = 2000,
                    state = "UNDERCUT",
                    by = 100,
                    cost = 25,
                },
                {
                    auctionID = 1,
                    keyString = "i:13935:0:0:0",
                    itemID = 13935,
                    isCommodity = true,
                    quantity = 40,
                    unitPrice = 954,
                    state = "TIED",
                    unitsAhead = 3,
                    rowsAhead = 1,
                    cost = 25,
                },
            },
            count = 2,
            cost = 50,
            stale = {},
            pending = 0,
            confirming = 0,
            unknown = 0,
        }
        local lines = texts(CancelButton.tooltipLines(plan, nil, label, "CTRL-F1"))
        assert.equals("VUT cancel - your lots that are not first in queue", lines[1])
        assert.equals("[Mace] 1 lot(s), 1 unit(s) @ 20s - undercut by 1s, cancel cost 25c", lines[3])
        assert.equals("[Fish13935] 1 lot(s), 40 unit(s) @ 9s 54c - tied, 3 unit(s) ahead, cancel cost 25c", lines[4])
        assert.equals("Cancel cost: 50c", lines[5])
        assert.equals("Key: CTRL-F1   Macro: /click VUTCancelUndercutButton", lines[#lines])
        assert.equals(6, #lines)
    end)

    it("tooltip explains blocked, stale and empty states", function()
        local empty =
            { lots = {}, count = 0, cost = 0, stale = { "i:852:14:0:0" }, pending = 0, confirming = 0, unknown = 0 }
        local lines = texts(CancelButton.tooltipLines(empty, "no cancel confirmation 8s after the request", label, nil))
        assert.equals("!Last cancel refused: no cancel confirmation 8s after the request", lines[3])
        assert.equals("Nothing to cancel right now.", lines[5])
        assert.equals("[Mace] skipped: stale verdict - /vut scan or open the Auctions tab", lines[6])
        assert.equals("Macro: /click VUTCancelUndercutButton   Keybind: /vut set cancelkey CTRL-F1", lines[#lines])
        local waiting = texts(
            CancelButton.tooltipLines(
                { lots = {}, count = 0, cost = 0, stale = {}, pending = 2, confirming = 0, unknown = 0 },
                nil,
                label,
                nil
            )
        )
        assert.equals("Waiting for the auction house to confirm 2 cancel(s)...", waiting[3])
        -- lots the last market answer did not list: named, never silently skipped
        lines = texts(
            CancelButton.tooltipLines(
                { lots = {}, count = 0, cost = 0, stale = {}, pending = 0, confirming = 0, unknown = 2 },
                nil,
                label,
                nil
            )
        )
        assert.equals("Nothing to cancel right now.", lines[3])
        assert.equals("!2 lot(s) have no market position yet - /vut scan or wait for the rotation", lines[4])
        -- lots still planned while one is in flight: the plan plus the hold
        local plan = {
            lots = {
                {
                    auctionID = 3,
                    keyString = "i:852:14:0:0",
                    itemID = 852,
                    quantity = 1,
                    unitPrice = 2000,
                    state = "UNDERCUT",
                    by = 100,
                    cost = 25,
                },
            },
            count = 1,
            cost = 25,
            stale = {},
            pending = 0,
            confirming = 0,
            unknown = 0,
        }
        local mixed = texts(CancelButton.tooltipLines(plan, nil, label, nil, nil, nil, 1))
        assert.equals("[Mace] 1 lot(s), 1 unit(s) @ 20s - undercut by 1s, cancel cost 25c", mixed[3])
        assert.equals("Cancel cost: 25c", mixed[4])
        assert.equals("!Waiting for the auction house to confirm 1 cancel(s)...", mixed[5])
        assert.equals("Macro: /click VUTCancelUndercutButton   Keybind: /vut set cancelkey CTRL-F1", mixed[#mixed])
    end)

    it("tooltip shows non-direct modes and recent throttle drops", function()
        local empty = { lots = {}, count = 0, cost = 0, stale = {}, pending = 0, confirming = 0, unknown = 0 }
        local lines =
            texts(CancelButton.tooltipLines(empty, nil, label, nil, "popup", "Throttle drops: 3 (last 4s ago)"))
        assert.equals("Mode: popup - through Blizzard's cancel dialog (click Accept)", lines[3])
        assert.equals("!Throttle drops: 3 (last 4s ago)", lines[4])
        assert.equals("Nothing to cancel right now.", lines[5])
        lines = texts(CancelButton.tooltipLines(empty, nil, label, nil, "auto", nil))
        assert.equals("Mode: auto - through Blizzard's cancel dialog", lines[3])
        -- direct adds no mode line; a stale throttle adds no throttle line
        lines = texts(CancelButton.tooltipLines(empty, nil, label, nil, "direct", nil))
        assert.equals("Nothing to cancel right now.", lines[3])
        assert.is_nil(CancelButton.throttleLine({ throttle = { drops = 3, age = 90 } }))
        assert.is_nil(CancelButton.throttleLine({ throttle = { drops = 0, age = 0 } }))
        assert.is_nil(CancelButton.throttleLine(nil))
        assert.equals(
            "Throttle drops: 2 in the last minute (VUT sent 5, last 4s ago) - the house is rate-limiting requests (scans slowed x2)",
            CancelButton.throttleLine({ throttle = { drops = 2, recent = 2, sent = 5, age = 4, slowdown = 2 } })
        )
        -- the slowdown is a setting: off reads as off
        assert.equals(
            "Throttle drops: 2 in the last minute (VUT sent 5, last 4s ago) - the house is rate-limiting requests (slowdown off)",
            CancelButton.throttleLine({
                throttle = { drops = 2, recent = 2, sent = 5, age = 4, slowdown = 1, slowdownMax = 1 },
            })
        )
    end)
end)
