-- VUT - slash adapter. Pure text parsing over the console
-- adapter's machine API; no logic of its own.

local V = _G.VUT or {}
_G.VUT = V
V.adapters = V.adapters or {}

local Config = V.domain.Config
local Types = V.domain.Types
local Alerts = V.domain.Alerts

local Slash = {}

local function reply(text)
    local console = V.adapters and V.adapters.ConsoleAdapter
    if console and console.echo then
        console.echo(text)
    else
        print("|cff33ccffVUT|r " .. text)
    end
end

local function replyAll(lines)
    for _, line in ipairs(lines) do
        reply(line)
    end
end

local function parseValue(text)
    if text == "true" or text == "on" then
        return true
    elseif text == "false" or text == "off" then
        return false
    end
    return tonumber(text) or text
end

local function help()
    reply("commands:")
    reply("  status                       session, lots, verdicts, channel state")
    reply("  scan                         refresh owned + poll every commodity now")
    reply("  pause | resume               stop/resume monitoring beats")
    reply("  probe                        re-run the item refresh gate probe")
    reply("  cancel                        cancel the lots that are not first, one batch per call")
    reply("  cancel list                   dry run: what would be canceled + cost")
    reply("  cancel probe [mode] [id]      raw cancel probe: direct|popup|auto (type it; diagnostics)")
    reply("  set <key> <value>            owned|commodity|rotation|lowpct|sound|soundfile|flash|toast|items")
    reply("                                cancelbatch (lots per click) | cancelkey (key; off clears)")
    reply("                                cancelmode direct|popup|auto (how the button reaches the call)")
    reply("                                slowdown N (max scan slowdown after throttle drops; 1 = off)")
    reply("  cooldown <kind> <seconds>    per-kind alert cooldown")
    reply("  channel <kind> <ch> on|off   ch: chat|sound|flash|toast")
    reply("  test <kind>                  dispatch a test alert through the bus")
    reply("kinds: " .. table.concat(Config.KINDS, ", "))
end

local function status(console)
    local s = console:status()
    reply(
        ("session=%s paused=%s baseline=%s lots=%d keys=%d"):format(
            tostring(s.session),
            tostring(s.paused),
            tostring(s.ownedBaseline),
            s.activeLots,
            s.activeKeys
        )
    )
    reply(("items: channel=%s probe=%s"):format(s.itemChannel, s.itemProbe))
    if s.cancelMode then
        local extra = ""
        if s.throttle and s.throttle.drops > 0 then
            extra = (", throttle drops=%d (%d in the last minute, VUT sent %d, last %ss ago), %s"):format(
                s.throttle.drops,
                s.throttle.recent or 0,
                s.throttle.sent or 0,
                tostring(s.throttle.age),
                Alerts.slowdownText(s.throttle.slowdown, s.throttle.slowdownMax)
            )
        end
        reply(("cancel: mode=%s planned=%d pending=%d%s"):format(s.cancelMode, s.cancel.count, s.cancel.pending, extra))
    end
    if s.lastCommodityQuery then
        reply(("last commodity query: #%d (%ds ago)"):format(s.lastCommodityQuery.itemID, s.lastCommodityQuery.age))
    end
    local any = false
    local keys = {}
    for keyString in pairs(s.verdicts) do
        keys[#keys + 1] = keyString
    end
    table.sort(keys)
    for _, keyString in ipairs(keys) do
        any = true
        reply(("  %s -> %s (%ds ago)"):format(keyString, s.verdicts[keyString], s.verdictAges[keyString] or 0))
    end
    if not any then
        reply("  no verdicts yet (open the auction house)")
    end
    -- Per-lot market positions: what the Cancel button acts on.
    for _, lot in ipairs(s.lots or {}) do
        local detail = ""
        if lot.state == "UNDERCUT" then
            detail = (" by %s"):format(Types.money(lot.by or 0))
        elseif lot.state == "TIED" then
            if lot.isCommodity then
                detail = (" - %d unit(s) ahead"):format(lot.unitsAhead or 0)
            else
                detail = (" - %d listing(s) ahead"):format(lot.rowsAhead or 0)
            end
        end
        reply(
            ("    lot #%d @ %s -> %s%s (%s)"):format(
                lot.auctionID,
                Types.money(lot.unitPrice or 0),
                lot.state,
                detail,
                lot.age and (lot.age .. "s ago") or "no scan yet"
            )
        )
    end
end

---@param console ConsoleAdapter
function Slash.register(console)
    SLASH_VUT1 = "/vut"
    SlashCmdList["VUT"] = function(msg)
        local cmd, rest = msg:match("^%s*(%S*)%s*(.-)%s*$")
        local a, b = rest:match("^(%S*)%s*(.*)$")
        cmd = cmd:lower()
        if cmd == "" or cmd == "help" then
            help()
        elseif cmd == "status" then
            status(console)
        elseif cmd == "scan" then
            reply((select(2, console:scanNow())))
        elseif cmd == "pause" then
            reply((select(2, console:pause())))
        elseif cmd == "resume" then
            reply((select(2, console:resume())))
        elseif cmd == "probe" then
            reply((select(2, console:probe())))
        elseif cmd == "cancel" then
            if a == "" then
                replyAll((select(2, console:cancel())))
            elseif a == "list" then
                replyAll((select(2, console:cancelList())))
            elseif a == "probe" then
                -- probe [direct|popup|auto] <id>
                local mode, idText = b:match("^(%S*)%s*(.*)$")
                if mode ~= "direct" and mode ~= "popup" and mode ~= "auto" then
                    mode, idText = "direct", b
                end
                replyAll((select(2, console:cancelProbe(tonumber(idText), mode))))
            else
                reply("usage: cancel [list | probe [direct|popup|auto] <auctionID>]")
            end
        elseif cmd == "set" then
            if a == "" or b == "" then
                reply("usage: set <key> <value>")
            else
                local ok, text = console:set(a, parseValue(b))
                reply((ok and text) or ("error: " .. text))
            end
        elseif cmd == "cooldown" then
            local seconds = tonumber(b)
            if a == "" or seconds == nil then
                reply("usage: cooldown <kind> <seconds>")
            else
                reply((select(2, console:setCooldown(a, seconds))))
            end
        elseif cmd == "channel" then
            -- %. is a LITERAL dot: kind and channel split on it (a bare . is a
            -- wildcard and parsed "tied.sound" as kind "tied.sou", channel "d")
            local kind, channel = a:match("^(%S+)%.(%S+)$")
            if kind and channel and (b == "on" or b == "off") then
                reply((select(2, console:setChannel(kind, channel, b == "on"))))
            else
                reply("usage: channel <kind>.<chat|sound|flash|toast> on|off")
            end
        elseif cmd == "test" then
            if a == "" then
                reply("usage: test <kind>")
            else
                reply((select(2, console:test(a))))
            end
        else
            reply("unknown command: " .. cmd .. " (try /vut help)")
        end
    end
end

V.adapters.SlashAdapter = Slash
return Slash
