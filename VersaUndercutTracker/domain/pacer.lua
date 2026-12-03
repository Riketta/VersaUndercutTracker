-- VUT - send pacer: the auction house's message budget as pure policy. Every
-- outbound AH message is one "action" against a shared 60-100/min budget
-- (user experience - AGENTS.md wire fact 9), and same-frame pairs are what
-- the fork's limiter drops (observed with cancel bursts). Three rules, no
-- game API:
--   GAP     no two sends closer than GAP_SECONDS;
--   BUDGET  at most CAP_PER_MINUTE sends in the rolling WINDOW_SECONDS - a
--           send over it WAITS (never drops) until a slot frees;
--   YIELD   a channel waits while a higher-priority one is waiting for a
--           slot (owned > commodity > item: the truth channel never starves,
--           the item rotation yields first).
-- Cancels never ask - CancelAuction is hardware-event bound and cannot be
-- delayed - but they RECORD, so they spend budget and push beats aside.
--
-- Phase 1 of the unified queue: beats still own their timers, they only ask
-- before sending and report holds so the timer retries them sooner. A poll
-- loop with priority ordering can grow here without touching the callers.

local V = _G.VUT or {}
_G.VUT = V
V.domain = V.domain or {}

---@class Pacer
---@field stamps number[] session-seconds send stamps inside the window
---@field lastSendAt number|nil stamp of the last send of any kind
---@field waiting table<string, boolean> channel -> a held beat is waiting
local Pacer = {}
Pacer.__index = Pacer

--- No two sends closer than this (same-frame pairs are the burst the fork
--- drops; the gap alone caps VUT at 120/min, the budget rule does the rest).
Pacer.GAP_SECONDS = 0.5
--- Sends per rolling window, cancels included: the top of the user's
--- "60-80 definitely OK" room (a cancel run is 60 cancels + 20 owned).
Pacer.CAP_PER_MINUTE = 80
Pacer.WINDOW_SECONDS = 60
--- Lower sends first when several channels wait for a slot.
Pacer.PRIORITY = { owned = 1, commodity = 2, item = 3 }

---@return Pacer
function Pacer.new()
    return setmetatable({ stamps = {}, lastSendAt = nil, waiting = {} }, Pacer)
end

--- Drops stamps that left the window; returns the oldest one still inside.
---@param now number session clock seconds
---@return number|nil oldest
function Pacer:prune(now)
    local keep = {}
    local oldest = nil
    for _, at in ipairs(self.stamps) do
        if (now - at) < Pacer.WINDOW_SECONDS then
            if not oldest or at < oldest then
                oldest = at
            end
            keep[#keep + 1] = at
        end
    end
    self.stamps = keep
    return oldest
end

--- May `kind` send now?
---@param kind string owned|commodity|item
---@param now number session clock seconds
---@return boolean ok
---@return number|nil retryAfter seconds until an attempt can pass the failed rule
---@return string|nil reason yield|gap|budget
function Pacer:allowed(kind, now)
    local rank = Pacer.PRIORITY[kind]
    if rank then
        for other, otherRank in pairs(Pacer.PRIORITY) do
            if otherRank < rank and self.waiting[other] then
                return false, Pacer.GAP_SECONDS, "yield"
            end
        end
    end
    local since = self.lastSendAt and (now - self.lastSendAt)
    if since and since < Pacer.GAP_SECONDS then
        return false, Pacer.GAP_SECONDS - since, "gap"
    end
    local oldest = self:prune(now)
    if #self.stamps >= Pacer.CAP_PER_MINUTE then
        return false, Pacer.WINDOW_SECONDS - (now - (oldest or now)), "budget"
    end
    return true, nil, nil
end

--- A send went out (cancels included): spends budget and clears the wait.
---@param kind string
---@param now number session clock seconds
function Pacer:record(kind, now)
    self:prune(now)
    self.stamps[#self.stamps + 1] = now
    self.lastSendAt = now
    self.waiting[kind] = nil
end

--- A held beat waits for a slot; lower-priority channels yield until it
--- sends. Every holder must have a retry scheduled (the timer driver's).
---@param kind string
function Pacer:hold(kind)
    self.waiting[kind] = true
end

--- Sends inside the window (status().throttle.sent).
---@param now number session clock seconds
---@return number
function Pacer:recent(now)
    self:prune(now)
    return #self.stamps
end

--- Forgets the waits (pause/resume: no beat is pending while paused).
function Pacer:reset()
    self.waiting = {}
end

V.domain.Pacer = Pacer
return Pacer
