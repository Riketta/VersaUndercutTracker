require("VersaUndercutTracker.domain.types")
require("VersaUndercutTracker.domain.config")
require("VersaUndercutTracker.domain.ownlist")
require("VersaUndercutTracker.domain.queue")
require("VersaUndercutTracker.domain.cancel")
require("VersaUndercutTracker.domain.alerts")
require("VersaUndercutTracker.domain.pacer")
local Core = require("VersaUndercutTracker.domain.core")

local function makeRow(unitPrice, quantity, ownUnits, auctionID)
    return {
        auctionID = auctionID or unitPrice * 100000 + quantity,
        unitPrice = unitPrice,
        quantity = quantity,
        ownUnits = ownUnits or 0,
        isOwn = (ownUnits or 0) > 0,
        ownersCount = 1,
    }
end

local function copyOf(record)
    local out = {}
    for key, value in pairs(record) do
        out[key] = value
    end
    return out
end

local function ownedRecord(auctionID, quantity, status, opts)
    opts = opts or {}
    local itemID = opts.itemID or 13935
    local itemLevel = opts.itemLevel or 55
    local itemSuffix = opts.itemSuffix or 0
    return {
        auctionID = auctionID,
        keyString = ("i:%d:%d:%d:0"):format(itemID, itemLevel, itemSuffix),
        itemID = itemID,
        itemLevel = itemLevel,
        itemSuffix = itemSuffix,
        battlePetSpeciesID = 0,
        quantity = quantity,
        status = status,
        buyoutRaw = opts.buyout,
        unitPrice = opts.unit or 954,
        isCommodity = opts.commodity ~= false,
        timeLeftSeconds = opts.timeLeft or 7200,
        itemLink = nil,
    }
end

describe("domain core", function()
    local core, clock, owned, market, notify, cancelPort

    before_each(function()
        clock = {
            t = 1000,
            now = function()
                return clock.t
            end,
        }
        owned = {
            refreshes = 0,
            records = {},
            full = true,
            refresh = function(self)
                self.refreshes = self.refreshes + 1
                return true
            end,
            hasFull = function(self)
                return self.full
            end,
            read = function(self)
                return self.records
            end,
        }
        market = {
            commodityQueries = {},
            queryCommodity = function(self, itemID)
                self.commodityQueries[#self.commodityQueries + 1] = itemID
                return true
            end,
            readCommodityRows = function(self, itemID)
                return self.rowsByItem and self.rowsByItem[itemID] or {}
            end,
            hasItemResults = function(_, itemKey)
                return (itemKey and itemKey.itemID) == 10123
            end,
            refreshItem = function(_, itemKey)
                market.refreshed = itemKey and itemKey.itemID
                return true
            end,
            readItemRows = function(self, itemKey)
                return self.itemRowsByItemID and self.itemRowsByItemID[itemKey.itemID] or {}
            end,
            supportsItemClick = function()
                return false
            end,
            clickItemScan = function()
                return false, "unsupported"
            end,
        }
        notify = {
            dispatched = {},
            dispatch = function(self, alert)
                self.dispatched[#self.dispatched + 1] = alert
            end,
        }
        cancelPort = {
            calls = {},
            popups = {},
            popupAccepts = {},
            refuse = false,
            refuseMessage = nil,
            noCancel = {},
            cancel = function(self, auctionID)
                self.calls[#self.calls + 1] = auctionID
                if self.refuse then
                    return false, self.refuseMessage or "ADDON_ACTION_BLOCKED"
                end
                return true, nil
            end,
            popup = function(self, auctionID)
                self.popups[#self.popups + 1] = auctionID
                return true, nil
            end,
            popupAccept = function(self, auctionID)
                self.popupAccepts[#self.popupAccepts + 1] = auctionID
                if self.refuse then
                    return false, self.refuseMessage or "ADDON_ACTION_BLOCKED"
                end
                return true, nil
            end,
            cancelCost = function()
                return 5
            end,
            canCancel = function(self, auctionID)
                return not self.noCancel[auctionID]
            end,
        }
        core = Core.new({
            settings = require("VersaUndercutTracker.domain.config").defaults(),
            ownedPort = owned,
            marketPort = market,
            notify = notify,
            clock = clock,
            itemInfo = {
                name = function(_, itemID)
                    return "Item" .. itemID
                end,
            },
            persist = nil,
            cancelPort = cancelPort,
        })
    end)

    it("fires no market alerts on the first verdict (transition-only alerts)", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        market.rowsByItem = { [13935] = { makeRow(954, 615, 60), makeRow(955, 462) } }
        core:onCommodityRows(13935)
        assert.equals(0, #notify.dispatched)
        -- commodity verdicts key on the bare market key (itemID view)
        assert.equals("FIRST", core.verdicts["i:13935:0:0:0"].state)
    end)

    it("alerts on the undercut transition, stays quiet while it holds, recovers", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        market.rowsByItem = { [13935] = { makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        -- competitor undercuts
        market.rowsByItem = { [13935] = { makeRow(950, 100), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals(1, #notify.dispatched)
        assert.equals("undercut", notify.dispatched[1].kind)
        -- still undercut: transition-only, no repeat
        core:onCommodityRows(13935)
        assert.equals(1, #notify.dispatched)
        -- competitor bought out: recovered
        market.rowsByItem = { [13935] = { makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals(2, #notify.dispatched)
        assert.equals("recovered", notify.dispatched[2].kind)
    end)

    it("alerts tied when newer sellers share the price", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        market.rowsByItem = { [13935] = { makeRow(954, 3), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals("tied", notify.dispatched[1].kind)
        assert.is_true(notify.dispatched[1].text:find("3 units sell before yours") ~= nil)
    end)

    it("alerts sold from the sale ledger and dedups the matching closure", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178305292, 4, 0, { unit = 11000, buyout = 11000 }) }
        core:onOwnedUpdated()
        -- full sale: ledger record (4 x 11000) + lot gone in one snapshot.
        -- The sale alert carries the gold; the closure's sold alert dedups
        -- against it (same quantity tag); noactive fires as the restock
        -- reminder in the same cycle.
        owned.records = { ownedRecord(178305292, 4, 1, { buyout = 44000 }) }
        core:onOwnedUpdated()
        assert.equals(2, #notify.dispatched)
        assert.equals("sold", notify.dispatched[1].kind)
        assert.is_true(notify.dispatched[1].text:find("sold 4 for 4g 40s") ~= nil)
        assert.equals("noactive", notify.dispatched[2].kind)
        -- further empty snapshots stay quiet
        owned.records = {}
        core:onOwnedUpdated()
        assert.equals(2, #notify.dispatched)
    end)

    it("does not replay pre-session sale rows on the first snapshot", function()
        -- reload + open AH: the server still carries the old sale ledger
        core:onAhOpen()
        owned.records = { ownedRecord(178305292, 4, 1, { buyout = 44000 }) }
        core:onOwnedUpdated()
        assert.equals(0, #notify.dispatched)
        -- sales that happen AFTER the session baselined still alert
        clock.t = clock.t + 30
        table.insert(owned.records, copyOf(owned.records[1]))
        core:onOwnedUpdated()
        assert.equals(1, #notify.dispatched)
        assert.equals("sold", notify.dispatched[1].kind)
    end)

    it("alerts partial sales and low quantity", function()
        core.settings.lowQuantityPct = 25
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        clock.t = clock.t + 30
        owned.records = { ownedRecord(178364562, 10, 0) }
        core:onOwnedUpdated()
        assert.equals("sold", notify.dispatched[1].kind)
        assert.is_true(notify.dispatched[1].text:find("sold 50") ~= nil)
        assert.equals("lowqty", notify.dispatched[2].kind)
        assert.is_true(notify.dispatched[2].text:find("10 of 60 left") ~= nil)
    end)

    it("classifies user cancels quietly (default channels off)", function()
        core:onAhOpen()
        owned.records = { ownedRecord(1, 5, 0) }
        core:onOwnedUpdated()
        core:markCancelRequested(1)
        owned.records = {}
        core:onOwnedUpdated()
        assert.equals(1, #notify.dispatched)
        assert.equals("canceled", notify.dispatched[1].kind)
        assert.is_false(notify.dispatched[1].routing.chat)
    end)

    it("cancel window quiets unmatched-id cancels: no sold, no noactive", function()
        -- The wire cancel argument is garbage on this fork (verified: 110);
        -- only the window attributes the closure.
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        clock.t = clock.t + 30
        core:markCancelRequested(110)
        clock.t = clock.t + 2
        owned.records = {}
        core:onOwnedUpdated()
        assert.equals(1, #notify.dispatched)
        assert.equals("canceled", notify.dispatched[1].kind)
    end)

    it("ledger rows born in the cancel window never alert as sold", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        clock.t = clock.t + 30
        core:markCancelRequested(110)
        clock.t = clock.t + 2
        -- canceled lot leaves a status record + vanishes from actives
        owned.records = { ownedRecord(178364562, 60, 1, { buyout = 57240 }) }
        core:onOwnedUpdated()
        assert.equals(1, #notify.dispatched)
        assert.equals("canceled", notify.dispatched[1].kind)
    end)

    it("ignores partial owned snapshots; the first FULL snapshot baselines", function()
        -- reload + open AH: the first OWNED_AUCTIONS_UPDATED can fire while
        -- rows are still streaming; only a complete set may be ingested.
        core:onAhOpen()
        owned.full = false
        owned.records = { ownedRecord(178305292, 4, 1, { buyout = 44000 }) }
        core:onOwnedUpdated()
        assert.equals(0, #notify.dispatched)
        assert.is_false(core.ownlist.baselined)
        -- the same rows arrive again once the set is complete: silent baseline
        owned.full = true
        core:onOwnedUpdated()
        assert.equals(0, #notify.dispatched)
        assert.is_true(core.ownlist.baselined)
        -- growth after the full baseline is still a sale
        clock.t = clock.t + 30
        table.insert(owned.records, copyOf(owned.records[1]))
        core:onOwnedUpdated()
        assert.equals(1, #notify.dispatched)
        assert.equals("sold", notify.dispatched[1].kind)
    end)

    it("onStartup fires the early owned refresh before the AH opens", function()
        core:onStartup()
        assert.equals(1, owned.refreshes)
    end)

    it("re-alerts when the tie deepens, not when it eases", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        market.rowsByItem = { [13935] = { makeRow(954, 3), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals(1, #notify.dispatched)
        assert.equals("tied", notify.dispatched[1].kind)
        -- more units jump ahead of the existing tie: re-alert (cooldown passed)
        clock.t = clock.t + 301
        market.rowsByItem = { [13935] = { makeRow(954, 61), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals(2, #notify.dispatched)
        assert.equals("tied", notify.dispatched[2].kind)
        assert.is_true(notify.dispatched[2].text:find("61 units sell before yours") ~= nil)
        -- the tie eases or holds: quiet
        clock.t = clock.t + 301
        market.rowsByItem = { [13935] = { makeRow(954, 30), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        clock.t = clock.t + 301
        core:onCommodityRows(13935)
        assert.equals(2, #notify.dispatched)
    end)

    it("alerts a fresh tie after a cancel/repost cycle reaches FIRST", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        -- cycle one: competitor ties ahead -> alert, tied stamp set
        market.rowsByItem = { [13935] = { makeRow(954, 3), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals("tied", notify.dispatched[1].kind)
        -- user cancels (own rows gone) and reposts cheaper: GONE then FIRST;
        -- recovered stays quiet from GONE, but the cycle-end must clear stamps
        market.rowsByItem = { [13935] = {} }
        core:onCommodityRows(13935)
        assert.equals("GONE", core.verdicts["i:13935:0:0:0"].state)
        market.rowsByItem = { [13935] = { makeRow(940, 60, 60), makeRow(954, 3) } }
        core:onCommodityRows(13935)
        assert.equals("FIRST", core.verdicts["i:13935:0:0:0"].state)
        assert.equals(1, #notify.dispatched)
        -- cycle two: competitor ties the NEW price 30s later - inside the
        -- 300s tied cooldown inherited from cycle one, but the stamps were
        -- reset at FIRST, so the fresh tie must alert
        clock.t = clock.t + 30
        market.rowsByItem = { [13935] = { makeRow(940, 25), makeRow(940, 60, 60), makeRow(954, 3) } }
        core:onCommodityRows(13935)
        assert.equals(2, #notify.dispatched)
        assert.equals("tied", notify.dispatched[2].kind)
        assert.is_true(notify.dispatched[2].text:find("25 units sell before yours") ~= nil)
    end)

    it("alerts a fresh tie after a direct recovery to FIRST", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        market.rowsByItem = { [13935] = { makeRow(954, 3), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals("tied", notify.dispatched[1].kind)
        -- the tying competitor sells out: direct TIED -> FIRST recovery
        market.rowsByItem = { [13935] = { makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals(2, #notify.dispatched)
        assert.equals("recovered", notify.dispatched[2].kind)
        -- a NEW competitor re-ties 30s later, inside the tied cooldown
        clock.t = clock.t + 30
        market.rowsByItem = { [13935] = { makeRow(954, 12), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals(3, #notify.dispatched)
        assert.equals("tied", notify.dispatched[3].kind)
        assert.is_true(notify.dispatched[3].text:find("12 units sell before yours") ~= nil)
    end)

    it("re-alerts when the undercut deepens", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        market.rowsByItem = { [13935] = { makeRow(950, 100), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals(1, #notify.dispatched)
        assert.equals("undercut", notify.dispatched[1].kind)
        clock.t = clock.t + 121
        market.rowsByItem = { [13935] = { makeRow(900, 100), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals(2, #notify.dispatched)
        assert.equals("undercut", notify.dispatched[2].kind)
    end)

    it("re-alerts when more item listings tie ahead of own", function()
        core:onAhOpen()
        owned.records = {
            ownedRecord(178228136, 1, 0, { itemID = 10123, itemLevel = 57, itemSuffix = 14327, commodity = false }),
        }
        core:onOwnedUpdated()
        local key = { itemID = 10123, itemLevel = 57, itemSuffix = 14327, battlePetSpeciesID = 0 }
        local function irow(unit, own)
            return { auctionID = unit, unitPrice = unit, quantity = 1, ownersCount = 1, isOwn = own == true }
        end
        market.itemRowsByItemID = { [10123] = { irow(17700), irow(17700, true) } }
        core:onItemRows(key)
        assert.equals(1, #notify.dispatched)
        assert.equals("tied", notify.dispatched[1].kind)
        assert.is_true(notify.dispatched[1].text:find("1 listings sell before yours") ~= nil)
        -- a second seller ties ahead of own: re-alert past the tied cooldown
        clock.t = clock.t + 301
        market.itemRowsByItemID = { [10123] = { irow(17700), irow(17700), irow(17700, true) } }
        core:onItemRows(key)
        assert.equals(2, #notify.dispatched)
        assert.is_true(notify.dispatched[2].text:find("2 listings sell before yours") ~= nil)
    end)

    it("item reads: a grouped shape proves only undercuts, a per-listing shape proves ties", function()
        core:onAhOpen()
        owned.records = {
            ownedRecord(
                178228136,
                1,
                0,
                { itemID = 10123, itemLevel = 57, itemSuffix = 14327, commodity = false, unit = 299600 }
            ),
        }
        core:onOwnedUpdated()
        local key = { itemID = 10123, itemLevel = 57, itemSuffix = 14327, battlePetSpeciesID = 0 }
        local keyString = "i:10123:57:14327:0"
        -- 2026-12 Shifting Cloak, fresh lot: the Sell tab's price lookup left
        -- the cache grouped, so VUT's refresh reads the own 29g 96s listing
        -- inside a 3-seller row with a FOREIGN representative id - order
        -- unknowable, not evidence of being behind (it alerted "tied").
        local grouped = {
            { auctionID = 9002, unitPrice = 299600, quantity = 3, ownersCount = 3, isOwn = true },
            { auctionID = 9003, unitPrice = 299800, quantity = 3, ownersCount = 3, isOwn = false },
        }
        market.itemRowsByItemID = { [10123] = grouped }
        core:onItemRows(key)
        assert.equals("FIRST", core.verdicts[keyString].state)
        assert.is_true(core.verdicts[keyString].grouped)
        assert.equals(0, #notify.dispatched)
        assert.equals(0, core:planCancel(false).count)
        -- the Auctions tab's own query: "You" separate, 2 foreign listings at
        -- the same price ABOVE own - a proven tie: alert, red, cancelable
        market.itemRowsByItemID = {
            [10123] = {
                { auctionID = 9001, unitPrice = 299600, quantity = 2, ownersCount = 2, isOwn = false },
                { auctionID = 9002, unitPrice = 299600, quantity = 1, ownersCount = 1, isOwn = true },
                { auctionID = 9003, unitPrice = 299800, quantity = 3, ownersCount = 3, isOwn = false },
            },
        }
        core:onItemRows(key)
        assert.equals("TIED", core.verdicts[keyString].state)
        assert.equals(1, #notify.dispatched)
        assert.equals("tied", notify.dispatched[1].kind)
        assert.equals(
            "[Item10123] tied at market min 29g 96s - 2 listings sell before yours",
            notify.dispatched[1].text
        )
        local plan = core:planCancel(false)
        assert.equals(1, plan.count)
        assert.equals("TIED", plan.lots[1].state)
        -- the next beat's grouped refresh cannot overturn it: no flip, no new
        -- alert, and the lot stays in the plan
        clock.t = clock.t + 5
        market.itemRowsByItemID = { [10123] = grouped }
        core:onItemRows(key)
        assert.equals("TIED", core.verdicts[keyString].state)
        assert.equals(1, #notify.dispatched)
        assert.equals(1, core:planCancel(false).count)
        -- own on top in the per-listing shape is the real recovery
        market.itemRowsByItemID = {
            [10123] = {
                { auctionID = 9002, unitPrice = 299600, quantity = 1, ownersCount = 1, isOwn = true },
                { auctionID = 9001, unitPrice = 299600, quantity = 2, ownersCount = 2, isOwn = false },
            },
        }
        core:onItemRows(key)
        assert.equals("FIRST", core.verdicts[keyString].state)
        assert.equals(2, #notify.dispatched)
        assert.equals("recovered", notify.dispatched[2].kind)
        assert.equals(0, core:planCancel(false).count)
        -- an undercut is proven in either shape, and the position reaches the
        -- lot although its merged row carries a foreign representative id
        market.itemRowsByItemID = {
            [10123] = {
                { auctionID = 9009, unitPrice = 200000, quantity = 1, ownersCount = 1, isOwn = false },
                { auctionID = 9008, unitPrice = 299600, quantity = 3, ownersCount = 3, isOwn = true },
            },
        }
        core:onItemRows(key)
        assert.equals("UNDERCUT", core.verdicts[keyString].state)
        assert.equals(99600, core.verdicts[keyString].by)
        assert.equals(3, #notify.dispatched)
        plan = core:planCancel(false)
        assert.equals(1, plan.count)
        assert.equals(178228136, plan.lots[1].auctionID)
        assert.equals(99600, plan.lots[1].by)
    end)

    it("a kept per-listing tie ends once the tied lot is gone", function()
        core:onAhOpen()
        local opts = { itemID = 10123, itemLevel = 57, itemSuffix = 14327, commodity = false, unit = 299600 }
        owned.records = { ownedRecord(178228136, 1, 0, opts) }
        core:onOwnedUpdated()
        local key = { itemID = 10123, itemLevel = 57, itemSuffix = 14327, battlePetSpeciesID = 0 }
        local keyString = "i:10123:57:14327:0"
        market.itemRowsByItemID = {
            [10123] = {
                { auctionID = 9001, unitPrice = 299600, quantity = 2, ownersCount = 2, isOwn = false },
                { auctionID = 9002, unitPrice = 299600, quantity = 1, ownersCount = 1, isOwn = true },
            },
        }
        core:onItemRows(key)
        assert.equals("TIED", core.verdicts[keyString].state)
        -- cancel/repost at the same price: a new lot id, nothing tied anymore
        owned.records = { ownedRecord(178228999, 1, 0, opts) }
        core:onOwnedUpdated()
        market.itemRowsByItemID = {
            [10123] = {
                { auctionID = 9002, unitPrice = 299600, quantity = 3, ownersCount = 3, isOwn = true },
            },
        }
        core:onItemRows(key)
        assert.equals("FIRST", core.verdicts[keyString].state)
        assert.equals(0, core:planCancel(false).count)
    end)

    it("pause freezes monitoring; resume re-baselines silently", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        -- establish a tie so verdicts and stamps hold live state
        market.rowsByItem = { [13935] = { makeRow(954, 3), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals(1, #notify.dispatched)
        -- PAUSE: user cancels/reposts; owned diffs, market answers and
        -- events all arrive - everything stays silent, verdicts untouched
        core:pause()
        clock.t = clock.t + 5
        owned.records = { ownedRecord(178364562, 40, 0) }
        core:onOwnedUpdated()
        market.rowsByItem = { [13935] = { makeRow(900, 10), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        core:onCommodityReceived()
        assert.equals(1, #notify.dispatched)
        assert.equals("TIED", core.verdicts["i:13935:0:0:0"].state)
        -- RESUME: re-baseline query fired, verdicts and stamps cleared
        local refreshes = owned.refreshes
        core:resume()
        assert.is_true(owned.refreshes > refreshes)
        assert.is_nil(core.verdicts["i:13935:0:0:0"])
        -- the post-churn owned snapshot lands on a FRESH baseline: silent
        clock.t = clock.t + 1
        core:onOwnedUpdated()
        assert.equals(1, #notify.dispatched)
        -- a fresh tie 36s after the original alert (tied cooldown is 120s
        -- now) still alerts: the resume cleared the market stamps
        market.rowsByItem = { [13935] = { makeRow(954, 5), makeRow(954, 40, 40) } }
        core:onCommodityRows(13935)
        assert.equals(2, #notify.dispatched)
        assert.equals("tied", notify.dispatched[2].kind)
    end)

    it("resume while running is a no-op", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        market.rowsByItem = { [13935] = { makeRow(954, 3), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals(1, #notify.dispatched)
        local refreshes = owned.refreshes
        core:resume()
        assert.equals(refreshes, owned.refreshes)
        assert.equals("TIED", core.verdicts["i:13935:0:0:0"].state)
        -- worsening inside the tied cooldown stays gated (stamps preserved)
        clock.t = clock.t + 30
        market.rowsByItem = { [13935] = { makeRow(954, 61), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        assert.equals(1, #notify.dispatched)
    end)

    it("status exposes the not-first set for the summary painter", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        -- tied item + first item: only the tied key lands in notFirst
        market.rowsByItem = { [13935] = { makeRow(954, 3), makeRow(954, 60, 60) } }
        core:onCommodityRows(13935)
        owned.records = {
            ownedRecord(178364562, 60, 0),
            ownedRecord(178364563, 20, 0, { itemID = 13932, itemLevel = 45 }),
        }
        core:onOwnedUpdated()
        market.rowsByItem[13932] = { makeRow(954, 20, 20), makeRow(955, 100) }
        core:onCommodityRows(13932)
        local s = core:status()
        assert.is_true(s.notFirst["i:13935:0:0:0"])
        assert.is_nil(s.notFirst["i:13932:0:0:0"])
        -- recovery drops the key from the set
        market.rowsByItem[13935] = { makeRow(954, 60, 60) }
        core:onCommodityRows(13935)
        assert.is_nil(core:status().notFirst["i:13935:0:0:0"])
    end)

    it("auto refreshes held item keys and click-seeds cold ones", function()
        core:onAhOpen()
        owned.records = {
            ownedRecord(178228136, 1, 0, { itemID = 10123, itemLevel = 57, itemSuffix = 14327, commodity = false }),
        }
        core:onOwnedUpdated()
        -- the AH-open owned query went out this instant; the timer's first
        -- beat lands seconds later in game - model that
        clock.t = clock.t + 1
        -- held key (e.g. results cached this session): silent script refresh
        core:beatItems()
        assert.equals(10123, market.refreshed)
        assert.equals("ok", core.itemProbe.state)
        -- cold key (post-reload cache wipe): one seeding click while the
        -- Auctions tab is visible
        market.hasItemResults = function()
            return false
        end
        ---@diagnostic disable-next-line: duplicate-set-field
        market.supportsItemClick = function()
            return true
        end
        market.clicked = nil
        market.clickItemScan = function(self, itemID)
            self.clicked = itemID
        end
        clock.t = clock.t + 1
        core:beatItems()
        assert.equals(10123, market.clicked)
        assert.equals("seed", core.itemProbe.state)
        -- cold key and tab hidden: nothing fires (passive)
        ---@diagnostic disable-next-line: duplicate-set-field
        market.supportsItemClick = function()
            return false
        end
        market.clicked = nil
        core:beatItems()
        assert.is_nil(market.clicked)
    end)

    it("re-verdicts the last queried commodity on RECEIVED (payload-less)", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        clock.t = clock.t + 1
        core:beatCommodities()
        assert.equals(13935, core.lastCommodityQuery.itemID)
        market.rowsByItem = { [13935] = { makeRow(954, 3), makeRow(954, 60, 60) } }
        core:onCommodityReceived()
        assert.equals("TIED", core.verdicts["i:13935:0:0:0"].state)
        local s = core:status()
        assert.equals("TIED", s.verdicts["i:13935:0:0:0"])
        assert.equals("number", type(s.verdictAges["i:13935:0:0:0"]))
        assert.equals(13935, s.lastCommodityQuery.itemID)
    end)

    it("skips channel beats during throttle backoff, resumes after", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        clock.t = clock.t + 1
        core:beatCommodities()
        assert.equals(1, #market.commodityQueries)
        core:onThrottleDrop()
        core:beatCommodities()
        assert.equals(1, #market.commodityQueries)
        -- a short window: the slowed cadence, not the skip, does the pacing
        clock.t = clock.t + 0.5
        core:beatCommodities()
        assert.equals(1, #market.commodityQueries)
        clock.t = clock.t + 0.6
        core:beatCommodities()
        assert.equals(2, #market.commodityQueries)
    end)

    it("ignores item rows for keys it does not own", function()
        core:onAhOpen()
        core:onItemRows({ itemID = 99999, itemLevel = 0, itemSuffix = 0, battlePetSpeciesID = 0 })
        assert.equals(0, #notify.dispatched)
        assert.is_nil(core.verdicts["i:99999:0:0:0"])
    end)

    -- ===== cancel port ========================================================

    -- Owns: lot 1 (13935 TIED, 3 units ahead), lot 2 (13932 UNDERCUT by 1s),
    -- lot 3 (13933 UNDERCUT by 54c). Deepest undercut plans first: 2, 3, 1.
    local function seedCancelPlan()
        core:onAhOpen()
        owned.records = {
            ownedRecord(1, 60, 0),
            ownedRecord(2, 20, 0, { itemID = 13932, itemLevel = 45 }),
            ownedRecord(3, 10, 0, { itemID = 13933 }),
        }
        core:onOwnedUpdated()
        market.rowsByItem = {
            [13935] = { makeRow(954, 3), makeRow(954, 60, 60, 1) },
            [13932] = { makeRow(854, 10), makeRow(954, 20, 20, 2) },
            [13933] = { makeRow(900, 10), makeRow(954, 10, 10, 3) },
        }
        core:onCommodityRows(13935)
        core:onCommodityRows(13932)
        core:onCommodityRows(13933)
        assert.equals(3, core:status().cancel.count)
    end

    it("cancelUndercut issues one batch, marks the lot pending and sends nothing else", function()
        seedCancelPlan()
        local refreshes = owned.refreshes
        local r = core:cancelUndercut()
        assert.equals(1, r.requested)
        assert.equals(2, r.lots[1].auctionID)
        assert.equals("2", table.concat(cancelPort.calls, ","))
        assert.equals(2, r.remaining)
        assert.equals(5, r.cost)
        assert.is_false(r.blocked)
        assert.is_not_nil(core.ownlist.cancelRequested[2])
        -- no owned query rides out beside the cancel: the push pulls it, the
        -- owned beat is the fallback (a burst is what the fork's limiter drops)
        assert.equals(refreshes, owned.refreshes)
        assert.equals(1, core:status().cancel.pending)
        -- the pending lot leaves the plan until the snapshot confirms it
        assert.equals(2, core:status().cancel.count)
        -- canceled lots classify quietly once the snapshot lands
        local before = #notify.dispatched
        owned.records = { ownedRecord(1, 60, 0), ownedRecord(3, 10, 0, { itemID = 13933 }) }
        core:onOwnedUpdated()
        assert.equals(before + 1, #notify.dispatched)
        assert.equals("canceled", notify.dispatched[#notify.dispatched].kind)
        assert.is_false(notify.dispatched[#notify.dispatched].routing.chat)
        assert.is_nil(core.ownlist.cancelRequested[2])
    end)

    it("honors the batch size and holds while a previous cancel awaits confirmation", function()
        seedCancelPlan()
        core.settings.cancelBatch = 2
        local first = core:cancelUndercut()
        assert.equals(2, first.requested)
        assert.equals("2,3", table.concat(cancelPort.calls, ","))
        assert.equals(1, first.remaining)
        -- ONE request in flight: the next click waits for the owned snapshot
        -- (a burst outruns the confirmation channel - observed in game)
        clock.t = clock.t + 0.6
        local held = core:cancelUndercut()
        assert.equals(0, held.requested)
        assert.equals(2, #cancelPort.calls)
        assert.equals("waiting for the house to confirm the last cancel (2 pending, retry in 8s)", held.message)
        -- the house confirms: the snapshot drops the two lots
        owned.records = { ownedRecord(1, 60, 0) }
        core:onOwnedUpdated()
        -- ... and the pacing floor has passed
        clock.t = clock.t + 2
        local second = core:cancelUndercut()
        assert.equals(1, second.requested)
        assert.equals(1, second.lots[1].auctionID)
        assert.equals("2,3,1", table.concat(cancelPort.calls, ","))
        assert.equals(0, second.remaining)
        held = core:cancelUndercut()
        assert.equals(0, held.requested)
        assert.equals(3, #cancelPort.calls)
        owned.records = {}
        core:onOwnedUpdated()
        assert.equals(0, core:status().cancel.count)
        assert.equals(0, core:status().cancel.pending)
    end)

    it("popup mode opens Blizzard's dialog without issuing or marking", function()
        seedCancelPlan()
        core.settings.cancelMode = "popup"
        core.settings.cancelBatch = 3 -- one dialog at a time regardless
        local refreshes = owned.refreshes
        local r = core:cancelUndercut()
        assert.equals(1, r.opened)
        assert.equals(0, r.requested)
        assert.equals(2, r.remaining)
        assert.equals("2", table.concat(cancelPort.popups, ","))
        assert.equals(0, #cancelPort.calls)
        -- nothing issued yet: the lot stays plannable until Accept
        assert.is_nil(core.ownlist.cancelRequested[2])
        assert.equals(3, core:status().cancel.count)
        assert.equals(refreshes, owned.refreshes)
    end)

    it("auto mode opens the dialog and clicks Accept in the same call", function()
        seedCancelPlan()
        core.settings.cancelMode = "auto"
        local refreshes = owned.refreshes
        local r = core:cancelUndercut()
        assert.equals(1, r.requested)
        assert.equals(0, r.opened)
        assert.equals("2", table.concat(cancelPort.popupAccepts, ","))
        assert.equals(0, #cancelPort.calls)
        assert.is_not_nil(core.ownlist.cancelRequested[2])
        assert.equals(refreshes, owned.refreshes)
        cancelPort.refuse = true
        cancelPort.refuseMessage = "ADDON_ACTION_BLOCKED"
        core.ownlist.cancelRequested[2] = nil
        clock.t = clock.t + 2
        r = core:cancelUndercut()
        assert.is_true(r.blocked)
        assert.equals("ADDON_ACTION_BLOCKED", r.message)
    end)

    it("probe modes route through the chosen path", function()
        seedCancelPlan()
        local r = core:cancelProbe(nil, "popup")
        assert.equals(2, r.auctionID)
        assert.equals("popup", r.mode)
        assert.equals("2", table.concat(cancelPort.popups, ","))
        assert.is_nil(core.ownlist.cancelRequested[2])
        r = core:cancelProbe(5, "auto")
        assert.equals(5, r.auctionID)
        assert.equals("auto", r.mode)
        assert.equals("5", table.concat(cancelPort.popupAccepts, ","))
        assert.is_not_nil(core.ownlist.cancelRequested[5])
        r = core:cancelProbe(nil, "bogus")
        assert.equals("direct", r.mode)
        assert.equals("2", table.concat(cancelPort.calls, ","))
    end)

    it("throttle drops are counted, slow the beats and decay after a clean window", function()
        core:onAhOpen()
        local cadence = core:cadence()
        assert.equals(3, cadence.owned)
        assert.equals(2, cadence.commodity)
        core:onThrottleDrop()
        local s = core:status()
        assert.equals(1, s.throttle.drops)
        assert.equals(1, s.throttle.recent)
        assert.equals(0, s.throttle.age)
        assert.equals(2, s.throttle.slowdown)
        cadence = core:cadence()
        assert.equals(6, cadence.owned)
        assert.equals(4, cadence.commodity)
        assert.equals(10, cadence.item)
        -- the operational notice rides the bus, chat-routed, cooldown-gated
        assert.equals(1, #notify.dispatched)
        assert.equals("throttle", notify.dispatched[1].kind)
        assert.equals("info", notify.dispatched[1].severity)
        assert.is_true(notify.dispatched[1].routing.chat)
        assert.is_false(notify.dispatched[1].routing.sound)
        clock.t = clock.t + 4
        core:onThrottleDrop()
        s = core:status()
        assert.equals(2, s.throttle.drops)
        assert.equals(2, s.throttle.recent)
        assert.equals(0, s.throttle.age)
        assert.equals(4, s.throttle.slowdown)
        -- second drop inside the 30s cooldown: counted, not re-announced
        assert.equals(1, #notify.dispatched)
        -- cap
        core:onThrottleDrop()
        core:onThrottleDrop()
        core:onThrottleDrop()
        assert.equals(8, core:status().throttle.slowdown)
        assert.equals(8, core:status().throttle.slowdownMax)
        -- clean window: halves back, 20s at a time (owned beat 3s x factor)
        clock.t = clock.t + 20
        assert.equals(12, core:cadence().owned)
        assert.equals(12, core:cadence().owned)
        clock.t = clock.t + 20
        assert.equals(6, core:cadence().owned)
        clock.t = clock.t + 20
        assert.equals(3, core:cadence().owned)
        assert.equals(1, core:status().throttle.slowdown)
        -- the display window forgets old drops
        clock.t = clock.t + 61
        assert.equals(0, core:status().throttle.recent)
        assert.equals(5, core:status().throttle.drops)
        assert.equals("direct", core:status().cancelMode)
    end)

    it("slowdownMax 1: a drop costs only the post-drop window, the cadences never grow", function()
        core.settings.slowdownMax = 1
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        clock.t = clock.t + 1
        core:onThrottleDrop()
        local s = core:status()
        assert.equals(1, s.throttle.slowdown)
        assert.equals(1, s.throttle.slowdownMax)
        assert.equals(2, core:cadence().commodity)
        assert.equals(3, core:cadence().owned)
        assert.equals(
            "[Auction House] throttled VUT - 1 drop(s) in the last minute, slowdown off",
            notify.dispatched[1].text
        )
        -- the window still holds the beat and says when to retry; then the
        -- beat goes out at the normal cadence
        local sent, retryAfter = core:beatCommodities()
        assert.is_false(sent)
        assert.equals(1, retryAfter)
        clock.t = clock.t + 1
        assert.is_true(core:beatCommodities())
        -- the cap is live: raising it lets the next drop slow the beats,
        -- lowering it clamps a slowdown already in effect
        core.settings.slowdownMax = 8
        core:onThrottleDrop()
        assert.equals(2, core:status().throttle.slowdown)
        core.settings.slowdownMax = 1
        assert.equals(2, core:cadence().commodity)
    end)

    it("one owned channel: events coalesce into the beat, a cancel run starves the push", function()
        core:onAhOpen()
        local sent = owned.refreshes
        -- inside the owned interval an event adds nothing: the beat carries it
        core:onExpiredHint(3)
        assert.equals(sent, owned.refreshes)
        clock.t = clock.t + 2
        -- outside a run an event sends at once (through the gate)
        core:onCommodityPurchased(13935, 5)
        assert.equals(sent + 1, owned.refreshes)
        -- a cancel run: the push, hints and purchases all wait, the beat lands
        -- the truth - a 1 s run used to push ~120-140 sends/min
        seedCancelPlan()
        clock.t = clock.t + 2
        sent = owned.refreshes
        assert.equals(1, core:cancelUndercut().requested)
        assert.equals(sent, owned.refreshes)
        clock.t = clock.t + 0.6
        core:onCanceledHint()
        core:onExpiredHint(3)
        core:onCommodityPurchased(13935, 5)
        assert.equals(sent, owned.refreshes)
        clock.t = clock.t + 2.4
        assert.is_true(core:beatOwned())
        assert.equals(sent + 1, owned.refreshes)
        -- no run anymore: the push pulls a snapshot again
        clock.t = clock.t + 2
        core:onCanceledHint()
        assert.equals(sent + 2, owned.refreshes)
    end)

    it("throttle backoff pauses the item beat too", function()
        core:onAhOpen()
        owned.records = {
            ownedRecord(178228136, 1, 0, { itemID = 10123, itemLevel = 57, itemSuffix = 14327, commodity = false }),
        }
        core:onOwnedUpdated()
        clock.t = clock.t + 1
        core:beatItems()
        assert.equals(10123, market.refreshed)
        market.refreshed = nil
        core:onThrottleDrop()
        core:beatItems()
        assert.is_nil(market.refreshed)
        clock.t = clock.t + 1
        core:beatItems()
        assert.equals(10123, market.refreshed)
    end)

    it("sends never pair up: a beat inside the gap is held and says when to return", function()
        core:onAhOpen()
        owned.records = {
            ownedRecord(178364562, 60, 0),
            ownedRecord(178228136, 1, 0, { itemID = 10123, itemLevel = 57, itemSuffix = 14327, commodity = false }),
        }
        core:onOwnedUpdated()
        -- the AH-open owned query went out this instant: nothing follows
        -- inside the gap, and a held beat reports the delay
        local sent, retryAfter = core:beatCommodities()
        assert.is_false(sent)
        assert.equals(0.5, retryAfter)
        assert.equals(0, #market.commodityQueries)
        sent, retryAfter = core:beatItems()
        assert.is_false(sent)
        assert.equals(0.5, retryAfter)
        clock.t = clock.t + 0.5
        assert.is_true(core:beatCommodities())
        assert.equals(1, #market.commodityQueries)
        -- the item beat now sits inside the commodity send's gap
        sent, retryAfter = core:beatItems()
        assert.is_false(sent)
        assert.equals(0.5, retryAfter)
        clock.t = clock.t + 0.5
        assert.is_true(core:beatItems())
        assert.equals(10123, market.refreshed)
    end)

    it("yield order: the item rotation waits behind a held commodity beat", function()
        core:onAhOpen()
        owned.records = {
            ownedRecord(178364562, 60, 0),
            ownedRecord(178228136, 1, 0, { itemID = 10123, itemLevel = 57, itemSuffix = 14327, commodity = false }),
        }
        core:onOwnedUpdated()
        assert.is_false((core:beatCommodities()))
        assert.is_false((core:beatItems()))
        clock.t = clock.t + 0.5
        -- the item beat asks first, but the commodity beat is waiting: yield
        assert.is_false((core:beatItems()))
        assert.is_nil(market.refreshed)
        assert.is_true((core:beatCommodities()))
        assert.equals(1, #market.commodityQueries)
        -- then its own turn, behind the commodity send's gap
        assert.is_false((core:beatItems()))
        clock.t = clock.t + 0.5
        assert.is_true((core:beatItems()))
        assert.equals(10123, market.refreshed)
    end)

    it("the budget waits, never drops: a beat over the cap goes out when a slot frees", function()
        core:onAhOpen()
        owned.records = { ownedRecord(178364562, 60, 0) }
        core:onOwnedUpdated()
        -- a busy minute: the open query plus 79 more sends inside the window
        for _ = 1, 79 do
            core.pacer:record("cancel", clock.t)
        end
        assert.equals(80, core:status().throttle.sent)
        clock.t = clock.t + 1
        local sent, retryAfter = core:beatCommodities()
        assert.is_false(sent)
        assert.equals(59, retryAfter)
        assert.equals(0, #market.commodityQueries)
        -- the timer keeps re-checking at the cadence; once the window slides
        -- the same beat goes out
        clock.t = clock.t + 60
        assert.is_true(core:beatCommodities())
        assert.equals(1, #market.commodityQueries)
    end)

    it("beats give a just-issued cancel room; the owned beat retries instead of skipping a cycle", function()
        seedCancelPlan()
        clock.t = clock.t + 2
        assert.equals(1, core:cancelUndercut().requested)
        local sent, retryAfter = core:beatOwned()
        assert.is_false(sent)
        assert.equals(0.5, retryAfter)
        assert.equals(1, owned.refreshes)
        clock.t = clock.t + 0.5
        assert.is_true(core:beatOwned())
        assert.equals(2, owned.refreshes)
    end)

    it("skips stale verdicts while running, honors them while paused", function()
        seedCancelPlan()
        clock.t = clock.t + 100
        local r = core:cancelUndercut()
        assert.equals(0, r.requested)
        assert.equals(0, #cancelPort.calls)
        assert.equals(3, #r.plan.stale)
        assert.equals(0, r.plan.count)
        core:pause()
        r = core:cancelUndercut()
        assert.equals(1, r.requested)
        assert.equals(1, #cancelPort.calls)
    end)

    it("refuses while the auction house is closed or without a port", function()
        seedCancelPlan()
        core.sessionOpen = false
        local r = core:cancelUndercut()
        assert.equals(0, r.requested)
        assert.equals("auction house closed", r.message)
        assert.equals(0, #cancelPort.calls)
        core.sessionOpen = true
        core.cancelPort = nil
        r = core:cancelUndercut()
        assert.equals("cancel port not wired", r.message)
    end)

    it("a refused cancel flags blocked and stops the batch; success clears it", function()
        seedCancelPlan()
        core.settings.cancelBatch = 3
        cancelPort.refuse = true
        cancelPort.refuseMessage = "ADDON_ACTION_BLOCKED"
        local r = core:cancelUndercut()
        assert.is_true(r.blocked)
        assert.equals(0, r.requested)
        assert.equals(1, #cancelPort.calls)
        assert.equals("ADDON_ACTION_BLOCKED", core:status().cancel.blocked)
        -- refused lots are not pending: the next click tries them again
        assert.equals(3, core:status().cancel.count)
        cancelPort.refuse = false
        r = core:cancelUndercut()
        assert.equals(3, r.requested)
        assert.is_nil(core.cancelBlocked)
        assert.is_nil(core:status().cancel.blocked)
    end)

    it("skips lots the client says it cannot cancel", function()
        seedCancelPlan()
        core.settings.cancelBatch = 3
        cancelPort.noCancel[2] = true
        local r = core:cancelUndercut()
        assert.equals(2, r.requested)
        assert.equals("3,1", table.concat(cancelPort.calls, ","))
        assert.equals(1, r.notCancelable)
        assert.equals(0, r.remaining)
    end)

    it("an unconfirmed request flags blocked after the grace window and frees the lot", function()
        seedCancelPlan()
        local before = #notify.dispatched
        core:cancelUndercut()
        clock.t = clock.t + 3
        core:onOwnedUpdated()
        assert.is_nil(core.cancelBlocked)
        assert.equals(2, core:status().cancel.count)
        clock.t = clock.t + 6
        core:onOwnedUpdated()
        assert.is_not_nil(core.cancelBlocked)
        assert.is_not_nil(core:status().cancel.blocked)
        -- pending mark dropped: the lot is plannable again, nothing alerted
        assert.is_nil(core.ownlist.cancelRequested[2])
        assert.equals(3, core:status().cancel.count)
        assert.equals(before, #notify.dispatched)
    end)

    it("the grace frees an unconfirmed request with NO owned snapshot; the click re-issues it", function()
        seedCancelPlan()
        assert.equals(1, core:cancelUndercut().requested)
        -- the owned channel is starved (throttle slowdown/drops) or paused:
        -- no snapshot lands, so onOwnedUpdated never gets to run the grace
        clock.t = clock.t + 8
        local r = core:cancelUndercut()
        assert.equals(1, r.requested)
        assert.equals(2, r.lots[1].auctionID)
        assert.equals("2,2", table.concat(cancelPort.calls, ","))
        assert.is_true(r.retried)
        assert.is_nil(core:status().cancel.blocked)
        local echo = require("VersaUndercutTracker.domain.cancel").echo(r, function()
            return "Item"
        end)
        assert.is_not_nil(echo[1]:find("(retried: the house did not confirm the last request)", 1, true))
    end)

    it("the button sees the aged-out request too (1 Hz status, no snapshot)", function()
        seedCancelPlan()
        core:cancelUndercut()
        clock.t = clock.t + 7.5
        assert.equals(1, core:status().cancel.pending)
        assert.is_nil(core:status().cancel.blocked)
        clock.t = clock.t + 0.5
        local cancel = core:status().cancel
        assert.equals(0, cancel.pending)
        assert.equals(3, cancel.count)
        assert.equals("no cancel confirmation 8s after the request", cancel.blocked)
    end)

    it("a throttle drop shortens the grace with no owned snapshot either", function()
        seedCancelPlan()
        core:cancelUndercut()
        core:onThrottleDrop()
        clock.t = clock.t + 3
        local r = core:cancelUndercut()
        assert.equals(1, r.requested)
        assert.equals(2, r.lots[1].auctionID)
        assert.is_true(r.retried)
        assert.equals("2,2", table.concat(cancelPort.calls, ","))
    end)

    it("the drop flag dies with the request it was attributed to", function()
        seedCancelPlan()
        core:cancelUndercut()
        core:onThrottleDrop()
        assert.is_true(core.dropSeenSinceCancel)
        clock.t = clock.t + 3
        core:status()
        assert.is_false(core.dropSeenSinceCancel)
    end)

    it("held beats resume once the grace passes, without a snapshot", function()
        seedCancelPlan()
        core:cancelUndercut()
        local queries = #market.commodityQueries
        core:beatCommodities()
        assert.equals(queries, #market.commodityQueries)
        clock.t = clock.t + 8
        core:beatCommodities()
        assert.equals(queries + 1, #market.commodityQueries)
    end)

    it("the push confirms the pending lot while paused; no owned query rides out", function()
        seedCancelPlan()
        core:pause()
        assert.equals(1, core:cancelUndercut().requested)
        local refreshes = owned.refreshes
        core:onCanceledHint()
        assert.is_nil(core.ownlist.cancelRequested[2])
        assert.is_not_nil(core.ownlist.cancelConfirmed[2])
        assert.equals(0, core:status().cancel.pending)
        assert.equals(refreshes, owned.refreshes)
        clock.t = clock.t + 2
        local r = core:cancelUndercut()
        assert.equals(1, r.requested)
        assert.equals(3, r.lots[1].auctionID)
        assert.is_nil(r.retried)
        assert.equals(refreshes, owned.refreshes)
    end)

    it("paused with no push: the hold counts down and the grace frees the lot on the next click", function()
        seedCancelPlan()
        core:pause()
        assert.equals(1, core:cancelUndercut().requested)
        clock.t = clock.t + 7
        local held = core:cancelUndercut()
        assert.equals("waiting for the house to confirm the last cancel (1 pending, retry in 1s)", held.message)
        assert.equals(1, #cancelPort.calls)
        clock.t = clock.t + 1
        local r = core:cancelUndercut()
        assert.equals(1, r.requested)
        assert.equals(2, r.lots[1].auctionID)
        assert.is_true(r.retried)
        assert.equals("2,2", table.concat(cancelPort.calls, ","))
    end)

    it("cancelProbe issues one raw cancel for the given or first planned lot", function()
        seedCancelPlan()
        local r = core:cancelProbe(nil)
        assert.equals(2, r.auctionID)
        assert.is_true(r.ok)
        assert.is_nil(r.message)
        assert.is_not_nil(core.ownlist.cancelRequested[2])
        r = core:cancelProbe(123)
        assert.equals(123, r.auctionID)
        assert.equals("2,123", table.concat(cancelPort.calls, ","))
        assert.equals(2, r.planned)
        cancelPort.refuse = true
        cancelPort.refuseMessage = "nope"
        r = core:cancelProbe(123)
        assert.is_false(r.ok)
        assert.equals("nope", r.message)
    end)

    it("cancelProbe without a plan reports nothing to probe", function()
        core:onAhOpen()
        local r = core:cancelProbe(nil)
        assert.is_nil(r.auctionID)
        assert.equals(0, #cancelPort.calls)
        assert.equals("no lot to probe (nothing planned)", r.message)
    end)

    it("AUCTION_CANCELED confirms the pending lot; the floor still paces the next cancel", function()
        seedCancelPlan()
        core:cancelUndercut()
        assert.equals(1, core:status().cancel.pending)
        -- the house's push (payload-less on this fork) confirms that lot
        core:onCanceledHint()
        assert.is_nil(core.ownlist.cancelRequested[2])
        assert.is_not_nil(core.ownlist.cancelConfirmed[2])
        assert.equals(0, core:status().cancel.pending)
        assert.equals(2, core:status().cancel.count)
        clock.t = clock.t + 0.6
        local r = core:cancelUndercut()
        assert.equals(0, r.requested)
        -- the pacing floor (1s) outlives the confirmation; its echo is not the
        -- throttle's - no drop happened
        assert.equals("wait 1s between cancels", r.message)
        assert.is_nil(r.silent)
        -- a repeat inside the echo window carries the reason but stays silent
        r = core:cancelUndercut()
        assert.equals("wait 1s between cancels", r.message)
        assert.is_true(r.silent)
        assert.equals(0, #require("VersaUndercutTracker.domain.cancel").echo(r, function()
            return "x"
        end))
        -- past the 1s floor (0.6 + 0.5): the next lot goes out
        clock.t = clock.t + 0.5
        r = core:cancelUndercut()
        assert.equals(1, r.requested)
        assert.equals(3, r.lots[1].auctionID)
        core:onCanceledHint()
        -- the owned snapshot lands long after the cancel window: both
        -- closures still classify as quiet cancels, never as sales
        local before = #notify.dispatched
        clock.t = clock.t + 20
        owned.records = { ownedRecord(1, 60, 0) }
        core:onOwnedUpdated()
        local canceled = 0
        for i = before + 1, #notify.dispatched do
            assert.equals("canceled", notify.dispatched[i].kind)
            canceled = canceled + 1
        end
        assert.equals(2, canceled)
        -- lot 1 (tied) is still listed and planned
        assert.equals(1, core:status().cancel.count)
        assert.equals(0, core:status().cancel.pending)
    end)

    it("a throttle drop while a cancel is pending shortens the confirmation window", function()
        seedCancelPlan()
        core:cancelUndercut()
        core:onThrottleDrop()
        clock.t = clock.t + 3
        core:onOwnedUpdated()
        assert.equals("cancel dropped by the house throttle - click again", core:status().cancel.blocked)
        assert.is_nil(core.ownlist.cancelRequested[2])
        assert.equals(3, core:status().cancel.count)
    end)

    it("nothing is issued inside the throttle window; beats hold while a cancel is in flight", function()
        seedCancelPlan()
        core:onThrottleDrop()
        local r = core:cancelUndercut()
        assert.equals(0, r.requested)
        assert.equals("auction house is throttling - try in 1s", r.message)
        assert.equals(0, #cancelPort.calls)
        -- VUT's own traffic is counted next to the drops (the AH-open refresh)
        assert.equals(1, core:status().throttle.recent)
        assert.equals(1, core:status().throttle.sent)
        clock.t = clock.t + 1
        r = core:cancelUndercut()
        assert.equals(1, r.requested)
        -- the cancel alone: no owned query beside it
        assert.equals(2, core:status().throttle.sent)
        local queries = #market.commodityQueries
        core:beatCommodities()
        assert.equals(queries, #market.commodityQueries)
        -- past the post-issue quiet window but still unconfirmed: still held
        clock.t = clock.t + 2.1
        core:beatCommodities()
        assert.equals(queries, #market.commodityQueries)
        assert.equals(2, core:status().throttle.sent)
        -- the push confirms without an owned query (inside the cancel run the
        -- beat carries the truth) and the beats resume
        core:onCanceledHint()
        assert.equals(2, core:status().throttle.sent)
        core:beatCommodities()
        assert.equals(queries + 1, #market.commodityQueries)
        assert.equals(3, core:status().throttle.sent)
    end)

    it("a click inside the debounce window after an issue is ignored without an echo", function()
        seedCancelPlan()
        assert.equals(1, core:cancelUndercut().requested)
        clock.t = clock.t + 0.3
        local spam = core:cancelUndercut()
        assert.equals(0, spam.requested)
        assert.is_true(spam.silent)
        assert.is_nil(spam.message)
        assert.equals(1, #cancelPort.calls)
        -- past the window the pending hold speaks - once per echo window
        clock.t = clock.t + 0.3
        local held = core:cancelUndercut()
        assert.equals("waiting for the house to confirm the last cancel (1 pending, retry in 8s)", held.message)
        assert.is_nil(held.silent)
        held = core:cancelUndercut()
        assert.equals("waiting for the house to confirm the last cancel (1 pending, retry in 8s)", held.message)
        assert.is_true(held.silent)
        clock.t = clock.t + 2
        held = core:cancelUndercut()
        assert.is_nil(held.silent)
        -- no drop happened: the hold never claims the house is throttling
        assert.is_nil(core.lastThrottleAt)
    end)

    it("a throttle drop while pending is named in the hold", function()
        seedCancelPlan()
        core:cancelUndercut()
        core:onThrottleDrop()
        clock.t = clock.t + 0.6
        local held = core:cancelUndercut()
        assert.equals(
            "waiting for the house to confirm the last cancel (1 pending, throttle drop seen, retry in 3s)",
            held.message
        )
        assert.equals(1, core:status().cancel.pending)
    end)

    it("a pending id the own list never held neither holds nor blocks", function()
        seedCancelPlan()
        -- Blizzard's own cancel path: the post-hook argument is not an owned id
        core:markCancelRequested(999999)
        assert.equals(0, core:status().cancel.pending)
        clock.t = clock.t + 1
        core:beatCommodities()
        assert.equals(1, #market.commodityQueries)
        assert.equals(3, core:status().cancel.count)
        -- swept silently once past the grace; never flagged as a dropped cancel
        clock.t = clock.t + 9
        core:onOwnedUpdated()
        assert.is_nil(core.ownlist.cancelRequested[999999])
        assert.is_nil(core.cancelBlocked)
    end)

    it("a lot behind under a FIRST key is red and planned; the first lot stays", function()
        core:onAhOpen()
        owned.records = { ownedRecord(1, 40, 0), ownedRecord(2, 40, 0) }
        core:onOwnedUpdated()
        -- lot 1 tops the min tier; a foreign 954 row sits above lot 2
        market.rowsByItem = { [13935] = { makeRow(954, 40, 40, 1), makeRow(954, 20), makeRow(954, 40, 40, 2) } }
        core:onCommodityRows(13935)
        -- the key verdict still reads first (it follows the best own row)...
        assert.equals("FIRST", core:status().verdicts["i:13935:0:0:0"])
        -- ...but lot 2 is behind: red on both key forms, and planned alone
        local s = core:status()
        assert.is_true(s.notFirst["i:13935:0:0:0"])
        assert.is_true(s.notFirst["i:13935:55:0:0"])
        assert.equals("FIRST", s.lots[1].state)
        assert.equals("TIED", s.lots[2].state)
        assert.equals(20, s.lots[2].unitsAhead)
        assert.equals(1, s.cancel.count)
        local r = core:cancelUndercut()
        assert.equals(1, r.requested)
        assert.equals(2, r.lots[1].auctionID)
        assert.equals("2", table.concat(cancelPort.calls, ","))
    end)

    it("positions follow the latest answer per key and drop with the owned list", function()
        core:onAhOpen()
        owned.records = { ownedRecord(1, 60, 0), ownedRecord(2, 60, 0) }
        core:onOwnedUpdated()
        market.rowsByItem = {
            [13935] = { makeRow(954, 3), makeRow(954, 60, 60, 1), makeRow(954, 60, 60, 2) },
        }
        core:onCommodityRows(13935)
        assert.equals("TIED", core.lotPositions[1].state)
        assert.equals("TIED", core.lotPositions[2].state)
        assert.equals(0, core:status().cancel.unknown)
        -- before any answer a lot has no position at all
        owned.records = { ownedRecord(1, 60, 0), ownedRecord(2, 60, 0), ownedRecord(3, 20, 0, { itemID = 13932 }) }
        core:onOwnedUpdated()
        assert.equals(1, core:status().cancel.unknown)
        assert.equals("UNKNOWN", core:status().lots[3].state)
        market.rowsByItem[13932] = { makeRow(854, 10), makeRow(954, 20, 20, 3) }
        core:onCommodityRows(13932)
        assert.equals(0, core:status().cancel.unknown)
        -- the next 13935 answer no longer lists lot 2: its position goes with it
        market.rowsByItem[13935] = { makeRow(954, 3), makeRow(954, 60, 60, 1) }
        core:onCommodityRows(13935)
        assert.is_nil(core.lotPositions[2])
        assert.equals("UNKNOWN", core:status().lots[2].state)
        -- the owned list catches up while the key stays live: lot 1 keeps its position
        owned.records = { ownedRecord(1, 60, 0), ownedRecord(3, 20, 0, { itemID = 13932 }) }
        core:onOwnedUpdated()
        assert.is_not_nil(core.lotPositions[1])
        assert.equals(2, #core:status().lots)
        -- the whole key goes: its positions go with it
        owned.records = { ownedRecord(3, 20, 0, { itemID = 13932 }) }
        core:onOwnedUpdated()
        assert.is_nil(core.lotPositions[1])
        assert.equals("UNDERCUT", core.lotPositions[3].state)
        -- resume re-baselines: no stale positions
        core:pause()
        core:resume()
        assert.is_nil(next(core.lotPositions))
    end)
end)
