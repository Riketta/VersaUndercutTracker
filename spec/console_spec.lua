require("VersaUndercutTracker.domain.types")
require("VersaUndercutTracker.domain.config")
require("VersaUndercutTracker.domain.cancel")
local Console = require("VersaUndercutTracker.adapters.inbound.console")

describe("console adapter (settings)", function()
    local settings, saved, console

    before_each(function()
        settings = require("VersaUndercutTracker.domain.config").defaults()
        saved = nil
        console = Console.new({
            settings = settings,
            persist = {
                save = function(_, value)
                    saved = value
                end,
            },
        })
    end)

    it("maps slash alias keys onto real settings fields", function()
        -- these short names are what /vut help advertises; they used to be
        -- silent no-ops writing a junk key that coerce dropped
        assert.is_true((console:set("owned", 4)))
        assert.equals(4, settings.ownedPollSeconds)
        assert.is_true((console:set("commodity", 3)))
        assert.equals(3, settings.commodityPollSeconds)
        assert.is_true((console:set("rotation", 7)))
        assert.equals(7, settings.itemRotationSeconds)
        assert.is_true((console:set("items", "click")))
        assert.equals("click", settings.itemChannel)
        -- nil-defaulted fields are settings too (soundfile used to be refused
        -- as unknown because its default is nil)
        assert.is_true((console:set("soundfile", "Interface\\AddOns\\Mine\\ding.mp3")))
        assert.equals("Interface\\AddOns\\Mine\\ding.mp3", settings.soundFile)
        -- and a value coerced back to nil clears the field in place
        assert.is_true((console:set("soundfile", "")))
        assert.is_nil(settings.soundFile)
        -- every set persists
        assert.is_not_nil(saved)
    end)

    it("coerces junk values and refuses unknown keys", function()
        assert.is_true((console:set("rotation", 9999)))
        assert.equals(600, settings.itemRotationSeconds)
        assert.is_true((console:set("items", " nonsense ")))
        assert.equals("auto", settings.itemChannel)
        local ok = console:set("bogus", 1)
        assert.is_false(ok)
    end)

    it("maps the slowdown alias and clamps it (1 = off)", function()
        assert.is_true((console:set("slowdown", 1)))
        assert.equals(1, settings.slowdownMax)
        assert.is_true((console:set("slowdownMax", 0)))
        assert.equals(1, settings.slowdownMax)
        assert.is_true((console:set("slowdown", 500)))
        assert.equals(64, settings.slowdownMax)
    end)

    it("maps the cancel aliases and routes the keybind through the hook", function()
        assert.is_true((console:set("cancelbatch", 4)))
        assert.equals(4, settings.cancelBatch)
        assert.is_true((console:set("cancelbatch", 999)))
        assert.equals(10, settings.cancelBatch)
        assert.is_true((console:set("cancelmode", "Popup")))
        assert.equals("popup", settings.cancelMode)
        assert.is_true((console:set("cancelmode", "nope")))
        assert.equals("direct", settings.cancelMode)
        local hookArgs
        console.onCancelKeyChanged = function(key, previous)
            hookArgs = { key, previous }
            if key == "CTRL-NOPE" then
                return false, "unknown key: CTRL-NOPE"
            end
            return true, key and ("cancel key: " .. key) or "cancel key cleared"
        end
        local ok, text = console:set("cancelkey", "f13")
        assert.is_true(ok)
        assert.equals("cancel key: F13", text)
        assert.equals("F13", hookArgs[1])
        assert.is_nil(hookArgs[2])
        ok, text = console:set("cancelkey", false)
        assert.is_true(ok)
        assert.equals("cancel key cleared", text)
        assert.is_nil(hookArgs[1])
        assert.equals("F13", hookArgs[2])
        assert.is_nil(settings.cancelKey)
        -- the hook's verdict wins over the raw field echo
        ok, text = console:set("cancelkey", "ctrl-f13")
        assert.is_true(ok)
        assert.equals("cancel key: CTRL-F13", text)
        ok, text = console:set("cancelkey", "ctrl-nope")
        assert.is_false(ok)
        assert.equals("unknown key: CTRL-NOPE", text)
        -- a name the validator rejects never reaches the hook
        ok, text = console:set("cancelkey", "not a key")
        assert.is_false(ok)
        assert.equals("unknown key: not a key", text)
    end)
end)
