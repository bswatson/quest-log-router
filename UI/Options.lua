-- Quest Log Router: the settings panel under Options > AddOns > Quest Log Router (and /qlr options).
-- Everything here is also a slash command; the panel is the easy way to see and change it. A change
-- re-plans right away (a slider waits until you stop dragging).
local _, ns = ...

local Options = {}
ns.Options = Options

local WIDTH = 600
local outer, panel, category -- outer: what the Options window shows; panel: the scrolling content
local controls = {} -- {refresh = fn} for each control, so the panel shows current values when opened

-- Settings that change which quests can be suggested at all: the cached answers must go.
local AFFECTS_CANDIDATES = {maxLevelAbove = true, includeDungeons = true, includePvP = true, allowGroup = true,
    preferNewContent = true} -- "Where next" is ranked with it

local replanPending = false
local pendingLabels = {}
local function changed(key, label)
    if AFFECTS_CANDIDATES[key] then
        ns.Recommender.ClearCaches()
        if ns.RebuildZoneSummary then ns.RebuildZoneSummary() end
    end
    if key == "targetButton" and ns.Target then ns.Target.Update(ns.state.plan) end
    pendingLabels[key] = label or key
    if replanPending then return end
    replanPending = true
    -- A moment's wait, so dragging a slider re-plans once, with the value you let go at.
    C_Timer.After(0.6, ns.Safe("options", function()
        replanPending = false
        local names = {}
        for k, l in pairs(pendingLabels) do
            local v = ns.settings[k]
            names[#names + 1] = string.format("%s: %s", l, type(v) == "boolean" and (v and "on" or "off") or tostring(v))
        end
        pendingLabels = {}
        table.sort(names)
        ns.Print("settings changed (" .. table.concat(names, "; ") .. ").")
        if not ns.state.ready then return end
        if not ns.PlanWanted() then
            ns.Print("the planner and the guide are closed: Quest Log Router re-plans when you open one (/qlr).")
            return
        end
        ns.Refresh(true)
    end))
end

---Changes a setting the way the panel does: saves it, says so, and re-plans.
function Options.Set(key, value, label)
    ns.settings[key] = value
    changed(key, label)
end

-- A template's child region, when the template has one (a table); nil otherwise.
local function part(...)
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        if type(v) == "table" then return v end
    end
end

local function tooltip(frame, title, text)
    frame:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(title, 1, 0.82, 0)
        if text then GameTooltip:AddLine(text, 1, 1, 1, true) end
        GameTooltip:Show()
    end)
    frame:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

local y = 0
local function place(frame, height, x)
    frame:SetPoint("TOPLEFT", panel, "TOPLEFT", x or 16, -y)
    y = y + height
end

local function header(text)
    y = y + 10
    local fs = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    fs:SetText(text)
    place(fs, 22)
end

local function note(text)
    local fs = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    fs:SetWidth(WIDTH - 60)
    fs:SetJustifyH("LEFT")
    fs:SetText(text)
    place(fs, 18, 20)
    return fs
end

---A checkbox for a true/false setting.
local function check(key, label, tip, available)
    local cb = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
    cb:SetSize(26, 26)
    place(cb, 28, 14)
    local text = part(cb.Text, cb.text) or panel:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    text:ClearAllPoints()
    text:SetPoint("LEFT", cb, "RIGHT", 4, 1)
    text:SetText(label)
    tooltip(cb, label, tip)
    cb:SetScript("OnClick", function(self)
        Options.Set(key, self:GetChecked() and true or false, label)
    end)
    controls[#controls + 1] = {refresh = function()
        cb:SetChecked(ns.settings[key] and true or false)
        local on = available == nil or available()
        if cb.SetEnabled then cb:SetEnabled(on) end
        if text.SetTextColor then
            if on then text:SetTextColor(1, 1, 1) else text:SetTextColor(0.5, 0.5, 0.5) end
        end
    end}
end

---A slider for a number setting. `scale`: what the stored value is multiplied by to show (100 for %).
local function slider(key, label, tip, min, max, step, unit, scale)
    scale = scale or 1
    local title = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    title:SetText(label)
    place(title, 18, 20)
    -- The classic options slider when the client still has it, else a plain one dressed the same way.
    local ok, s = pcall(CreateFrame, "Slider", nil, panel, "OptionsSliderTemplate")
    if not ok or not s then
        s = CreateFrame("Slider", nil, panel, "BackdropTemplate")
        s:SetOrientation("HORIZONTAL")
        if s.SetBackdrop then
            s:SetBackdrop({bgFile = "Interface\\Buttons\\UI-SliderBar-Background",
                edgeFile = "Interface\\Buttons\\UI-SliderBar-Border", tile = true, tileSize = 8, edgeSize = 8,
                insets = {left = 3, right = 3, top = 6, bottom = 6}})
        end
        s:SetThumbTexture("Interface\\Buttons\\UI-SliderBar-Button-Horizontal")
        s:EnableMouse(true)
    end
    s:SetWidth(260)
    s:SetHeight(16)
    place(s, 34, 24)
    s:SetMinMaxValues(min, max)
    s:SetValueStep(step)
    if s.SetObeyStepOnDrag then s:SetObeyStepOnDrag(true) end
    local low, high = part(s.Low, s.LowText), part(s.High, s.HighText)
    if low and low.SetText then low:SetText(min .. (unit or "")) end
    if high and high.SetText then high:SetText(max .. (unit or "")) end
    local value = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
    value:SetPoint("LEFT", s, "RIGHT", 12, 0)
    tooltip(s, label, tip)
    local updating = false
    s:SetScript("OnValueChanged", function(self, v)
        v = math.floor(v / step + 0.5) * step
        value:SetText(v .. (unit or ""))
        if updating then return end
        Options.Set(key, v / scale, label)
    end)
    controls[#controls + 1] = {refresh = function()
        updating = true
        local v = (ns.settings[key] or min / scale) * scale
        s:SetValue(v)
        value:SetText(math.floor(v / step + 0.5) * step .. (unit or ""))
        updating = false
    end}
end

local function button(label, width, onClick, x)
    local b = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    b:SetSize(width, 22)
    b:SetText(label)
    b:SetScript("OnClick", onClick)
    if x then
        b:SetPoint("TOPLEFT", panel, "TOPLEFT", x, -(y - 26))
    else
        place(b, 26, 20)
    end
    return b
end

local function build()
    outer = CreateFrame("Frame", "QuestLogRouterOptionsPanel")
    outer.name = "Quest Log Router"
    -- The settings are taller than the Options window: they scroll.
    local scroll = CreateFrame("ScrollFrame", nil, outer, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", 0, -4)
    scroll:SetPoint("BOTTOMRIGHT", -28, 4)
    panel = CreateFrame("Frame", nil, scroll)
    panel:SetSize(WIDTH, 760)
    scroll:SetScrollChild(panel)
    outer:SetScript("OnSizeChanged", function(_, w) if w and w > 100 then panel:SetWidth(w - 32) end end)

    local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetText("Quest Log Router")
    place(title, 24)
    note("Plans the quests you can actually do, in the order that saves the most travel. Every change re-plans.")
    note("|cff808080Version " .. tostring(ns.VERSION) .. "|r")
    button("Open Quest Log Router's own settings", 220, function()
        if ns.UI then ns.UI.ShowTab("settings") end
        if HideUIPanel and SettingsPanel then HideUIPanel(SettingsPanel) end
    end)

    header("Suggestions")
    slider("maxDetour", "Most extra travel for one suggested quest",
        "A quest is only suggested if picking it up, doing it and handing it in adds at most this much travel to your route.",
        300, 2500, 100, " yd")
    slider("maxLevelAbove", "Suggest quests up to this many levels above you",
        "Quests further above you are left out, and so are mobs more than this many levels up.", 0, 5, 1)
    slider("questLogSpare", "Quest log slots to keep free",
        "Suggestions stop when your quest log, at its fullest point along the route, would leave fewer free slots than this.",
        0, 10, 1)
    slider("followUpDepth", "Follow-up quests to plan ahead",
        "When a quest leads to another, plan the next one (or more) into the route too.", 0, 3, 1)

    header("What to include")
    check("includeDungeons", "Dungeon quests in suggestions",
        "Suggest quests whose work is inside a dungeon. The Dungeons tab lists them either way.")
    check("allowGroup", "Quests that need a group (elites)",
        "Plan quests with elite mobs or bosses as if you had a group with you.")
    check("includePvP", "PvP and battleground quests", "Off by default.")
    check("preferNewContent", "Prefer new WoW Forever quests",
        "New Forever quests count as worth 50% more XP when choosing which quests to suggest and where to go next.")
    check("preferGear", "Prefer quests with gear upgrades",
        "Quests whose rewards are upgrades for your Pawn build, or GearQuest picks for your spec, rank higher.")

    header("Route")
    slider("xpTravelSlack", "Extra travel allowed to earn more XP an hour",
        "When the route levels you up, hand-ins are reordered for more XP per hour, as long as travel grows by no more than this.",
        0, 20, 1, "%", 100)
    check("learnFlightPaths", "Learn new flight paths on the way",
        "Adds a stop at a flight master you don't know yet when it's close to your route.")
    slider("flightPathDetour", "Most extra walking to learn a flight path",
        "How far out of the way Quest Log Router sends you for a new flight path.", 0, 1000, 50, " yd")
    check("useHearth", "Use your Hearthstone in the route",
        "When your Hearthstone is ready, plans a trip home with it if that saves real travel or lets you hand in finished quests sooner.")
    check("guideShown", "Show the guide",
        "The small panel with your next stop and what to do there, on screen while you play.")
    check("targetButton", "Show a button that targets your next stop's NPC or mobs",
        "Click it, or bind a key to it under Key Bindings > AddOns > Quest Log Router. It targets the quest giver, the NPC "
            .. "to hand in to, or the mobs to kill, whichever is nearby.")
    check("tomtom", "Keep a TomTom arrow on your next stop",
        "Needs TomTom. Shortest Path Forever guidance (click a stop) works without it.",
        function() return ns.Providers.TomTom() ~= nil end)

    header("Skipped quests")
    local skipNote = note("")
    controls[#controls + 1] = {refresh = function()
        local now, never = 0, 0
        for _, sk in ipairs(ns.Recommender.SkippedList()) do
            if sk.state == "excluded" then never = never + 1 elseif sk.state == "skipped" then now = now + 1 end
        end
        skipNote:SetText(string.format("Never shown: %d. Skipped for now: %d. Shift-click a quest in the window to skip it.",
            never, now))
    end}
    button("Clear the never-show list", 190, function()
        local n = ns.Recommender.ClearExcluded()
        ns.Print(n == 1 and "1 quest is back in the plan." or (n .. " quests are back in the plan."))
        if ns.RebuildZoneSummary then ns.RebuildZoneSummary() end
        ns.Refresh()
        Options.Refresh()
    end)
    button("Bring back quests skipped for now", 230, function()
        ns.UnskipQuest(nil)
        Options.Refresh()
    end, 220)

    header("Window")
    button("Show / hide the window", 180, function() if ns.UI then ns.UI.Toggle() end end)
    button("Reset its position", 140, function() if ns.UI then ns.UI.ResetPosition() end end, 210)
    button("Copy debug info", 140, function() if ns.Debug then ns.Debug.Show() end end, 360)
    check("debugLog", "Keep a debug log",
        "Saves what Quest Log Router planned and what then happened (quests, levels, kills, zones, a snapshot every 10 minutes) "
            .. "for review afterwards. Written to Quest Log Router's saved variables on /reload or logout. /qlr log clear empties it.")

    header("Optional addons")
    note("Quest Log Router only needs Questie. Each of these adds something when installed:")
    local status = {}
    for i = 1, 8 do status[i] = note("") end
    controls[#controls + 1] = {refresh = function()
        local list = ns.Providers.Status()
        list[#list + 1] = {"TomTom", ns.Providers.TomTom() ~= nil, "an arrow to your next stop"}
        for i, line in ipairs(status) do
            local s = list[i]
            if s then
                line:SetText((s[2] and "|cff40ff40Installed|r  " or "|cff808080Not installed|r  ") .. s[1] .. ": " .. s[3])
            else
                line:SetText("")
            end
        end
    end}

    panel:SetHeight(y + 20) -- everything placed: scroll exactly that far
    outer:SetScript("OnShow", ns.Safe("options", function()
        for _, c in ipairs(controls) do c.refresh() end
    end))
end

---Adds the panel to Options > AddOns. Call once the saved settings are loaded.
function Options.Register()
    if panel then return end
    build()
    if Settings and Settings.RegisterCanvasLayoutCategory and Settings.RegisterAddOnCategory then
        category = Settings.RegisterCanvasLayoutCategory(outer, "Quest Log Router")
        Settings.RegisterAddOnCategory(category)
    elseif InterfaceOptions_AddCategory then
        InterfaceOptions_AddCategory(outer)
    end
end

---Opens the panel (/qlr options).
function Options.Open()
    Options.Register()
    if Settings and Settings.OpenToCategory and category then
        local id = category.GetID and category:GetID() or category.ID
        Settings.OpenToCategory(id)
    elseif InterfaceOptionsFrame_OpenToCategory then
        -- Called twice: the first call only opens the frame the first time.
        InterfaceOptionsFrame_OpenToCategory(outer)
        InterfaceOptionsFrame_OpenToCategory(outer)
    end
end

---Values on the panel, for tests.
function Options.Refresh()
    for _, c in ipairs(controls) do c.refresh() end
end
