-- VUT - settings model: defaults, clamps, untrusted-blob
-- coercion. The SavedVariables blob is NEVER trusted: coerce() rebuilds every
-- field from scratch, defaults what is absent, clamps what is out of range,
-- and never aliases input tables.

local V = _G.VUT or {}
_G.VUT = V
V.domain = V.domain or {}

local Config = {}

--- Alert kinds the system knows. Channel routing and cooldowns key on these.
--- "throttle" is operational: the house rate-limited VUT and the beats
--- slowed down (chat only by default, 30 s cooldown).
Config.KINDS = { "undercut", "tied", "sold", "expired", "canceled", "lowqty", "noactive", "recovered", "throttle" }
Config.ITEM_CHANNELS = { auto = true, passive = true, click = true, off = true }

--- Every settings field the console may write. Explicit, because defaults
--- alone cannot answer this: cancelKey and soundFile default to nil and
--- vanish from pairs().
Config.SETTABLE = {
    ownedPollSeconds = true,
    commodityPollSeconds = true,
    itemChannel = true,
    itemRotationSeconds = true,
    lowQuantityPct = true,
    cooldownSeconds = true,
    channels = true,
    soundKit = true,
    soundFile = true,
    flashSeconds = true,
    toastSeconds = true,
    cancelBatch = true,
    cancelKey = true,
    cancelMode = true,
    slowdownMax = true,
}

--- How the Cancel button reaches C_AuctionHouse.CancelAuction (hardware-event
--- restricted): "direct" calls the API from the button's OnClick; "popup"
--- opens Blizzard's CANCEL_AUCTION dialog and the user clicks Accept
--- (Blizzard's own handler issues the call); "auto" opens the dialog and
--- clicks Accept from inside the same OnClick. All three run the restricted
--- call synchronously on a hardware-event stack.
Config.CANCEL_MODES = { direct = true, popup = true, auto = true }

--- Item competitor-data channel: "auto" = per-key path choice on every beat
--- (silent script refresh for keys the client already holds; one seeding
--- summary-row click for cold keys while the Auctions tab is visible;
--- passive when it is not); "passive" = only opportunistic reads while the
--- user browses; "click" = always the click rotation (moves the Auctions tab
--- selection); "off" = unmonitored.
Config.ITEM_CHANNELS = { auto = true, passive = true, click = true, off = true }

---@param n number|nil
---@param lo number
---@param hi number
---@param def number
---@return number
local function clampNum(n, lo, hi, def)
    if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then
        return def
    end
    return math.min(hi, math.max(lo, n))
end

---@param s any
---@param def string
---@return string
local function channelOf(s, def)
    if type(s) == "string" and Config.ITEM_CHANNELS[s] then
        return s
    end
    return def
end

---@param s any
---@param def string
---@return string
local function cancelModeOf(s, def)
    if type(s) == "string" then
        local mode = s:lower():match("^%s*(.-)%s*$")
        if mode and Config.CANCEL_MODES[mode] then
            return mode
        end
    end
    return def
end

--- Key names are the binding system's tokens ("CTRL-SHIFT-F1", "BUTTON4",
--- "NUMPAD_MINUS"): letters, digits, dash and underscore, nothing else.
--- Uppercased so the stored name matches what the keybinding UI shows.
---@param s any
---@return string|nil
local function keyNameOf(s)
    if type(s) ~= "string" then
        return nil
    end
    local name = s:upper()
    if #name == 0 or #name > 32 or not name:match("^[%w_%-$]+$") then
        return nil
    end
    return name
end

--- The default channel matrix per kind: chat always; sound/flash for the
--- states that need pulling eyes back to the screen; toast for everything
--- except canceled (noise).
local DEFAULT_CHANNELS = {
    undercut = { chat = true, sound = true, flash = true, toast = true },
    tied = { chat = true, sound = true, flash = true, toast = true },
    sold = { chat = true, sound = false, flash = false, toast = true },
    expired = { chat = true, sound = false, flash = false, toast = true },
    canceled = { chat = false, sound = false, flash = false, toast = false },
    lowqty = { chat = true, sound = true, flash = false, toast = true },
    noactive = { chat = true, sound = true, flash = true, toast = true },
    recovered = { chat = true, sound = false, flash = false, toast = false },
    throttle = { chat = true, sound = false, flash = false, toast = false },
}

local DEFAULT_COOLDOWNS = {
    undercut = 120,
    tied = 120,
    sold = 20,
    expired = 20,
    canceled = 0,
    lowqty = 600,
    noactive = 600,
    recovered = 0,
    throttle = 30,
}

--- A fully-defaulted settings table.
---@return Settings
function Config.defaults()
    local channels = {}
    local cooldowns = {}
    for _, kind in ipairs(Config.KINDS) do
        local row = DEFAULT_CHANNELS[kind]
        channels[kind] = { chat = row.chat, sound = row.sound, flash = row.flash, toast = row.toast }
        cooldowns[kind] = DEFAULT_COOLDOWNS[kind]
    end
    ---@class Settings
    ---@field ownedPollSeconds number owned-list refresh cadence (2..120)
    ---@field commodityPollSeconds number commodity rotation beat (1..300);
    ---searches cost 60/beat per minute TOTAL across the rotation (constant in
    ---item count), per-item latency = beat x owned item count
    ---@field itemChannel string auto|passive|click|off
    ---@field itemRotationSeconds number item rotation beat (5..600)
    ---@field lowQuantityPct number alert when remaining <= this % of first-seen (0 = off, 0..100)
    ---@field cooldownSeconds table<string, number> per-kind alert cooldown seconds
    ---@field channels table<string, table<string, boolean>> kind -> channel -> enabled
    ---@field soundKit string SOUNDKIT symbolic name (resolved at play time)
    ---@field soundFile string|nil custom media path (wins over soundKit when set)
    ---@field flashSeconds number screen-flash duration (0.5..5)
    ---@field toastSeconds number toast lifetime (2..15)
    ---@field cancelBatch number lots canceled per Cancel click / slash call (1..10);
    ---one hardware event covers the whole batch - raise only after verifying
    ---the server accepts several cancels per event
    ---@field cancelKey string|nil key bound to the Cancel button (CLICK command); nil = none
    ---@field cancelMode string direct|popup|auto - how the button reaches the restricted call
    ---@field slowdownMax number scan slowdown cap: each throttle drop doubles the beats up to
    ---this factor and 20 s without drops halves it back; 1 = off (a drop then costs
    ---only the short post-drop window, after which the held beats retry) (1..64)
    -- Cadence budget: the commodity beat costs 60/beat searches per minute
    -- TOTAL (the rotation spends one query per beat whatever the item count);
    -- the wire cap is 100/min SHARED with the Blizzard UI and co-resident
    -- addons. Default beat 2 = 30/min, leaving headroom; the send pacer (80/min
    -- hard cap) and the 1 s post-drop window are the safety valves.
    return {
        ownedPollSeconds = 3,
        commodityPollSeconds = 2,
        itemChannel = "auto",
        itemRotationSeconds = 5,
        lowQuantityPct = 25,
        cooldownSeconds = cooldowns,
        channels = channels,
        soundKit = "AUCTION_WINDOW_OPEN",
        soundFile = nil,
        flashSeconds = 1.5,
        toastSeconds = 6,
        cancelBatch = 1,
        cancelKey = nil,
        cancelMode = "direct",
        slowdownMax = 8,
    }
end

---@param untrusted any raw SavedVariables settings blob
---@return Settings
function Config.coerce(untrusted)
    local out = Config.defaults()
    if type(untrusted) ~= "table" then
        return out
    end
    out.ownedPollSeconds = clampNum(untrusted.ownedPollSeconds, 2, 120, out.ownedPollSeconds)
    out.commodityPollSeconds = clampNum(untrusted.commodityPollSeconds, 1, 300, out.commodityPollSeconds)
    out.itemRotationSeconds = clampNum(untrusted.itemRotationSeconds, 5, 600, out.itemRotationSeconds)
    out.itemChannel = channelOf(untrusted.itemChannel, out.itemChannel)
    out.lowQuantityPct = clampNum(untrusted.lowQuantityPct, 0, 100, out.lowQuantityPct)
    out.soundKit = "AUCTION_WINDOW_OPEN"
    if type(untrusted.soundKit) == "string" and #untrusted.soundKit > 0 then
        out.soundKit = untrusted.soundKit
    end
    if type(untrusted.soundFile) == "string" and #untrusted.soundFile > 0 then
        out.soundFile = untrusted.soundFile
    end
    out.flashSeconds = clampNum(untrusted.flashSeconds, 0.5, 5, out.flashSeconds)
    out.toastSeconds = clampNum(untrusted.toastSeconds, 2, 15, out.toastSeconds)
    out.cancelBatch = math.floor(clampNum(untrusted.cancelBatch, 1, 10, out.cancelBatch) + 0.5)
    out.cancelKey = keyNameOf(untrusted.cancelKey)
    out.cancelMode = cancelModeOf(untrusted.cancelMode, out.cancelMode)
    out.slowdownMax = math.floor(clampNum(untrusted.slowdownMax, 1, 64, out.slowdownMax) + 0.5)
    if type(untrusted.cooldownSeconds) == "table" then
        for _, kind in ipairs(Config.KINDS) do
            out.cooldownSeconds[kind] =
                math.floor(clampNum(untrusted.cooldownSeconds[kind], 0, 86400, out.cooldownSeconds[kind]) + 0.5)
        end
    end
    if type(untrusted.channels) == "table" then
        for _, kind in ipairs(Config.KINDS) do
            local row = untrusted.channels[kind]
            if type(row) == "table" then
                for _, channel in ipairs({ "chat", "sound", "flash", "toast" }) do
                    if type(row[channel]) == "boolean" then
                        out.channels[kind][channel] = row[channel]
                    end
                end
            end
        end
    end
    return out
end

V.domain.Config = Config
return Config
