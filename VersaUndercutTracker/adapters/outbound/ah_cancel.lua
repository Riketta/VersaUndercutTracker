-- VUT - cancel adapter. Thin pcall wrappers over the three cancel APIs.
--
-- C_AuctionHouse.CancelAuction is HARDWARE-EVENT restricted on this client
-- (1.60.1.70790 dump: HasRestrictions = true - the PostItem/PlaceBid/
-- SendChatMessage family; the search/query APIs carry no such flag). Every
-- call must therefore run synchronously inside a real click or keypress
-- handler (the Cancel button's OnClick, a slash command, a /click macro or a
-- CLICK keybinding). From a timer, an event handler or button:Click() the
-- client blocks it with ADDON_ACTION_BLOCKED. The adapter cannot verify the
-- context itself - it reports what the API said and the core confirms the
-- outcome through the owned-snapshot diff.

local V = _G.VUT or {}
_G.VUT = V
V.adapters = V.adapters or {}

---@class CancelAdapter : CancelPort
local Cancel = {}
Cancel.__index = Cancel

---@return CancelAdapter
function Cancel.new()
    return setmetatable({}, Cancel)
end

--- Issues one cancel. Never throws; a client refusal comes back as the
--- message (the core flags it and the button shows "blocked").
---@param auctionID number
---@return boolean ok true when the call did not throw
---@return string|nil message the refusal when ok is false
function Cancel:cancel(auctionID)
    if not (C_AuctionHouse and C_AuctionHouse.CancelAuction) then
        return false, "CancelAuction unavailable"
    end
    local ok, err = pcall(C_AuctionHouse.CancelAuction, auctionID)
    if not ok then
        return false, tostring(err)
    end
    return true, nil
end

--- Cancel cost in copper for one lot (what Blizzard's own dialog shows).
---@param auctionID number
---@return number|nil
function Cancel:cancelCost(auctionID)
    if not (C_AuctionHouse and C_AuctionHouse.GetCancelCost) then
        return nil
    end
    local ok, cost = pcall(C_AuctionHouse.GetCancelCost, auctionID)
    if ok and type(cost) == "number" and cost >= 0 then
        return cost
    end
    return nil
end

--- Whether the client allows canceling this lot (false e.g. once a bid
--- exists). Unknown API = allowed; the core reports skipped lots.
---@param auctionID number
---@return boolean
function Cancel:canCancel(auctionID)
    if not (C_AuctionHouse and C_AuctionHouse.CanCancelAuction) then
        return true
    end
    local ok, can = pcall(C_AuctionHouse.CanCancelAuction, auctionID)
    return ok and can == true
end

-- ===== Blizzard dialog path ==================================================
-- Blizzard's own flow ends in StaticPopupDialogs.CANCEL_AUCTION.OnAccept ->
-- C_AuctionHouse.CancelAuction(data.auctionID). "popup" opens that dialog
-- and leaves the Accept click to the user (Blizzard's handler, a real
-- hardware event); "auto" clicks Accept from inside OUR hardware event so
-- the restricted call still runs synchronously on a click's stack.

---@return table|nil dialog
---@return string|nil message
local function showCancelDialog(auctionID)
    if not (StaticPopup_Show and StaticPopupDialogs and StaticPopupDialogs.CANCEL_AUCTION) then
        return nil, "CANCEL_AUCTION dialog unavailable"
    end
    local ok, dialog = pcall(StaticPopup_Show, "CANCEL_AUCTION", nil, nil, { auctionID = auctionID })
    if not ok then
        return nil, tostring(dialog)
    end
    if type(dialog) ~= "table" then
        return nil, "dialog not shown (another exclusive dialog up?)"
    end
    return dialog, nil
end

--- Opens Blizzard's cancel dialog (cost shown) for the lot. Nothing is
--- issued until the user clicks Accept.
---@param auctionID number
---@return boolean ok
---@return string|nil message
function Cancel:popup(auctionID)
    local _, err = showCancelDialog(auctionID)
    return err == nil, err
end

--- Opens the dialog and clicks its Accept button right away - must be called
--- synchronously from a hardware event (the call lands inside our stack).
---@param auctionID number
---@return boolean ok
---@return string|nil message
function Cancel:popupAccept(auctionID)
    local dialog, err = showCancelDialog(auctionID)
    if not dialog then
        return false, err
    end
    local accept = dialog.Button1 or dialog.button1
    if type(accept) ~= "table" or type(accept.Click) ~= "function" then
        return false, "dialog has no Accept button"
    end
    local ok, clickErr = pcall(accept.Click, accept)
    if not ok then
        return false, tostring(clickErr)
    end
    return true, nil
end

V.adapters.CancelAdapter = Cancel
return Cancel
