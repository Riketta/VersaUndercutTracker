-- Wire facts pinned here (verified in game, 2026-11):
--   * commodity rows arrive in MATCH order: unitPrice ASC, NEWEST first
--     within a tier ("last placed sells first" - the delivered order IS the
--     buy order, no reversal);
--   * rows can merge several owners; own units ride inside via ownUnits;
--   * item rows are single-unit listings priced by buyoutAmount (never
--     divided; a row's quantity counts the same-price listings merged into
--     it - the grouped shape the client caches from separateOwnerItems=false);
--   * item display order = delivered row order, and buyers buy top-down, so
--     the position inside the cheapest tier is the delivered index; a merged
--     own row proves no order (FIRST with grouped = true) - only per-listing
--     rows prove a tie.

local Queue = require("VersaUndercutTracker.domain.queue")

local function row(unitPrice, quantity, ownUnits)
    return {
        auctionID = math.floor(unitPrice * 1000 + quantity),
        unitPrice = unitPrice,
        quantity = quantity,
        ownUnits = ownUnits or 0,
        isOwn = (ownUnits or 0) > 0,
        ownersCount = 1,
    }
end

describe("domain queue", function()
    it("GONE on empty rows or when no own row is present", function()
        assert.equals("GONE", Queue.commodity({}).state)
        local verdict = Queue.commodity({ row(954, 3), row(955, 462) })
        assert.equals("GONE", verdict.state)
        assert.equals(954, verdict.cheapest)
    end)

    it("FIRST when the first row already contains own units (merged row)", function()
        -- The real 13935 dump shape: one merged 954 row, 615 units, 60 ours.
        local verdict = Queue.commodity({ row(954, 615, 60), row(955, 462), row(2899, 10) })
        assert.equals("FIRST", verdict.state)
        assert.equals(954, verdict.ownMin)
        assert.equals(615, verdict.tierUnits)
    end)

    it("TIED with unitsAhead when newer sellers share the price", function()
        -- Delivered order: newest 954 row first (match order), ours behind.
        local verdict = Queue.commodity({ row(954, 3), row(954, 60, 60), row(955, 462) })
        assert.equals("TIED", verdict.state)
        assert.equals(3, verdict.unitsAhead)
        assert.equals(63, verdict.tierUnits)
    end)

    it("UNDERCUT when a cheaper competitor tier exists", function()
        local verdict = Queue.commodity({ row(950, 100), row(954, 60, 60) })
        assert.equals("UNDERCUT", verdict.state)
        assert.equals(954, verdict.ownMin)
        assert.equals(950, verdict.cheapest)
        assert.equals(4, verdict.by)
    end)

    it("item verdicts: first / tied / undercut from single-unit listings", function()
        local function irow(unit, own, qty, owners)
            return {
                auctionID = unit,
                unitPrice = unit,
                quantity = qty or 1,
                ownersCount = owners or 1,
                isOwn = own == true,
            }
        end
        assert.equals("FIRST", Queue.item({ irow(17700, true), irow(18000) }).state)
        -- own listing at the TOP of the tied tier: first in display order
        assert.equals("FIRST", Queue.item({ irow(17700, true), irow(17700) }).state)
        -- foreign ties displayed ABOVE own: own is behind them
        local tied = Queue.item({ irow(17700), irow(17700, true) })
        assert.equals("TIED", tied.state)
        assert.equals(1, tied.tiedCount)
        assert.equals(1, tied.rowsAhead)
        assert.equals(1, tied.unitsAhead)
        assert.is_nil(tied.grouped)
        -- merged row ahead: several same-price listings in one row, all sell first
        local stacked = Queue.item({ irow(17700, false, 20), irow(17700, true) })
        assert.equals("TIED", stacked.state)
        assert.equals(20, stacked.rowsAhead)
        assert.equals(20, stacked.unitsAhead)
        local under = Queue.item({ irow(15000), irow(17700, true) })
        assert.equals("UNDERCUT", under.state)
        assert.equals(2700, under.by)
        assert.equals(1, under.cheaperCount)
        assert.equals("GONE", Queue.item({}).state)
    end)

    it("item verdicts: grouped rows price listings, never stacks; shared rows prove no tie", function()
        local function irow(unit, own, qty, owners)
            return {
                auctionID = unit + (own and 1 or 0),
                unitPrice = unit,
                quantity = qty or 1,
                ownersCount = owners or 1,
                isOwn = own == true,
            }
        end
        -- 2026-12 Shifting Cloak dump: the own 29g 98s listing merged into a
        -- 3-seller row, a 7-listing 29g 99s row below. The old stack division
        -- read 29.98g/3 and 29.99g/7 and cried UNDERCUT by 5g 70s 90c.
        local cloak = Queue.item({ irow(299800, true, 3, 3), irow(299900, false, 7, 4) })
        assert.equals("FIRST", cloak.state)
        assert.equals(299800, cloak.ownMin)
        assert.equals(299800, cloak.cheapest)
        assert.equals(2, cloak.tiedCount)
        -- ...but the co-tenants' order is unknowable: not a proven first
        assert.is_true(cloak.grouped)
        -- the per-listing shape of the same market (the Auctions tab's own
        -- query: "You" separate, the foreign listings merged below) IS proof
        local listing = Queue.item({ irow(299800, true, 1, 1), irow(299800, false, 2, 2), irow(299900, false, 7, 4) })
        assert.equals("FIRST", listing.state)
        assert.is_false(listing.grouped)
        -- the seller's own lots alone (one owner) merge too: a proven first
        local alone = Queue.item({ irow(299800, true, 2, 1) })
        assert.equals("FIRST", alone.state)
        assert.is_false(alone.grouped)
        -- cheaper listings count listings, not rows
        local deep = Queue.item({ irow(29000, false, 5), irow(299800, true) })
        assert.equals("UNDERCUT", deep.state)
        assert.equals(5, deep.cheaperCount)
        assert.equals(299800 - 29000, deep.by)
    end)

    it("lot positions: each own row verdicts from the foreign rows above it", function()
        -- The real 13935 dump shape (separateOwnerItems=true), ids shortened.
        local rows = {
            { auctionID = 11, unitPrice = 714, quantity = 20, ownUnits = 0, isOwn = false },
            { auctionID = 22, unitPrice = 714, quantity = 40, ownUnits = 40, isOwn = true },
            { auctionID = 13, unitPrice = 714, quantity = 20, ownUnits = 0, isOwn = false },
            { auctionID = 24, unitPrice = 714, quantity = 40, ownUnits = 40, isOwn = true },
            { auctionID = 15, unitPrice = 715, quantity = 148, ownUnits = 0, isOwn = false },
            { auctionID = 26, unitPrice = 716, quantity = 30, ownUnits = 30, isOwn = true },
        }
        local pos = Queue.lotPositions(rows)
        assert.equals("TIED", pos[22].state)
        assert.equals(20, pos[22].unitsAhead)
        assert.equals(1, pos[22].rowsAhead)
        assert.equals("TIED", pos[24].state)
        assert.equals(40, pos[24].unitsAhead)
        assert.equals(2, pos[24].rowsAhead)
        assert.equals("UNDERCUT", pos[26].state)
        assert.equals(2, pos[26].by)
        assert.is_nil(pos[11])
        assert.is_nil(next(Queue.lotPositions({})))
        assert.is_nil(next(Queue.lotPositions(nil)))
    end)

    it("lot positions: own lots are never competition", function()
        local pos = Queue.lotPositions({
            { auctionID = 1, unitPrice = 954, quantity = 40, ownUnits = 40, ownersCount = 1, isOwn = true },
            { auctionID = 2, unitPrice = 954, quantity = 10, ownUnits = 10, ownersCount = 1, isOwn = true },
        })
        -- own newer lot above own older lot, nothing foreign: both first
        assert.equals("FIRST", pos[1].state)
        assert.equals("FIRST", pos[2].state)
        -- a lot priced above a cheaper OWN lot is not undercut either
        pos = Queue.lotPositions({
            { auctionID = 1, unitPrice = 954, quantity = 40, ownUnits = 40, ownersCount = 1, isOwn = true },
            { auctionID = 2, unitPrice = 960, quantity = 40, ownUnits = 40, ownersCount = 1, isOwn = true },
        })
        assert.equals("FIRST", pos[2].state)
        -- ...but a foreign row between them undercuts only the upper lot
        pos = Queue.lotPositions({
            { auctionID = 1, unitPrice = 954, quantity = 40, ownUnits = 40, ownersCount = 1, isOwn = true },
            { auctionID = 3, unitPrice = 957, quantity = 10, ownUnits = 0, ownersCount = 1, isOwn = false },
            { auctionID = 2, unitPrice = 960, quantity = 40, ownUnits = 40, ownersCount = 1, isOwn = true },
        })
        assert.equals("FIRST", pos[1].state)
        assert.equals("UNDERCUT", pos[2].state)
        assert.equals(3, pos[2].by)
        -- merged own row: only its foreign part competes with the lot below
        pos = Queue.lotPositions({
            { auctionID = 1, unitPrice = 954, quantity = 60, ownUnits = 10, ownersCount = 1, isOwn = true },
            { auctionID = 2, unitPrice = 954, quantity = 20, ownUnits = 20, ownersCount = 1, isOwn = true },
        })
        assert.equals("FIRST", pos[1].state)
        assert.equals("TIED", pos[2].state)
        assert.equals(50, pos[2].unitsAhead)
    end)

    it("lot positions: item listings by display order, foreign ties above, unsorted higher rows ignored", function()
        local function irow(id, unit, own, qty, owners)
            return {
                auctionID = id,
                unitPrice = unit,
                quantity = qty or 1,
                ownersCount = owners or 1,
                isOwn = own == true,
            }
        end
        local pos = Queue.lotPositions({
            irow(7, 25000, false), -- higher-priced row displayed above: not competition
            irow(1, 17700, true), -- first
            irow(5, 17700, false), -- foreign tie below own: not ahead
            irow(2, 17700, true), -- behind the foreign tie
        })
        assert.equals("FIRST", pos[1].state)
        assert.equals("TIED", pos[2].state)
        assert.equals(1, pos[2].rowsAhead)
        assert.equals(1, pos[2].unitsAhead)
        -- merged foreign row above: 20 same-price listings, all of them ahead
        pos = Queue.lotPositions({ irow(5, 17700, false, 20), irow(2, 17700, true) })
        assert.equals("TIED", pos[2].state)
        assert.equals(20, pos[2].rowsAhead)
        assert.equals(20, pos[2].unitsAhead)
        -- grouped own row: co-tenants, order unknowable - first, but not proven
        pos = Queue.lotPositions({ irow(9, 17700, true, 3, 3) })
        assert.equals("FIRST", pos[9].state)
        assert.equals(0, pos[9].unitsAhead)
        assert.is_true(pos[9].grouped)
        -- the per-listing shape of the same market: foreign ties above own
        pos = Queue.lotPositions({ irow(5, 17700, false, 2, 2), irow(9, 17700, true, 1, 1) })
        assert.equals("TIED", pos[9].state)
        assert.equals(2, pos[9].rowsAhead)
        assert.is_false(pos[9].grouped)
        -- own alone: a proven first
        pos = Queue.lotPositions({ irow(9, 17700, true, 1, 1) })
        assert.equals("FIRST", pos[9].state)
        assert.is_false(pos[9].grouped)
    end)
end)
