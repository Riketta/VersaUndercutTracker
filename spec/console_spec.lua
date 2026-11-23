require("VersaUndercutTracker.domain.types")
require("VersaUndercutTracker.domain.config")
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
end)
