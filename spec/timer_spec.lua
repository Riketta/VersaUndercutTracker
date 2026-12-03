-- luacheck: globals C_Timer
require("VersaUndercutTracker.domain.types")
require("VersaUndercutTracker.domain.config")
local TimerDriver = require("VersaUndercutTracker.adapters.inbound.timer")

-- Fake C_Timer: every NewTimer records (seconds, callback) and returns a
-- cancellable handle; tests fire callbacks by hand.
local function fakeTimer()
    local timers = {}
    _G.C_Timer = {
        NewTimer = function(seconds, fn)
            local handle = { seconds = seconds, cancelled = false, fired = false }
            handle.fn = function()
                handle.fired = true
                fn()
            end
            handle.Cancel = function(self)
                self.cancelled = true
            end
            timers[#timers + 1] = handle
            return handle
        end,
    }
    return timers
end

local function pending(timers)
    local out = {}
    for _, t in ipairs(timers) do
        if not t.cancelled and not t.fired then
            out[#out + 1] = t
        end
    end
    return out
end

describe("timer driver (adaptive cadence)", function()
    local timers, driver, core, settings, beats

    before_each(function()
        timers = fakeTimer()
        driver = TimerDriver.new()
        settings = require("VersaUndercutTracker.domain.config").defaults()
        beats = { owned = 0, commodity = 0, item = 0 }
        core = {
            factor = 1,
            cadence = function(self)
                return {
                    owned = settings.ownedPollSeconds * self.factor,
                    commodity = settings.commodityPollSeconds * self.factor,
                    item = settings.itemRotationSeconds * self.factor,
                }
            end,
            beatOwned = function()
                beats.owned = beats.owned + 1
            end,
            beatCommodities = function()
                beats.commodity = beats.commodity + 1
            end,
            beatItems = function()
                beats.item = beats.item + 1
            end,
        }
    end)

    after_each(function()
        _G.C_Timer = nil
    end)

    it("schedules the three beats at the core's effective cadence", function()
        driver:start(core, settings)
        local live = pending(timers)
        assert.equals(3, #live)
        table.sort(live, function(a, b)
            return a.seconds < b.seconds
        end)
        assert.equals(2, live[1].seconds)
        assert.equals(3, live[2].seconds)
        assert.equals(5, live[3].seconds)
    end)

    it("reschedules each beat with the CURRENT cadence (slowdown applies without restart)", function()
        driver:start(core, settings)
        local commodity = pending(timers)[2]
        assert.equals(2, commodity.seconds)
        commodity.fn()
        assert.equals(1, beats.commodity)
        -- the newest timer is the rescheduled commodity beat
        local next = timers[#timers]
        assert.equals(2, next.seconds)
        -- the house throttled: the core now reports x4
        core.factor = 4
        next.fn()
        assert.equals(2, beats.commodity)
        assert.equals(8, timers[#timers].seconds)
    end)

    it("a held beat is delayed, not dropped: it re-checks at the suggested delay", function()
        local heldAfter = nil
        core.beatCommodities = function()
            beats.commodity = beats.commodity + 1
            if heldAfter then
                return false, heldAfter
            end
            return true
        end
        driver:start(core, settings)
        local commodity = pending(timers)[2]
        assert.equals(2, commodity.seconds)
        heldAfter = 0.4
        commodity.fn()
        assert.equals(0.4, timers[#timers].seconds)
        heldAfter = nil
        timers[#timers].fn()
        assert.equals(2, timers[#timers].seconds)
        -- a suggested wait longer than the cadence never stretches the beat
        heldAfter = 30
        timers[#timers].fn()
        assert.equals(2, timers[#timers].seconds)
        heldAfter = 0.001
        timers[#timers].fn()
        assert.equals(0.05, timers[#timers].seconds)
    end)

    it("stop cancels every pending beat and nothing fires afterwards", function()
        driver:start(core, settings)
        local live = pending(timers)
        driver:stop()
        for _, t in ipairs(live) do
            assert.is_true(t.cancelled)
            t.fn() -- a stale callback must not resurrect the chain
        end
        assert.equals(0, #pending(timers))
        assert.equals(0, beats.commodity)
    end)

    it("restart rebuilds the chain from scratch", function()
        driver:start(core, settings)
        assert.equals(3, #pending(timers))
        core.factor = 2
        driver:restart(core, settings)
        assert.equals(3, #pending(timers))
    end)

    it("falls back to the settings cadence when the core has none", function()
        core.cadence = nil
        driver:start(core, settings)
        local live = pending(timers)
        table.sort(live, function(a, b)
            return a.seconds < b.seconds
        end)
        assert.equals(2, live[1].seconds)
        assert.equals(5, live[3].seconds)
    end)
end)
