-- Quest Log Router: the guide. A small panel that stays on screen while you play, for doing the route rather
-- than planning it: the stop you're heading for, what to do there (with progress), what comes next,
-- and buttons to skip the stop, be guided there, or open the planner. The target button sits on top of
-- it. In combat it shrinks to the stop's name and the first task.
--
-- It holds no secure buttons itself (the target button is its own frame, placed above it out of
-- combat), so it can be redrawn and moved during a fight.
local _, ns = ...

local Guide = {}
ns.Guide = Guide

local Theme = ns.Theme
local WIDTH = 300
local MAX_TASKS = 5

local frame, lastPlan
local lines, bars = {}, {}
local usedL, usedB, gy = 0, 0, 0

local function inCombat() return InCombatLockdown and InCombatLockdown() end

local function duration(seconds)
    if not seconds then return "?" end
    if seconds < 60 then return "<1 min" end
    local m = math.floor(seconds / 60 + 0.5)
    if m < 60 then return m .. " min" end
    return string.format("%d h %d min", math.floor(m / 60), m % 60)
end

function Guide.Shown()
    return ns.settings and ns.settings.guideShown ~= false
end

---------------------------------------------------------------------------------------------------
-- Building blocks: lines of text (left and right) and progress bars, reused on every draw
---------------------------------------------------------------------------------------------------

local function line(left, right, kind, after)
    usedL = usedL + 1
    local l = lines[usedL]
    if not l then
        l = {}
        l.left = frame.body:CreateFontString(nil, "OVERLAY")
        l.left:SetJustifyH("LEFT")
        l.right = frame.body:CreateFontString(nil, "OVERLAY")
        l.right:SetJustifyH("RIGHT")
        lines[usedL] = l
    end
    l.left:SetFontObject(Theme.Font(kind or "body"))
    l.right:SetFontObject(Theme.Font("small"))
    l.left:ClearAllPoints()
    l.left:SetPoint("TOPLEFT", frame.body, "TOPLEFT", 14, -gy)
    l.left:SetPoint("RIGHT", frame.body, "RIGHT", right and -70 or -14, 0)
    l.right:ClearAllPoints()
    l.right:SetPoint("TOPRIGHT", frame.body, "TOPRIGHT", -14, -gy)
    l.left:SetText(left or "")
    l.right:SetText(right or "")
    l.left:Show()
    l.right:Show()
    local h = l.left.GetStringHeight and l.left:GetStringHeight()
    gy = gy + ((type(h) == "number" and h > 0) and h or 13) + (after or 4)
    return l
end

local function bar(value, max, color)
    usedB = usedB + 1
    local b = bars[usedB]
    if not b then
        b = Theme.Bar(frame.body, 3)
        bars[usedB] = b
    end
    b:ClearAllPoints()
    b:SetPoint("TOPLEFT", frame.body, "TOPLEFT", 14, -gy)
    b:SetPoint("TOPRIGHT", frame.body, "TOPRIGHT", -14, -gy)
    b:Show()
    Theme.SetBar(b, value, max, color)
    gy = gy + 8
    return b
end

local function rule()
    usedB = usedB + 1
    local b = bars[usedB]
    if not b then
        b = Theme.Bar(frame.body, 1)
        bars[usedB] = b
    end
    b:ClearAllPoints()
    b:SetPoint("TOPLEFT", frame.body, "TOPLEFT", 0, -gy)
    b:SetPoint("TOPRIGHT", frame.body, "TOPRIGHT", 0, -gy)
    b:Show()
    Theme.SetBar(b, 0, 1)
    gy = gy + 10
end

---------------------------------------------------------------------------------------------------
-- What a stop asks of you, in a line each
---------------------------------------------------------------------------------------------------

local T = Theme.T

local function taskLine(t)
    local name = tostring(t.name or "")
    if t.kind == "objective" then
        local cur, max = (t.progress or ""):match("(%d+)%s*/%s*(%d+)")
        local what = t.text or "Objective"
        local note = t.farmPart and "farm while here" or (t.shuttle and "trips to " .. tostring(t.shuttle.to)) or name
        return T("text", what) .. "  " .. T("mute", note), t.progress, tonumber(cur), tonumber(max)
    elseif t.kind == "pickup" then
        local s = t.suggested
        local why = s and (s.dungeon or s.chainFor) and ("for " .. (s.dungeon or s.chainFor)) or t.who
        return T("gold", "Pick up ") .. T("text", name) .. (why and ("  " .. T("mute", why)) or "")
    elseif t.kind == "turnin" then
        return T("gold", "Hand in ") .. T("text", name) .. (t.who and ("  " .. T("mute", t.who)) or ""),
            t.ready and "ready" or nil
    elseif t.kind == "dungeon" then
        return T("run", "Run " .. name) .. (t.inside and ("  " .. T("mute", "+" .. #t.inside .. " inside")) or "")
    elseif t.kind == "trainer" then
        return T("blue", "Train new abilities") .. "  " .. T("mute", name)
    elseif t.kind == "bank" then
        return T("blue", tostring(t.text)) .. "  " .. T("mute", "for " .. name)
    elseif t.kind == "flightpath" then
        return T("blue", "Learn the flight path") .. "  " .. T("mute", name)
    elseif t.kind == "corpse" then
        return T("warn", name) .. "  " .. T("mute", "nothing else until you're alive")
    elseif t.kind == "hearth" then
        return T("blue", "Hearth to " .. name) .. "  " .. T("mute", "use your Hearthstone")
    end
    return T("text", name)
end

local function stopSummary(stop)
    local names, seen = {}, {}
    for _, step in ipairs(stop.steps or {}) do
        local n = step.task.name
        if n and not seen[n] then seen[n] = true; names[#names + 1] = n end
    end
    local first = names[1] or ""
    return #names > 1 and (first .. string.format(" +%d", #names - 1)) or first
end

local function placeName(loc)
    local zone = ns.Source.ZoneName(loc.areaId)
    local here = ns.Places and ns.Places.NameAt(loc)
    return (here and here ~= zone) and (here .. ", " .. zone) or zone
end

---------------------------------------------------------------------------------------------------
-- The panel
---------------------------------------------------------------------------------------------------

local function savePoint()
    local point, _, rel, x, y = frame:GetPoint()
    ns.settings.guidePoint = {point, rel, x, y}
end

local function create()
    if frame then return end
    frame = CreateFrame("Frame", "QuestLogRouterGuide", UIParent, "BackdropTemplate")
    Theme.Panel(frame, {0.047, 0.051, 0.063, 0.88}, Theme.C.border)
    frame:SetWidth(WIDTH)
    frame:SetHeight(120)
    frame:SetFrameStrata("MEDIUM")
    frame:SetClampedToScreen(true)
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", function(self) self:StartMoving() end)
    frame:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        savePoint()
        Guide.Dock()
    end)
    local p = ns.settings.guidePoint
    if type(p) == "table" and p[1] then
        frame:SetPoint(p[1], UIParent, p[2] or p[1], p[3] or 0, p[4] or 0)
    else
        frame:SetPoint("TOPRIGHT", UIParent, "TOPRIGHT", -24, -250)
    end

    frame.title = frame:CreateFontString(nil, "OVERLAY")
    frame.title:SetFontObject(Theme.Font("title"))
    frame.title:SetPoint("TOPLEFT", 14, -10)
    frame.title:SetText("Quest Log Router")
    frame.levelText = frame:CreateFontString(nil, "OVERLAY")
    frame.levelText:SetFontObject(Theme.Font("small"))
    frame.levelText:SetPoint("TOPRIGHT", -14, -12)
    frame.xp = Theme.Bar(frame, 3)
    frame.xp:SetPoint("TOPLEFT", 14, -32)
    frame.xp:SetPoint("TOPRIGHT", -14, -32)

    frame.body = CreateFrame("Frame", nil, frame)
    frame.body:SetPoint("TOPLEFT", 0, -42)
    frame.body:SetPoint("TOPRIGHT", 0, -42)
    frame.body:SetHeight(10)

    frame.buttons = CreateFrame("Frame", nil, frame)
    frame.buttons:SetPoint("BOTTOMLEFT", 0, 0)
    frame.buttons:SetPoint("BOTTOMRIGHT", 0, 0)
    frame.buttons:SetHeight(40)
    local function btn(label, kind, fn)
        local b = Theme.Button(frame.buttons, label, kind, fn)
        b:SetHeight(24)
        return b
    end
    frame.skip = btn("Skip stop", "plain", function() Guide.SkipStop() end)
    frame.guide = btn("Guide", "primary", function() Guide.GuideNow() end)
    frame.planner = btn("Planner", "plain", function() if ns.UI then ns.UI.Toggle(true) end end)
    local third = (WIDTH - 28 - 12) / 3
    frame.skip:SetPoint("BOTTOMLEFT", frame.buttons, "BOTTOMLEFT", 14, 10)
    frame.guide:SetPoint("LEFT", frame.skip, "RIGHT", 6, 0)
    frame.planner:SetPoint("LEFT", frame.guide, "RIGHT", 6, 0)
    for _, b in ipairs({frame.skip, frame.guide, frame.planner}) do b:SetWidth(third) end

    frame:RegisterEvent("PLAYER_REGEN_DISABLED")
    frame:RegisterEvent("PLAYER_REGEN_ENABLED")
    frame:RegisterEvent("PLAYER_XP_UPDATE")
    frame:SetScript("OnEvent", ns.Safe("guide", function(_, event)
        Guide.Update(lastPlan)
        if event == "PLAYER_REGEN_ENABLED" then Guide.Dock() end
    end))
end

---The stop the guide is about: the one you're being guided to, else the route's first.
function Guide.Current(plan)
    if not plan or plan.error or not plan.stops or #plan.stops == 0 then return nil end
    local index = ns.Waypoint and ns.Waypoint.GuidedFrom and ns.Waypoint.GuidedFrom(plan.stops) or 1
    return plan.stops[index] and index or 1
end

function Guide.SkipStop()
    local plan = lastPlan
    local i = Guide.Current(plan)
    local stop = i and plan.stops[i]
    if not stop then return end
    -- Every quest at the stop for now; a stop with no quest (a trainer, a flight path, a dungeon's
    -- entrance) is left out until you reload.
    local seen, any = {}, false
    for _, step in ipairs(stop.steps) do
        local t = step.task
        if t.questId and not seen[t.questId] then
            seen[t.questId] = true
            any = true
            ns.SkipQuest(t.questId, t.name, false)
        elseif not t.questId then
            ns.state.skippedStops = ns.state.skippedStops or {}
            ns.state.skippedStops[t.id] = true
            if t.kind == "trainer" then ns.state.skipTrainer = true end
            if t.kind == "dungeon" and ns.IsRun and ns.IsRun(t.dungeon) then ns.SetDungeonFocus(nil) end
        end
    end
    if not any then
        ns.Print("skipped this stop until you reload.")
        ns.Refresh(true)
    end
end

function Guide.GuideNow()
    local plan = lastPlan
    local i = Guide.Current(plan)
    if i then ns.Waypoint.Guide(plan.stops, i) end
    Guide.Update(plan)
end

---Puts the target button on top of the guide (out of combat: it's a secure frame).
function Guide.Dock()
    if not frame or inCombat() or not ns.Target or not ns.Target.Dock then return end
    if Guide.Shown() and frame:IsShown() then
        ns.Target.Dock(frame)
    else
        ns.Target.Dock(nil)
    end
end

---While a re-plan runs: says so in the header, and dims the stop until the new plan is in.
function Guide.SetBusy(busy)
    if not frame then return end
    frame.busy = busy and true or nil
    frame.body:SetAlpha(busy and 0.45 or 1)
    if busy then frame.levelText:SetText(T("blue", ns.state.busyReason or "Re-planning..."))
    else Guide.Update(lastPlan) end
end

---Draws the guide for a plan (after every re-plan, in and out of combat).
function Guide.Update(plan)
    lastPlan = plan or lastPlan
    if not Guide.Shown() then
        if frame then frame:Hide(); Guide.Dock() end
        return
    end
    create()
    frame:Show()
    for i = 1, usedL do lines[i].left:Hide(); lines[i].right:Hide() end
    for i = 1, usedB do bars[i]:Hide() end
    usedL, usedB, gy = 0, 0, 4

    local level = UnitLevel and UnitLevel("player") or 0
    local xp, xpMax = UnitXP and UnitXP("player") or 0, UnitXPMax and UnitXPMax("player") or 1
    Theme.SetBar(frame.xp, xp, xpMax, Theme.C.xp)
    local p = lastPlan
    frame.levelText:SetText(string.format("Level %d%s", level,
        (p and p.nextLevelIn) and (" · " .. duration(p.nextLevelIn) .. " to " .. (level + 1)) or ""))

    local combat = inCombat()
    local i = Guide.Current(p)
    local stop = i and p.stops[i]
    if not p then
        line(T("dim", "Planning your route..."), nil, "small", 6)
    elseif not stop then
        line(T("dim", "Nothing planned nearby."), nil, "body", 4)
        line(T("mute", "Open the planner for where to go next."), nil, "small", 6)
    else
        local away = stop.travelSeconds or ns.Recommender.TravelSeconds(stop)
        local there = (stop.workSeconds or 0) > 0 and (" · " .. duration(stop.workSeconds) .. " there") or ""
        line(T("blue", "NOW"), (away < 20 and "here" or (duration(away) .. " away")) .. there, "label", 3)
        if stop.flight then
            -- Get there by flight: the flight master comes first, so say so before the place.
            line(T("blue", "Fly") .. "  " .. T("text", tostring(stop.flight.from.name)) .. T("mute", "  to  ")
                .. T("text", tostring(stop.flight.to.name)), nil, "body", 3)
        elseif stop.danger then
            line(T("warn", "Go around " .. ns.Source.ZoneName(stop.danger.areaId)) .. T("mute", "  mobs around level "
                .. stop.danger.level), nil, "body", 3)
        end
        line(T("text", placeName(stop.loc)), nil, "heading", 6)
        local shown = 0
        for _, step in ipairs(stop.steps) do
            if shown >= (combat and 1 or MAX_TASKS) then break end
            local text, right, cur, max = taskLine(step.task)
            line(text, right, "body", (cur and max) and 2 or 5)
            if cur and max then bar(cur, max, cur >= max and Theme.C.green or Theme.C.gold) end
            shown = shown + 1
        end
        if not combat then
            local extra = #stop.steps - shown
            if extra > 0 then line(T("mute", string.format("+%d more here", extra)), nil, "small", 6) end
            local after = {}
            for k = i + 1, math.min(#p.stops, i + 2) do after[#after + 1] = p.stops[k] end
            if #after > 0 then
                gy = gy + 2
                rule()
                line(T("mute", "THEN"), nil, "label", 3)
                for _, s in ipairs(after) do
                    local t = s.travelSeconds or ns.Recommender.TravelSeconds(s)
                    line((s.flight and T("blue", "Fly ") or "") .. T("dim", placeName(s.loc)) .. "  " .. T("mute", stopSummary(s)),
                        duration(t), "small", 4)
                end
            end
        end
    end
    frame.body:SetHeight(math.max(gy, 1))
    local following = ns.Waypoint and ns.Waypoint.Following and ns.Waypoint.Following()
    Theme.SetButton(frame.guide, following and "Guiding" or "Guide", frame.guide.fn)
    frame.guide:SetWidth((WIDTH - 40) / 3)
    frame.buttons:SetShown(not combat and stop ~= nil)
    frame:SetHeight(42 + gy + ((not combat and stop) and 44 or 8))
    Guide.Dock()
end
