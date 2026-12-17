-- Run from the addon folder:  luajit -joff tests/perf_test.lua
-- (-joff turns LuaJIT's compiler off, which is closer to the game's plain Lua 5.1.)
-- A busy quest log in a busy zone: how much work is one full re-plan, and how much of it is saved
-- by the caches on the second one?
local ns = {}
assert(loadfile("Core/Geo.lua"))("QuestLogRouter", ns)
assert(loadfile("Core/Planner.lua"))("QuestLogRouter", ns)
assert(loadfile("Core/Recommender.lua"))("QuestLogRouter", ns)
local Rec = ns.Recommender

local failures = 0
local function check(cond, msg)
    if cond then print("  ok   " .. msg) else failures = failures + 1; print("  FAIL " .. msg) end
end

math.randomseed(3)
local function P(x, y) return {x = x, y = y, inst = 0, areaId = 12} end
local function spawns(n, cx, cy)
    local t = {}
    for i = 1, n do t[i] = P(cx + math.random(-300, 300), cy + math.random(-300, 300)) end
    return t
end

-- 25 quests in the log, three objectives each with 400 spawns; 400 more quests to pick up nearby.
local quests, log = {}, {}
for id = 1, 425 do
    local cx, cy = math.random(-3000, 3000), math.random(-3000, 3000)
    quests[id] = {
        level = 30, req = 28, xp = 2000, starter = {P(cx, cy)}, finisher = {P(cx + 50, cy)},
        objectives = {{text = "a", points = spawns(400, cx + 400, cy)}, {text = "b", points = spawns(400, cx, cy + 400)}},
    }
end
for id = 1, 25 do
    local objectives = {}
    for i, o in ipairs(quests[id].objectives) do
        objectives[i] = {index = i, text = o.text, done = false, points = o.points}
    end
    log[#log + 1] = {questId = id, name = "Q" .. id, level = 30, complete = 0, objectives = objectives}
end

local calls = {doable = 0}
local S = {}
for k, v in pairs({
    PlayerPosition = function() return P(0, 0) end, CurrentAreaId = function() return 12 end,
    QuestLog = function() return log end, QuestName = function(id) return "Q" .. id end,
    QuestLevels = function(id) return quests[id].level, quests[id].req end,
    StarterPoints = function(id) return quests[id].starter end, FinisherPoints = function(id) return quests[id].finisher end,
    StarterName = function() return "giver" end, FinisherName = function() return "ender" end,
    ObjectivesFromDB = function(id) return quests[id].objectives end, FollowUps = function() return {} end,
    AllQuestIds = function() local t = {} for id in pairs(quests) do t[#t + 1] = id end return t end,
    StarterArea = function() return 12 end, QuestSortArea = function() return 12 end,
    InLog = function(id) return id <= 25 end, IsCompleted = function() return false end,
    IsTrivial = function() return false end, IsRepeatable = function() return false end,
    IsDungeonOrRaid = function() return false end, IsPvP = function() return false end,
    IsRaidOrPvP = function() return false end, IsDungeonQuest = function() return false end,
    HasWorldStarter = function() return true end, IsStarterFriendly = function() return true end,
    IsDoable = function()
        calls.doable = calls.doable + 1
        local x = 0
        for i = 1, 2000 do x = x + i end -- Questie's check walks races, classes, prerequisites, exclusions...
        return true
    end,
    Dungeons = function() return {} end, ZoneName = function() return "Zone" end,
    ToWorld = function() return P(0, 0) end, QuestXP = function(id) return quests[id].xp end,
    IsNewContent = function() return false end, IsReducedXP = function() return false end,
    QuestExists = function() return false end, ObjectiveUnits = function() return 2 end,
    NeedsFromDB = function() return {} end,
}) do S[k] = v end
ns.Source = S
UnitLevel = function() return 30 end

local settings = {
    followUpDepth = 1, followUpRange = 1500, stopRadius = 90, maxStops = 10, maxSuggestions = 6,
    maxDetour = 900, maxLevelAbove = 3, includeDungeons = false, includePvP = false,
    moveOnBelow = 3, lowLevelMaxDetour = 150, lowLevelMaxSeconds = 120,
    questLogSize = 40, -- the stress log is bigger than a real one
}

-- Twelve flight masters spread over the area, as on a well-travelled continent.
local nodes = {}
for i = 1, 12 do
    local n = P(math.random(-4000, 4000), math.random(-4000, 4000)); n.name = "FM" .. i
    nodes[i] = n
end
ns.Geo.SetFlightNetwork(nodes)

local function routeOnly()
    local t0 = os.clock()
    local tasks = Rec.BuildTasks(log, P(0, 0), 30, settings)
    local route = ns.Planner.Plan(P(0, 0), tasks)
    return (os.clock() - t0) * 1000, #tasks, ns.Planner.RouteCost(P(0, 0), route)
end

local function replan()
    local t0 = os.clock()
    local plan = Rec.Plan(settings)
    plan.suggestions = Rec.Suggest(plan, settings)
    plan.dungeons = Rec.DungeonAdvice(30, settings)
    return (os.clock() - t0) * 1000, plan
end

print("Busy log: 25 quests, 50 objectives with 400 spawns each, 400 quests to consider nearby")
local co = coroutine.create(Rec.BuildZoneIndexAsync)
assert(coroutine.resume(co))
local first, plan = replan()
local doableFirst = calls.doable
local second = replan()
print(string.format("  first re-plan %.0f ms (%d doable checks), second %.0f ms (%d more)",
    first, doableFirst, second, calls.doable - doableFirst))
check(#plan.stops > 0 and #plan.suggestions > 0, "plan and suggestions built")
check(calls.doable - doableFirst == 0, "the second re-plan asks Questie nothing it already asked")
check(second < first, "the second re-plan is cheaper than the first")
local ms, n, cost = routeOnly()
print(string.format("  route for %d steps with flight paths: %.0f ms, %.0f yd", n, ms, cost))
-- Two full passes (nearest-first, and one other starting place), so allow for both.
check(ms < 100, "routing a busy log with flight paths stays cheap")

do
    -- Ordering hand-ins for XP when the route levels you up: costly, so keep an eye on it.
    local tasks = Rec.BuildTasks(log, P(0, 0), 30, settings)
    local route = ns.Planner.Plan(P(0, 0), tasks)
    local t0 = os.clock()
    Rec.PolishForXP(P(0, 0), route, {level = 30, xp = 49999, xpMax = 50000}, 20, 0.075)
    local ms = (os.clock() - t0) * 1000
    print(string.format("  XP ordering for %d steps: %.0f ms", #route, ms))
    check(ms < 100, "ordering hand-ins for XP stays affordable")
end

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
os.exit(failures == 0 and 0 or 1)
