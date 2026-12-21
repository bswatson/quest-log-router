-- Quest Log Router: the planner. A flat dark window (UI/Theme.lua) with its sections down the left (Route,
-- Goals, Quest log, Where next, Settings), the selected section in the middle, and a detail pane on the
-- right for whatever you click: a stop, a quest or a dungeon, with what you can do about it.
-- Doing the route is the guide's job (UI/Guide.lua): this window is for deciding.
local _, ns = ...

local UI = {}
ns.UI = UI

local WIDTH, HEIGHT = 1000, 640
local NAV_W, DETAIL_W = 150, 280
local ROW = 18
local Theme = ns.Theme
local frame, scroll, content, nav, detail
local rows, used, y = {}, 0, 0
local currentTab = "route"
local selection -- what the detail pane shows: {kind = "stop"|"quest"|"dungeon", ...}
local lastPlan, pendingPlan

local ICON = {
    pickup = "Interface\\GossipFrame\\AvailableQuestIcon",
    turnin = "Interface\\GossipFrame\\ActiveQuestIcon",
    objective = "Interface\\QuestFrame\\UI-Quest-BulletPoint",
    flight = "Interface\\TaxiFrame\\UI-Taxi-Icon-Green",
    dungeon = "Interface\\Icons\\Ability_Warrior_DefensiveStance",
    raid = "Interface\\Icons\\INV_Misc_Head_Dragon_01",
    zone = "Interface\\Icons\\INV_Misc_Map_01",
    plus = "Interface\\Buttons\\UI-PlusButton-Up",
    minus = "Interface\\Buttons\\UI-MinusButton-Up",
}

-- Yellow, orange and red mean a quest's difficulty in WoW (the quest log's colours, see questColor),
-- so they're kept for that: headings and places are neutral, labels blue, dungeon and attunement tags
-- purple, problems red, good things green.
local COLOR = {
    head = "e8e6e1", place = "e8e6e1", white = "e8e6e1", grey = "a9a69e", dim = "8f8c85", green = "8bd17c",
    blue = "7cc0ff", label = "7cc0ff", tag = "b9a2ff", warn = "f07a6a", new = "8bd17c", gear = "a8d8ff",
    gold = "e5c26b",
}
local function c(key, text) return "|cff" .. (COLOR[key] or key) .. text .. "|r" end

---------------------------------------------------------------------------------------------------
-- Formatting
---------------------------------------------------------------------------------------------------

local function duration(seconds)
    if not seconds then return "?" end
    if seconds < 60 then return "<1 min" end
    local minutes = math.floor(seconds / 60 + 0.5)
    if minutes < 60 then return minutes .. " min" end
    return string.format("%d h %d min", math.floor(minutes / 60), minutes % 60)
end

local function thousands(n)
    local s = tostring(math.floor((n or 0) + 0.5))
    local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    return (out:gsub("^,", ""))
end

-- Costs are in ground yards (see Core/Geo.lua); show them as travel time at your ground speed.
local function travelTime(d)
    if d >= ns.Geo.CROSS_CONTINENT_COST then return "another continent" end
    if d < 40 then return "here" end
    return duration(d / ns.Geo.groundSpeed)
end

---How long the trip to a stop takes, as the plan's time estimate counts it (Rec.TravelSeconds: ground
---travel at the pace you really travel at).
local function legTimeText(stop)
    if (stop.travel or 0) >= ns.Geo.CROSS_CONTINENT_COST and not stop.eta then return "another continent" end
    if not stop.eta and (stop.travel or 0) < 40 then return "here" end
    return duration(stop.travelSeconds or ns.Recommender.TravelSeconds(stop))
end

---The quest log's difficulty colour for a quest of this level (grey, green, yellow, orange, red).
local function questColor(level)
    if level and level > 0 and GetQuestDifficultyColor then
        local ok, col = pcall(GetQuestDifficultyColor, level)
        if ok and type(col) == "table" and col.r then
            return string.format("%02x%02x%02x", col.r * 255, col.g * 255, col.b * 255)
        end
    end
    return COLOR.white -- level unknown: no difficulty colour to show
end

local function questName(name, level) return c(questColor(level), name) end

---------------------------------------------------------------------------------------------------
-- Rows
---------------------------------------------------------------------------------------------------

local function showTooltip(self)
    if not self.tooltip then return end
    -- Open on whichever side of the window has room, so it never goes off screen.
    -- Outside the window, level with the row: beside the details pane it would cover what you read.
    local left = frame:GetLeft()
    local onLeft = type(left) == "number" and left > 320
    GameTooltip:SetOwner(frame, "ANCHOR_NONE")
    GameTooltip:ClearAllPoints()
    local top = self:GetTop()
    if onLeft then
        GameTooltip:SetPoint("TOPRIGHT", frame, "TOPLEFT", -8, (type(top) == "number" and frame:GetTop()) and (top - frame:GetTop()) or 0)
    else
        GameTooltip:SetPoint("TOPLEFT", frame, "TOPRIGHT", 8, (type(top) == "number" and frame:GetTop()) and (top - frame:GetTop()) or 0)
    end
    for i, line in ipairs(self.tooltip) do
        if i == 1 then GameTooltip:SetText(line) else GameTooltip:AddLine(line, 1, 1, 1, true) end
    end
    GameTooltip:Show()
end

local function actionButton(row, i)
    if type(row.actions) ~= "table" then row.actions = {} end
    local b = row.actions[i]
    if not b then
        b = Theme.Button(row, "", "plain")
        row.actions[i] = b
    end
    return b
end

-- The game's font names the rows were written with, as the planner's own.
local FONTS = {GameFontNormal = "heading", GameFontNormalSmall = "heading", GameFontHighlightSmall = "body"}

local function getRow()
    used = used + 1
    local row = rows[used]
    if not row then
        -- Plain buttons: targeting is the guide's target button (UI/Target.lua), so the planner has no
        -- secure parts and works in combat like any window.
        row = CreateFrame("Button", nil, content)
        row:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        row.bg = row:CreateTexture(nil, "BACKGROUND")
        row.bg:SetAllPoints()
        row.edge = row:CreateTexture(nil, "BORDER")
        row.edge:SetPoint("TOPLEFT")
        row.edge:SetPoint("BOTTOMLEFT")
        row.edge:SetWidth(2)
        row.ctl = {} -- a setting's checkbox or slider, made when first needed
        row.icon = row:CreateTexture(nil, "ARTWORK")
        row.text = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        row.text:SetJustifyH("LEFT")
        row.right = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        row.right:SetJustifyH("RIGHT")
        row.bar = CreateFrame("StatusBar", nil, row)
        row.bar:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
        row.bar.bg = row.bar:CreateTexture(nil, "BACKGROUND")
        row.bar.bg:SetAllPoints()
        row.bar.bg:SetColorTexture(0, 0, 0, 0.6)
        row.bar.extra = row.bar:CreateTexture(nil, "ARTWORK")
        row.bar.extra:SetTexture("Interface\\TargetingFrame\\UI-StatusBar")
        local hl = row:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints()
        hl:SetColorTexture(1, 1, 1, 0.04)
        row:SetScript("OnEnter", showTooltip)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
        row:SetScript("OnClick", ns.Safe("click", function(self, button)
            if button ~= "RightButton" and self.onClick then self.onClick() end
        end))
        rows[used] = row
    end
    return row
end

---Adds a row. spec: {text, right?, icon?, iconSize?, indent?, height?, font?, tooltip?, onClick?,
---target? (NPC to /target on right-click), bar? {value, max, extra?, r, g, b}, actions? {{label, fn}...}}
local function addRow(spec)
    local row = getRow()
    local height = spec.height or ROW
    local indent = (spec.indent or 0) * 14
    row:ClearAllPoints()
    row:SetPoint("TOPLEFT", content, "TOPLEFT", 0, -y)
    row:SetPoint("RIGHT", content, "RIGHT")
    row:SetHeight(height)
    y = y + height

    local x = indent + (spec.bg and 10 or 4)
    if spec.icon then
        local size = spec.iconSize or 12
        row.icon:SetTexture(spec.icon)
        row.icon:SetSize(size, size)
        row.icon:ClearAllPoints()
        row.icon:SetPoint("LEFT", x, 0)
        row.icon:Show()
        x = x + size + 4
    else
        row.icon:Hide()
    end

    row.text:SetFontObject(Theme.Font(FONTS[spec.font] or spec.font or "body"))
    row.right:SetFontObject(Theme.Font("small"))
    local bg = spec.bg and Theme.C[spec.bg] or spec.bg
    if type(bg) == "table" then row.bg:SetColorTexture(bg[1], bg[2], bg[3], bg[4] or 1); row.bg:Show() else row.bg:Hide() end
    local edge = spec.edge and Theme.C[spec.edge] or spec.edge
    if type(edge) == "table" then row.edge:SetColorTexture(edge[1], edge[2], edge[3], edge[4] or 1); row.edge:Show() else row.edge:Hide() end
    row.text:ClearAllPoints()
    row.text:SetPoint("LEFT", x, 0)
    row.text:SetWordWrap(true)
    row.right:ClearAllPoints()
    row.right:SetPoint("RIGHT", -8, 0)
    row.right:SetText(spec.right or "")
    -- How much of the row's right side the text must leave free: the right-hand note, the buttons, a
    -- setting's control. Worked out below, as each is placed.
    local reserved = 6
    if spec.right then
        local rw = row.right.GetStringWidth and row.right:GetStringWidth()
        reserved = math.max(reserved, (type(rw) == "number" and rw or 60) + 16)
    end

    if spec.bar then
        local b = spec.bar
        row.bar:ClearAllPoints()
        row.bar:SetPoint("LEFT", x, 0)
        row.bar:SetPoint("RIGHT", -4, 0)
        row.bar:SetHeight(height - 6)
        row.bar:SetMinMaxValues(0, math.max(1, b.max or 1))
        row.bar:SetValue(math.min(b.value or 0, b.max or 1))
        row.bar:SetStatusBarColor(b.r or 0.58, b.g or 0, b.b or 0.55)
        if b.extra and b.extra > 0 and b.max and b.max > 0 then
            -- Rested XP, shown beyond the XP like the game's own bar.
            local width = (row.bar:GetWidth() or 0)
            local from = width * math.min(1, (b.value or 0) / b.max)
            local len = width * math.min(1 - math.min(1, (b.value or 0) / b.max), b.extra / b.max)
            row.bar.extra:ClearAllPoints()
            row.bar.extra:SetPoint("TOPLEFT", from, 0)
            row.bar.extra:SetPoint("BOTTOMLEFT", from, 0)
            row.bar.extra:SetWidth(math.max(1, len))
            row.bar.extra:SetVertexColor(0.0, 0.39, 0.88, 0.6)
            row.bar.extra:Show()
        else
            row.bar.extra:Hide()
        end
        row.bar:Show()
    else
        row.bar:Hide()
    end

    for _, b in ipairs(type(row.actions) == "table" and row.actions or {}) do b:Hide() end
    -- Buttons sized to their labels, right to left.
    local ax = -6
    for i, a in ipairs(spec.actions or {}) do
        local b = actionButton(row, i)
        Theme.StyleButton(b, a[3] or "plain")
        Theme.SetButton(b, a[1], a[2])
        b:ClearAllPoints()
        b:SetPoint("RIGHT", ax, 0)
        b:Show()
        local w = b:GetWidth()
        ax = ax - ((type(w) == "number" and w) or 80) - 6
    end
    if spec.actions and #spec.actions > 0 then reserved = math.max(reserved, -ax + 4) end

    -- A setting's control: a checkbox or a slider at the right.
    if row.ctl.check then row.ctl.check:Hide() end
    if row.ctl.slider then row.ctl.slider:Hide() end
    local ctl = spec.control
    if ctl and ctl.kind == "check" then
        if not row.ctl.check then
            row.ctl.check = CreateFrame("CheckButton", nil, row, "UICheckButtonTemplate")
            row.ctl.check:SetSize(24, 24)
            row.ctl.check:SetScript("OnClick", ns.Safe("setting", function(self)
                UI.SetSetting(self.key, self:GetChecked() and true or false, self.label)
            end))
        end
        row.ctl.check.key, row.ctl.check.label = ctl.key, ctl.label
        row.ctl.check:SetChecked(ctl.value and true or false)
        row.ctl.check:ClearAllPoints()
        row.ctl.check:SetPoint("RIGHT", row, "RIGHT", -8, 0)
        row.ctl.check:Show()
        reserved = math.max(reserved, 60)
    elseif ctl and ctl.kind == "slider" then
        if not row.ctl.slider then
            local ok, sl = pcall(CreateFrame, "Slider", nil, row, "OptionsSliderTemplate")
            if not ok or not sl then
                sl = CreateFrame("Slider", nil, row, "BackdropTemplate")
                sl:SetOrientation("HORIZONTAL")
                sl:SetThumbTexture("Interface\\Buttons\\UI-SliderBar-Button-Horizontal")
            end
            sl:SetSize(150, 16)
            sl.valueText = row:CreateFontString(nil, "OVERLAY")
            sl.valueText:SetFontObject(Theme.Font("body"))
            sl.valueText:SetPoint("RIGHT", row, "RIGHT", -8, 0)
            sl.valueText:SetWidth(70)
            sl.valueText:SetJustifyH("RIGHT")
            -- The template's own labels (Low, High, the title) aren't used.
            for _, k in ipairs({"Low", "High", "Text"}) do
                local r = sl[k] or (sl.GetName and sl:GetName() and _G[sl:GetName() .. k])
                if type(r) == "table" and r.Hide then r:Hide() end
            end
            sl:SetScript("OnValueChanged", ns.Safe("setting", function(self, value)
                if self.updating then return end
                local v = math.floor(value / self.step + 0.5) * self.step
                self.valueText:SetText(self.format(v))
                UI.SetSetting(self.key, v, self.label)
            end))
            row.ctl.slider = sl
        end
        local sl = row.ctl.slider
        sl.key, sl.label, sl.step = ctl.key, ctl.label, ctl.step
        local scale, unit = ctl.scale or 1, ctl.unit or ""
        sl.format = function(v)
            local shownV = v * scale
            return (ctl.step * scale < 1 and string.format("%.1f", shownV) or tostring(math.floor(shownV + 0.5))) .. unit
        end
        sl.updating = true
        sl:SetMinMaxValues(ctl.min, ctl.max)
        sl:SetValueStep(ctl.step)
        if sl.SetObeyStepOnDrag then sl:SetObeyStepOnDrag(true) end
        sl:SetValue(tonumber(ctl.value) or ctl.min)
        sl.updating = false
        sl.valueText:SetText(sl.format(tonumber(ctl.value) or ctl.min))
        sl:ClearAllPoints()
        sl:SetPoint("RIGHT", row, "RIGHT", -84, 0)
        sl:Show()
        sl.valueText:Show()
        reserved = math.max(reserved, 236)
    end
    if not (ctl and ctl.kind == "slider") and row.ctl.slider then row.ctl.slider.valueText:Hide() end

    -- The text, clear of everything on the right, and the row as tall as the text needs.
    row.text:SetPoint("RIGHT", row, "RIGHT", -reserved, 0)
    row.text:SetText(spec.text or "")
    local th = row.text.GetStringHeight and row.text:GetStringHeight()
    if type(th) == "number" and not spec.bar then
        local want = math.ceil(th + (spec.bg and 16 or 6))
        if want > height then
            row:SetHeight(want)
            y = y + (want - height)
            height = want
        end
    end

    row.tooltip, row.onClick = spec.tooltip, spec.onClick
    row:EnableMouse(spec.tooltip ~= nil or spec.onClick ~= nil or ctl ~= nil)
    row:Show()
    return row
end

local function gap(h) y = y + (h or 6) end

---A quest-log style header that folds open and closed (remembered between sessions).
local function section(key, label, count, note, defaultOpen)
    ns.settings.folded = ns.settings.folded or {}
    local folded = ns.settings.folded[key]
    if folded == nil then folded = not defaultOpen end
    gap(6)
    addRow({
        text = c("dim", label:upper()) .. (count and c("dim", "  " .. count) or ""), right = note and c("dim", note),
        icon = folded and ICON.plus or ICON.minus, iconSize = 10, font = "label", height = 20,
        tooltip = {label, folded and "Click to show." or "Click to hide."},
        onClick = function()
            ns.settings.folded[key] = not folded
            UI.Render(lastPlan)
        end,
    })
    return not folded
end

---------------------------------------------------------------------------------------------------
-- Actions
---------------------------------------------------------------------------------------------------

---"Mirage Raceway, Thousand Needles (78, 77)": the local place name when Quest Log Router has learned it
---(see Data/Places.lua), the zone, and the coordinates.
local function placeText(loc)
    local zone = ns.Source.ZoneName(loc.areaId)
    local local_ = ns.Places and ns.Places.NameAt(loc)
    local name = (local_ and local_ ~= zone) and (local_ .. ", " .. zone) or zone
    local x, y_ = ns.Source.ToZone(loc)
    if x then return string.format("%s (%.0f, %.0f)", name, x, y_), name end
    return name, name
end

---Guides you from stop `first` onward, on request (a click). Quest Log Router itself never draws arrows:
---Shortest Path Forever does the guiding when it is loaded (and keeps getting the route as the plan
---changes, see UI/Waypoint.lua), else TomTom gets a waypoint.
local function guideFrom(stops, first)
    return ns.Waypoint.Guide(stops, first)
end

local function setWaypoint(loc, title)
    local tomtom = ns.Providers.TomTom()
    if tomtom then
        local uiMapId = ns.Source.UiMapFor and ns.Source.UiMapFor(loc.areaId)
        local x, y_ = ns.Source.ToZone(loc)
        if uiMapId and x then
            pcall(tomtom.AddWaypoint, tomtom, uiMapId, x / 100, y_ / 100, {title = title})
            return
        end
    end
    ns.Print(title .. " - " .. placeText(loc))
end

---Opens the world map on a zone. Questie's own icons show where the quest's people and objectives are.
local function openMap(areaId)
    local uiMapId = areaId and ns.Source.UiMapFor(areaId)
    if not uiMapId or not WorldMapFrame then return end
    if not WorldMapFrame:IsShown() then
        if OpenWorldMap then OpenWorldMap(uiMapId) else ToggleWorldMap() end
    end
    WorldMapFrame:SetMapID(uiMapId)
end

---Selects a quest in the quest log, if it is in your log. Returns true when it was.
local function openQuestLog(questId)
    if not questId then return false end
    local index = GetQuestLogIndexByID and GetQuestLogIndexByID(questId)
    if not index or index == 0 or not QuestLogFrame then return false end
    if not QuestLogFrame:IsShown() then ShowUIPanel(QuestLogFrame) end
    if QuestLog_SetSelection then QuestLog_SetSelection(index) end
    if QuestLog_Update then QuestLog_Update() end
    return true
end

---Click on a quest: its quest log entry (when you have it), then the map where it happens.
local function showQuest(questId, areaId)
    openQuestLog(questId)
    openMap(areaId)
end
UI.ShowQuest = showQuest
UI.OpenMap = openMap

---Forever's Looking for Group window.
local function openGroupFinder()
    if LFGVanilla_ToggleFrame then LFGVanilla_ToggleFrame()
    elseif ToggleGroupFinderFrame then ToggleGroupFinderFrame()
    elseif LFGParentFrame then ShowUIPanel(LFGParentFrame)
    else ns.Print("the Looking for Group window isn't available here.") end
end

---------------------------------------------------------------------------------------------------
-- Plan tab
---------------------------------------------------------------------------------------------------

---Small coloured tags after a quest name: dungeon, attunement, new content, gear upgrade.
local function tags(t)
    local s = t.suggested
    local out = {}
    local dungeon = s and s.dungeon
    if dungeon then out[#out + 1] = c("tag", "[" .. dungeon .. "]") end
    if s and s.chainFor then out[#out + 1] = c("tag", "[for " .. s.chainFor .. "]") end
    if s and s.later then out[#out + 1] = c("blue", "for later" .. (s.readyAt and (", at " .. s.readyAt) or "")) end
    if t.attunement then out[#out + 1] = c("tag", "[" .. t.attunement .. "]") end
    if t.isNew then out[#out + 1] = c("new", "NEW") end
    if t.times then out[#out + 1] = c("white", "x" .. t.times) end
    if t.unlockedAt then out[#out + 1] = c("new", "at level " .. t.unlockedAt) end
    if t.source then out[#out + 1] = c("blue", t.source) end
    if t.shuttle then
        out[#out + 1] = c("blue", string.format("%s trip%s to %s and back", tostring(t.remaining or 1),
            (t.remaining or 1) == 1 and "" or "s", t.shuttle.to or "the quest giver"))
    end
    local f = t.farmPart
    if f then
        out[#out + 1] = c("blue", f.of == 1 and string.format("farm %d here", f.total)
            or f.finish and string.format("finish here (about %d)", t.remaining)
            or string.format("about %d here, while you're here", t.remaining))
    end
    local gear = t.gear or (s and s.gear)
    if gear then
        out[#out + 1] = c("gear", gear.percent and string.format("+%.0f%%", gear.percent * 100) or "+gear")
    end
    return #out > 0 and ("  " .. table.concat(out, " ")) or ""
end

---Tooltip lines for a gear reward (see Rec.RewardValue).
local function gearLines(tip, gear)
    if not gear then return end
    if gear.percent then
        tip[#tip + 1] = c("gear", string.format("Reward %s: %.0f%% upgrade for %s (Pawn)", gear.name, gear.percent * 100,
            gear.scale or "your build"))
    end
    if gear.pick then
        tip[#tip + 1] = c("gear", string.format("Reward %s: a GearQuest pick for your %s", gear.name,
            tostring(gear.pick.slot or "gear"):lower()))
    end
end

---Why Quest Log Router added a quest to your plan (see Rec.Suggest).
local function suggestionLines(tip, s)
    if s.later then
        tip[#tip + 1] = c("blue", "Pick it up now while you're here: you won't likely pass this way again.")
        tip[#tip + 1] = s.readyAt and string.format("You'll be able to do it from about level %d.", s.readyAt)
            or "You'll be able to do it in a few levels."
    else
        tip[#tip + 1] = c("blue", "Added to your plan: worth picking up on the way.")
    end
    if s.giver then tip[#tip + 1] = "Given by " .. s.giver .. (s.areaId and (" in " .. ns.Source.ZoneName(s.areaId)) or "") end
    if s.attunement then tip[#tip + 1] = c("tag", "Next step toward " .. s.attunement .. ".") end
    if s.dungeon then tip[#tip + 1] = c("tag", "A " .. s.dungeon .. " quest: pick it up now, do it in the run.") end
    if s.chainFor then
        tip[#tip + 1] = c("tag", "Opens " .. (s.chainQuest and ("\"" .. s.chainQuest .. "\", ") or "") .. "a " .. s.chainFor
            .. " quest" .. (ns.IsRun({name = s.chainFor}) and " for your run." or "."))
    end
    if s.isNew then tip[#tip + 1] = c("new", "New in WoW Forever: ranked higher.") end
    if s.xp and s.xp > 0 then tip[#tip + 1] = string.format("About %s XP", thousands(s.xp)) end
    if s.gear then tip[#tip + 1] = c("gear", "Ranked higher for its gear reward.") end
    if s.startDistance then tip[#tip + 1] = "Extra travel it adds: about " .. travelTime(s.detour) end
end

local function stepTooltip(step)
    local t = step.task
    local tip = {t.name}
    if t.kind == "dungeon" then
        tip[#tip + 1] = "The dungeon at your level to run next: its quests are picked up on the way here."
        for _, q in ipairs(t.dungeon.inLog) do tip[#tip + 1] = c("green", "In your log: ") .. questName(q.name, q.level) end
        for _, q in ipairs(t.dungeon.available) do tip[#tip + 1] = c("blue", "Picked up on the way: ") .. questName(q.name, q.level) end
        for _, name in ipairs(t.inside or {}) do tip[#tip + 1] = c("blue", "Picked up inside: ") .. name end
        if t.dungeon.lastChance then tip[#tip + 1] = c("warn", "You're at the top of its level range: run it soon.") end
        tip[#tip + 1] = "Click for details."
        return tip
    end
    if t.kind == "trainer" then
        return {"Train new abilities", "You have new abilities to learn at your class trainer" .. (t.who and (", " .. t.who) or "") .. "."}
    end
    if t.kind == "corpse" then
        return {t.name, t.state == "ghost" and "You're a ghost: the route goes on from your corpse once you're alive again."
            or "You're dead: release and run back here, or take a resurrection. The route goes on from here."}
    end
    if t.kind == "hearth" then
        return {"Hearth to " .. tostring(t.name), "Use your Hearthstone here: it takes you to " .. tostring(t.name)
            .. " faster than travelling, or lets you hand in finished quests there sooner and free quest log room."}
    end
    if t.kind == "bank" then
        tip[#tip + 1] = tostring(t.text) .. ": " .. tostring(t.name) .. " needs it with you, and it's in your bank."
        return tip
    end
    if t.kind == "flightpath" then
        tip[#tip + 1] = "A flight path you don't have yet, close to your route. Talk to " .. tostring(t.who)
            .. " to learn it: later trips can fly from here."
        return tip
    end
    if t.kind == "turnin" then
        tip[#tip + 1] = (t.ready and "Ready to hand in" or "Hand in after the objectives") .. (t.who and (" to " .. t.who) or "")
        for _, need in ipairs(t.offRoute or {}) do tip[#tip + 1] = c("warn", "Before that: " .. need) end
    elseif t.kind == "pickup" and not t.suggested then
        tip[#tip + 1] = "Follow-up of " .. (t.from or "a quest in your log") .. (t.who and (", from " .. t.who) or "")
        tip[#tip + 1] = "Not in your log yet: planned so you don't have to come back later."
    elseif t.kind == "pickup" then
        tip[#tip + 1] = "Pick it up" .. (t.who and (" from " .. t.who) or "")
    else
        tip[#tip + 1] = (t.text or "Objective") .. (t.progress and (" (" .. t.progress .. ")") or "")
        if t.need and t.need.kind == "item" and t.need.drops and #t.need.drops > 0 and not t.bought then
            local names = {}
            local rates = t.need.dropRates or {}
            for _, m in ipairs(t.mainDrops or t.need.drops) do
                names[#names + 1] = m.name .. (rates[m.id] and string.format(" (%.0f%%)", rates[m.id]) or "")
            end
            tip[#tip + 1] = "Drops from: " .. table.concat(names, ", ")
        end
        if t.projected and not t.suggested then tip[#tip + 1] = "Part of a follow-up quest you will be offered." end
    end
    if t.leadsAway then tip[#tip + 1] = "Its work continues in " .. ns.Source.ZoneName(t.leadsTo) .. "." end
    if t.attunement then tip[#tip + 1] = c("tag", "Step toward " .. t.attunement .. ".") end
    if t.isNew then tip[#tip + 1] = c("new", "New in WoW Forever.") end
    gearLines(tip, t.gear or (t.suggested and t.suggested.gear))
    if t.suggested then suggestionLines(tip, t.suggested) end
    tip[#tip + 1] = "Click for details."
    return tip
end

-- Shift-click a quest to leave it out of the plan: for now, or for good.
-- Only a field of StaticPopupDialogs is set, never the global itself: writing the global (even to its
-- own value) taints it, and every popup and the Esc menu after that are blocked as if Quest Log Router ran them.
local skipDialog = {
    text = "Leave %s out of your plan?\n\nFor now: for " .. ns.Recommender.SKIP_MINUTES
        .. " minutes (say, an escort whose NPC isn't there yet).\nNever show: until you bring it back from the Plan tab or the settings.",
    button1 = "For now", button3 = "Never show", button2 = CANCEL or "Cancel",
    OnAccept = function(_, data) if data then ns.SkipQuest(data.questId, data.name, false) end end,
    OnAlt = function(_, data) if data then ns.SkipQuest(data.questId, data.name, true) end end,
    timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
}
if type(StaticPopupDialogs) == "table" then StaticPopupDialogs.QUESTLOGROUTER_SKIP = skipDialog end

---Asks whether to skip a quest for now or for good.
function UI.AskSkip(questId, name)
    if not questId then return end
    name = name or ns.Source.QuestName(questId) or ("quest " .. questId)
    if StaticPopup_Show then
        StaticPopup_Show("QUESTLOGROUTER_SKIP", name, nil, {questId = questId, name = name})
    else
        ns.SkipQuest(questId, name, false)
    end
end

-- A click that opens the quest, or with Shift held asks whether to skip it.
local function orSkip(questId, name, open)
    return function()
        if IsShiftKeyDown and IsShiftKeyDown() then UI.AskSkip(questId, name) else open() end
    end
end
UI.OrSkip = orSkip

-- "  from Drysnap Crawler, Drysnap Pincer": which mobs an item comes from, so the stop says what to kill.
local function dropsFrom(t)
    local need = t.need
    if t.bought or not need or need.kind ~= "item" or not need.drops or #need.drops == 0 then return "" end
    local names, seen = {}, {}
    for _, m in ipairs(t.mainDrops or need.drops) do
        if m.name and not seen[m.name] then
            seen[m.name] = true
            names[#names + 1] = m.name
        end
    end
    if #names == 0 then return "" end
    local more = #names > 2 and (" +" .. (#names - 2)) or ""
    return c("grey", "  from " .. names[1] .. (names[2] and (", " .. names[2]) or "") .. more)
end

local VERB_TEXT = {pickup = "pick up", turnin = "hand in", objective = "do", dungeon = "run", flightpath = "learn the flight path",
    bank = "take from the bank"}

local function addStep(step, stop)
    local t = step.task
    local questId, areaId = t.questId, stop.loc.areaId
    local spec = {indent = 1, tooltip = stepTooltip(step), height = 20,
        onClick = function() UI.Select({kind = "quest", questId = questId, task = t, areaId = areaId}) end}
    if t.kind == "dungeon" then
        local d = t.dungeon
        local n = #d.inLog + #d.available
        spec.icon, spec.iconSize = d.icon or ICON.dungeon, 14
        spec.text = c("tag", "Run " .. t.name) .. c("grey", string.format("  %d quest%s", n, n == 1 and "" or "s"))
            .. (t.inside and c("blue", string.format("  +%d to pick up inside", #t.inside)) or "")
        local name = t.name
        spec.onClick = function() UI.Select({kind = "dungeon", name = name}) end
    elseif t.kind == "trainer" then
        spec.icon = ICON.turnin
        spec.text = c("blue", "Train new abilities") .. (t.who and c("grey", "  " .. t.who) or "")
        spec.onClick = function() openMap(areaId) end
    elseif t.kind == "bank" then
        spec.icon = ICON.turnin
        spec.text = c("blue", tostring(t.text)) .. c("grey", "  for " .. tostring(t.name))
    elseif t.kind == "flightpath" then
        spec.icon = ICON.flight
        spec.text = c("blue", "Learn the flight path") .. (t.who and c("grey", "  " .. t.who) or "")
        spec.onClick = function() openMap(areaId) end
    elseif t.kind == "corpse" then
        spec.icon = ICON.objective
        spec.text = c("warn", tostring(t.name)) .. c("grey", "  then the route")
        spec.onClick = function() openMap(areaId) end
    elseif t.kind == "hearth" then
        spec.icon = ICON.flight
        spec.text = c("blue", "Hearth to " .. tostring(t.name)) .. c("grey", "  use your Hearthstone")
    elseif t.kind == "pickup" then
        spec.icon = ICON.pickup
        spec.text = questName(t.name, t.level) .. (t.who and c("grey", "  " .. t.who) or "") .. tags(t)
    elseif t.kind == "turnin" then
        spec.icon = ICON.turnin
        spec.text = questName(t.name, t.level) .. (t.who and c("grey", "  " .. t.who) or "") .. tags(t)
            .. (t.offRoute and c("warn", "  " .. t.offRoute[1] .. " first") or "")
        if not t.ready then spec.right = c("grey", "after") end
    else
        spec.icon = ICON.objective
        spec.text = questName(t.text or "Objective", t.level) .. dropsFrom(t) .. tags(t)
        spec.right = t.progress
    end
    if questId and t.kind ~= "dungeon" and t.kind ~= "flightpath" then
        spec.onClick = orSkip(questId, t.name, spec.onClick)
        spec.tooltip[#spec.tooltip + 1] = c("grey", "Shift-click to skip this quest, for now or for good.")
    end
    addRow(spec)
end

---The top of the Plan tab: your level and XP bar, time to the next level, the dungeon to run.
---Is the dungeon's entrance one of the route's stops?
function UI.RouteHasDungeon(plan)
    for _, stop in ipairs(plan.stops or {}) do
        for _, step in ipairs(stop.steps) do
            if step.task.kind == "dungeon" then return true end
        end
    end
    return false
end

-- The top of the Route section: what the route is, what it's worth, and the run you chose.
local legFoldedRef -- set below (the areas folded or open)
local function summary(plan)
    local stops = plan.stops or {}
    local legs = UI.Legs(stops)
    local p = plan.xp
    local bits = {string.format("%d stop%s", #stops, #stops == 1 and "" or "s")}
    if #legs > 1 then bits[#bits + 1] = string.format("in %d areas", #legs) end
    bits[#bits + 1] = "about " .. duration(UI.LegsSeconds(legs))
    if p and p.endLevel and p.endLevel > (plan.level or 0) then bits[#bits + 1] = "to level " .. p.endLevel end
    if p and p.xpPerHour then bits[#bits + 1] = thousands(p.xpPerHour) .. " XP an hour" end
    local guided = ns.Waypoint and ns.Waypoint.Following and ns.Waypoint.Following()
    local allOpen = true
    for li = 1, #legs do
        local folded = legFoldedRef and legFoldedRef[legs[li].key]
        if folded == nil then folded = li > 2 end
        if folded then allOpen = false end
    end
    local actions = {}
    if #stops > 0 then
        actions[#actions + 1] = {guided and "Guiding" or "Guide route", function() guideFrom(stops, 1) end, "primary"}
    end
    if #legs > 2 then
        actions[#actions + 1] = {allOpen and "Fold all" or "Open all", function()
            for li = 1, #legs do legFoldedRef[legs[li].key] = allOpen end
            UI.Render(lastPlan)
        end}
    end
    addRow({text = c("head", "Route"), font = "big", height = 30, actions = actions})
    addRow({text = c("grey", table.concat(bits, " · ")), height = 18,
        tooltip = p and {"This route", string.format("About %s XP: %s from hand-ins, %s from about %d kills.",
            thousands(p.totalXP), thousands(p.questXP), thousands(p.mobXP + p.restedBonus), p.kills),
            p.pace and string.format("Kill time from your last %d fights: %.0f s a kill.", p.pace.fights, p.pace.secondsPerKill)
                or string.format("Using %d s a kill until Quest Log Router has timed 5 of your fights.", ns.Recommender.SECONDS_PER_KILL)} or nil})
    if plan.questLogRoom and plan.questLogRoom <= 0 then
        addRow({text = c("warn", string.format("Quest log full (%d of %d): no new quests suggested. See Quest log.",
            #(plan.log or {}), plan.questLogMax or 0)), height = 18, onClick = function() UI.ShowTab("log") end})
    end
    if plan.death then
        addRow({text = c("warn", plan.death.corpse
            and "You're dead: back to your body first. The route goes on from there."
            or "You're dead: get back to your body first (the game won't say where it is)."), height = 18})
    end
    local trip = ns.Transit and ns.Transit.Trip()
    if trip then
        local what = trip.kind == "flight" and "flight" or trip.kind
        addRow({icon = ICON.flight, text = c("blue", "Planned from where your " .. what .. " lands: " .. tostring(trip.name)), height = 18})
    end
    local target = plan.dungeonTarget
    if target then
        local focused = ns.IsRun(target)
        local n = #(target.available or {}) + #(target.inLog or {}) + #(target.chain or {}) + #(target.chainInLog or {})
        gap(6)
        addRow({
            bg = focused and "runBg" or "panel", edge = focused and "run" or nil, height = 40, indent = 0,
            icon = target.icon or ICON.dungeon, iconSize = 22,
            text = c("tag", focused and "YOUR RUN · FIRST" or "DUNGEON AT YOUR LEVEL") .. "\n" .. c("head", target.name)
                .. c("grey", UI.RouteHasDungeon(plan) and string.format("  %d quest%s, in your route", n, n == 1 and "" or "s")
                    or "  entrance not known"),
            tooltip = {target.name, focused and "You chose to run it: its quests, and the chains that open more of them, come first, then the entrance."
                or "The plan picks up its quests and takes you to the entrance. Plan run (in Goals) puts it first.", "Click for details."},
            actions = focused and {{"Stop run", function() ns.SetDungeonFocus(nil) end}, {"Find group", openGroupFinder, "run"}}
                or {{"Plan run", function() ns.SetDungeonFocus(target.areaId, target.name) end, "run"}},
            onClick = function() UI.Select({kind = "dungeon", name = target.name}) end,
        })
    end
    gap(6)
end

-- Areas of the route ("legs"), folded or not for this session. The key is where the leg starts, so
-- the choice survives re-plans that keep the same areas.
local legFolded = {}
legFoldedRef = legFolded
local LEG_GAP = 400 -- yards between stops that start a new area

local function stopSeconds(stop)
    if stop.travelSeconds then return stop.travelSeconds end
    if stop.eta then return stop.eta end
    if (stop.travel or 0) >= ns.Geo.CROSS_CONTINENT_COST then return 0 end
    return (stop.travel or 0) / ns.Geo.groundSpeed
end

---The route cut into areas: consecutive stops less than LEG_GAP apart.
---@return table[] {first, last, name, key, seconds, quests = {names}}
function UI.Legs(stops)
    local legs = {}
    for i, stop in ipairs(stops) do
        local leg = legs[#legs]
        local prev = stops[i - 1]
        local near = prev and prev.loc.inst == stop.loc.inst and ns.Geo.Straight(prev.loc, stop.loc) < LEG_GAP
        if not leg or not near then
            local _, name = placeText(stop.loc)
            local x, y_ = ns.Source.ToZone(stop.loc)
            leg = {first = i, name = x and string.format("%s (%.0f, %.0f)", name, x, y_) or name, seconds = 0,
                travel = 0, work = 0, kills = 0, quests = {}, seen = {},
                key = string.format("%s:%d:%d", tostring(stop.loc.inst), math.floor(stop.loc.x / 200), math.floor(stop.loc.y / 200))}
            legs[#legs + 1] = leg
        end
        leg.last = i
        -- Getting there, plus the time there: talking, and killing or collecting what the quests ask
        -- (at your measured kill speed, see Rec.EstimateXP).
        leg.travel = leg.travel + stopSeconds(stop)
        leg.work = leg.work + (stop.workSeconds or 0)
        leg.kills = leg.kills + (stop.kills or 0)
        leg.seconds = leg.travel + leg.work
        for _, step in ipairs(stop.steps) do
            local t = step.task
            local key = t.questId or t.name
            if key and not leg.seen[key] then
                leg.seen[key] = true
                leg.quests[#leg.quests + 1] = tostring(t.name)
            end
        end
    end
    return legs
end

function UI.LegsSeconds(legs)
    local total = 0
    for _, leg in ipairs(legs) do total = total + leg.seconds end
    return total
end

local function legOpen(leg, index)
    local folded = legFolded[leg.key]
    if folded == nil then return index <= 2 end
    return not folded
end

local levelUpAt = {} -- stop index -> the level you reach there (from Rec.EstimateXP)

local function renderStop(stops, i)
    local stop = stops[i]
    local place = placeText(stop.loc)
    local legTime = legTimeText(stop)
    local tip = {place, "Travel from the previous stop: " .. legTime}
    if (stop.workSeconds or 0) > 0 then
        tip[#tip + 1] = "Time here: about " .. duration(stop.workSeconds)
            .. ((stop.kills or 0) > 0 and string.format(" (about %d kills at your pace)", stop.kills) or "")
    end
    tip[#tip + 1] = "Click for details and to be guided from here."
    local picked = selection and selection.kind == "stop" and selection.index == i
    addRow({
        text = c("dim", i .. "   ") .. c("place", place), font = "body",
        right = c("grey", legTime .. ((stop.workSeconds or 0) >= 60 and (" + " .. duration(stop.workSeconds) .. " there") or "")),
        tooltip = tip, height = 22, bg = picked and "selected" or nil, edge = picked and "blue" or nil,
        onClick = function() UI.Select({kind = "stop", index = i}) end,
    })
    if stop.crossing then
        addRow({indent = 1, icon = ICON.flight, text = c("blue", "Cross the sea to " .. ns.Source.ZoneName(stop.loc.areaId)
            .. " (boat or zeppelin)"), tooltip = {"This stop is on another continent.",
            "Shortest Path Forever finds the boat or zeppelin when it guides you there."}})
    elseif stop.flight then
        addRow({indent = 1, icon = ICON.flight, text = c("blue", "Fly " .. tostring(stop.flight.from.name) .. " to " .. tostring(stop.flight.to.name)),
            tooltip = {"Go to the flight master at " .. tostring(stop.flight.from.name) .. " first, and fly to "
                .. tostring(stop.flight.to.name) .. "."}})
    elseif stop.danger then
        addRow({indent = 1, text = c("warn", "Go around " .. ns.Source.ZoneName(stop.danger.areaId)
            .. " (mobs around level " .. stop.danger.level .. ")"),
            tooltip = {"The straight way here runs through " .. ns.Source.ZoneName(stop.danger.areaId) .. ",",
                "far above your level, and no flight path you know goes around it."}})
    end
    for _, step in ipairs(stop.steps) do addStep(step, stop) end
    if levelUpAt[i] then
        addRow({indent = 1, text = c("new", "Level " .. levelUpAt[i] .. " here"), height = 15,
            tooltip = {"You should reach level " .. levelUpAt[i] .. " at this stop.",
                "Hand-ins are ordered so quests that would pay less after it are done before, when that costs little extra travel."}})
    end
end

local function renderPlan(plan)
    summary(plan)
    local stops = plan.stops
    if #stops == 0 then
        addRow({text = c("grey", "Nothing left to do nearby in your quest log."), indent = 1})
    end
    -- Every stop of the route, in legs: stops close together are one area, under a header saying
    -- where it is, how many stops and quests, and how long. Fold an area to see the whole route at a
    -- glance; the first two are open.
    -- Guidance started past stop 1: say which stops it skips, and offer the whole route.
    local from = ns.Waypoint and ns.Waypoint.GuidedFrom(stops)
    if from and from > 1 then
        addRow({text = c("label", string.format("Guiding from stop %d: %s skipped.", from,
            from == 2 and "stop 1" or ("stops 1-" .. (from - 1)))),
            right = c("blue", "Guide all"), height = 16,
            tooltip = {"Shortest Path Forever is guiding you from the stop you clicked.", "Click to guide the whole route from stop 1."},
            onClick = function() guideFrom(stops, 1) end})
    end
    levelUpAt = {}
    for _, u in ipairs(plan.xp and plan.xp.levelUps or {}) do levelUpAt[u.stop] = u.level end
    local legs = UI.Legs(stops)
    for li, leg in ipairs(legs) do
        local open = legOpen(leg, li)
        local quests = {}
        for _, name in ipairs(leg.quests) do quests[#quests + 1] = name end
        gap(6)
        addRow({
            bg = "panel", height = open and 26 or 40,
            icon = open and ICON.minus or ICON.plus, iconSize = 10, font = "heading",
            text = c("head", leg.name) .. c("dim", leg.first == leg.last and string.format("  stop %d", leg.first)
                or string.format("  stops %d-%d", leg.first, leg.last))
                .. (open and "" or ("\n" .. c("grey", (#quests > 4 and (table.concat({quests[1], quests[2], quests[3]}, ", ") .. string.format(" +%d", #quests - 3))
                    or table.concat(quests, ", "))))),
            right = c("grey", duration(leg.seconds)),
            tooltip = {leg.name, string.format("%d quest%s: %s", #quests, #quests == 1 and "" or "s", table.concat(quests, ", ")),
                string.format("About %s: %s getting there and between stops, %s there%s.", duration(leg.seconds),
                    duration(leg.travel), duration(leg.work), leg.kills > 0 and string.format(" (about %d kills)", leg.kills) or ""),
                open and "Click to fold." or "Click to show its stops."},
            onClick = function()
                legFolded[leg.key] = open
                UI.Render(lastPlan)
            end,
        })
        if open then
            for i = leg.first, leg.last do renderStop(stops, i) end
        end
    end
    if #plan.elsewhere > 0 then
        local zones, seen = {}, {}
        for _, stop in ipairs(plan.elsewhere) do
            local z = ns.Source.ZoneName(stop.loc.areaId)
            if not seen[z] then seen[z] = true; zones[#zones + 1] = z end
        end
        local tip = {"After this route: a trip to another continent"}
        for _, stop in ipairs(plan.elsewhere) do
            for _, step in ipairs(stop.steps) do
                local t = step.task
                tip[#tip + 1] = string.format("%s: %s %s", ns.Source.ZoneName(stop.loc.areaId), VERB_TEXT[t.kind] or t.kind,
                    tostring(t.text or t.name))
            end
        end
        addRow({text = c("grey", "Then another continent: " .. table.concat(zones, ", ")), indent = 1, tooltip = tip})
    end
    if not ns.Recommender.zoneIndex then
        addRow({text = c("grey", "Reading the quest database: quests worth picking up will join the plan shortly."), indent = 1})
    end

end

-- Quest log: what's in your log and not planned, and why; what to abandon; what you skipped.
local function renderLog(plan)
    local log = plan.log or {}
    local max = plan.questLogMax
    gap(4)
    addRow({text = c("head", "Quest log"), font = "big", height = 26})
    addRow({text = c("grey", string.format("%d quests%s%s", #log, max and (" of " .. max) or "",
        plan.logPeak and string.format(" · at its fullest along the route: %d", plan.logPeak) or "")), height = 18})
    if max and max > 0 then
        addRow({bar = {value = #log, max = max, r = 0.55, g = 0.82, b = 0.49}, height = 8})
    end
    local info = plan.info
    local notNow = info.notNow or {}
    if #notNow > 0 and section("notNow", "Not now", #notNow, "in your log, not planned", true) then
        local label = {hard = "too hard", skill = "needs a gathering skill", group = "needs a group",
            unknown = "can't get what it needs", dungeon = "needs the dungeon run"}
        for _, n in ipairs(notNow) do
            local q = n.quest
            local tip = {q.name, "Left out of the plan: " .. label[n.status] .. "."}
            for _, r in ipairs(n.reasons) do tip[#tip + 1] = c("warn", r) end
            tip[#tip + 1] = "It comes back once you can do it. Click to open it in your quest log."
            tip[#tip + 1] = c("grey", "Shift-click to skip it, for now or for good.")
            local questId = q.questId
            addRow({indent = 1, icon = ICON.objective, text = questName(q.name, q.level) .. c("grey", "  " .. (n.reasons[1] or label[n.status])),
                tooltip = tip, onClick = orSkip(questId, q.name, function() showQuest(questId) end)})
        end
    end
    local abandon = info.abandon or {}
    if #abandon > 0 and section("abandon", "Abandon", #abandon, "outlevelled, nothing needs them", true) then
        for _, q in ipairs(abandon) do
            local questId = q.questId
            addRow({indent = 1, icon = ICON.objective, text = questName(q.name, q.level) .. c("grey", "  grey to you now"),
                tooltip = {q.name, "You've outlevelled it: it gives next to no XP now.",
                    "No attunement, dungeon or key chain needs it, so it's only taking a quest log slot.",
                    "Click to open it in your quest log, where you can abandon it."},
                onClick = function() showQuest(questId) end})
        end
    end
    local skipped = ns.Recommender.SkippedList()
    if #skipped > 0 and section("skipped", "Skipped", #skipped, "left out by you", false) then
        local clockNow = time and time() or 0
        for _, sk in ipairs(skipped) do
            local questId, dungeon = sk.questId, sk.dungeon
            local when = sk.state == "dungeon" and "dungeon, and all its quests"
                or sk.state == "excluded" and "never shown"
                or string.format("back in %d min", math.max(1, math.ceil(((sk.untilTime or clockNow) - clockNow) / 60)))
            addRow({indent = 1, icon = dungeon and ICON.dungeon or ICON.objective, text = c("white", tostring(sk.name)) .. c("grey", "  " .. when),
                tooltip = {tostring(sk.name), dungeon and "You chose never to run this dungeon: its quests are left out."
                    or sk.state == "excluded" and "You chose never to see this quest."
                    or "You skipped it for now.", "Bring it back to plan it again."},
                actions = {{"Bring back", function()
                    if dungeon then ns.SkipDungeon(dungeon, false) else ns.UnskipQuest(questId) end
                end}}})
        end
    end
    if #info.unlocated > 0 then
        local tip = {"No location data"}
        for _, u in ipairs(info.unlocated) do tip[#tip + 1] = u.quest.name .. ": " .. (u.objective.text or "?") end
        addRow({text = c("grey", #info.unlocated .. " objective(s) with no known location"), indent = 1, tooltip = tip})
    end
    if #info.failed > 0 then
        local tip = {"Failed quests"}
        for _, q in ipairs(info.failed) do tip[#tip + 1] = q.name end
        addRow({text = c("warn", #info.failed .. " failed quest(s): abandon and pick up again"), indent = 1, tooltip = tip})
    end

end

-- Where next: every zone with quests left for you, sorted by XP an hour, total XP, level or number of quests.
local ZONE_SORT_LABELS = {xph = "XP/h", xp = "Total XP", level = "Level", quests = "Quests"}

-- Zones and dungeons you chose to leave off this page (shift-click), kept between sessions.
local function zoneKey(zone) return zone.dungeon and ("dungeon:" .. tostring(zone.name)) or ("zone:" .. tostring(zone.areaId)) end

local function renderZones(plan)
    gap(4)
    addRow({text = c("head", "Where next"), font = "big", height = 26})
    local z = plan.zones
    ns.settings.skippedZones = ns.settings.skippedZones or {}
    local skippedZones = ns.settings.skippedZones
    local zones = {}
    for _, zone in ipairs(z and z.zones or {}) do
        if not skippedZones[zoneKey(zone)] then zones[#zones + 1] = zone end
    end
    if #zones > 0 then
        local sortBy = ZONE_SORT_LABELS[ns.settings.zoneSort] and ns.settings.zoneSort or "xph"
        local actions = {}
        for _, key in ipairs(ns.Recommender.ZONE_SORTS) do
            actions[#actions + 1] = {ZONE_SORT_LABELS[key], function()
                ns.settings.zoneSort = key
                ns.Recommender.SortZones(z.zones, key)
                UI.Render(lastPlan)
            end, key == sortBy and "primary" or "plain"}
        end
        addRow({text = c("grey", "Sort by"), height = 26, actions = actions})
        local note = z.moveOn and "time to move on" or string.format("%s: %d left", z.current.name, z.current.count)
        local title = (z.level and z.level > (plan.level or 0)) and ("Zones at level " .. z.level) or "Zones"
        if section("zones", title, #zones, note, true) then
            for _, zone in ipairs(zones) do
                local range = zone.minLevel == zone.maxLevel and tostring(zone.minLevel) or (zone.minLevel .. "-" .. zone.maxLevel)
                local extra = {}
                if zone.dungeon then extra[#extra + 1] = c("grey", "dungeon") end
                if zone.here then extra[#extra + 1] = c("green", "you're here") end
                if zone.newCount and zone.newCount > 0 then extra[#extra + 1] = c("new", zone.newCount .. " new") end
                if zone.onRoute then extra[#extra + 1] = c("grey", "on your route") end
                if zone.otherContinent then extra[#extra + 1] = c("grey", "other continent") end
                local areaId = zone.mapAreaId or zone.areaId
                local inLog = zone.logCount or 0
                local countText = string.format("%d quests%s", zone.count, inLog > 0 and (" (" .. inLog .. " in your log)") or "")
                gap(6)
                addRow({bg = "panel", icon = zone.dungeon and (ICON.dungeon or ICON.zone) or ICON.zone, iconSize = 22, height = 44, font = "heading",
                    text = c("white", zone.name) .. "\n" .. c("grey", string.format("%s, level %s", countText, range)
                        .. (zone.levelIn and (" · a level in " .. duration(zone.levelIn)) or ""))
                        .. (#extra > 0 and ("\n" .. table.concat(extra, ", ")) or ""),
                    right = zone.xpPerHour and (c("green", thousands(zone.xpPerHour) .. " XP/h") .. "\n"
                        .. c("grey", thousands(zone.xp or 0) .. " XP")) or nil,
                    tooltip = {zone.name, string.format("%d you can pick up%s, %d in your log", zone.count - inLog,
                        z.level and (" at level " .. z.level) or "", inLog),
                        "Quest levels " .. range .. " (up to orange; red ones are too hard to start and aren't counted). Quests in your log count where their work is left, with no giver to walk to; complete ones just for the hand-in.",
                        string.format("Doing them, lowest first: about %s XP (hand-ins and kills) in about %s%s",
                            thousands(zone.xp or 0), duration(zone.seconds), (zone.endLevel and z.level and zone.endLevel > z.level)
                            and (", reaching level " .. zone.endLevel) or ""),
                        string.format("Getting there: about %s. XP an hour counts it, and the travel between the quests' givers, work and hand-ins.",
                            duration(zone.travel or 0)),
                        "Quests you've outlevelled by the time you get to them count for less.",
                        "Click to open its map. Shift-click to leave it off this list.",
                        zone.dungeon and string.format("Dungeon quests, wherever you pick them up: %d minutes for the run, plus the trips to their givers. Kill XP is a group of five's share.", ns.Recommender.DungeonRunMinutes(zone.name)) or nil},
                    onClick = function()
                        if IsShiftKeyDown and IsShiftKeyDown() then
                            skippedZones[zoneKey(zone)] = zone.name
                            UI.Render(lastPlan)
                        else
                            openMap(areaId)
                        end
                    end})
            end
        end
    end
    local hidden = {}
    for key, name in pairs(skippedZones) do hidden[#hidden + 1] = {key = key, name = tostring(name)} end
    table.sort(hidden, function(a, b) return a.name < b.name end)
    if #hidden > 0 and section("zonesSkipped", "Left off", #hidden, nil, false) then
        for _, h in ipairs(hidden) do
            addRow({indent = 1, icon = h.key:find("^dungeon:") and ICON.dungeon or ICON.zone, text = c("white", h.name),
                tooltip = {h.name, "You left this off Where next.", "Bring it back to list it again."},
                actions = {{"Bring back", function()
                    skippedZones[h.key] = nil
                    UI.Render(lastPlan)
                end}}})
        end
    end
    if #zones == 0 and #hidden > 0 and z and #(z.zones or {}) > 0 then
        addRow({text = c("grey", "Every zone with quests for you is left off. Bring one back under Left off."), height = 32})
    elseif #zones == 0 then
        addRow({text = c("grey", "Quest Log Router is still reading the quest database, or no zone at your level has quests left."), height = 32})
    end
end

---------------------------------------------------------------------------------------------------
-- Dungeons tab
---------------------------------------------------------------------------------------------------

local function questRow(q, label, extra)
    local icon = (q.state == "log" and ICON.turnin) or (q.state == "available" and ICON.pickup) or ICON.objective
    local text
    if q.state == "locked" then
        text = c("dim", q.name .. "  (" .. (q.why or "later") .. ")")
    elseif q.state == "done" then
        text = c("dim", q.name .. "  done")
    else
        text = questName(q.name, q.level) .. (q.giver and q.state == "available" and c("grey", "  " .. q.giver
            .. (q.giverArea and (", " .. ns.Source.ZoneName(q.giverArea)) or "")) or "")
    end
    local tip = {q.name}
    if q.state == "log" then tip[#tip + 1] = "In your quest log: do it in the run."
    elseif q.state == "available" then
        tip[#tip + 1] = "Pick it up before you go: " .. (q.giver or "?") .. (q.giverArea and (" in " .. ns.Source.ZoneName(q.giverArea)) or "") .. "."
    elseif q.state == "locked" then tip[#tip + 1] = "Not offered to you yet: " .. (q.why or "?") .. "."
    end
    if extra then tip[#tip + 1] = extra end
    tip[#tip + 1] = "Click to show it on the map."
    local questId, area = q.questId, q.giverArea
    addRow({indent = 1, icon = icon, text = text, right = label, tooltip = tip,
        onClick = function() showQuest(questId, area) end})
end

---"~3 h 20 min" once Quest Log Router knows your real pace and it's less than half a day away; otherwise how
---many levels away, which is what you can actually plan with.
local function waitText(plan, seconds, levels)
    local rate = plan.rate
    if seconds and rate and rate.source == "recent" and seconds <= 12 * 3600 then return "~" .. duration(seconds) end
    if not levels or levels <= 0 then return nil end
    return levels == 1 and "1 level away" or (levels .. " levels away")
end
UI.WaitText = waitText

---One dungeon quest, as the thing to do about it now. A quest behind a chain shows the chain's next
---step instead, with the quest it unlocks. Clicking opens it in the Dungeon Journal when that's loaded.
local function dungeonQuestRow(d, q)
    local journal = d.journal and ns.Providers.OpenJournal
    local function open(questId, area)
        if journal and ns.Providers.OpenJournal(d.name, q.questId) then return end
        showQuest(questId, area)
    end
    local tip = {q.name}
    if q.pickup then tip[#tip + 1] = c("grey", "Picked up from: ") .. q.pickup end
    if q.turnin and q.turnin ~= q.pickup then tip[#tip + 1] = c("grey", "Handed in to: ") .. q.turnin end
    if q.note then tip[#tip + 1] = c("grey", q.note) end
    if q.state == "chain" then
        local s = q.nextStep
        tip[#tip + 1] = q.chainTotal and string.format("Unlocked by a chain: %d of %d steps done.", q.chainDone or 0, q.chainTotal)
            or "Unlocked by earlier quests."
        tip[#tip + 1] = (s.state == "log" and "Next step, in your log: " or "Next step: pick up ") .. s.name
            .. (s.giver and (" from " .. s.giver .. (s.giverArea and (", " .. ns.Source.ZoneName(s.giverArea)) or "")) or "")
        tip[#tip + 1] = journal and "Click to see the whole chain in the Dungeon Journal." or "Click to show the next step on the map."
        local stepId, area = s.questId, s.giverArea
        addRow({indent = 1, icon = s.state == "log" and ICON.turnin or ICON.pickup,
            text = questName(s.name, s.level) .. c("grey", "  starts ") .. questName(q.name, q.level),
            right = q.chainTotal and c("grey", string.format("step %d/%d", (q.chainDone or 0) + 1, q.chainTotal)) or nil,
            tooltip = tip,
            target = s.state == "available" and s.giver or nil,
            onClick = function() open(stepId, area) end})
        return
    end
    local giver = q.pickup or (q.giver and (q.giver .. (q.giverArea and (", " .. ns.Source.ZoneName(q.giverArea)) or "")))
    if q.state == "log" then
        tip[#tip + 1] = c("green", "In your quest log: do it in the run.")
    else
        tip[#tip + 1] = "Pick it up before you go."
    end
    tip[#tip + 1] = journal and "Click to open it in the Dungeon Journal." or "Click to show it on the map."
    local questId, area = q.questId, q.giverArea
    addRow({indent = 1, icon = q.state == "log" and ICON.turnin or ICON.pickup,
        text = questName(q.name, q.level) .. (q.state == "available" and giver and c("grey", "  " .. giver) or ""),
        right = q.state == "log" and c("green", "in log") or nil, tooltip = tip,
        onClick = function() open(questId, area) end})
end

local function renderDungeons(plan)
    local list = plan.dungeonOverview
    if not list then
        addRow({text = c("grey", "Reading the quest database...")})
        return
    end
    if #list == 0 then addRow({text = c("grey", "No dungeons at or near your level.")}) end
    local target = plan.dungeonTarget
    local level = plan.level or 0
    local headed = {}
    -- Dungeons you skip are listed apart, at the end.
    local visible, skippedList = {}, {}
    for _, d in ipairs(list) do
        if d.skipped then skippedList[#skippedList + 1] = d else visible[#visible + 1] = d end
    end
    for _, d in ipairs(visible) do
        local key = d.status == "now" and "now" or "soon"
        if not headed[key] then
            headed[key] = true
            gap(4)
            gap(8)
            addRow({text = c("dim", key == "now" and "AT YOUR LEVEL NOW" or "COMING UP"), font = "label", height = 18})
        end
        local ready, later, doneCount = {}, {}, 0
        for _, q in ipairs(d.quests) do
            if q.state == "done" then doneCount = doneCount + 1
            elseif q.state == "locked" then later[#later + 1] = q
            else ready[#ready + 1] = q end
        end
        local status
        if d.status == "soon" then
            status = c("blue", "at level " .. d.minLevel)
        elseif d.lastChance then
            status = c("warn", "last chance")
        else
            local left = d.maxLevel + 1 - level
            status = c("green", left == 1 and "1 level left" or (left .. " levels left"))
        end
        local isTarget = target and target.name == d.name
        local mine = ns.IsRun(d)
        local cleared = ns.Providers.DungeonCleared and ns.Providers.DungeonCleared(d.name)
        local where = d.location or (d.entranceAreaId and ns.Source.ZoneName(d.entranceAreaId))
        local inLog, toGet = 0, 0
        for _, q in ipairs(ready) do if q.state == "log" then inLog = inLog + 1 else toGet = toGet + 1 end end
        local bits = {}
        if inLog > 0 then bits[#bits + 1] = inLog .. " in your log" end
        if toGet > 0 then bits[#bits + 1] = toGet .. " to pick up" end
        if #later > 0 then bits[#bits + 1] = #later .. " unlock later" end
        if #d.quests == 0 then bits[#bits + 1] = "no quests for you: run it for the gear" end
        local picked = selection and selection.kind == "dungeon" and selection.name == d.name
        gap(6)
        addRow({
            bg = mine and "runBg" or (picked and "selected" or "panel"), edge = mine and "run" or (picked and "blue" or nil),
            icon = d.icon or ICON.dungeon, iconSize = 26, height = 52, font = "heading",
            text = c("head", d.name) .. (mine and c("tag", "  your run") or (isTarget and c("tag", "  in your route") or ""))
                .. (cleared and c("grey", "  cleared") or "") .. "\n"
                .. c("grey", string.format("Level %d-%d", d.minLevel, d.maxLevel) .. (where and (" · " .. where) or "")) .. "\n"
                .. c("dim", table.concat(bits, " · ")),
            right = status,
            tooltip = {d.name, "Click for its quests and to plan a run."},
            onClick = function() UI.Select({kind = "dungeon", name = d.name}) end,
        })
    end
    if #skippedList > 0 and section("skippedDungeons", "Dungeons you skip", #skippedList, "their quests are left out", false) then
        for _, d in ipairs(skippedList) do
            local name = d.name
            addRow({indent = 1, icon = d.icon or ICON.dungeon, iconSize = 16, text = c("dim", name), height = 26,
                actions = {{"Bring back", function() ns.SkipDungeon(name, false) end}},
                onClick = function() UI.Select({kind = "dungeon", name = name}) end})
        end
    end
end

---------------------------------------------------------------------------------------------------
-- Attunements tab
---------------------------------------------------------------------------------------------------

local STEP_ICON = {
    Kill = "Interface\\TargetingFrame\\UI-TargetingFrame-Skull",
    Item = "Interface\\Icons\\INV_Misc_Bag_10",
}

---One of Attune's chains as a card: progress, what to do next, and a button to open it in Attune.
local function attuneCard(plan, a)
    local level = plan.level or 0
    local status
    if a.status == "done" then
        status = c("green", "done")
    elseif a.status == "ready" then
        status = c("green", a.percent .. "%")
    else
        local wait = waitText(plan, a.opensIn, (a.opensAt or level) - level)
        status = c("blue", "at " .. (a.opensAt or "?")) .. (wait and c("grey", ", " .. wait) or "")
    end
    local openAttune = function() ns.Providers.OpenAttune(a.id) end
    local tip = {a.name, (a.group or "") .. string.format(": %d of %d steps done", a.done, a.total)}
    for _, w in ipairs(a.waiting) do tip[#tip + 1] = c("grey", "Waiting: " .. w.name .. " (level " .. (w.gate or "?") .. ")") end
    tip[#tip + 1] = "Click to open it in Attune."
    gap(4)
    addRow({
        icon = a.icon or ICON.raid, iconSize = 28, height = 32, font = "GameFontNormal",
        text = c(a.status == "ready" and "gold" or "dim", a.name) .. "\n"
            .. c("grey", (a.group and (a.group:sub(1, 1) .. a.group:sub(2):lower()) or "") .. string.format(" · %d of %d steps", a.done, a.total)),
        right = status, tooltip = tip, onClick = openAttune,
    })
    if a.status == "done" then return end
    if a.total > 0 then
        addRow({indent = 1, bar = {value = a.done, max = a.total, r = 0.9, g = 0.7, b = 0.1}, height = 10, tooltip = tip})
    end
    for _, s in ipairs(a.next) do
        local icon, text, right, target = STEP_ICON[s.type] or ICON.objective, nil, nil, nil
        local where = s.location and s.location ~= "" and c("grey", "  " .. s.location) or ""
        if s.state == "pickup" then
            icon = ICON.pickup
            text = questName(s.name, s.level) .. c("grey", "  " .. (s.giver or "") .. (s.giverArea and (", " .. ns.Source.ZoneName(s.giverArea)) or ""))
            target = s.giver
        elseif s.state == "handin" or s.state == "log" then
            icon = ICON.turnin
            text = questName(s.name, s.level) .. where
            right = c("green", "in log")
        else
            local verb = s.type == "Kill" and "Kill " or (s.type == "Item" and "Get " or "")
            text = c("white", verb .. s.name) .. where
        end
        local questId, area = s.questId, s.giverArea
        addRow({indent = 1, icon = icon, text = text, right = right, target = target,
            tooltip = {s.name, s.type .. (s.location and s.location ~= "" and (" · " .. s.location) or ""),
                questId and "Click to show it on the map." or "Click to open the chain in Attune."},
            onClick = function()
                if questId then showQuest(questId, area) else openAttune() end
            end})
    end
    if a.status == "later" and #a.waiting > 0 then
        local w = a.waiting[1]
        addRow({indent = 1, icon = ICON.objective, text = c("dim", "Next: " .. w.name) .. c("grey", "  (level " .. (w.gate or "?") .. ")"),
            tooltip = tip, onClick = openAttune})
    end
    addRow({indent = 1, actions = {{"Attune", openAttune}}, height = 22})
end

local function renderAttuneOverview(plan, list)
    local groups = {ready = {}, later = {}, done = {}}
    for _, a in ipairs(list) do table.insert(groups[a.status], a) end
    if #groups.ready > 0 then
        addRow({text = c("dim", "ATTUNEMENTS READY FOR YOU"), font = "label", height = 18})
        for _, a in ipairs(groups.ready) do attuneCard(plan, a) end
    end
    if #groups.later > 0 then
        gap(6)
        table.sort(groups.later, function(x, y) return (x.opensAt or 99) < (y.opensAt or 99) end)
        if section("attLater", "Later", #groups.later, "not yet at your level", false) then
            for _, a in ipairs(groups.later) do attuneCard(plan, a) end
        end
    end
    if #groups.done > 0 then
        gap(6)
        if section("attDone", "Done", #groups.done, nil, false) then
            for _, a in ipairs(groups.done) do attuneCard(plan, a) end
        end
    end
end

local function renderAttunements(plan)
    if plan.attuneOverview then return renderAttuneOverview(plan, plan.attuneOverview) end
    local list = plan.attunementsAll
    if not list or #list == 0 then
        addRow({text = c("grey", "No attunement chains found for your character.")})
        return
    end
    local active, later, done = {}, {}, {}
    for _, a in ipairs(list) do
        if a.complete then done[#done + 1] = a elseif #a.next > 0 then active[#active + 1] = a else later[#later + 1] = a end
    end
    local function card(a, dim)
        local kind = a.kind == "raid" and "Raid attunement" or "Dungeon key"
        local status
        if a.complete then status = c("green", "done")
        elseif #a.next > 0 then status = c("green", "in progress")
        else
            local wait = waitText(plan, a.opensIn, (a.opensAt or 0) - (plan.level or 0))
            status = c("blue", "at " .. (a.opensAt or "?")) .. (wait and c("grey", ", " .. wait) or "")
        end
        gap(4)
        addRow({
            icon = a.icon or (a.kind == "raid" and ICON.raid or ICON.dungeon), iconSize = 28, height = 32, font = "GameFontNormal",
            text = c(dim and "dim" or "gold", a.name) .. "\n" .. c("grey", kind .. (a.total > 0 and string.format(" · %d of %d steps", a.done, a.total) or "")),
            right = status,
            tooltip = {a.name, kind, a.waitingOn and ("Next: " .. a.waitingOn.name .. " (level " .. (a.waitingOn.req or "?") .. ")") or nil},
        })
        if a.total > 0 and not a.complete then
            addRow({indent = 1, bar = {value = a.done, max = a.total, r = 0.9, g = 0.7, b = 0.1}, height = 10,
                tooltip = {string.format("%d of %d steps done", a.done, a.total)}})
        end
        for _, step in ipairs(a.next) do
            questRow(step, step.state == "log" and c("green", "in log") or nil, "Part of the " .. a.name .. " chain.")
        end
    end
    if #active > 0 then
        addRow({text = c("dim", "ATTUNEMENTS READY FOR YOU"), font = "label", height = 18})
        for _, a in ipairs(active) do card(a) end
    end
    if #later > 0 then
        gap(6)
        if section("attLater", "Later", #later, "not yet at your level", false) then
            for _, a in ipairs(later) do card(a, true) end
        end
    end
    if #done > 0 then
        gap(6)
        if section("attDone", "Done", #done, nil, false) then
            for _, a in ipairs(done) do card(a, true) end
        end
    end
end

---------------------------------------------------------------------------------------------------
-- Window
---------------------------------------------------------------------------------------------------

local TABS = {
    {key = "route", label = "Route"},
    {key = "goals", label = "Goals"},
    {key = "log", label = "Quest log"},
    {key = "zones", label = "Where next"},
    {key = "settings", label = "Settings"},
}
-- Older names (the tabs before the redesign, slash commands, other files).
local TAB_ALIAS = {plan = "route", dungeons = "goals", attunements = "goals"}

-- Before the first plan: say what's happening, so an empty window doesn't look stuck.
local loadingSince, loadingTicker
local function renderLoading()
    for i = 1, used do rows[i]:Hide() end
    used, y = 0, 0
    gap(10)
    local secs = loadingSince and math.floor((GetTime and GetTime() or 0) - loadingSince) or 0
    addRow({text = c("head", "Planning your route") .. c("grey", secs > 0 and string.format("  %d s", secs) or ""),
        font = "heading", height = 22})
    addRow({text = c("grey", "The first plan after logging in takes a few seconds while Quest Log Router reads "
        .. "your quest log and Questie's database. Later updates are quicker."), height = 44})
    content:SetHeight(math.max(y, 1))
end

---------------------------------------------------------------------------------------------------
-- Goals: dungeons, then attunements
---------------------------------------------------------------------------------------------------

local function renderGoals(plan)
    gap(4)
    addRow({text = c("head", "Goals"), font = "big", height = 26})
    addRow({text = c("grey", "Dungeons at your level and the attunements they lead to. Click one for its quests."), height = 18})
    renderDungeons(plan)
    gap(10)
    renderAttunements(plan)
end

---------------------------------------------------------------------------------------------------
-- Settings, inside the planner
---------------------------------------------------------------------------------------------------

local function setSetting(key, value, label)
    if ns.Options and ns.Options.Set then ns.Options.Set(key, value, label) else ns.settings[key] = value end
    if key == "guideShown" and ns.Guide then ns.Guide.Update(lastPlan) end
end
UI.SetSetting = setSetting

---A settings row: label and help on the left, a checkbox or a slider on the right.
local function settingRow(spec)
    local s = ns.settings
    local ctl = spec.check and {kind = "check", key = spec.check} or spec.slider
    local value = s[ctl.key]
    if ctl.kind == "check" then
        if value == nil then value = spec.default or false end
        value = value and true or false
    end
    local shown
    if ctl.kind == "slider" then
        local v = (tonumber(value) or ctl.min) * (ctl.scale or 1)
        shown = (ctl.step < 1 and string.format("%.1f", v) or tostring(math.floor(v + 0.5))) .. (ctl.unit or "")
    end
    addRow({
        text = c("head", spec.label) .. "\n" .. c("grey", spec.help or ""), height = 40, font = "body",
        control = {kind = ctl.kind, key = ctl.key, value = value, min = ctl.min, max = ctl.max, step = ctl.step,
            scale = ctl.scale, unit = ctl.unit, shown = shown, label = spec.label},
    })
end

local SETTINGS = {
    {title = "Route", rows = {
        {slider = {kind = "slider", key = "xpTravelSlack", min = 0, max = 0.2, step = 0.01, scale = 100, unit = "%"},
            label = "Extra travel for more XP an hour", help = "When the route levels you up, hand-ins move earlier if travel grows by no more than this."},
        {check = "learnFlightPaths", label = "Learn new flight paths on the way", help = "Adds a flight master you don't know when it's close to your route."},
        {slider = {kind = "slider", key = "flightPathDetour", min = 0, max = 1000, step = 50, unit = " yd"},
            label = "Furthest out of the way for a flight path", help = "How far Quest Log Router sends you for a new flight path."},
        {check = "trainerStops", default = true, label = "Visit your class trainer", help = "A stop at each even level until you've learned everything new."},
    }},
    {title = "Quests to suggest", rows = {
        {slider = {kind = "slider", key = "maxDetour", min = 300, max = 2500, step = 100, unit = " yd"},
            label = "Most extra travel for one quest", help = "Pick-up, work and hand-in together."},
        {slider = {kind = "slider", key = "maxLevelAbove", min = 0, max = 5, step = 1},
            label = "Levels above you", help = "Quests and mobs further above you are left out."},
        {slider = {kind = "slider", key = "followUpDepth", min = 0, max = 3, step = 1},
            label = "Follow-up quests to plan ahead", help = "When a quest leads to another, plan the next ones too."},
        {check = "preferNewContent", label = "Prefer new WoW Forever quests", help = "They count as worth 50% more when choosing."},
        {check = "preferGear", label = "Prefer quests with gear upgrades", help = "Rewards that are upgrades for your Pawn build rank higher."},
    }},
    {title = "Dungeons and goals", rows = {
        {check = "includeDungeons", label = "Suggest dungeon quests", help = "Quests whose work is inside a dungeon. Goals lists them either way."},
        {check = "allowGroup", label = "Plan quests that need a group", help = "Elite mobs and bosses, as if you had a group with you."},
        {check = "includePvP", label = "PvP and battleground quests", help = "Off by default."},
    }},
    {title = "Guide and targeting", rows = {
        {check = "guideShown", default = true, label = "Show the guide", help = "The small panel with your next stop, on screen while you play."},
        {check = "targetButton", label = "Target button", help = "Targets your next stop's quest giver or mobs. Bind a key under Key Bindings > AddOns > Quest Log Router."},
        {check = "tomtom", label = "TomTom arrow on your next stop", help = "Needs TomTom. Shortest Path Forever guides without it."},
    }},
    {title = "Quest log", rows = {
        {slider = {kind = "slider", key = "questLogSpare", min = 0, max = 10, step = 1},
            label = "Quest log slots to keep free", help = "Suggestions stop when your log, at its fullest along the route, would have fewer free."},
    }},
    {title = "Help and debug", rows = {
        {check = "debugLog", label = "Keep a debug log", help = "Plans and what happened, saved on /reload or logout. /qlr log clear empties it."},
    }},
}

local function renderSettings(plan)
    gap(4)
    addRow({text = c("head", "Settings"), font = "big", height = 26})
    addRow({text = c("grey", "Every change re-plans."), height = 18})
    for _, group in ipairs(SETTINGS) do
        gap(10)
        addRow({text = c("dim", group.title:upper()), font = "label", height = 18})
        for _, r in ipairs(group.rows) do settingRow(r) end
    end
    gap(10)
    addRow({text = c("dim", "MORE"), font = "label", height = 18})
    addRow({text = c("head", "Skipped quests"), height = 28, actions = {
        {"Clear never-show", function()
            local n = ns.Recommender.ClearExcluded()
            ns.Print(n == 1 and "1 quest is back in the plan." or (n .. " quests are back in the plan."))
            ns.Refresh(true)
        end},
        {"Bring back for-now", function() ns.UnskipQuest(nil) end}}})
    addRow({text = c("head", "Window and debug"), height = 28, actions = {
        {"Reset position", function() UI.ResetPosition() end},
        {"Copy debug info", function() if ns.Debug then ns.Debug.Show() end end}}})
    local status = ns.Providers.Status and ns.Providers.Status() or {}
    if #status > 0 then
        gap(10)
        addRow({text = c("dim", "OTHER ADDONS"), font = "label", height = 18})
        for _, st in ipairs(status) do
            addRow({text = (st[2] and c("green", "Installed  ") or c("dim", "Not installed  ")) .. c("head", st[1]) .. c("grey", ": " .. st[3]), height = 18})
        end
    end
end

---------------------------------------------------------------------------------------------------
-- The detail pane: what you selected, and what you can do about it
---------------------------------------------------------------------------------------------------

local dTexts, dButtons, dUsedT, dUsedB, dy = {}, {}, 0, 0, 0

local function dText(text, kind, after)
    dUsedT = dUsedT + 1
    local fs = dTexts[dUsedT]
    if not fs then
        fs = detail:CreateFontString(nil, "OVERLAY")
        fs:SetJustifyH("LEFT")
        if fs.SetWordWrap then fs:SetWordWrap(true) end
        dTexts[dUsedT] = fs
    end
    fs:SetFontObject(Theme.Font(kind or "body"))
    fs:ClearAllPoints()
    fs:SetPoint("TOPLEFT", detail, "TOPLEFT", 16, -dy)
    fs:SetWidth(DETAIL_W - 32)
    fs:SetText(text or "")
    fs:Show()
    local h = fs.GetStringHeight and fs:GetStringHeight()
    dy = dy + ((type(h) == "number" and h > 0) and h or 14) + (after or 6)
    return fs
end

-- Buttons stack up from the bottom of the pane, first one lowest.
local function dButton(label, kind, fn)
    dUsedB = dUsedB + 1
    local b = dButtons[dUsedB]
    if not b then
        b = Theme.Button(detail, "", "plain")
        dButtons[dUsedB] = b
    end
    Theme.StyleButton(b, kind or "plain")
    Theme.SetButton(b, label, fn)
    b:ClearAllPoints()
    b:SetPoint("BOTTOMLEFT", detail, "BOTTOMLEFT", 16, 14 + (dUsedB - 1) * 30)
    b:SetPoint("BOTTOMRIGHT", detail, "BOTTOMRIGHT", -16, 14 + (dUsedB - 1) * 30)
    b:SetHeight(24)
    b:Show()
    return b
end

local STEP_VERB = {pickup = "Pick up", turnin = "Hand in", dungeon = "Run", trainer = "Train at", flightpath = "Learn the flight path at",
    bank = "From the bank, for"}

local function findDungeon(plan, name)
    for _, d in ipairs(plan.dungeonOverview or {}) do if d.name == name then return d end end
    for _, d in ipairs(plan.dungeons or {}) do if d.name == name then return d end end
end

local function renderDetail(plan)
    if not detail then return end
    for i = 1, dUsedT do dTexts[i]:Hide() end
    for i = 1, dUsedB do dButtons[i]:Hide() end
    dUsedT, dUsedB, dy = 0, 0, 18
    local sel = selection
    if sel and sel.kind == "stop" then
        local stop = plan.stops and plan.stops[sel.index]
        if not stop then selection, sel = nil, nil else
            local stops = plan.stops
            local i = sel.index
            dText(c("dim", "STOP " .. i), "label", 4)
            dText(c("head", placeText(stop.loc)), "heading", 4)
            local legTime = legTimeText(stop)
            dText(c("grey", legTime .. " to get there" .. ((stop.workSeconds or 0) > 0 and (" · " .. duration(stop.workSeconds) .. " there") or "")), "small", 12)
            for _, step in ipairs(stop.steps) do
                local t = step.task
                local line
                if t.kind == "objective" then
                    line = questName(t.text or "Objective", t.level) .. (t.progress and c("grey", "  " .. t.progress) or "")
                        .. c("dim", "  " .. tostring(t.name))
                else
                    line = c("blue", (STEP_VERB[t.kind] or t.kind) .. " ") .. (t.questId and questName(t.name, t.level) or c("head", tostring(t.name or t.who)))
                        .. (t.who and t.kind ~= "trainer" and t.kind ~= "flightpath" and c("dim", "  " .. t.who) or "")
                end
                dText(line, "body", 6)
            end
            if levelUpAt[i] then dText(c("new", "Level " .. levelUpAt[i] .. " here"), "body", 6) end
            local quests, seen = {}, {}
            for _, step in ipairs(stop.steps) do
                local id = step.task.questId
                if id and not seen[id] then seen[id] = true; quests[#quests + 1] = {id = id, name = step.task.name} end
            end
            if #quests > 0 then
                dButton("Skip " .. (#quests == 1 and "this quest" or "these quests") .. " for now", "plain", function()
                    for _, q in ipairs(quests) do ns.SkipQuest(q.id, q.name, false) end
                    selection = nil
                end)
            end
            dButton("Show on map", "plain", function() openMap(stop.loc.areaId) end)
            dButton(i == 1 and "Guide the route" or "Guide from here", "primary", function()
                if not guideFrom(stops, i) then setWaypoint(stop.loc, "Quest Log Router stop " .. i) end
            end)
        end
    elseif sel and sel.kind == "quest" then
        local id = sel.questId
        local t = sel.task or {}
        dText(c("dim", "QUEST"), "label", 4)
        dText(questName(t.name or ns.Source.QuestName(id), t.level), "heading", 8)
        local lines = (id and ns.Recommender.Explain) and ns.Recommender.Explain(id, plan, ns.settings) or {}
        for n, line in ipairs(lines) do
            if n > 7 then break end
            dText(c("grey", line), "small", 5)
        end
        if id then
            dButton("Never show this quest", "plain", function() ns.SkipQuest(id, t.name, true); selection = nil end)
            dButton("Skip for now", "plain", function() ns.SkipQuest(id, t.name, false); selection = nil end)
            dButton("Show on map", "plain", function() openMap(sel.areaId) end)
            if ns.Source.InLog and ns.Source.InLog(id) then
                dButton("Open in quest log", "primary", function() showQuest(id) end)
            end
        end
    elseif sel and sel.kind == "dungeon" then
        local d = findDungeon(plan, sel.name)
        if not d then selection, sel = nil, nil else
            local mine = ns.IsRun(d)
            local cleared = ns.Providers.DungeonCleared and ns.Providers.DungeonCleared(d.name)
            dText(c("dim", "DUNGEON"), "label", 4)
            dText(c("head", d.name), "heading", 4)
            local where = d.location or (d.entranceAreaId and ns.Source.ZoneName(d.entranceAreaId))
            dText(c("grey", string.format("Level %d-%d", d.minLevel or 0, d.maxLevel or 0) .. (where and (" · " .. where) or "")
                .. (cleared and " · cleared" or "")), "small", 12)
            for _, q in ipairs(d.quests or {}) do
                local state = ({log = c("green", "in log"), available = c("blue", "to pick up"), chain = c("blue", "chain"),
                    locked = c("dim", q.why or "later"), done = c("dim", "done")})[q.state] or ""
                local name = (q.state == "locked" or q.state == "done") and c("dim", q.name) or questName(q.name, q.level)
                dText(name .. "  " .. state, "body", 5)
            end
            if d.quests and #d.quests == 0 then dText(c("grey", "No quests for you here: worth a run for the gear."), "small", 6) end
            dText(c("grey", mine and "Your run: its quests and the chains that open more of them come first in the route, then the entrance."
                or "Plan run puts it first in your route: its pickups, any chain that opens more of it, then the entrance."), "small", 6)
            if d.entranceAreaId then dButton("Map", "plain", function() openMap(d.entranceAreaId) end) end
            if d.journal or (ns.Providers.HasJournal and ns.Providers.HasJournal()) then
                dButton("Dungeon Journal", "plain", function() ns.Providers.OpenJournal(d.name) end)
            end
            if d.attuneId then dButton("Attune", "plain", function() ns.Providers.OpenAttune(d.attuneId) end) end
            dButton("Find group", "plain", openGroupFinder)
            local skippedNow = ns.Recommender.DungeonSkipped(d.name)
            dButton(skippedNow and "Bring this dungeon back" or "Never run this dungeon", "plain", function()
                ns.SkipDungeon(d.name, not skippedNow)
            end)
            if d.areaId and (d.status == "now" or d.status == nil) and not skippedNow then
                local areaId = d.areaId
                dButton(mine and "Stop run" or "Plan run", "run", function() ns.SetDungeonFocus(not mine and areaId or nil, d.name) end)
            end
        end
    end
    if not sel then
        dText(c("dim", "DETAILS"), "label", 6)
        dText(c("grey", "Click a stop, a quest or a dungeon to see what you can do there."), "small", 14)
        local p = plan.xp
        if p and p.totalXP then
            dText(c("head", "This route"), "heading", 4)
            dText(c("grey", string.format("About %s XP in %s, %s an hour.", thousands(p.totalXP), duration(p.seconds), thousands(p.xpPerHour or 0))), "small", 6)
        end
    end
end

---Shows something in the detail pane: {kind = "stop", index} | {kind = "quest", questId, task, areaId} |
---{kind = "dungeon", name} | nil.
function UI.Select(sel)
    selection = sel
    UI.Render(lastPlan)
end

---------------------------------------------------------------------------------------------------
-- The navigation column
---------------------------------------------------------------------------------------------------

local function renderNav(plan)
    if not nav then return end
    for _, b in ipairs(nav.buttons) do
        local on = b.key == currentTab
        b.bg:SetShown(on)
        b.label:SetTextColor(on and 0.91 or 0.79, on and 0.90 or 0.78, on and 0.88 or 0.75)
        local count = ""
        if plan and b.key == "route" then count = tostring(#(plan.stops or {}))
        elseif plan and b.key == "goals" then count = tostring(#(plan.dungeons or {}))
        elseif plan and b.key == "log" then
            local n = #(plan.info and plan.info.notNow or {}) + #(plan.info and plan.info.abandon or {})
            count = n > 0 and tostring(n) or ""
        end
        b.count:SetText(count)
    end
    local level = plan and plan.level or (UnitLevel and UnitLevel("player")) or 0
    local xp, xpMax = UnitXP and UnitXP("player") or 0, UnitXPMax and UnitXPMax("player") or 1
    nav.level:SetText("Level " .. tostring(level))
    Theme.SetBar(nav.xpBar, xp, xpMax, Theme.C.xp)
    nav.levelNote:SetText(plan and plan.nextLevelIn and (duration(plan.nextLevelIn) .. " to " .. (level + 1)) or "")
end

local function buildNav()
    nav = CreateFrame("Frame", nil, frame, "BackdropTemplate")
    Theme.Panel(nav, Theme.C.panelAlt, Theme.C.line)
    nav:SetPoint("TOPLEFT", frame, "TOPLEFT", 1, -36)
    nav:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", 1, 1)
    nav:SetWidth(NAV_W)
    nav.buttons = {}
    for i, t in ipairs(TABS) do
        local b = CreateFrame("Button", nil, nav)
        b:SetHeight(28)
        b:SetPoint("TOPLEFT", nav, "TOPLEFT", 8, -10 - (i - 1) * 32)
        b:SetPoint("TOPRIGHT", nav, "TOPRIGHT", -8, -10 - (i - 1) * 32)
        b.bg = Theme.Fill(b, Theme.C.hover)
        b.bg:SetAllPoints()
        local hl = b:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints()
        hl:SetColorTexture(1, 1, 1, 0.04)
        b.label = b:CreateFontString(nil, "OVERLAY")
        b.label:SetFontObject(Theme.Font("body"))
        b.label:SetPoint("LEFT", 10, 0)
        b.label:SetText(t.label)
        b.count = b:CreateFontString(nil, "OVERLAY")
        b.count:SetFontObject(Theme.Font("small"))
        b.count:SetPoint("RIGHT", -8, 0)
        b.key = t.key
        b:SetScript("OnClick", ns.Safe("nav", function() UI.ShowTab(t.key) end))
        nav.buttons[i] = b
    end
    nav.level = nav:CreateFontString(nil, "OVERLAY")
    nav.level:SetFontObject(Theme.Font("heading"))
    nav.level:SetPoint("BOTTOMLEFT", nav, "BOTTOMLEFT", 14, 40)
    nav.xpBar = Theme.Bar(nav, 4)
    nav.xpBar:SetPoint("BOTTOMLEFT", nav, "BOTTOMLEFT", 14, 30)
    nav.xpBar:SetPoint("BOTTOMRIGHT", nav, "BOTTOMRIGHT", -14, 30)
    nav.levelNote = nav:CreateFontString(nil, "OVERLAY")
    nav.levelNote:SetFontObject(Theme.Font("small"))
    nav.levelNote:SetPoint("BOTTOMLEFT", nav, "BOTTOMLEFT", 14, 12)
end

---------------------------------------------------------------------------------------------------
-- Drawing
---------------------------------------------------------------------------------------------------

function UI.Render(plan)
    lastPlan = plan or lastPlan
    if frame and not lastPlan then
        renderLoading()
        return
    end
    if loadingTicker and loadingTicker.Cancel then loadingTicker:Cancel() end
    loadingTicker = nil
    if not frame or not lastPlan then return end
    pendingPlan = nil
    for i = 1, used do rows[i]:Hide() end
    used, y = 0, 0
    levelUpAt = {}
    for _, u in ipairs(lastPlan.xp and lastPlan.xp.levelUps or {}) do levelUpAt[u.stop] = u.level end
    if lastPlan.error then
        addRow({text = c("warn", lastPlan.error), height = 32})
    elseif currentTab == "goals" then
        renderGoals(lastPlan)
    elseif currentTab == "log" then
        renderLog(lastPlan)
    elseif currentTab == "zones" then
        renderZones(lastPlan)
    elseif currentTab == "settings" then
        renderSettings(lastPlan)
    else
        renderPlan(lastPlan)
    end
    gap(12)
    content:SetHeight(math.max(y, 1))
    renderNav(lastPlan)
    renderDetail(lastPlan)
end

local function selectTab(key)
    key = TAB_ALIAS[key] or key
    local known = false
    for _, t in ipairs(TABS) do if t.key == key then known = true end end
    currentTab = known and key or "route"
    ns.settings.tab = currentTab
    if scroll and scroll.SetVerticalScroll then scroll:SetVerticalScroll(0) end
    UI.Render(lastPlan)
end

function UI.ShowTab(key)
    if not frame then return end
    if not frame:IsShown() then UI.Toggle(true) end
    selectTab(key)
end

function UI.ResetPosition()
    if not frame then return end
    frame:ClearAllPoints()
    frame:SetPoint("CENTER", UIParent, "CENTER", 0, 40)
end

local function part(v) return type(v) == "table" and v or nil end

-- Content width follows the window: the rows are as wide as the middle column.
local function layout()
    if not frame or not content then return end
    local w = frame:GetWidth()
    if type(w) ~= "number" then return end
    content:SetWidth(math.max(200, w - NAV_W - DETAIL_W - 44))
end

function UI.Create()
    if frame then return end
    frame = CreateFrame("Frame", "QuestLogRouterFrame", UIParent, "BackdropTemplate")
    Theme.Panel(frame, Theme.C.bg, Theme.C.border)
    local size = ns.settings.size
    frame:SetSize(size and size[1] or WIDTH, size and size[2] or ns.settings.height or HEIGHT)
    -- A layer above the guide and the target button (MEDIUM): in the same layer their rows and text
    -- interleave where the windows overlap, instead of one covering the other.
    frame:SetFrameStrata("HIGH")
    if frame.SetToplevel then frame:SetToplevel(true) end
    frame:SetClampedToScreen(true)
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", function(self) self:StartMoving() end)
    frame:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local point, _, relPoint, x, y_ = self:GetPoint()
        ns.settings.point = {point, relPoint, x, y_}
    end)
    if UISpecialFrames and not ns.state.escRegistered then
        -- Esc closes it like any window. (A table insert, not a write of the global: no taint.)
        table.insert(UISpecialFrames, "QuestLogRouterFrame")
        ns.state.escRegistered = true
    end
    if frame.SetResizable then
        frame:SetResizable(true)
        if frame.SetResizeBounds then frame:SetResizeBounds(720, 420, 1600, 1400)
        elseif frame.SetMinResize then frame:SetMinResize(720, 420); frame:SetMaxResize(1600, 1400) end
        local grip = CreateFrame("Button", nil, frame)
        grip:SetSize(16, 16)
        grip:SetPoint("BOTTOMRIGHT", -2, 2)
        grip:SetFrameLevel((frame:GetFrameLevel() or 0) + 10)
        if grip.SetNormalTexture then
            grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
            grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
            grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
        end
        grip:SetScript("OnMouseDown", function() frame:StartSizing("BOTTOMRIGHT") end)
        grip:SetScript("OnMouseUp", function()
            frame:StopMovingOrSizing()
            ns.settings.size = {math.floor(frame:GetWidth() + 0.5), math.floor(frame:GetHeight() + 0.5)}
            local point, _, relPoint, x, y_ = frame:GetPoint()
            ns.settings.point = {point, relPoint, x, y_}
            layout()
            UI.Render(lastPlan)
        end)
    end

    -- Title bar: the name, Report a bug, Refresh, close.
    local title = frame:CreateFontString(nil, "OVERLAY")
    title:SetFontObject(Theme.Font("title"))
    title:SetPoint("TOPLEFT", frame, "TOPLEFT", 16, -11)
    title:SetText("Quest Log Router")
    local line = Theme.Fill(frame, Theme.C.line, "BORDER")
    line:SetPoint("TOPLEFT", frame, "TOPLEFT", 1, -35)
    line:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -1, -35)
    line:SetHeight(1)
    local close = Theme.Button(frame, "Close", "plain", function() UI.Toggle(false) end)
    close:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -8, -7)
    local refresh = Theme.Button(frame, "Refresh", "plain", function() ns.Refresh(true) end)
    refresh:SetPoint("RIGHT", close, "LEFT", -6, 0)
    local bug = Theme.Button(frame, "Report a bug", "plain", function() ns.BugReport.Open() end)
    bug:SetPoint("RIGHT", refresh, "LEFT", -6, 0)
    -- SetText keeps working for the busy state (UI.SetBusy).
    function refresh:SetText(t) Theme.SetButton(self, t, self.fn) end
    frame.refreshButton = refresh

    -- While a re-plan runs: a pill in the title bar saying so (with the seconds), a bar sliding along
    -- under the title, and the old plan dimmed until the new one is ready.
    local busy = CreateFrame("Frame", nil, frame, "BackdropTemplate")
    Theme.Panel(busy, Theme.C.blueBg, Theme.C.blueEdge)
    busy:SetHeight(22)
    busy:SetPoint("TOP", frame, "TOP", 0, -7)
    busy.text = busy:CreateFontString(nil, "OVERLAY")
    busy.text:SetFontObject(Theme.Font("small"))
    busy.text:SetPoint("CENTER")
    busy.slider = Theme.Fill(frame, Theme.C.blue, "OVERLAY")
    busy.slider:SetHeight(2)
    busy.slider:SetWidth(120)
    busy:Hide()
    busy.slider:Hide()
    busy.st = {t = 0, since = 0} -- animation time, when it started, why
    busy.animate = function(self, elapsed)
        local st = self.st
        st.t = st.t + (tonumber(elapsed) or 0)
        local w = frame:GetWidth()
        if type(w) ~= "number" then return end
        local span = w - 120
        local pos = (st.t * 260) % (span * 2)
        if pos > span then pos = span * 2 - pos end
        self.slider:ClearAllPoints()
        self.slider:SetPoint("TOPLEFT", frame, "TOPLEFT", pos, -34)
        local secs = math.floor((GetTime and GetTime() or 0) - st.since)
        self.text:SetText((st.reason or "Re-planning your route") .. (secs >= 1 and string.format("  %d s", secs) or "..."))
        local tw = self.text.GetStringWidth and self.text:GetStringWidth()
        if type(tw) == "number" then self:SetWidth(tw + 28) end
    end
    frame.busy = busy

    buildNav()

    detail = CreateFrame("Frame", nil, frame, "BackdropTemplate")
    Theme.Panel(detail, Theme.C.panelAlt, Theme.C.line)
    detail:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -1, -36)
    detail:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -1, 1)
    detail:SetWidth(DETAIL_W)

    scroll = CreateFrame("ScrollFrame", nil, frame, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", frame, "TOPLEFT", NAV_W + 14, -44)
    scroll:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -DETAIL_W - 26, 10)
    content = CreateFrame("Frame", nil, scroll)
    content:SetSize(WIDTH - NAV_W - DETAIL_W - 44, 1)
    scroll:SetScrollChild(content)
    layout()

    local p = ns.settings.point
    if p then
        frame:SetPoint(p[1], UIParent, p[2], p[3], p[4])
    else
        UI.ResetPosition()
    end
    frame:SetShown(ns.settings.shown)
    currentTab = TAB_ALIAS[ns.settings.tab] or ns.settings.tab or "route"
    selectTab(currentTab)
end

function UI.Toggle(show)
    if not frame then
        ns.Print("still waiting for Questie to load.")
        return
    end
    if show == nil then show = not frame:IsShown() end
    ns.settings.shown = show
    frame:SetShown(show)
    if show then ns.Refresh() end
end

-- The Dungeons window became the Dungeons tab; /qlr dg and older calls land there.
ns.DungeonsUI = {
    Toggle = function() UI.ShowTab("dungeons") end,
    Render = function() end,
}

---While a re-plan runs, the Refresh button says so.
function UI.SetBusy(busy)
    local b = frame and frame.refreshButton
    if not b then return end
    b:SetText(busy and "Planning" or "Refresh")
    local pill = frame.busy
    if pill then
        if busy and lastPlan then
            if not pill:IsShown() then pill.st.since, pill.st.t = (GetTime and GetTime() or 0), 0 end
            pill.st.reason = ns.state.busyReason
            pill:Show()
            pill.slider:Show()
            pill:SetScript("OnUpdate", pill.animate) -- only while it shows
            content:SetAlpha(0.45)
            if detail then detail:SetAlpha(0.6) end
        else
            pill:Hide()
            pill:SetScript("OnUpdate", nil)
            pill.slider:Hide()
            content:SetAlpha(1)
            if detail then detail:SetAlpha(1) end
            if not busy then ns.state.busyReason = nil end
        end
    end
    if ns.Guide and ns.Guide.SetBusy then ns.Guide.SetBusy(busy) end
    -- No plan yet: the loading message, with the seconds counting up.
    if busy and not lastPlan then
        loadingSince = loadingSince or (GetTime and GetTime() or 0)
        UI.Render()
        if not loadingTicker and C_Timer and C_Timer.NewTicker then
            loadingTicker = C_Timer.NewTicker(1, function()
                if lastPlan then
                    if loadingTicker and loadingTicker.Cancel then loadingTicker:Cancel() end
                    loadingTicker = nil
                elseif frame and frame:IsShown() then
                    UI.Render()
                end
            end)
        end
    end
end
