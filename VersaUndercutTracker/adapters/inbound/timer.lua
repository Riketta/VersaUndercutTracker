-- VUT - timer driver. Owns the C_Timer timers that drive the core's beats
-- while the auction house session is open; stopped on AH close.
--
-- Beats self-reschedule: every firing asks the core for its EFFECTIVE cadence
-- (configured x throttle slowdown - see Core:cadence), so pacing adapts to the
-- house's rate limit without a restart. Settings changes still restart the
-- chain through restart().

local V = _G.VUT or {}
_G.VUT = V
V.adapters = V.adapters or {}

---@class TimerDriver
---@field live table<string, table> beat name -> pending C_Timer
---@field running boolean
local TimerDriver = {}
TimerDriver.__index = TimerDriver

---@return TimerDriver
function TimerDriver.new()
    return setmetatable({ live = {}, running = false }, TimerDriver)
end

--- Settings field per beat, the fallback when the core exposes no cadence.
local SETTINGS_FIELD = {
    owned = "ownedPollSeconds",
    commodity = "commodityPollSeconds",
    item = "itemRotationSeconds",
}

---@param self TimerDriver
---@param core table ControlPort implementor
---@param settings Settings
---@param name string beat name
---@param fn function the beat
local function schedule(self, core, settings, name, fn)
    if not self.running then
        return
    end
    local cadence = type(core.cadence) == "function" and core:cadence() or nil
    local seconds = type(cadence) == "table" and tonumber(cadence[name]) or nil
    if seconds == nil then
        seconds = tonumber(settings[SETTINGS_FIELD[name]])
    end
    if seconds == nil or seconds <= 0 then
        seconds = 1
    end
    self.live[name] = C_Timer.NewTimer(seconds, function()
        self.live[name] = nil
        -- A callback that raced stop() (AH closed) must neither run a beat
        -- nor resurrect the chain.
        if not self.running then
            return
        end
        fn()
        schedule(self, core, settings, name, fn)
    end)
end

---@param core table ControlPort implementor
---@param settings Settings
function TimerDriver:start(core, settings)
    self:stop()
    self.running = true
    schedule(self, core, settings, "owned", function()
        core:beatOwned()
    end)
    schedule(self, core, settings, "commodity", function()
        core:beatCommodities()
    end)
    schedule(self, core, settings, "item", function()
        core:beatItems()
    end)
end

function TimerDriver:stop()
    self.running = false
    for _, timer in pairs(self.live) do
        if timer and timer.Cancel then
            timer:Cancel()
        end
    end
    self.live = {}
end

---@param core table
---@param settings Settings
function TimerDriver:restart(core, settings)
    self:start(core, settings)
end

V.adapters.TimerDriver = TimerDriver
return TimerDriver
