-- Quest Log Router: startup, events, background work and slash commands.
local addonName, ns = ...

local Source, Rec = ns.Source, ns.Recommender

local DEFAULTS = {
    shown = true,
    followUpDepth = 1,      -- how many follow-up quests ahead to plan (0 = only what is in the log)
    followUpRange = 1500,   -- yards: follow-ups whose work is further than this are only noted, not planned
    stopRadius = 90,        -- yards: steps this close together are one stop
    maxStops = 10,
    maxSuggestions = 6,
    maxDetour = 900,        -- yards: suggestions costing more extra travel than this are not shown
    maxLevelAbove = 3,      -- suggest quests up to this many levels above you
    questLogSize = 20,       -- the quest log limit, when the game doesn't say (it usually does)
    questLogSpare = 2,       -- slots "for later" pickups leave free
    maxLater = 3,            -- "for later" pickups at most in one plan
    guideShown = true,       -- the guide: your next stop, on screen while you play
    trainerStops = true,     -- a stop at your class trainer when there's something new to learn
    targetButton = true,     -- a button (and key binding) that targets your next stop's NPC or mobs
    tomtom = true,           -- keep a TomTom waypoint on your next stop (when TomTom is installed)
    onTheWay = 150,          -- yards: a quest picked up and done this close to your route is always suggested
    laterPickupRange = 200,  -- yards: a "for later" quest's giver must be this close to your route
    lowLevelMaxDetour = 150, -- yards: reduced-XP quests only when pickup and hand-in are this close to your route
    lowLevelMaxSeconds = 120, -- seconds: ... and their objectives take no longer than this
    includeDungeons = false,
    includePvP = false,     -- PvP, arena and battleground quests
    allowGroup = false,     -- plan quests with elites as if you had a group
    debugLog = false,        -- keep a log of plans and what happened (QuestLogRouterLog, its own file), for review
    preferNewContent = true, -- new WoW Forever quests count as worth more when ranking
    preferGear = true,       -- quests whose rewards are upgrades for you count as worth more
    learnFlightPaths = true, -- add a stop to learn a new flight path near the route
    flightPathDetour = 300,  -- yards: ... when it costs at most this much extra walking
    useHearth = true,        -- plan a hearthstone trip when it saves real travel or frees quest log room sooner
    xpTravelSlack = 0.075,  -- extra travel (fraction) allowed when reordering hand-ins for XP per hour
    zoneSort = "xph",       -- "Where next" order: "xph" (XP an hour), "level" or "quests"
    moveOnBelow = 3,        -- suggest a new zone when fewer quests than this are left to pick up here
    replanDistance = 200,   -- yards moved before the plan is redone
}

ns.settings = {}
ns.state = {ready = false}

-- Timers run through ns.Safe, so an error in one is logged (see UI/ErrorLog.lua) instead of shown.
local function After(delay, fn) C_Timer.After(delay, ns.Safe("timer", fn)) end
local function NewTicker(seconds, fn) return C_Timer.NewTicker(seconds, ns.Safe("ticker", fn)) end

local function print(...)
    DEFAULT_CHAT_FRAME:AddMessage("|cff66ccffQuest Log Router|r: " .. table.concat({...}, " "))
end
ns.Print = print

---------------------------------------------------------------------------------------------------
-- Background jobs: all heavy work runs a slice per frame so the game never stutters.
-- Work code calls ns.Yield() often; it only actually pauses once the slice has used its budget.
---------------------------------------------------------------------------------------------------

local jobs = {}
local jobFrame = CreateFrame("Frame")
-- Quest Log Router's work per frame: a quarter of the frame at your frame rate, between 3 and 6 ms. A fixed
-- 3 ms left a long re-plan crawling at a high frame rate's cost and a low one's alike.
local FRAME_BUDGET_MS = 3
local FRAME_BUDGET_MAX_MS = 6
local FRAME_SHARE = 0.25
local function frameBudget()
    local fps = GetFramerate and GetFramerate()
    if type(fps) ~= "number" or fps <= 0 then return FRAME_BUDGET_MS end
    return math.max(FRAME_BUDGET_MS, math.min(FRAME_BUDGET_MAX_MS, 1000 / fps * FRAME_SHARE))
end
local SLICE_MS = 1.5         -- a job pauses after this much work, so one frame can serve several jobs
local sliceStart = 0

ns.stats = {refreshes = {}, lastRefresh = nil, zoneSummaryMs = nil}

function ns.Yield()
    if coroutine.running() and debugprofilestop() - sliceStart > SLICE_MS then
        coroutine.yield()
    end
end

local currentJob

---Work done so far by the running job, in ms (for /qlr timing).
local function jobWork()
    return currentJob and (currentJob.cpu + debugprofilestop() - sliceStart) or 0
end

-- In combat, WoW Forever hides some values from addons ("secret" values: your speed, and possibly
-- position and more), and comparing one is an error. So Quest Log Router does no work in combat at all:
-- jobs pause, the ticker skips, and a re-plan asked for in combat runs once the fight is over.
local function inCombat()
    return (InCombatLockdown and InCombatLockdown()) or (UnitAffectingCombat and UnitAffectingCombat("player")) or false
end
ns.InCombat = inCombat

local function isSecret(v)
    return issecretvalue ~= nil and issecretvalue(v) or false
end

local function runJobs()
    if inCombat() then return end
    local deadline = debugprofilestop() + frameBudget()
    while #jobs > 0 and debugprofilestop() < deadline do
        local job = jobs[1]
        sliceStart = debugprofilestop()
        currentJob = job
        local ok, err = coroutine.resume(job.co)
        currentJob = nil
        job.cpu = job.cpu + (debugprofilestop() - sliceStart)
        job.slices = job.slices + 1
        if not ok then
            table.remove(jobs, 1)
            local okStack, stack = pcall(debugstack, job.co)
            ns.LogError("job " .. job.name, err, okStack and stack or "")
            if job.failed then job.failed() end
        elseif coroutine.status(job.co) == "dead" then
            table.remove(jobs, 1)
            if job.done then job.done(job) end
        else
            -- Round-robin, so a long scan never holds up a quick re-plan.
            table.remove(jobs, 1)
            jobs[#jobs + 1] = job
        end
    end
    if #jobs == 0 then jobFrame:SetScript("OnUpdate", nil) end
end

---@return boolean started false when a job of that name is already running
-- Errors in a frame's work (outside a job's own coroutine) are logged too, not shown.
local safeRunJobs = ns.Safe("jobs", runJobs)

function ns.RunJob(name, fn, done, failed)
    for _, j in ipairs(jobs) do if j.name == name then return false end end
    jobs[#jobs + 1] = {name = name, co = coroutine.create(fn), done = done, failed = failed, cpu = 0, slices = 0,
        started = GetTime and GetTime() or 0}
    jobFrame:SetScript("OnUpdate", safeRunJobs)
    return true
end

---------------------------------------------------------------------------------------------------
-- Planning
---------------------------------------------------------------------------------------------------

-- The quest log changes constantly while you quest (every kill and loot fires QUEST_LOG_UPDATE), so
-- re-planning is debounced: it waits for things to settle, and never runs more often than this.
local MIN_INTERVAL = 6       -- seconds between automatic re-plans
local PROGRESS_INTERVAL = 2  -- ... after a kill or a bag change, which you want to see right away
local progressGeneration = 0 -- bumped by kills and bag changes, so they are never skipped as "no change"
local lastRefreshAt = -1000
local refreshTimerPending = false
local refreshAgain = false
local lastPlanPos

local function now() return GetTime and GetTime() or 0 end

-- What the last plan was built from. When none of it has changed (you stood still and nothing in your
-- quest log moved on), a requested re-plan is skipped: the result would be the same.
local lastInputs

local gearGeneration = 0 -- bumped when quest reward values may have changed (see gearChanged)

local function inputSignature(log)
    local s = ns.settings
    local settingsSig = {}
    for _, k in ipairs({"followUpDepth", "followUpRange", "stopRadius", "maxStops", "maxSuggestions", "maxDetour",
        "maxLevelAbove", "includeDungeons", "includePvP", "moveOnBelow", "lowLevelMaxDetour",
        "lowLevelMaxSeconds"}) do
        settingsSig[#settingsSig + 1] = tostring(s[k])
    end
    return table.concat({
        Rec.LogSignature(log), UnitLevel("player"), table.concat(settingsSig, ","),
        ns.Flights.Count(), string.format("%.1f", ns.Geo.groundSpeed),
        tostring(Rec.zoneIndex ~= nil), tostring(Rec.zoneSummary), Rec.cacheGeneration, gearGeneration,
        progressGeneration, tostring(ns.Death.State()),
    }, "|")
end

local function computePlan(force)
    local settings = ns.settings
    local phases, last = {}, jobWork()
    local function mark(name)
        local w = jobWork()
        phases[#phases + 1] = {name = name, ms = w - last}
        last = w
    end
    local log = Source.QuestLog()
    local sig = inputSignature(log)
    -- On a flight, zeppelin or boat, plan from where it lands (Data/Transit.lua). A ghost: from your corpse.
    local pos = ns.Transit.Destination() or ns.Death.Corpse() or Source.PlayerPosition()
    if not force and lastInputs and sig == lastInputs and pos and lastPlanPos and pos.inst == lastPlanPos.inst
        and ns.Geo.Straight(pos, lastPlanPos) <= settings.replanDistance then
        return nil -- nothing changed
    end
    lastInputs = sig
    Rec.hearth = nil
    local plan = Rec.Plan(settings, mark, log)
    -- Your hearthstone, when it's ready: kept in this and the following plans only when it clearly helps.
    local hearth = settings.useHearth ~= false and ns.Hearth.Available()
    if hearth then
        plan = Rec.ChooseHearth(plan, hearth, Rec.QuestLogSize(settings) - (settings.questLogSpare or 2),
            function() return Rec.Plan(settings, mark, log) end)
        mark("hearthstone")
    end
    if not plan.error then
        -- Suggestions are found along the route of your own quests, then woven into it: the route is
        -- planned again with them in, so their pickups, work and hand-ins become stops like the rest.
        -- The dungeon to head for (you want to run every one at your level): its quests are picked up
        -- on the way and its entrance is a stop.
        local dungeons = Rec.DungeonAdvice(plan.level, settings)
        -- A dungeon whose stop you skipped (the guide's Skip stop) isn't headed for this session.
        local candidates = dungeons
        if ns.state.skippedStops and dungeons then
            candidates = {}
            for _, d in ipairs(dungeons) do
                if not (d.areaId and ns.state.skippedStops["dungeon:" .. d.areaId]) then candidates[#candidates + 1] = d end
            end
        end
        local target = Rec.ChooseDungeon(candidates, settings.dungeonFocus, settings.dungeonFocusName)
        plan.dungeonTarget = target
        local suggestions = Rec.Suggest(plan, settings)
        mark("suggestions")
        local logMax, logRoom = plan.questLogMax, plan.questLogRoom
        if #suggestions > 0 or target then
            plan = Rec.Plan(settings, mark, log, suggestions, target)
        end
        -- The suggestions take the route to new places: weigh the rest again against that route,
        -- and add the best while your quest log has room at its fullest point along the way.
        if logMax then
            local limit = logMax - (settings.questLogSpare or 2)
            -- Again while the log still has room somewhere along the way: each round's quests take the
            -- route to new places, and hand-ins along a long route free room for more.
            for _ = 1, Rec.MORE_ROUNDS do
                local slack = limit - Rec.LogPeak(plan)
                if slack <= 0 then break end
                local more = Rec.SuggestMore(plan, settings, suggestions)
                local n = math.min(slack, #more)
                for i = 1, n do suggestions[#suggestions + 1] = more[i] end
                Rec.RecordWeighed(more, slack)
                if n == 0 then break end
                plan = Rec.Plan(settings, mark, log, suggestions, target)
                mark("more suggestions")
            end
            -- Too full somewhere along the way (follow-ups picked up before hand-ins): drop the
            -- least worthwhile suggestions until it fits.
            local over = Rec.LogPeak(plan) - limit
            if over > 0 then
                Rec.DropWorst(suggestions, over)
                plan = Rec.Plan(settings, mark, log, suggestions, target)
                mark("fit the quest log")
            end
        end
        -- Rare drops are farmed a share at a time wherever the route already takes you near their mobs.
        if not plan.error and Rec.FarmAlong(plan, settings) > 0 then mark("farm along the way") end
        -- The finished route: hand-ins ordered for XP when it levels you up.
        local pace = ns.Pace.Calibration()
        if not plan.error and Rec.OrderForXP(plan, settings,
            {level = plan.level, xp = UnitXP("player"), xpMax = UnitXPMax("player")},
            pace and pace.secondsPerKill or Rec.SECONDS_PER_KILL) then
            mark("XP order")
        end
        -- Quests that open up at a level you'll reach along the way, while you're still close by.
        if not plan.error and Rec.AddLevelUnlocked(plan, settings,
            {level = plan.level, xp = UnitXP("player"), xpMax = UnitXPMax("player")},
            pace and pace.secondsPerKill or Rec.SECONDS_PER_KILL) > 0 then
            mark("quests you level into")
        end
        -- New flight paths near the route: learn them on the way (each makes later travel faster).
        if not plan.error and settings.learnFlightPaths and Source.FlightMasters then
            local unknown = {}
            for _, fm in ipairs(Source.FlightMasters()) do
                if fm.loc.inst == plan.player.inst and ns.Flights.Knows(fm.loc) ~= true
                    and not (ns.state.skippedStops and ns.state.skippedStops["fp:" .. fm.id]) then
                    local node = ns.Flights.NodeFor(fm.loc)
                    unknown[#unknown + 1] = {id = fm.id, name = fm.name, loc = fm.loc, node = node and node.name}
                end
            end
            if Rec.AddFlightPaths(plan, settings, unknown) > 0 then mark("flight paths") end
        end
        -- New abilities to learn: a stop at your class trainer.
        if not plan.error and settings.trainerStops ~= false and not ns.state.skipTrainer
            and Rec.NeedsTraining(plan.level, settings.trainedLevel)
            and Source.ClassTrainers then
            if Rec.AddTrainer(plan, settings, Source.ClassTrainers()) then mark("trainer") end
        end
        -- Whatever moved after planning, a pickup, hand-in or objective where you stand still comes first.
        if not plan.error and Rec.HereFirst(plan, settings) then mark("here first") end
        -- No walking through a zone far above your level: fly around it, or say so.
        if not plan.error and Rec.AvoidDangerousWalks(plan, settings) > 0 then mark("dangerous zones") end
        -- What it sends you to first: kept first next time unless a new route is clearly better.
        Rec.lastFirstId = plan.route and plan.route[1] and plan.route[1].task.id or nil
        -- Dead: back to your body before anything else (Data/Death.lua).
        local death = ns.Death.Info()
        if death and not plan.error and Rec.AddCorpseRun(plan, settings, death) then mark("corpse run") end
        plan.suggestions = suggestions
        plan.questLogMax, plan.questLogRoom = logMax, logRoom
        plan.logPeak = Rec.LogPeak(plan)
        plan.dungeons = dungeons
        plan.dungeonTarget = target
        plan.zones = Rec.ZoneAdvice(plan, settings)
        mark("dungeons and zones")
        -- Real travel times for the stops on show, from Shortest Path Forever (roads, flight paths, boats).
        if ns.Providers.HasTravel() then
            local fromMap, fx, fy
            local trip = ns.Transit.Trip()
            if trip then
                -- Times are from where your ride lands. A dock gets its continent's map.
                if trip.map then
                    fromMap, fx, fy = trip.map, trip.x, trip.y
                elseif Source.WorldToMap then
                    fromMap, fx, fy = Source.WorldToMap(trip.to)
                end
            end
            for i, stop in ipairs(plan.stops) do
                if i > settings.maxStops then break end
                local map = Source.UiMapFor(stop.loc.areaId)
                local x, y = Source.ToZone(stop.loc)
                if not map or not x then break end
                stop.map, stop.x, stop.y = map, x / 100, y / 100
                if stop.steps[1] and stop.steps[1].task.kind == "hearth" then
                    stop.eta = ns.Geo.HEARTH_SECONDS
                elseif stop.flight and (stop.flight.from.learned or stop.flight.to.learned) then
                    -- It flies from a flight path the route has you learn first: Shortest Path Forever
                    -- doesn't know it yet, so its time would be for the long way round.
                    stop.eta = nil
                else
                    stop.eta = ns.Providers.TravelSeconds(map, x / 100, y / 100, fromMap, fx, fy)
                end
                fromMap, fx, fy = map, x / 100, y / 100
                ns.Yield()
            end
            mark("travel times")
        end
        -- What the plan is worth, and how soon it gets you to the next level. Ground travel is timed at
        -- the pace you really travel at, once it's measured (Data/Pace.lua).
        local travel = ns.Pace.TravelCalibration()
        Rec.travelFactor = travel and travel.travelFactor or nil
        local me = {
            level = plan.level, xp = UnitXP("player"), xpMax = UnitXPMax("player"),
            rested = GetXPExhaustion and GetXPExhaustion() or 0,
            pace = ns.Pace.Calibration(),
        }
        plan.xp = Rec.EstimateXP(plan, me)
        -- The headline: how long to the next level, and to the next dungeon you can't run yet. The plan's
        -- estimate, blended with your own recent XP rate (everything you earned over the last few hours of
        -- play) once there is enough of it.
        local rate, source = ns.Pace.BlendedRate(plan.xp.xpPerHour)
        local _, minutes = ns.Pace.RecentRate()
        plan.rate = {xpPerHour = rate, source = source, minutes = minutes}
        plan.nextLevelIn = Rec.TimeToLevel(plan.level + 1, plan.rate, me)
        plan.nextDungeon = Rec.NextDungeon(plan.level)
        if plan.nextDungeon then
            plan.nextDungeon.inSeconds = Rec.TimeToLevel(plan.nextDungeon.minLevel, plan.rate, me)
        end
        plan.dungeonOverview = Rec.DungeonOverview(plan.level, settings, plan.rate, me)
        -- Attune's chains with what to do next, for the Attunements tab.
        plan.attuneOverview = Rec.AttuneOverview(plan.level)
        for _, a in ipairs(plan.attuneOverview or {}) do
            if a.opensAt and a.opensAt > plan.level then a.opensIn = Rec.TimeToLevel(a.opensAt, plan.rate, me) end
        end
        -- Every chain, those still to come included (the tab's fallback without Attune).
        plan.attunementsAll = Rec.Attunements(plan.level, true)
        for _, a in ipairs(plan.attunementsAll) do
            if a.opensAt and a.opensAt > plan.level then a.opensIn = Rec.TimeToLevel(a.opensAt, plan.rate, me) end
        end
    end
    plan.phases = phases
    return plan
end

local startRefresh

-- The last plan in words, kept in the saved variables (written on /reload or logout), so a route
-- that looks wrong can be looked at afterwards: every stop and step in order, and what was left out.
local function snapshot(plan)
    if plan.error then return end
    local stops = {}
    for i, stop in ipairs(plan.stops or {}) do
        local x, y = Source.ToZone(stop.loc)
        local steps = {}
        for _, step in ipairs(stop.steps) do
            local t = step.task
            steps[#steps + 1] = string.format("%s %s [%s]%s", t.kind, tostring(t.name), tostring(t.questId),
                t.text and (" " .. t.text) or "")
        end
        stops[i] = string.format("%d. %s (%.0f, %.0f) %.0f yd: %s", i, tostring(Source.ZoneName(stop.loc.areaId)),
            x or -1, y or -1, stop.travel or 0, table.concat(steps, "; "))
    end
    local left = {}
    for _, n in ipairs(plan.info and plan.info.notNow or {}) do
        left[#left + 1] = string.format("not now: %s [%s] %s: %s", tostring(n.quest.name), tostring(n.quest.questId),
            tostring(n.status), table.concat(n.reasons or {}, "; "))
    end
    local p = plan.player
    QuestLogRouterDB.lastPlan = {at = date and date("%Y-%m-%d %H:%M:%S") or nil, level = plan.level,
        from = p and string.format("%.0f, %.0f, %s", p.x, p.y, tostring(p.inst)) or nil, stops = stops, left = left}
end

local announce = false -- you asked for this re-plan: say when it's done
local forceAgain = false -- you asked while one was already running: run a full one right after

local function finishRefresh(job, plan)
    lastRefreshAt = now()
    -- Where next counts your quest log at your level: work it out again once a quest in it is done.
    if plan and plan.log and Rec.zoneSummary and ns.RebuildZoneSummary
        and (Rec.LogKey(plan.log) ~= Rec.zoneSummary.logKey or Rec.zoneSummary.level ~= UnitLevel("player")) then
        ns.RebuildZoneSummary()
    end
    if ns.UI and ns.UI.SetBusy then ns.UI.SetBusy(false) end
    if announce and plan then
        announce = false
        local suggested = 0
        for _, x in ipairs(plan.suggestions or {}) do if not x.later then suggested = suggested + 1 end end
        ns.Print(string.format("plan updated: %d stops, %d quests to pick up (%.1f s).", #(plan.stops or {}),
            suggested, math.max(0, now() - (job.started or now()))))
    end
    local s = ns.stats
    if not plan then
        s.skipped = (s.skipped or 0) + 1
        return
    end
    s.lastRefresh = {cpu = job.cpu, slices = job.slices, at = lastRefreshAt, phases = plan.phases,
        wall = math.max(0, now() - (job.started or now()))}
    plan.work = {cpu = job.cpu, wall = s.lastRefresh.wall, slices = job.slices}
    s.refreshes[#s.refreshes + 1] = {at = lastRefreshAt, cpu = job.cpu}
    while s.refreshes[1] and s.refreshes[1].at < lastRefreshAt - 300 do table.remove(s.refreshes, 1) end
    if not plan.error then lastPlanPos = plan.player end
    ns.state.plan = plan
    ns.Safe("snapshot", snapshot)(plan)
    if ns.UI then ns.UI.Render(plan) end
    if ns.DungeonsUI then ns.DungeonsUI.Render(plan) end
    if ns.Waypoint then ns.Safe("waypoint", ns.Waypoint.Update)(plan) end
    if ns.Target then ns.Safe("target", ns.Target.Update)(plan) end
    if ns.Guide then ns.Safe("guide", ns.Guide.Update)(plan) end
    if ns.Debug then ns.Safe("debug log", ns.Debug.OnPlan)(plan) end
    if forceAgain then
        forceAgain, refreshAgain = false, false
        startRefresh(true)
    elseif refreshAgain then
        refreshAgain = false
        ns.ScheduleRefresh(0)
    end
end

local refreshAfterCombat = false

---Is anything showing the plan? The planner, the guide or Shortest Path Forever's guidance: then
---it's kept up to date as you play. With all of them off, Quest Log Router rests until one opens.
function ns.PlanWanted()
    local s = ns.settings
    if s.shown then return true end
    if s.guideShown ~= false then return true end
    return ns.Waypoint and ns.Waypoint.Following and ns.Waypoint.Following() or false
end

startRefresh = function(force)
    if not ns.state.ready or not ns.PlanWanted() then return end
    if inCombat() then
        refreshAfterCombat = (force and "force") or refreshAfterCombat or "auto"
        return
    end
    local plan
    local started = ns.RunJob("refresh", function() plan = computePlan(force) end,
        function(job) finishRefresh(job, plan) end,
        function()
            lastRefreshAt = now()
            if ns.UI and ns.UI.SetBusy then ns.UI.SetBusy(false) end
        end)
    if started then
        if ns.UI and ns.UI.SetBusy then ns.UI.SetBusy(true) end
    elseif force then
        forceAgain = true -- the one running may have started before your change
    else
        refreshAgain = true
    end
end

---Re-plan now (a click, a slash command, opening the window). `fromYou`: say in chat when it's done.
function ns.Refresh(fromYou)
    if fromYou then
        announce = true
        if inCombat() then ns.Print("re-planning after this fight.") end
    end
    startRefresh(true)
end

---Re-plan after `delay` seconds, at most once per MIN_INTERVAL. Repeated calls fold into one.
---@param soon boolean? progress you just made (a kill, an item): allow a re-plan sooner
function ns.ScheduleRefresh(delay, soon)
    if refreshTimerPending then return end
    refreshTimerPending = true
    local wait = math.max(delay or 1, lastRefreshAt + (soon and PROGRESS_INTERVAL or MIN_INTERVAL) - now())
    After(wait, function()
        refreshTimerPending = false
        startRefresh()
    end)
end

-- "Where next" is where to go from here, now: at your level, with the quests in your log counted.
local function rebuildZoneSummary()
    if not Rec.zoneIndex then return end
    local level = UnitLevel("player")
    ns.RunJob("zone-summary", function() Rec.BuildZoneSummaryAsync(level, ns.settings) end, function(job)
        ns.stats.zoneSummaryMs = job.cpu
        ns.ScheduleRefresh(0.1)
    end)
end
ns.RebuildZoneSummary = rebuildZoneSummary

-- What you can pick up changes when you accept, hand in or abandon a quest, or level up.
local function questStateChanged()
    Rec.ClearCaches()
end

-- Which quest rewards are upgrades changes with your gear, your Pawn build, or as item data loads.
local function gearChanged()
    gearGeneration = gearGeneration + 1
    Rec.ClearGear()
    ns.ScheduleRefresh(1)
end


-- Flights are weighed against how fast you move on the ground, so learn that as you play: the speed
-- you move at most often this session, outside flights and water (7 running, more once mounted). The
-- most common speed, not the fastest: a moment of a speed boost shouldn't make the whole plan think
-- you travel faster. Never below a run.
local SPEED_SAMPLES = 60
local speedSamples = {}
local function typicalSpeed()
    local count, best = {}, nil
    for _, v in ipairs(speedSamples) do
        count[v] = (count[v] or 0) + 1
        if not best or count[v] > count[best] or (count[v] == count[best] and v > best) then best = v end
    end
    return best
end

local function sampleGroundSpeed()
    if not GetUnitSpeed or (UnitOnTaxi and UnitOnTaxi("player")) or (IsSwimming and IsSwimming()) then return end
    local speed = GetUnitSpeed("player")
    if not speed or isSecret(speed) or speed < 1 or speed >= 20 then return end -- standing, or not on the ground
    speedSamples[#speedSamples + 1] = math.floor(speed * 2 + 0.5) / 2
    while #speedSamples > SPEED_SAMPLES do table.remove(speedSamples, 1) end
    if #speedSamples < 5 then return end
    local typical = math.max(7, typicalSpeed())
    if math.abs(typical - ns.Geo.groundSpeed) >= 0.5 then
        ns.Geo.SetGroundSpeed(typical)
        ns.ScheduleRefresh(0.5)
    end
end
ns.SampleGroundSpeed = sampleGroundSpeed

local function loadFlightNetwork()
    ns.Geo.SetFlightNetwork(ns.Flights.KnownNodes())
end

-- Re-plan once you have walked a fair distance, since the plan starts from where you stand.
NewTicker(4, function()
    if not ns.state.ready or inCombat() then return end
    sampleGroundSpeed()
    local here = Source.PlayerPosition()
    if ns.Transit.Sample(here) then ns.ScheduleRefresh(0.1) end
    local riding = ns.Transit.Destination() or (UnitOnTaxi and UnitOnTaxi("player"))
    if not riding then ns.Places.Record(here) end
    ns.Pace.Tick(here, riding and true or false)
    -- While riding, the plan already starts where the ride lands: don't chase your position.
    -- A ghost: the plan starts at your corpse, wherever you run.
    if not ns.PlanWanted() or not lastPlanPos or riding or ns.Death.State() == "ghost" then return end
    local pos = Source.PlayerPosition()
    if pos and (pos.inst ~= lastPlanPos.inst or ns.Geo.Straight(pos, lastPlanPos) > ns.settings.replanDistance) then
        ns.ScheduleRefresh(0.1)
    end
end)

---------------------------------------------------------------------------------------------------
-- Startup
---------------------------------------------------------------------------------------------------

local function start()
    local ok, problem = Source.Init()
    if not ok then
        print("cannot start: " .. tostring(problem))
        return
    end
    ns.state.ready = true
    loadFlightNetwork()
    if ns.UI then ns.UI.Create() end
    ns.Refresh()
    ns.RunJob("zone-index", Rec.BuildZoneIndexAsync, function()
        -- Zone levels (which places are too dangerous yet) come from the index: judge quests again.
        Rec.ClearCaches()
        rebuildZoneSummary()
    end)
    ns.RunJob("reward-index", Source.BuildRewardIndexAsync, function() gearChanged() end)
    if Source.BuildTrainerIndexAsync then
        ns.RunJob("trainers", Source.BuildTrainerIndexAsync, function() ns.ScheduleRefresh(0.5) end)
    end
end

local function waitForQuestie(attempt)
    attempt = attempt or 1
    if Source.IsReady() then
        start()
    elseif attempt > 120 then
        print("Questie did not finish loading, so there is nothing to plan with. Is Questie (and QuestieDB) enabled?")
    else
        After(1, function() waitForQuestie(attempt + 1) end)
    end
end

local events = CreateFrame("Frame")
events:RegisterEvent("ADDON_LOADED")
events:RegisterEvent("PLAYER_LOGIN")
-- "Interface action failed because of an AddOn": the game says which addon and what it tried, in
-- these two events. Logged (/qlr errors) and said once in chat, whichever addon it was.
events:RegisterEvent("ADDON_ACTION_BLOCKED")
events:RegisterEvent("ADDON_ACTION_FORBIDDEN")
local blockedSeen = {}
events:SetScript("OnEvent", function(_, event, arg1, arg2, arg3)
    if event == "ADDON_ACTION_BLOCKED" or event == "ADDON_ACTION_FORBIDDEN" then
        local who, what = tostring(arg1), tostring(arg2)
        local text = string.format("%s: %s tried %s%s", event == "ADDON_ACTION_BLOCKED" and "blocked" or "forbidden",
            who, what, InCombatLockdown and InCombatLockdown() and " (in combat)" or "")
        -- Only Quest Log Router's own go in /qlr errors; another addon's is named once in chat and noted in the debug log.
        if who == "QuestLogRouter" then ns.LogError("interface action", text, debugstack and debugstack(2, 8, 0) or "") end
        if ns.Debug then ns.Debug.LogEvent("interface action", text) end
        local key = who .. ":" .. what
        if not blockedSeen[key] then
            blockedSeen[key] = true
            print("\"Interface action failed\" came from " .. who .. " (" .. what .. ")."
                .. (who == "QuestLogRouter" and " /qlr errors keeps the details." or " That's not Quest Log Router."))
        end
        return
    end
    -- Each quest taken or handed in ends one walk and starts the next: how fast you really travel.
    if (event == "QUEST_TURNED_IN" or event == "QUEST_ACCEPTED") and ns.state.ready then
        ns.Safe("travel pace", function() ns.Pace.OnQuestEvent(Source.PlayerPosition(), ns.Geo.groundSpeed) end)()
    end
    if ns.Debug and ns.settings.debugLog and ns.state.ready then
        ns.Safe("debug log", function()
            if event == "QUEST_TURNED_IN" then
                ns.Debug.LogEvent("handed in", string.format("%s [%s] +%s XP", tostring(Source.QuestName(arg1)),
                    tostring(arg1), tostring(arg2)))
            elseif event == "QUEST_ACCEPTED" then
                local id = arg2 or arg1 -- (questLogIndex, questID) on older clients, (questID) on newer
                ns.Debug.LogEvent("accepted", string.format("%s [%s]", tostring(Source.QuestName(id)), tostring(id)))
            elseif event == "QUEST_REMOVED" then
                ns.Debug.LogEvent("removed", string.format("[%s]", tostring(arg1)))
            elseif event == "PLAYER_LEVEL_UP" then
                ns.Debug.LogEvent("level up", tostring(arg1))
                After(3, function() ns.Debug.Snapshot("level " .. tostring(arg1)) end)
            elseif event == "ZONE_CHANGED_NEW_AREA" then
                ns.Debug.LogEvent("zone", "")
            elseif event == "TAXIMAP_OPENED" then
                ns.Debug.LogEvent("flight master", "")
            elseif event == "CHAT_MSG_COMBAT_XP_GAIN" then
                ns.Debug.CountKill()
            end
        end)()
    end
    if event == "ADDON_LOADED" and arg1 == addonName then
        QuestLogRouterDB = QuestLogRouterDB or {}
        for k, v in pairs(DEFAULTS) do
            if QuestLogRouterDB[k] == nil then QuestLogRouterDB[k] = v end
        end
        ns.settings = QuestLogRouterDB
        if ns.Options then ns.Safe("options", ns.Options.Register)() end
    elseif event == "PLAYER_LOGIN" then
        if ns.Debug then ns.Safe("debug log", ns.Debug.MoveOldLog)() end
        waitForQuestie()
        for _, e in ipairs({"QUEST_LOG_UPDATE", "QUEST_ACCEPTED", "QUEST_REMOVED", "QUEST_TURNED_IN",
            "ZONE_CHANGED_NEW_AREA", "PLAYER_LEVEL_UP", "PLAYER_ENTERING_WORLD", "TAXIMAP_OPENED",
            "TRADE_SKILL_SHOW", "TRADE_SKILL_LIST_UPDATE", "AUCTION_HOUSE_CLOSED", "PLAYER_EQUIPMENT_CHANGED", "GET_ITEM_INFO_RECEIVED",
            "SKILL_LINES_CHANGED", "PLAYER_REGEN_ENABLED", "PLAYER_REGEN_DISABLED", "CHAT_MSG_COMBAT_XP_GAIN",
            "BAG_UPDATE_DELAYED", "BANKFRAME_OPENED", "BANKFRAME_CLOSED", "PLAYERBANKSLOTS_CHANGED",
            "TRAINER_SHOW", "TRAINER_UPDATE", "TRAINER_CLOSED", "HEARTHSTONE_BOUND",
            "PLAYER_DEAD", "PLAYER_ALIVE", "PLAYER_UNGHOST"}) do
            events:RegisterEvent(e)
        end
        events:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
    elseif event == "TRADE_SKILL_SHOW" or event == "TRADE_SKILL_LIST_UPDATE" then
        -- The only moment the game lists your recipes. Read them once the list has filled in; the
        -- list event fires in bursts, so one read per burst.
        if ns.state.ready and not ns.state.recipeScanPending then
            ns.state.recipeScanPending = true
            After(0.5, function()
                ns.state.recipeScanPending = false
                local n, profession, fresh = ns.Market.RecordOpenProfession()
                if fresh and fresh > 0 then
                    print(string.format("recorded %d new %s recipe%s.", fresh, tostring(profession), fresh == 1 and "" or "s"))
                end
                if n and n > 0 and n ~= ns.state.lastRecipeCount then
                    ns.state.lastRecipeCount = n
                    Rec.ClearCaches()
                    ns.ScheduleRefresh(0)
                end
            end)
        end
    elseif event == "PLAYER_REGEN_DISABLED" then
        ns.Pace.OnFightStart()
    elseif event == "CHAT_MSG_COMBAT_XP_GAIN" then
        -- One per kill that gives XP. Only counted, never read: in combat its text may be hidden.
        ns.Pace.OnXPGain()
        -- A kill: plan again (in combat this waits for the fight to end, see startRefresh).
        if ns.state.ready then
            progressGeneration = progressGeneration + 1
            ns.ScheduleRefresh(0.5, true)
        end
    elseif event == "BAG_UPDATE_DELAYED" then
        -- Something entered or left your bags: a quest item looted, used, sold, banked or mailed.
        if ns.state.ready then
            -- Moving items between bags and bank bags while the bank is open: keep the record current.
            if ns.state.bankOpen then ns.Bank.Record() end
            progressGeneration = progressGeneration + 1
            ns.ScheduleRefresh(0.5, true)
        end
    elseif event == "PLAYER_REGEN_ENABLED" then
        -- Read the XP bar a moment after the fight, once the last kill's XP has landed.
        After(1, function() ns.Pace.OnFightEnd() end)
        if refreshAfterCombat and ns.state.ready then
            local forced = refreshAfterCombat == "force"
            refreshAfterCombat = false
            if forced then ns.Refresh() else ns.ScheduleRefresh(0.5, true) end
        end
    elseif event == "BANKFRAME_OPENED" or event == "PLAYERBANKSLOTS_CHANGED" then
        -- The only time the game shows your bank: remember what's in it.
        if ns.state.ready then
            ns.state.bankOpen = event == "BANKFRAME_OPENED" or ns.state.bankOpen
            After(0.3, function()
                ns.Bank.Record()
                Rec.ClearCaches()
                ns.ScheduleRefresh(0.5, true)
            end)
        end
    elseif event == "BANKFRAME_CLOSED" then
        ns.state.bankOpen = false
    elseif event == "PLAYER_EQUIPMENT_CHANGED" then
        if ns.state.ready then
            ns.Providers.ClearGear()
            gearChanged()
        end
    elseif event == "GET_ITEM_INFO_RECEIVED" then
        -- A quest reward Pawn was waiting on has loaded: judge it on the next re-plan.
        if ns.state.ready and ns.Providers.ItemLoaded(arg1) then gearChanged() end
    elseif event == "SKILL_LINES_CHANGED" then
        -- A profession learned or skilled up: herb and ore nodes you could not gather may now be open.
        -- Fires often while gathering, so only clear when a gathering skill actually changed.
        if ns.state.ready then
            local now = (ns.Gathering.PlayerSkill("Mining") or -1) .. ":" .. (ns.Gathering.PlayerSkill("Herbalism") or -1)
            if now ~= ns.state.gatherSkills then
                ns.state.gatherSkills = now
                Rec.ClearCaches()
                ns.ScheduleRefresh(1)
            end
        end
    elseif event == "AUCTION_HOUSE_CLOSED" then
        -- Auctionator may have new prices: items you could not get before might be buyable now.
        if ns.state.ready then
            Rec.ClearCaches()
            ns.ScheduleRefresh(1)
        end
    elseif event == "TRAINER_SHOW" or event == "TRAINER_UPDATE" or event == "TRAINER_CLOSED" then
        -- At your class trainer: once nothing is left to learn, you're trained for this level.
        if ns.state.ready and event ~= "TRAINER_CLOSED" then
            ns.Safe("trainer", function()
                if IsTradeskillTrainer and IsTradeskillTrainer() then return end
                if not GetNumTrainerServices or not GetTrainerServiceInfo then return end
                local available = 0
                for i = 1, GetNumTrainerServices() do
                    local _, _, category = GetTrainerServiceInfo(i)
                    if category == "available" then available = available + 1 end
                end
                ns.state.trainerAvailable = available
            end)()
        elseif ns.state.ready and event == "TRAINER_CLOSED" then
            if ns.state.trainerAvailable == 0 and ns.settings.trainedLevel ~= UnitLevel("player") then
                ns.settings.trainedLevel = UnitLevel("player")
                ns.ScheduleRefresh(0.5)
            end
            ns.state.trainerAvailable = nil
        end
    elseif event == "PLAYER_DEAD" or event == "PLAYER_ALIVE" or event == "PLAYER_UNGHOST" then
        -- Died, released, or alive again: the route starts with your corpse, or no longer does.
        if ns.state.ready then ns.ScheduleRefresh(0, true) end
    elseif event == "HEARTHSTONE_BOUND" then
        -- You bound your hearthstone here: this is where it takes you from now on.
        ns.Hearth.Record()
        if ns.state.ready then ns.ScheduleRefresh(0.5) end
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        if arg1 == "player" and ns.state.ready then ns.Hearth.Cast(arg3) end
    elseif event == "TAXIMAP_OPENED" then
        -- The only moment the game tells us which flight paths you know.
        if ns.state.ready then
            ns.Flights.RecordOpenMap()
            loadFlightNetwork()
            ns.ScheduleRefresh(0.5)
        end
    elseif ns.state.ready then
        if event == "PLAYER_LEVEL_UP" or event == "QUEST_TURNED_IN" or event == "QUEST_ACCEPTED"
            or event == "QUEST_REMOVED" then
            -- What you can pick up has changed. Give Questie a moment to record it first.
            After(2, function()
                questStateChanged()
                rebuildZoneSummary() -- your level or your quest log changed
                ns.ScheduleRefresh(0)
            end)
        else
            -- Questie updates its own quest data a moment after the game's events.
            ns.ScheduleRefresh(2)
        end
    end
end)

---------------------------------------------------------------------------------------------------
-- Skipping quests
---------------------------------------------------------------------------------------------------

---Leaves a quest out of the plan: for Rec.SKIP_MINUTES, or `forGood`.
function ns.SkipQuest(questId, name, forGood)
    if not questId then return end
    Rec.Skip(questId, name, forGood)
    name = name or Source.QuestName(questId) or ("quest " .. questId)
    if forGood then
        ns.Print(name .. " won't be planned or suggested again. Bring it back from the Plan tab (Skipped) or /qlr unskip.")
    else
        ns.Print(string.format("%s skipped for %d minutes.", name, Rec.SKIP_MINUTES))
        -- Plan it again once the skip runs out.
        After(Rec.SKIP_MINUTES * 60 + 1, function() ns.ScheduleRefresh(0) end)
    end
    rebuildZoneSummary()
    ns.Refresh()
end

---Plans a run of a dungeon (its areaId): its quests and the chains that open more are picked up on
---the way to its entrance. nil stops planning one.
---Never run a dungeon (`skip` true), or bring it back: it's not suggested, and its quests are left out.
function ns.SkipDungeon(name, skip)
    ns.state.busyReason = skip and ("Re-planning without " .. name) or ("Re-planning with " .. name)
    Rec.SkipDungeon(name, skip)
    ns.Print(skip and (name .. ": skipped for good. Its quests won't be planned or suggested. Bring it back from Goals.")
        or (name .. " is back."))
    rebuildZoneSummary()
    ns.Refresh(true)
end

---Is this dungeon (a Rec.DungeonAdvice or DungeonOverview entry) the run you chose? By name: Scarlet
---Monastery's wings share one area.
function ns.IsRun(d)
    local s = ns.settings
    if not d or not s.dungeonFocus then return false end
    if s.dungeonFocusName then return d.name == s.dungeonFocusName end
    return d.areaId == s.dungeonFocus
end

function ns.SetDungeonFocus(areaId, name)
    ns.state.busyReason = areaId and ("Planning your run of " .. tostring(name or "the dungeon")) or "Planning without the run"
    ns.settings.dungeonFocus = areaId
    ns.settings.dungeonFocusName = areaId and name or nil
    if areaId then
        local name
        for _, d in ipairs(ns.state.plan and ns.state.plan.dungeons or {}) do if d.areaId == areaId then name = d.name end end
        ns.Print("planning your run of " .. tostring(name or "the dungeon") .. ": its quests, then the entrance.")
    else
        ns.Print("no longer planning a dungeon run; the plan picks the dungeon again.")
    end
    ns.Refresh(true)
end

---Brings a skipped quest back (`questId` nil: every quest skipped for now; "all": those never shown too).
function ns.UnskipQuest(questId)
    if questId == "all" or questId == nil then
        for _, sk in ipairs(Rec.SkippedList()) do
            if sk.questId and (questId == "all" or sk.state == "skipped") then Rec.Unskip(sk.questId) end
        end
    else
        Rec.Unskip(questId)
        ns.Print((Source.QuestName(questId) or ("quest " .. questId)) .. " is back in the plan.")
    end
    rebuildZoneSummary()
    ns.Refresh()
end

---------------------------------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------------------------------

local function onOff(value) return value and "on" or "off" end

SLASH_QUESTLOGROUTER1 = "/questlogrouter"
SLASH_QUESTLOGROUTER2 = "/qlr"
SlashCmdList.QUESTLOGROUTER = function(msg)
    local cmd, arg = (msg or ""):lower():match("^%s*(%S*)%s*(.-)%s*$")
    local s = ns.settings
    if cmd == "" or cmd == "toggle" then
        if ns.UI then ns.UI.Toggle() end
    elseif cmd == "refresh" then
        ns.Refresh(true)
    elseif cmd == "depth" and tonumber(arg) then
        s.followUpDepth = math.max(0, math.min(3, tonumber(arg)))
        print("planning " .. s.followUpDepth .. " follow-up quest(s) ahead.")
        ns.Refresh(true)
    elseif cmd == "spare" and tonumber(arg) then
        s.questLogSpare = math.max(0, math.min(10, math.floor(tonumber(arg))))
        print("keeping " .. s.questLogSpare .. " quest log slot(s) free when suggesting quests.")
        ns.Refresh(true)
    elseif cmd == "detour" and tonumber(arg) then
        s.maxDetour = math.max(100, tonumber(arg))
        print("suggesting quests costing up to " .. s.maxDetour .. " yards of extra travel.")
        ns.Refresh(true)
    elseif cmd == "dungeons" then
        s.includeDungeons = not s.includeDungeons
        print("dungeon quests in suggestions: " .. onOff(s.includeDungeons))
        Rec.ClearCaches()
        rebuildZoneSummary()
        ns.Refresh(true)
    elseif cmd == "options" or cmd == "config" or cmd == "settings" then
        ns.Options.Open()
    elseif cmd == "log" then
        if arg == "on" or arg == "off" then
            s.debugLog = arg == "on"
            if s.debugLog then ns.Debug.Snapshot("log turned on"); ns.Debug.LogEvent("log on", "") end
            print("debug log " .. arg .. ". It's saved when you /reload or log out (" .. ns.Debug.LogSummary() .. ").")
        elseif arg == "clear" then
            ns.Debug.ClearLog()
            print("debug log cleared.")
        else
            print("debug log: " .. (s.debugLog and "on" or "off") .. ", " .. ns.Debug.LogSummary()
                .. ". /qlr log on, /qlr log off, /qlr log clear.")
        end
    elseif cmd == "debug" then
        local note = arg:match("^snapshot") and ((msg or ""):match("^%s*%S+%s+%S+%s*(.-)%s*$") or "")
        if note then
            -- The full debug text, saved now (log on or not), with what you typed as its note.
            if ns.Debug.Snapshot(note ~= "" and ("you: " .. note) or "you asked", true, true) then
                print("snapshot saved (" .. ns.Debug.LogSummary() .. "). It's written to disk on /reload or logout.")
            else
                print("no plan yet to take a snapshot of.")
            end
        else
            ns.Debug.Show()
        end
    elseif cmd == "why" then
        local text = arg or ""
        if text == "" then print("Quest Log Router: /qlr why <quest name or id>"); return end
        local found = Rec.FindQuests(text, ns.state.plan)
        if #found == 0 then print("Quest Log Router: no quest near you or in your log matches \"" .. text .. "\".") return end
        for i = 1, math.min(#found, 3) do
            for _, line in ipairs(Rec.Explain(found[i], ns.state.plan, s)) do print("  " .. line) end
        end
        if #found > 3 then print(string.format("  ...and %d more. Use the quest's id to pick one.", #found - 3)) end
    elseif cmd == "skip" or cmd == "never" or cmd == "unskip" then
        local text = arg or ""
        if cmd == "unskip" and (text == "" or text == "all") then
            ns.UnskipQuest(text == "all" and "all" or nil)
            print(text == "all" and "every skipped quest is back." or "quests skipped for now are back.")
            return
        end
        if text == "" then
            local list = Rec.SkippedList()
            print(#list == 0 and "no quests skipped." or "skipped:")
            for _, sk in ipairs(list) do
                print(string.format("  %s%s %s", tostring(sk.name), sk.questId and (" [" .. sk.questId .. "]") or "",
                    sk.state == "dungeon" and "dungeon, never run (bring it back from Goals)"
                        or sk.state == "excluded" and "never shown" or "for now"))
            end
            print("  /qlr skip <quest>, /qlr never <quest>, /qlr unskip <quest|all>. Or shift-click a quest in the window.")
            return
        end
        local found = Rec.FindQuests(text, ns.state.plan)
        if cmd == "unskip" then
            local list = {}
            for _, sk in ipairs(Rec.SkippedList()) do
                if sk.questId and (tostring(sk.questId) == text or tostring(sk.name):lower():find(text, 1, true)) then
                    list[#list + 1] = sk.questId
                end
            end
            found = list
        end
        if #found == 0 then print("Quest Log Router: no quest matches \"" .. text .. "\".") return end
        if #found > 1 then
            print(string.format("Quest Log Router: %d quests match \"%s\". Use the quest's id:", #found, text))
            for i = 1, math.min(#found, 5) do print(string.format("  %s [%d]", tostring(Source.QuestName(found[i])), found[i])) end
            return
        end
        if cmd == "unskip" then ns.UnskipQuest(found[1]) else ns.SkipQuest(found[1], nil, cmd == "never") end
    elseif cmd == "guide" then
        s.guideShown = not (s.guideShown ~= false)
        print("guide: " .. onOff(s.guideShown))
        ns.Guide.Update(ns.state.plan)
        if s.guideShown then ns.Refresh() end
    elseif cmd == "target" then
        s.targetButton = not s.targetButton
        print("target button: " .. onOff(s.targetButton) .. (s.targetButton and ". Bind a key to it under Key Bindings > AddOns > Quest Log Router." or ""))
        ns.Target.Update(ns.state.plan)
    elseif cmd == "arrow" or cmd == "tomtom" then
        s.tomtom = not s.tomtom
        if not ns.Providers.TomTom() then
            print("Quest Log Router: TomTom isn't installed, so there's no waypoint to set.")
        else
            print("TomTom waypoint on your next stop: " .. onOff(s.tomtom))
            ns.Waypoint.Update(ns.state.plan)
        end
    elseif cmd == "pvp" then
        s.includePvP = not s.includePvP
        print("PvP and battleground quests: " .. onOff(s.includePvP))
        Rec.ClearCaches()
        rebuildZoneSummary()
        ns.Refresh(true)
    elseif cmd == "timing" then
        local st = ns.stats
        local r = st.lastRefresh
        if r then
            print(string.format("last re-plan: %.1f ms of work, spread over %d frame(s), %.0f s ago.",
                r.cpu, r.slices, now() - r.at))
            local parts = {}
            for _, p in ipairs(r.phases or {}) do parts[#parts + 1] = string.format("%s %.0f", p.name, p.ms) end
            if #parts > 0 then print("  ms by part: " .. table.concat(parts, ", ")) end
        else
            print("no re-plan yet.")
        end
        local recent = {}
        for _, x in ipairs(st.refreshes) do recent[#recent + 1] = string.format("%.0f", x.cpu) end
        print(string.format("re-plans in the last 5 minutes: %d (at most one every %d s)%s", #st.refreshes, MIN_INTERVAL,
            #recent > 0 and (", ms each: " .. table.concat(recent, ", ")) or "."))
        print(string.format("re-plans skipped because nothing had changed: %d", st.skipped or 0))
        print("the first re-plan after logging in is the slowest: it looks up every location once and keeps them.")
        if st.zoneSummaryMs then
            print(string.format("zone counts: %.0f ms of work, spread over many frames.", st.zoneSummaryMs))
        end
        print("Quest Log Router never uses more than " .. FRAME_BUDGET_MAX_MS .. " ms of a frame (a quarter of it, never under 3 ms). /qlr hides the window and stops re-planning.")
    elseif cmd == "check" then
        if not ns.state.ready then print("not started yet.") return end
        if inCombat() then print("try again after combat: positions are hidden from addons during a fight.") return end
        local c = Source.PositionCheck()
        if not c then print("your position is unknown here.") return end
        local function f(v) return v and string.format("%.2f", v) or "?" end
        print(string.format("%s: area %d, map %s (game uses map %s)", Source.ZoneName(c.areaId), c.areaId,
            tostring(c.uiMapId), tostring(c.gameMap)))
        print("  game:     " .. f(c.gameX) .. ", " .. f(c.gameY))
        print("  router:   " .. f(c.routerX) .. ", " .. f(c.routerY))
        local stop = ns.state.plan and ns.state.plan.stops and ns.state.plan.stops[1]
        if stop then
            local x, y = Source.ToZone(stop.loc)
            print("  stop 1:   " .. Source.ZoneName(stop.loc.areaId) .. " " .. f(x) .. ", " .. f(y)
                .. " (compare with Questie's map icon)")
        end
    elseif cmd == "flights" then
        if arg == "forget" then
            ns.Flights.Forget()
            loadFlightNetwork()
            print("forgot your flight paths. Talk to a flight master to record them again.")
            ns.Refresh(true)
        else
            local known, maps = ns.Flights.Count()
            print(string.format("planning with %d flight path(s) you know on %d continent(s); ground speed %.1f yd/s.",
                known, maps, ns.Geo.groundSpeed))
            if known == 0 then print("  talk to any flight master once to record the paths you know.") end
        end
    elseif cmd == "dg" or cmd == "dungeon" then
        if ns.DungeonsUI then ns.DungeonsUI.Toggle() end
    elseif cmd == "pace" then
        if arg == "reset" then
            ns.Pace.Reset()
            ns.Pace.ResetTravel()
            print("kill timing and travel pace forgotten; they will be learned again as you play.")
        else
            local p, seen = ns.Pace.Calibration()
            if p then
                print(string.format("from your last %d fights: %.0f s a kill (walk to the mob included), %d XP a kill, %d mob XP an hour.",
                    p.fights, p.secondsPerKill, p.xpPerKill, p.mobXPPerHour))
            else
                print(string.format("timed %d fight(s) so far; estimates use %d s a kill until there are 5.",
                    seen, Rec.SECONDS_PER_KILL))
            end
            local t, walks = ns.Pace.TravelCalibration()
            if t then
                print(string.format("from your last %d walks between quests: travel takes %.1fx a straight run at %.1f yd/s.",
                    t.walks, t.travelFactor, ns.Geo.groundSpeed))
            else
                print(string.format("timed %d walk(s) between quests so far; travel is counted at %.1fx a straight run until there are 8.",
                    walks, Rec.TRAVEL_FACTOR))
            end
        end
    elseif cmd == "errors" then
        if arg == "clear" then
            ns.ClearErrors()
            print("error log cleared.")
        else
            ns.ShowErrors()
        end
    elseif cmd == "bug" or cmd == "report" then
        -- What follows the command, as typed (not lowercased), goes in the description.
        ns.BugReport.Open((msg or ""):match("^%s*%S+%s*(.-)%s*$"))
    elseif cmd == "sources" then
        print("data from other addons:")
        for _, p in ipairs(ns.Providers.Status()) do
            print(string.format("  %s: %s - %s", p[1], p[2] and "in use" or "not loaded", p[3]))
        end
    elseif cmd == "recipes" then
        print("gathering: " .. ns.Gathering.Summary() .. ".")
        local n, professions = ns.Market.RecipeCount()
        print(string.format("%d recipe(s) known from: %s.", n, #professions > 0 and table.concat(professions, ", ") or "none yet"))
        if n == 0 then print("  open each profession window once so Quest Log Router can see what you can craft.") end
        print("  Auction House prices: " .. ((Auctionator and Auctionator.API) and "from Auctionator" or "not available (Auctionator not loaded)"))
    elseif cmd == "reset" then
        s.point = nil
        if ns.UI then ns.UI.ResetPosition() end
    else
        print("version " .. tostring(ns.VERSION) .. ". commands:")
        print("  /qlr  - show or hide the planner")
        print("  /qlr refresh  - plan again now")
        print("  /qlr depth 0-3  - follow-up quests to plan ahead (now " .. s.followUpDepth .. ")")
        print("  /qlr spare 0-10  - quest log slots to keep free (now " .. (s.questLogSpare or 2) .. ")")
        print("  /qlr detour <yards>  - most extra travel for a suggestion (now " .. s.maxDetour .. ")")
        print("  /qlr dg  - the Dungeons window: every dungeon at or near your level, and its quests")
        print("  /qlr dungeons  - include dungeon quests in suggestions (now " .. onOff(s.includeDungeons) .. ")")
        print("  /qlr pvp  - include PvP and battleground quests (now " .. onOff(s.includePvP) .. ")")
        print("  /qlr why <quest>  - why a quest is or isn't suggested")
        print("  /qlr skip <quest>  - leave a quest out for " .. Rec.SKIP_MINUTES .. " minutes (or shift-click it)")
        print("  /qlr never <quest>  - never plan or suggest a quest; /qlr unskip <quest|all> brings it back")
        print("  /qlr options  - the settings panel (also under Options > AddOns > Quest Log Router)")
        print("  /qlr log on|off|clear  - keep a log of plans and what happened, for review")
        print("  /qlr debug snapshot [note]  - save the debug text now, with an optional note, for review")
        print("  /qlr debug  - everything behind the current plan, ready to copy")
        print("  /qlr guide  - show or hide the guide (your next stop, on screen while you play)")
        print("  /qlr target  - show or hide the button that targets your next stop's NPC or mobs (now " .. onOff(s.targetButton) .. ")")
        print("  /qlr arrow  - keep a TomTom waypoint on your next stop (now " .. onOff(s.tomtom) .. ")")
        print("  /qlr timing  - how much time Quest Log Router spends planning")
        print("  /qlr recipes  - recipes Quest Log Router knows you can craft")
        print("  /qlr sources  - which data addons Quest Log Router is using")
        print("  /qlr bug [what happened]  - report a bug: you choose what's included, then copy it to the issue form")
        print("  /qlr errors  - Quest Log Router's error log, ready to copy (/qlr errors clear to empty it)")
        print("  /qlr pace  - your measured kill speed and mob XP (/qlr pace reset to start over)")
        print("  /qlr reset  - move the window back to its default spot")
        print("  /qlr check  - compare your map position with Quest Log Router's zone mapping")
        print("  /qlr flights  - flight paths Quest Log Router plans with (/qlr flights forget to clear them)")
    end
end

-- Events and slash commands run through ns.Safe too: errors are logged, never shown mid-fight.
events:SetScript("OnEvent", ns.Safe("events", events:GetScript("OnEvent")))
SlashCmdList.QUESTLOGROUTER = ns.Safe("slash", SlashCmdList.QUESTLOGROUTER)
