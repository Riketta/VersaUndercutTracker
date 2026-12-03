-- VUT - "Cancel" button left of the pause toggle: cancels every own lot that
-- is not first in queue (UNDERCUT/TIED - the red summary rows) without the
-- per-lot Blizzard dialog.
--
-- C_AuctionHouse.CancelAuction is HARDWARE-EVENT restricted on this client
-- (1.60.1.70790 dump: HasRestrictions = true, the PostItem/PlaceBid family),
-- so the restricted call runs synchronously inside THIS button's OnClick -
-- reached by a real click, a /click macro or a CLICK keybind - and never
-- from a timer or an event handler (the core's cancelUndercut is the only
-- caller of the port; it does no async hop). Own frame (CreateFrame)
-- parented into AuctionHouseFrame chrome like the pause button; globally
-- named so /click and SetBinding can reach it.

local V = _G.VUT or {}
_G.VUT = V
V.ui = V.ui or {}

local Types = V.domain.Types
local Cancel = V.domain.Cancel
local Alerts = V.domain.Alerts

---@class CancelButtonAdapter
---@field button table|nil the single frame instance (created on first AH open)
---@field key string|nil key currently bound (from settings; tooltip hint)
local CancelButton = {}

--- Global frame name: /click VUTCancelUndercutButton and keybindings.
CancelButton.NAME = "VUTCancelUndercutButton"
CancelButton.clickCommand = "CLICK " .. CancelButton.NAME .. ":LeftButton"
CancelButton.key = nil

--- Button text per state: gold when there is work, grey when not, red while
--- the last cancel was refused (cleared by the next confirmed cancel), and
--- "waiting" while a cancel is in flight - a click is held until the house
--- confirms, so the label says so instead of showing a count to click on.
---@param count number planned lots
---@param blocked string|nil last refusal message
---@param pending number|nil cancels awaiting the house
---@return string
function CancelButton.label(count, blocked, pending)
    if blocked then
        return "|cffff4444Cancel (blocked)|r"
    end
    if (pending or 0) > 0 then
        return "|cffffd100Cancel (waiting)|r"
    end
    if count > 0 then
        return ("|cffffd100Cancel (%d)|r"):format(count)
    end
    return "|cff888888Cancel (0)|r"
end

---@class TooltipLine
---@field text string
---@field red boolean

--- Tooltip body: the plan per item, the cost, stale hints, the keybind hint.
---@param plan CancelPlan
---@param blocked string|nil last refusal message
---@param label fun(itemID: number): string
---@param key string|nil bound key
---@param mode string|nil cancel mode; direct adds no line
---@param throttle string|nil recent throttle summary
---@param inFlight number|nil cancels awaiting the house (default: plan.pending)
---@return TooltipLine[]
function CancelButton.tooltipLines(plan, blocked, label, key, mode, throttle, inFlight)
    ---@type TooltipLine[]
    local lines = {}
    local function add(text, red)
        lines[#lines + 1] = { text = text, red = red == true }
    end
    local waiting = inFlight or plan.pending or 0
    add("VUT cancel - your lots that are not first in queue")
    add("(undercut or tied), all lots per item, no confirm dialog.")
    if mode and mode ~= "direct" then
        add("Mode: " .. mode .. " - through Blizzard's cancel dialog" .. (mode == "popup" and " (click Accept)" or ""))
    end
    if throttle then
        add(throttle, true)
    end
    if blocked then
        add("Last cancel refused: " .. blocked, true)
        add("Type /vut cancel probe in chat to diagnose.", true)
    end
    if plan.count == 0 then
        if waiting > 0 then
            add("Waiting for the auction house to confirm " .. waiting .. " cancel(s)...")
        else
            add("Nothing to cancel right now.")
        end
    else
        for _, g in ipairs(Cancel.group(plan)) do
            add(Cancel.groupLine(g, label(g.itemID), false))
        end
        if plan.cost and plan.cost > 0 then
            add("Cancel cost: " .. Types.money(plan.cost))
        end
        if waiting > 0 then
            add("Waiting for the auction house to confirm " .. waiting .. " cancel(s)...", true)
        end
    end
    for _, keyString in ipairs(plan.stale) do
        local itemID = Cancel.itemIDOf(keyString) or 0
        add("[" .. label(itemID) .. "] skipped: stale verdict - /vut scan or open the Auctions tab")
    end
    if (plan.unknown or 0) > 0 then
        add(plan.unknown .. " lot(s) have no market position yet - /vut scan or wait for the rotation", true)
    end
    if key then
        add("Key: " .. key .. "   Macro: /click " .. CancelButton.NAME)
    else
        add("Macro: /click " .. CancelButton.NAME .. "   Keybind: /vut set cancelkey CTRL-F1")
    end
    return lines
end

--- Recent throttle-drop summary for the tooltip (nil when none lately):
--- drops around a cancel burst mean the house rate-limited us and the
--- owned updates that confirm cancels may have been starved.
---@param status table|nil console:status() result
---@return string|nil
function CancelButton.throttleLine(status)
    local throttle = status and status.throttle
    if not (throttle and throttle.drops > 0 and throttle.age and throttle.age < 60) then
        return nil
    end
    return ("Throttle drops: %d in the last minute (VUT sent %d, last %ds ago) - the house is rate-limiting requests (%s)"):format(
        throttle.recent or 0,
        throttle.sent or 0,
        throttle.age,
        Alerts.slowdownText(throttle.slowdown, throttle.slowdownMax)
    )
end

---@param button table our button frame
---@param console ConsoleAdapter
local function refresh(button, console)
    local cancel = console:status().cancel or { count = 0, blocked = nil, pending = 0 }
    button:SetText(CancelButton.label(cancel.count or 0, cancel.blocked, cancel.pending))
end

--- Applies the cancel keybinding. The binding persists in Blizzard's own
--- files; this only sets it when the setting changes. Out of combat only
--- (the auction house cannot be open in combat anyway).
---@param key string|nil new key (nil clears)
---@param previous string|nil previously bound key to release
---@return boolean ok
---@return string message
function CancelButton.applyKeybinding(key, previous)
    if not (SetBinding and SaveBindings and GetCurrentBindingSet) then
        return false, "binding API unavailable"
    end
    if previous and previous ~= key then
        pcall(SetBinding, previous, nil)
    end
    if key then
        local ok, bound = pcall(SetBinding, key, CancelButton.clickCommand)
        if not ok or bound == false then
            return false, "unknown key: " .. key
        end
    end
    pcall(SaveBindings, GetCurrentBindingSet())
    CancelButton.key = key
    return true, key and ("cancel key: " .. key) or "cancel key cleared"
end

--- Creates the button inside the auction house frame, once per session.
--- Called on every AUCTION_HOUSE_SHOW; AuctionHouseUI is LoadOnDemand, so
--- the frame may not exist until the first open - if so, retry briefly.
---@param console ConsoleAdapter
---@param settings Settings|nil live settings (cancelKey for the tooltip)
---@return boolean attached
function CancelButton.attach(console, settings)
    if CancelButton.button then
        return true
    end
    local ah = AuctionHouseFrame
    if not ah then
        if (CancelButton.retries or 0) < 10 then
            CancelButton.retries = (CancelButton.retries or 0) + 1
            C_Timer.After(0.5, function()
                CancelButton.attach(console, settings)
            end)
        end
        return false
    end
    CancelButton.retries = 0
    CancelButton.key = settings and settings.cancelKey or nil
    local button = CreateFrame("Button", CancelButton.NAME, ah, "UIPanelButtonTemplate")
    -- Chrome level: above TitleContainer (510) / jump hints (515), below the
    -- modal DialogOverlay (1000) that should still cover everything.
    button:SetFrameLevel(600)
    -- Left of the pause toggle with a 6px gap on the same chrome row; when
    -- the pause button is not up yet (retry race) use its known geometry
    -- (96 wide at -70 from the right edge).
    local pauseButton = V.ui and V.ui.PauseButton and V.ui.PauseButton.button
    if pauseButton then
        button:SetPoint("TOPRIGHT", pauseButton, "TOPLEFT", -6, 0)
    else
        button:SetPoint("TOPRIGHT", ah, "TOPRIGHT", -172, -2)
    end
    button:SetSize(112, 18)
    button:SetScript("OnClick", function()
        -- Hardware event context: everything down to CancelAuction runs
        -- synchronously on this stack (see module header).
        local _, lines = console:cancel()
        local echo = V.adapters.ConsoleAdapter and V.adapters.ConsoleAdapter.echo
        for _, line in ipairs(lines) do
            if echo then
                echo(line)
            else
                print(line)
            end
        end
        refresh(button, console)
    end)
    -- Live count while the house is open (own frame, 1 Hz; hidden with the
    -- parent so nothing ticks after close). OnShow syncs across re-opens.
    local elapsed = 0
    button:SetScript("OnUpdate", function(self, dt)
        elapsed = elapsed + dt
        if elapsed < 1 then
            return
        end
        elapsed = 0
        refresh(self, console)
    end)
    button:SetScript("OnShow", function()
        refresh(button, console)
    end)
    button:SetScript("OnEnter", function(self)
        refresh(self, console)
        local plan = console:planCancel(true)
        local status = console:status()
        local cancel = status.cancel
        local blocked = cancel and cancel.blocked or nil
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOMLEFT")
        local tooltipLines = CancelButton.tooltipLines(plan, blocked, function(itemID)
            return console:itemLabel(itemID)
        end, CancelButton.key, status.cancelMode, CancelButton.throttleLine(status), cancel and cancel.pending or nil)
        for _, line in ipairs(tooltipLines) do
            if line.red then
                GameTooltip:AddLine(line.text, 1, 0.3, 0.3, true)
            else
                GameTooltip:AddLine(line.text, 0.9, 0.9, 0.9, true)
            end
        end
        GameTooltip:Show()
    end)
    button:SetScript("OnLeave", function()
        GameTooltip:Hide()
    end)
    CancelButton.button = button
    refresh(button, console)
    return true
end

V.ui.CancelButton = CancelButton
return CancelButton
