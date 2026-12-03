-- VUT - machine API adapter. Publishes the /run VUT.*
-- surface and owns the setting-application rules (every write goes through
-- Config.coerce on a candidate copy, then mutates the shared settings table
-- in place and persists). The slash adapter and any future GUI drive THIS,
-- never the core directly.

local V = _G.VUT or {}
_G.VUT = V
V.adapters = V.adapters or {}

local Config = V.domain.Config
local Cancel = V.domain.Cancel

---@class ConsoleAdapter
---@field core table ControlPort implementor
---@field settings Settings the shared live settings table
---@field persist PersistencePort|nil
---@field onSettingsChanged fun()|nil
---@field onCancelKeyChanged (fun(key: string|nil, previous: string|nil): boolean, string))|nil
---applies the Cancel button keybinding after cancelKey changes
local Console = {}
Console.__index = Console

---@param deps table {core, settings, persist?, onSettingsChanged?, onCancelKeyChanged?}
---@return ConsoleAdapter
function Console.new(deps)
    return setmetatable({
        core = deps.core,
        settings = deps.settings,
        persist = deps.persist,
        onSettingsChanged = deps.onSettingsChanged,
        onCancelKeyChanged = deps.onCancelKeyChanged,
    }, Console)
end

--- Chat echo for button-originated feedback. The slash adapter's reply
--- routes through here so the prefix and wording live in one place.
---@param text string
function Console.echo(text)
    print("|cff33ccffVUT|r " .. text)
end

local function shallowCopy(settings)
    local copy = {}
    for key, value in pairs(settings) do
        if type(value) == "table" then
            local inner = {}
            for k, v in pairs(value) do
                if type(v) == "table" then
                    local inner2 = {}
                    for k2, v2 in pairs(v) do
                        inner2[k2] = v2
                    end
                    inner[k] = inner2
                else
                    inner[k] = v
                end
            end
            copy[key] = inner
        else
            copy[key] = value
        end
    end
    return copy
end

--- Slash-friendly aliases onto real settings fields (the help text
--- advertises these short names).
local SET_ALIASES = {
    owned = "ownedPollSeconds",
    commodity = "commodityPollSeconds",
    rotation = "itemRotationSeconds",
    lowpct = "lowQuantityPct",
    items = "itemChannel",
    sound = "soundKit",
    soundfile = "soundFile",
    flash = "flashSeconds",
    toast = "toastSeconds",
    cancelbatch = "cancelBatch",
    cancelkey = "cancelKey",
    cancelmode = "cancelMode",
    slowdown = "slowdownMax",
}

-- Known settings are the defaulted field names, not "has a non-nil value":
-- cancelKey and soundFile are legitimate settings whose default is nil.
local KNOWN_KEYS = Config.SETTABLE

--- Applies one top-level setting. Value may be raw (number/string/boolean).
--- Returns ok plus a readable summary.
---@param key string
---@param value any
---@return boolean ok
---@return string message
function Console:set(key, value)
    local realKey = SET_ALIASES[key] or key
    if not KNOWN_KEYS[realKey] then
        return false, "unknown setting: " .. tostring(key)
    end
    local previous = self.settings[realKey]
    local candidate = shallowCopy(self.settings)
    candidate[realKey] = value
    local coerced = Config.coerce(candidate)
    for k, v in pairs(coerced) do
        self.settings[k] = v
    end
    -- pairs() never yields a nil field: a value coerced back to nil
    -- (cancelkey off, empty soundfile) must be cleared explicitly.
    self.settings[realKey] = coerced[realKey]
    self:commit()
    if realKey == "cancelKey" and self.onCancelKeyChanged then
        if type(value) == "string" and value ~= "" and self.settings.cancelKey == nil then
            return false, "unknown key: " .. tostring(value)
        end
        -- The binding is the button's; its verdict (unknown key, saved) is
        -- what the user needs to see, not the raw field echo.
        local ok, text = self.onCancelKeyChanged(self.settings.cancelKey, previous)
        if ok == false then
            return false, text or "keybind failed"
        end
        return true, text or ("cancelKey = " .. tostring(self.settings.cancelKey))
    end
    return true, ("%s = %s"):format(realKey, tostring(self.settings[realKey]))
end

--- Sets one per-kind cooldown.
---@param kind string
---@param seconds number
---@return boolean ok
---@return string message
function Console:setCooldown(kind, seconds)
    if type(self.settings.cooldownSeconds[kind]) ~= "number" then
        return false, "unknown kind: " .. tostring(kind)
    end
    local candidate = shallowCopy(self.settings)
    candidate.cooldownSeconds[kind] = seconds
    local coerced = Config.coerce(candidate)
    self.settings.cooldownSeconds = coerced.cooldownSeconds
    self:commit()
    return true, ("cooldown.%s = %d"):format(kind, self.settings.cooldownSeconds[kind])
end

--- Toggles one channel of one alert kind.
---@param kind string
---@param channel string chat|sound|flash|toast
---@param enabled boolean
---@return boolean ok
---@return string message
function Console:setChannel(kind, channel, enabled)
    if type(self.settings.channels[kind]) ~= "table" then
        return false, "unknown kind: " .. tostring(kind)
    end
    if self.settings.channels[kind][channel] == nil then
        return false, "unknown channel: " .. tostring(channel)
    end
    self.settings.channels[kind][channel] = enabled and true or false
    self:commit()
    return true, ("channel %s.%s = %s"):format(kind, channel, tostring(enabled and true or false))
end

function Console:commit()
    if self.persist then
        self.persist:save(self.settings)
    end
    if self.onSettingsChanged then
        self.onSettingsChanged()
    end
end

function Console:status()
    return self.core:status()
end

function Console:scanNow()
    self.core:scanNow()
    return true, "scan fired"
end

function Console:pause()
    self.core:pause()
    return true, "paused"
end

function Console:resume()
    self.core:resume()
    return true, "resumed"
end

function Console:test(kind)
    if V.domain.Alerts.SEVERITY[kind] == nil then
        return false, "unknown kind: " .. tostring(kind)
    end
    self.core:testAlert(kind)
    return true, "test alert dispatched"
end

--- Re-runs the item refresh-probe on the next item beat.
function Console:probe()
    self.core.itemProbe = { state = "unknown", at = 0, itemID = nil }
    return true, "item probe re-armed (fires on the next item beat)"
end

-- ===== cancel (hardware-driven: call only from OnClick / slash / /click / keybind)

---@param itemID number
---@return string
function Console:itemLabel(itemID)
    return self.core:itemLabel(itemID)
end

--- Dry run: the lots a Cancel click would cancel, with costs.
---@param withCosts boolean|nil
---@return CancelPlan
function Console:planCancel(withCosts)
    return self.core:planCancel(withCosts)
end

--- One batch of undercut/tied lots. Returns ok=false when nothing was issued
--- (nothing to do, refused, house closed) plus the chat lines to echo.
---@return boolean ok
---@return string[] lines
function Console:cancel()
    local result = self.core:cancelUndercut()
    return result.requested > 0,
        Cancel.echo(result, function(itemID)
            return self.core:itemLabel(itemID)
        end)
end

--- /vut cancel list
---@return boolean ok
---@return string[] lines
function Console:cancelList()
    local plan = self.core:planCancel(true)
    return true, Cancel.describe(plan, function(itemID)
        return self.core:itemLabel(itemID)
    end)
end

--- /vut cancel probe [mode] [id]: one cancel through direct|popup|auto,
--- reported verbatim. Type it in chat (a hardware event) - from a timer the
--- client blocks the call.
---@param auctionID number|nil
---@param mode string|nil direct|popup|auto
---@return boolean ok
---@return string[] lines
function Console:cancelProbe(auctionID, mode)
    local r = self.core:cancelProbe(auctionID, mode)
    local lines = {}
    if r.auctionID then
        local verdict = "cancel call issued (" .. r.mode .. " path passed)"
        if not r.ok then
            verdict = "refused: " .. tostring(r.message)
        elseif r.mode == "popup" then
            verdict = "dialog opened - click Accept (Blizzard's handler issues the call)"
        end
        lines[1] = ("probe auctionID=%d [%s]: %s"):format(r.auctionID, r.mode, verdict)
    else
        lines[1] = tostring(r.message)
    end
    if r.ok and r.mode ~= "popup" then
        lines[2] = "the lot must vanish from your auctions within ~3s; still listed after 8s flags 'blocked'"
    end
    return r.ok, lines
end

V.adapters.ConsoleAdapter = Console
return Console
