local Config = require("VersaUndercutTracker.domain.config")

describe("domain config", function()
    it("defaults every knob inside its clamp range", function()
        local s = Config.defaults()
        assert.equals(3, s.ownedPollSeconds)
        assert.equals(2, s.commodityPollSeconds)
        assert.equals(8, s.slowdownMax)
        assert.equals("auto", s.itemChannel)
        assert.equals(25, s.lowQuantityPct)
        for _, kind in ipairs(Config.KINDS) do
            assert.is_not_nil(s.channels[kind])
            assert.is_not_nil(s.cooldownSeconds[kind])
        end
        assert.is_true(s.channels.undercut.sound)
        assert.is_true(s.channels.undercut.flash)
        -- tied means someone sits IN FRONT at the same price: same urgency
        -- as an undercut (own lot is not first), same channels and cooldown
        assert.is_true(s.channels.tied.sound)
        assert.is_true(s.channels.tied.flash)
        assert.equals(120, s.cooldownSeconds.tied)
    end)

    it("coerces an untrusted blob: clamps, whitelists, defaults", function()
        local s = Config.coerce({
            ownedPollSeconds = 9999,
            commodityPollSeconds = "junk",
            itemChannel = " nonsense ",
            lowQuantityPct = -5,
            soundFile = "",
            cooldownSeconds = { undercut = -100 },
            channels = { undercut = { sound = false, bogus = true }, junkkind = { chat = false } },
        })
        assert.equals(120, s.ownedPollSeconds)
        assert.equals(2, s.commodityPollSeconds)
        assert.equals("auto", s.itemChannel)
        assert.equals(0, s.lowQuantityPct)
        assert.is_nil(s.soundFile)
        assert.equals(0, s.cooldownSeconds.undercut)
        assert.is_false(s.channels.undercut.sound)
        assert.is_nil(s.channels.junkkind)
        -- untouched kinds keep defaults
        assert.is_true(s.channels.noactive.flash)
    end)

    it("clamps poll cadences to the sub-5s floors", function()
        local s = Config.coerce({ ownedPollSeconds = 0, commodityPollSeconds = 0, itemRotationSeconds = 1 })
        assert.equals(2, s.ownedPollSeconds)
        assert.equals(1, s.commodityPollSeconds)
        assert.equals(5, s.itemRotationSeconds)
    end)

    it("coerces the sound kit to a symbolic name, rejecting junk", function()
        local s = Config.coerce({ soundKit = 8960 })
        assert.equals("AUCTION_WINDOW_OPEN", s.soundKit)
        s = Config.coerce({ soundKit = "LOOT_WINDOW_COIN_SOUND" })
        assert.equals("LOOT_WINDOW_COIN_SOUND", s.soundKit)
        s = Config.coerce({ soundKit = "" })
        assert.equals("AUCTION_WINDOW_OPEN", s.soundKit)
    end)

    it("coerces total junk into pure defaults without aliasing", function()
        local junk = { channels = "no" }
        local s = Config.coerce(junk)
        assert.equals(3, s.ownedPollSeconds)
        assert.is_not_nil(s.channels.undercut)
        junk.ownedPollSeconds = 1
        assert.equals(3, s.ownedPollSeconds)
    end)

    it("clamps the cancel batch and validates the key name", function()
        local s = Config.defaults()
        assert.equals(1, s.cancelBatch)
        assert.is_nil(s.cancelKey)
        s = Config.coerce({ cancelBatch = 99, cancelKey = "ctrl-shift-f1" })
        assert.equals(10, s.cancelBatch)
        assert.equals("CTRL-SHIFT-F1", s.cancelKey)
        s = Config.coerce({ cancelBatch = 0, cancelKey = "not a key" })
        assert.equals(1, s.cancelBatch)
        assert.is_nil(s.cancelKey)
        -- /vut set cancelkey off arrives as false
        s = Config.coerce({ cancelKey = false, cancelBatch = 2.6 })
        assert.is_nil(s.cancelKey)
        assert.equals(3, s.cancelBatch)
    end)

    it("whitelists the cancel mode", function()
        assert.equals("direct", Config.defaults().cancelMode)
        assert.equals("popup", Config.coerce({ cancelMode = " POPUP " }).cancelMode)
        assert.equals("auto", Config.coerce({ cancelMode = "auto" }).cancelMode)
        assert.equals("direct", Config.coerce({ cancelMode = "yolo" }).cancelMode)
        assert.equals("direct", Config.coerce({ cancelMode = 7 }).cancelMode)
    end)

    it("clamps the slowdown cap; 1 turns the slowdown off", function()
        assert.equals(8, Config.defaults().slowdownMax)
        assert.equals(1, Config.coerce({ slowdownMax = 1 }).slowdownMax)
        assert.equals(1, Config.coerce({ slowdownMax = 0 }).slowdownMax)
        assert.equals(64, Config.coerce({ slowdownMax = 500 }).slowdownMax)
        assert.equals(2, Config.coerce({ slowdownMax = 2.4 }).slowdownMax)
        assert.equals(8, Config.coerce({ slowdownMax = "junk" }).slowdownMax)
        assert.is_true(Config.SETTABLE.slowdownMax)
    end)

    it("routes the throttle notice to chat only, on a 30s cooldown", function()
        local s = Config.defaults()
        assert.is_true(s.channels.throttle.chat)
        assert.is_false(s.channels.throttle.sound)
        assert.is_false(s.channels.throttle.flash)
        assert.is_false(s.channels.throttle.toast)
        assert.equals(30, s.cooldownSeconds.throttle)
    end)
end)
