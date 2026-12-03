-- luacheck: globals SlashCmdList SLASH_VUT1
require("VersaUndercutTracker.domain.types")
require("VersaUndercutTracker.domain.config")
require("VersaUndercutTracker.domain.alerts")
local Slash = require("VersaUndercutTracker.adapters.inbound.slash")

describe("slash adapter (pure parsing)", function()
    local calls, handler

    before_each(function()
        calls = {}
        local console = {
            setChannel = function(_, kind, channel, enabled)
                calls[#calls + 1] = { "channel", kind, channel, enabled }
                return true, ("channel %s.%s = %s"):format(kind, channel, tostring(enabled))
            end,
            setCooldown = function(_, kind, seconds)
                calls[#calls + 1] = { "cooldown", kind, seconds }
                return true, ("cooldown.%s = %s"):format(kind, tostring(seconds))
            end,
            cancel = function()
                calls[#calls + 1] = { "cancel" }
                return true, { "canceled 1 lot(s): [Mace]" }
            end,
            cancelList = function()
                calls[#calls + 1] = { "cancelList" }
                return true, { "dry line 1", "dry line 2" }
            end,
            cancelProbe = function(_, auctionID, mode)
                calls[#calls + 1] = { "cancelProbe", auctionID, mode }
                return true, { "probe " .. tostring(auctionID) .. " " .. tostring(mode) }
            end,
        }
        -- Real busted sandboxes each spec file's environment: bare global
        -- writes stay local and never reach the adapter. Go through _G so
        -- both the shim and real busted exercise the real registration.
        _G.SlashCmdList = {}
        ---@diagnostic disable-next-line: assign-type-mismatch
        Slash.register(console)
        handler = _G.SlashCmdList.VUT
    end)

    after_each(function()
        _G.SlashCmdList = nil
        _G.SLASH_VUT1 = nil
    end)

    it("registers the /vut slash command", function()
        assert.is_not_nil(handler)
        assert.equals("/vut", _G.SLASH_VUT1)
    end)

    it("splits kind.channel on the literal dot", function()
        -- regression: the pattern used a bare . (wildcard) and parsed
        -- "tied.sound" as kind "tied.sou" + channel "d" -> "unknown kind"
        handler("channel tied.sound on")
        assert.equals(1, #calls)
        assert.equals("channel", calls[1][1])
        assert.equals("tied", calls[1][2])
        assert.equals("sound", calls[1][3])
        assert.is_true(calls[1][4])
    end)

    it("parses every channel toggle shape", function()
        handler("channel tied.flash on")
        handler("channel undercut.chat off")
        assert.equals(2, #calls)
        assert.equals("tied", calls[1][2])
        assert.equals("flash", calls[1][3])
        assert.is_true(calls[1][4])
        assert.equals("undercut", calls[2][2])
        assert.equals("chat", calls[2][3])
        assert.is_false(calls[2][4])
    end)

    it("rejects malformed channel args without touching the console", function()
        handler("channel tied sound on")
        handler("channel tied.sound maybe")
        handler("channel sound on")
        assert.equals(0, #calls)
    end)

    it("parses cooldown commands", function()
        handler("cooldown tied 120")
        assert.equals(1, #calls)
        assert.equals("cooldown", calls[1][1])
        assert.equals("tied", calls[1][2])
        assert.equals(120, calls[1][3])
    end)

    it("routes cancel, cancel list and cancel probe (with optional mode)", function()
        handler("cancel")
        handler("cancel list")
        handler("cancel probe 123")
        handler("cancel probe")
        handler("cancel probe auto 123")
        handler("cancel probe popup")
        handler("cancel bogus")
        assert.equals(6, #calls)
        assert.equals("cancel", calls[1][1])
        assert.equals("cancelList", calls[2][1])
        assert.equals("cancelProbe", calls[3][1])
        assert.equals(123, calls[3][2])
        assert.equals("direct", calls[3][3])
        assert.is_nil(calls[4][2])
        assert.equals("direct", calls[4][3])
        assert.equals(123, calls[5][2])
        assert.equals("auto", calls[5][3])
        assert.is_nil(calls[6][2])
        assert.equals("popup", calls[6][3])
    end)
end)
