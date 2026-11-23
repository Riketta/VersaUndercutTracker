require("VersaUndercutTracker.domain.types")
local Paint = require("VersaUndercutTracker.ui.undercut_paint")

describe("ui undercut paint (pure parts)", function()
    it("normalizes both ScrollUtil callback signatures", function()
        local frame = { Text = {} }
        -- event path: (owner, frame, elementData) - owner is our nil
        local f, e = Paint.frameArgs(nil, frame, 3)
        assert.equals(frame, f)
        assert.equals(3, e)
        -- iterateExisting path through ForEachFrame: (frame, elementData)
        f, e = Paint.frameArgs(frame, 3)
        assert.equals(frame, f)
        assert.equals(3, e)
    end)

    it("rewraps row text in red, stripping inline quality codes", function()
        -- rows carry inline quality colors (verified in the dump); inline
        -- codes override SetTextColor, so the recolor rewrites the text
        assert.equals("|cffff2020Baked Salmon (55)|r", Paint.redWrapped("|cffffffffBaked Salmon (55)|r"))
        assert.equals("|cffff2020Baked Salmon|r", Paint.redWrapped("Baked Salmon"))
        assert.equals("|cffff2020|r", Paint.redWrapped(""))
    end)
end)
