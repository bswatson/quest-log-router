-- Run from the addon folder:  luajit tests/recommender_test.lua
-- Exercises Core/Recommender.lua against a fake ns.Source, so no game or Questie is needed.
local ns = {}
assert(loadfile("Core/Geo.lua"))("QuestLogRouter", ns)
assert(loadfile("Core/Planner.lua"))("QuestLogRouter", ns)
assert(loadfile("Core/Recommender.lua"))("QuestLogRouter", ns)
local Rec, Geo = ns.Recommender, ns.Geo

local failures = 0
local function check(cond, msg)
    if cond then print("  ok   " .. msg) else failures = failures + 1; print("  FAIL " .. msg) end
end

---------------------------------------------------------------------------------------------------
-- Fake world
---------------------------------------------------------------------------------------------------

local ZONE_A, ZONE_B, ZONE_C, ZONE_FAR = 12, 40, 44, 1519   -- three zones on continent 0, one on continent 1

local function P(x, y, areaId, inst)
    return {x = x, y = y, areaId = areaId or ZONE_A, inst = inst or 0}
end

-- Builds a fake Source from a table of quests. Each quest:
-- {name, level, req, area, starter = {points}, finisher = {points}, objectives = {{text, points}},
--  followUps = {ids}, inLog, completed, trivial, repeatable, dungeon, noWorldStarter, unfriendly, notDoable}
local function fakeSource(world)
    local q = world.quests
    local S = {}
    Rec.ClearCaches() -- a new world: forget answers about the last one, as a quest turn-in would
    S.PlayerPosition = function() return world.player end
    S.CurrentAreaId = function() return world.currentArea end
    S.QuestLog = function() return world.log or {} end
    S.QuestName = function(id) return q[id] and q[id].name or ("Quest " .. id) end
    S.QuestLevels = function(id) return q[id].level or 0, q[id].req or 0 end
    S.StarterPoints = function(id) return q[id].starter or {} end
    S.FinisherPoints = function(id) return q[id] and q[id].finisher or {} end
    S.StarterName = function(id) return "giver of " .. id end
    S.FinisherName = function(id) return "ender of " .. id end
    S.ObjectivesFromDB = function(id) return q[id].objectives or {} end
    S.FollowUps = function(id) return q[id] and q[id].followUps or {} end
    S.AllQuestIds = function()
        local ids = {}
        for id in pairs(q) do ids[#ids + 1] = id end
        table.sort(ids)
        return ids
    end
    S.StarterArea = function(id) return q[id].area end
    S.InLog = function(id) return q[id].inLog or false end
    S.IsCompleted = function(id) return q[id].completed or false end
    S.IsTrivial = function(level) return level < (world.trivialBelow or 0) end
    S.IsRepeatable = function(id) return q[id].repeatable or false end
    S.IsDungeonOrRaid = function(id) return q[id].dungeon or false end
    S.HasWorldStarter = function(id) return not q[id].noWorldStarter end
    S.IsStarterFriendly = function(id) return not q[id].unfriendly end
    S.IsDoable = function(id) return not q[id].notDoable end
    S.ZoneName = function(areaId) return "Zone " .. tostring(areaId) end
    S.Dungeons = function() return world.dungeons or {} end
    S.QuestSortArea = function(id) return q[id].sort or q[id].area end
    S.IsRaidOrPvP = function(id) return q[id].raid or false end
    S.IsDungeonQuest = function(id) return q[id].dungeon or false end
    S.IsPvP = function(id) return q[id].pvp or false end
    S.QuestExists = function(id) return q[id] ~= nil end
    S.QuestXP = function(id) return q[id] and q[id].xp or 0 end
    S.ObjectiveUnits = function(id) return q[id].units or #(q[id].objectives or {}) end
    S.NeedsFromDB = function(id) return q[id] and q[id].needs or {} end
    S.RewardItems = function(id) return q[id] and q[id].rewards or {} end
    S.ItemName = function(itemId) return "Item " .. itemId end
    S.IsNewContent = function(id) return type(id) == "number" and id >= 10000 end
    S.IsReducedXP = function(qLevel, level) return qLevel > 0 and 2 * (qLevel - level) + 20 < 10 end
    S.Prerequisites = function(id) return q[id].group or {}, q[id].single or {} end
    S.IsForPlayer = function(id) return not q[id].otherFaction end
    S.ToWorld = function(areaId)
        if areaId == ZONE_FAR then return {x = 0, y = 0, inst = 1, areaId = areaId} end
        return {x = 0, y = 0, inst = 0, areaId = areaId}
    end
    return S
end

local function settings(over)
    local s = {
        followUpDepth = 1, followUpRange = 1500, stopRadius = 90, maxStops = 10, maxSuggestions = 6,
        maxDetour = 900, maxLevelAbove = 3, includeDungeons = false, moveOnBelow = 3,
        lowLevelMaxDetour = 150, lowLevelMaxSeconds = 120,
    }
    for k, v in pairs(over or {}) do s[k] = v end
    return s
end

local function byId(tasks)
    local m = {}
    for _, t in ipairs(tasks) do m[t.id] = t end
    return m
end

local function logEntry(questId, name, complete, objectives)
    return {questId = questId, name = name, level = 10, complete = complete, objectives = objectives or {}}
end

local function runCoroutine(fn, ...)
    local args = {...}
    local co = coroutine.create(function() fn(unpack(args)) end)
    local yields = 0
    while true do
        local ok, err = coroutine.resume(co)
        assert(ok, err)
        if coroutine.status(co) == "dead" then return yields end
        yields = yields + 1
    end
end

UnitLevel = function() return 10 end

---------------------------------------------------------------------------------------------------
print("BuildTasks: quests in the log")
---------------------------------------------------------------------------------------------------
do
    local world = {
        player = P(0, 0),
        quests = {
            [1] = {name = "Wolves", finisher = {P(0, 10)}},
            [2] = {name = "Letter", finisher = {P(500, 0)}},
            [3] = {name = "Failed escort", finisher = {P(0, 0)}},
            [4] = {name = "Lost", finisher = {P(0, 0)}},
            [5] = {name = "No ender"},
        },
    }
    world.log = {
        logEntry(1, "Wolves", 0, {
            {index = 1, text = "Wolf pelt", done = false, progress = "2/8", points = {P(300, 300), P(310, 300), P(305, 310)}},
            {index = 2, text = "Wolf fang", done = true, points = {P(300, 300)}},
        }),
        logEntry(2, "Letter", 1, {}),
        logEntry(3, "Failed escort", -1, {}),
        logEntry(4, "Lost", 0, {{index = 1, text = "Find the thing", done = false, points = {}}}),
        logEntry(5, "No ender", 1, {}),
    }
    ns.Source = fakeSource(world)
    local tasks, info = Rec.BuildTasks(world.log, world.player, 10, settings({followUpDepth = 0}))
    local t = byId(tasks)
    check(t["1:obj1"] ~= nil and t["1:obj1"].progress == "2/8", "open objective becomes a task with its progress")
    check(t["1:obj2"] == nil, "finished objective is left out")
    check(t["1:turnin"] and t["1:turnin"].after[1] == "1:obj1" and not t["1:turnin"].ready, "turn-in waits for the open objective")
    check(t["2:turnin"] and t["2:turnin"].ready and #t["2:turnin"].after == 0, "complete quest is a ready turn-in")
    check(#info.failed == 1 and info.failed[1].questId == 3 and t["3:turnin"] == nil, "failed quest is reported, not planned")
    check(#info.unlocated == 1 and info.unlocated[1].quest.questId == 4, "objective without spawns is reported as unlocated")
    check(t["4:turnin"] == nil, "a quest whose open objective can't be routed is not handed in (nothing to hand in yet)")
    local lost
    for _, n in ipairs(info.notNow) do if n.quest.questId == 4 then lost = n end end
    check(lost and lost.status == "unknown" and lost.reasons[1]:find("Find the thing"), "it is under Not now, saying which objective")
    check(#info.noFinisher == 1 and info.noFinisher[1].questId == 5, "quest without a finisher location is reported")
end

---------------------------------------------------------------------------------------------------
print("BuildTasks: follow-up quests")
---------------------------------------------------------------------------------------------------
do
    local world = {
        player = P(0, 0),
        quests = {
            [10] = {name = "Part 1", finisher = {P(100, 0)}, followUps = {11, 20}},
            [11] = {name = "Part 2", starter = {P(100, 0)}, finisher = {P(100, 0)},
                    objectives = {{text = "Kill boars", points = {P(400, 0), P(410, 0), P(405, 5)}}}, followUps = {12}},
            [12] = {name = "Part 3", starter = {P(100, 0)}, finisher = {P(120, 0)}, objectives = {}},
            [20] = {name = "Far away", starter = {P(100, 0)}, finisher = {P(100, 0)},
                    objectives = {{text = "Go far", points = {P(4000, 0), P(4005, 0), P(4010, 0)}}}},
            [30] = {name = "Already have it", starter = {P(100, 0)}, finisher = {P(100, 0)}},
        },
    }
    world.quests[10].followUps[#world.quests[10].followUps + 1] = 30
    world.log = {logEntry(10, "Part 1", 1), logEntry(30, "Already have it", 1)}
    ns.Source = fakeSource(world)

    local t = byId((Rec.BuildTasks(world.log, world.player, 10, settings({followUpDepth = 0}))))
    check(t["11:pickup"] == nil, "depth 0 plans no follow-ups")

    t = byId((Rec.BuildTasks(world.log, world.player, 10, settings({followUpDepth = 1}))))
    check(t["11:pickup"] and t["11:pickup"].after[1] == "10:turnin", "follow-up pickup comes after the turn-in")
    check(t["11:pickup"].projected and t["11:pickup"].from == "Part 1", "follow-up is marked as projected, from its parent")
    check(t["11:obj1"] and t["11:obj1"].after[1] == "11:pickup", "follow-up objective comes after its pickup")
    check(t["11:turnin"] and t["11:turnin"].after[1] == "11:obj1", "follow-up turn-in comes after its objective")
    check(t["12:pickup"] == nil, "depth 1 stops after one follow-up")
    check(t["20:pickup"] and t["20:pickup"].leadsAway and t["20:pickup"].leadsTo == ZONE_A, "far follow-up is only noted")
    check(t["20:obj1"] == nil and t["20:turnin"] == nil, "far follow-up's work is not planned")
    check(t["30:pickup"] == nil, "a follow-up already in the log is not projected again")

    -- A follow-up whose work is inside a dungeon (Egg Freezing, in Upper Blackrock Spire): picked up and
    -- noted, not routed to the entrance and back.
    local entrance = P(300, 0); entrance.dungeon = 1583
    world.quests[10].followUps[#world.quests[10].followUps + 1] = 40
    world.quests[40] = {name = "Egg Freezing", starter = {P(100, 0)}, finisher = {P(100, 0)},
        objectives = {{text = "Rookery Egg", points = {entrance}}}}
    t = byId((Rec.BuildTasks(world.log, world.player, 10, settings({followUpDepth = 1}))))
    check(t["40:pickup"] and t["40:pickup"].leadsAway and t["40:pickup"].leadsTo == 1583,
        "a follow-up done inside a dungeon is picked up and noted")
    check(t["40:obj1"] == nil and t["40:turnin"] == nil, "its work and hand-in aren't routed")
    world.quests[40] = nil
    table.remove(world.quests[10].followUps)

    t = byId((Rec.BuildTasks(world.log, world.player, 10, settings({followUpDepth = 2}))))
    check(t["12:pickup"] and t["12:pickup"].after[1] == "11:turnin", "depth 2 chains the second follow-up")
    check(t["12:turnin"] and t["12:turnin"].after[1] == "12:pickup", "follow-up without objectives turns in after pickup")

    local route = ns.Planner.Plan(world.player, (Rec.BuildTasks(world.log, world.player, 10, settings({followUpDepth = 2}))))
    local pos = {}
    for i, step in ipairs(route) do pos[step.task.id] = i end
    check(pos["10:turnin"] < pos["11:pickup"] and pos["11:obj1"] < pos["11:turnin"]
        and pos["11:turnin"] < pos["12:pickup"], "planned route keeps the chain in order")
end

---------------------------------------------------------------------------------------------------
print("Plan")
---------------------------------------------------------------------------------------------------
do
    local world = {
        player = P(0, 0),
        quests = {
            [1] = {name = "Here", finisher = {P(200, 0)}},
            [2] = {name = "Overseas", finisher = {P(0, 0, ZONE_FAR, 1)}},
        },
    }
    world.log = {logEntry(1, "Here", 1), logEntry(2, "Overseas", 1)}
    ns.Source = fakeSource(world)
    local plan = Rec.Plan(settings())
    check(plan.error == nil and plan.level == 10, "plan is built for the player's level")
    check(#plan.stops == 2 and plan.stops[1].steps[1].task.questId == 1, "stop on this continent comes first")
    check(plan.stops[2].loc.areaId == ZONE_FAR and plan.stops[2].crossing and plan.stops[2].overseas,
        "the stop on another continent follows, marked as a crossing")
    check(plan.taskCount == 2, "both turn-ins counted")

    world.player = nil
    plan = Rec.Plan(settings())
    check(plan.error ~= nil, "unknown position gives an error instead of a plan")
end

---------------------------------------------------------------------------------------------------
print("IsCandidate")
---------------------------------------------------------------------------------------------------
do
    local world = {
        trivialBelow = 6,
        quests = {
            ok = {level = 10, req = 8},
            inLog = {level = 10, req = 8, inLog = true},
            done = {level = 10, req = 8, completed = true},
            tooLowPlayer = {level = 14, req = 11},
            tooHard = {level = 14, req = 10},
            justRight = {level = 13, req = 10},
            grey = {level = 5, req = 1},
            repeatable = {level = 10, req = 8, repeatable = true},
            dungeon = {level = 10, req = 8, dungeon = true},
            itemStarted = {level = 10, req = 8, noWorldStarter = true},
            enemyGiver = {level = 10, req = 8, unfriendly = true},
            notDoable = {level = 10, req = 8, notDoable = true},
            battleground = {level = 10, req = 8, pvp = true},
        },
    }
    ns.Source = fakeSource(world)
    local s = settings()
    local expect = {
        ok = true, inLog = false, done = false, tooLowPlayer = false, tooHard = false, justRight = true,
        grey = false, repeatable = false, dungeon = false, itemStarted = false, enemyGiver = false, notDoable = false,
    }
    for _, id in ipairs({"ok", "inLog", "done", "tooLowPlayer", "tooHard", "justRight", "grey", "repeatable",
        "dungeon", "itemStarted", "enemyGiver", "notDoable"}) do
        check(Rec.IsCandidate(id, 10, s) == expect[id], string.format("%s -> %s", id, tostring(expect[id])))
    end
    check(Rec.IsCandidate("dungeon", 10, settings({includeDungeons = true})), "dungeon quest allowed when dungeons are on")
    check(not Rec.IsCandidate("battleground", 10, s), "PvP and battleground quests left out by default")
    check(Rec.IsCandidate("battleground", 10, settings({includePvP = true})), "PvP quests allowed when PvP is on")
    world.quests.ok.completed = true
    check(Rec.IsCandidate("ok", 10, s), "answers are cached until something changes")
    Rec.ClearCaches()
    check(not Rec.IsCandidate("ok", 10, s), "after a turn-in clears the cache, the new answer is used")
end

---------------------------------------------------------------------------------------------------
print("Zone index")
---------------------------------------------------------------------------------------------------
do
    local quests = {}
    for i = 1, 600 do quests[i] = {area = (i % 3 == 0) and ZONE_B or ZONE_A} end
    quests[601] = {area = nil}
    ns.Source = fakeSource({quests = quests})
    Rec.zoneIndex = nil
    -- In the game ns.Yield pauses on a time budget; here, pause every 100 calls to prove it is called.
    local calls, defaultYield = 0, ns.Yield
    ns.Yield = function()
        calls = calls + 1
        if calls % 100 == 0 then coroutine.yield() end
    end
    local yields = runCoroutine(Rec.BuildZoneIndexAsync)
    ns.Yield = defaultYield
    check(calls >= 601 and yields == 6, "offers to pause for every quest (" .. yields .. " pauses for 601)")
    check(#Rec.zoneIndex[ZONE_A] == 400 and #Rec.zoneIndex[ZONE_B] == 200, "quests bucketed by starting zone")
    local total = 0
    for _, ids in pairs(Rec.zoneIndex) do total = total + #ids end
    check(total == 600, "quest without a starting zone is left out")
end

---------------------------------------------------------------------------------------------------
print("Suggest")
---------------------------------------------------------------------------------------------------
do
    local function camp(x, y, area) return {P(x, y, area), P(x + 5, y, area), P(x, y + 5, area)} end
    local world = {
        player = P(0, 0),
        currentArea = ZONE_A,
        quests = {
            -- The giver stands at the plan's stop and the work is right next to it.
            [101] = {name = "On the way", level = 10, req = 8, area = ZONE_A, starter = {P(500, 0)},
                     objectives = {{text = "x", points = camp(520, 20)}}, finisher = {P(500, 0)}},
            -- Giver next to you, work 300 yards out.
            [102] = {name = "Short walk", level = 10, req = 8, area = ZONE_A, starter = {P(10, 0)},
                     objectives = {{text = "x", points = camp(0, 300)}}, finisher = {P(10, 0)}},
            -- Far outside the route.
            [103] = {name = "Too far", level = 10, req = 8, area = ZONE_A, starter = {P(3000, 3000)},
                     objectives = {{text = "x", points = camp(3200, 3000)}}, finisher = {P(3000, 3000)}},
            -- Would fit, but cannot be taken.
            [104] = {name = "Already done", level = 10, req = 8, area = ZONE_A, completed = true,
                     starter = {P(500, 0)}, finisher = {P(500, 0)}},
            -- In a zone neither you nor the plan visits.
            [105] = {name = "Other zone", level = 10, req = 8, area = ZONE_C, starter = {P(20, 0, ZONE_C)},
                     finisher = {P(20, 0, ZONE_C)}},
            -- In a zone the plan visits (stop 1 is in ZONE_A, so put a stop in ZONE_B too).
            [106] = {name = "Visited zone", level = 10, req = 8, area = ZONE_B, starter = {P(900, 0, ZONE_B)},
                     finisher = {P(900, 0, ZONE_B)}},
        },
    }
    ns.Source = fakeSource(world)
    local plan = {
        player = world.player, level = 10,
        stops = {{loc = P(500, 0)}, {loc = P(900, 10, ZONE_B)}},
    }
    Rec.zoneIndex = nil
    check(#Rec.Suggest(plan, settings()) == 0, "no suggestions before the zone index exists")
    runCoroutine(Rec.BuildZoneIndexAsync)

    local out = Rec.Suggest(plan, settings())
    local got = {}
    for i, s in ipairs(out) do got[s.questId] = s; got[s.questId].rank = i end
    check(got[101] and got[101].detour < 100, "quest whose giver is at a stop costs almost nothing")
    check(got[101] and got[101].startAnchor.stop == 1, "its giver is reported at stop 1")
    -- The estimate counts the walk out to an objective but not the walk back, so an out-and-back quest
    -- reads as roughly half its real cost. This pins the current behaviour; see the note in Rec.Suggest.
    check(got[102] and got[102].detour > 280 and got[102].detour < 330, "quest with work 300 yd out costs about 300 yd (one way)")
    check(got[101] and got[102] and got[101].rank < got[102].rank, "cheaper detour is listed first")
    check(got[103] == nil, "quest beyond the detour limit is left out")
    check(got[104] == nil, "completed quest is not suggested")
    check(got[105] == nil, "quest in an unvisited zone is not considered")
    check(got[106] and got[106].areaId == ZONE_B, "quest in a zone the plan visits is considered")

    out = Rec.Suggest(plan, settings({maxSuggestions = 1, onTheWay = -1}))
    check(#out == 1 and out[1].questId == 106, "list is cut to maxSuggestions, cheapest kept")
    out = Rec.Suggest(plan, settings({maxDetour = 50}))
    for _, s in ipairs(out) do check(s.detour < 50, "tight detour limit respected for " .. s.questId) end
end

---------------------------------------------------------------------------------------------------
print("Zone summary and advice")
---------------------------------------------------------------------------------------------------
do
    local quests = {
        [1] = {level = 9, req = 5, area = ZONE_A},
        [2] = {level = 12, req = 8, area = ZONE_B},
        [3] = {level = 11, req = 8, area = ZONE_B},
        [4] = {level = 10, req = 8, area = ZONE_B},
        [5] = {level = 10, req = 8, area = ZONE_FAR},
        [6] = {level = 10, req = 8, area = ZONE_FAR, completed = true},
        [7] = {level = 30, req = 25, area = ZONE_FAR},
        [8] = {level = 14, req = 10, area = ZONE_FAR}, -- orange at 10: counted
        [9] = {level = 15, req = 10, area = ZONE_FAR}, -- red at 10: too hard to start
        [10] = {level = 12, req = 11, area = ZONE_FAR}, -- can't pick it up until 11
        [16] = {level = 3, req = 1, area = ZONE_FAR}, -- green (reduced XP) still gives XP: counted
    }
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = quests}
    ns.Source = fakeSource(world)
    runCoroutine(Rec.BuildZoneIndexAsync)
    Rec.zoneSummary = nil
    check(Rec.ZoneAdvice({player = world.player, stops = {}}, settings()) == nil, "no advice before the summary exists")
    ns.Source.IsTrivialAt = function(q, L) return L - q > 10 end
    runCoroutine(Rec.BuildZoneSummaryAsync, 14, settings())
    for _, z in ipairs(Rec.zoneSummary.zones) do
        if z.areaId == ZONE_FAR then
            check(z.minLevel == 10, "quests grey at the level it's for (not just now) are left out (" .. z.minLevel .. ")")
        end
    end
    runCoroutine(Rec.BuildZoneSummaryAsync, 10, settings())
    ns.Source.IsTrivialAt = nil
    local zones = {}
    for _, z in ipairs(Rec.zoneSummary.zones) do zones[z.areaId] = z end
    check(Rec.zoneSummary.zones[1].areaId == ZONE_B, "zone with the most quests is first")
    check(zones[ZONE_B].count == 3 and zones[ZONE_B].minLevel == 10 and zones[ZONE_B].maxLevel == 12, "count and level range per zone")
    check(zones[ZONE_FAR].count == 3 and zones[ZONE_FAR].maxLevel == 14 and zones[ZONE_FAR].minLevel == 3,
        "green to orange quests are counted; completed, red and not-yet-startable ones are not")

    local advice = Rec.ZoneAdvice({player = world.player, stops = {}}, settings({maxLevelAbove = 1}))
    check(advice.current.areaId == ZONE_A and advice.current.count == 1, "current zone reports what is left in it")
    check(#advice.zones == 3, "every zone with quests is listed, the one you're in too")
    local byArea = {}
    for _, z in ipairs(advice.zones) do byArea[z.areaId] = z end
    check(byArea[ZONE_A].here == true and byArea[ZONE_B].here == false, "the zone you're in is marked")
    check(byArea[ZONE_FAR].otherContinent == true and byArea[ZONE_B].otherContinent == false, "other continent is flagged")
    check(advice.moveOn == true, "few quests left and no work here: time to move on")
    Rec.SortZones(advice.zones, "level")
    check(advice.zones[1].areaId == ZONE_FAR and advice.zones[3].areaId == ZONE_B, "sorted by level, lowest first")
    Rec.SortZones(advice.zones, "quests")
    check(advice.zones[3].areaId == ZONE_A and advice.zones[1].count >= advice.zones[2].count, "sorted by quests, most first")
    advice = Rec.ZoneAdvice({player = world.player, stops = {}}, settings({zoneSort = "level"}))
    check(advice.zones[1].areaId == ZONE_FAR, "the saved sort is used")

    advice = Rec.ZoneAdvice({player = world.player, stops = {{loc = P(0, 0)}, {loc = P(50, 0)}}}, settings())
    check(advice.moveOn == false, "still work planned in this zone: stay")
    advice = Rec.ZoneAdvice({player = world.player, stops = {{loc = P(900, 0, ZONE_B)}}}, settings())
    for _, z in ipairs(advice.zones) do byArea[z.areaId] = z end
    check(byArea[ZONE_B].onRoute == true and byArea[ZONE_FAR].onRoute == false, "zones your plan already visits are marked")
    Rec.zoneIndex = nil
end
do
    -- At level 11: three low quests pay less than two at your level. Ranked by XP, not count.
    local quests = {
        [11] = {level = 6, req = 4, area = ZONE_B, xp = 400}, [12] = {level = 6, req = 4, area = ZONE_B, xp = 400},
        [13] = {level = 7, req = 4, area = ZONE_B, xp = 450},
        [14] = {level = 11, req = 8, area = ZONE_FAR, xp = 1100}, [15] = {level = 12, req = 8, area = ZONE_FAR, xp = 1250},
    }
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = quests}
    ns.Source = fakeSource(world)
    ns.Source.QuestXPAt = function(id) return quests[id].xp end
    Rec.zoneIndex = nil
    runCoroutine(Rec.BuildZoneIndexAsync)
    runCoroutine(Rec.BuildZoneSummaryAsync, 11, settings())
    check(Rec.zoneSummary.zones[1].areaId == ZONE_FAR and Rec.zoneSummary.zones[1].xp == 2350,
        "where next ranks zones by the XP their quests pay at that level, not how many there are")
    -- Levelling inside the zone: once the first quest takes you to 12, a level 6 quest pays 80%.
    local base = {[31] = {6, 9000}, [32] = {6, 1000}}
    ns.Source.QuestXPAt = function(id, L)
        local q, b = base[id][1], base[id][2]
        return b * math.max(5, math.min(10, 2 * (q - L) + 20)) / 10
    end
    ns.Source.NeedsFromDB = function() return {} end
    ns.Source.ObjectiveUnits = function() return 0 end
    Rec.ClearCaches()
    local xp, secs, endLevel = Rec.ZoneRun({{questId = 31, qLevel = 6}, {questId = 32, qLevel = 6}}, 11, 20)
    check(endLevel == 12 and xp == 9000 + 800 and secs > 0,
        "quests you've outlevelled by the time you reach them count for less (" .. xp .. ")")
    -- Walking inside the zone counts: giver, then the work, then the hand-in, 700 yards in all.
    local savedStart, savedFinish, savedObj = ns.Source.StarterPoints, ns.Source.FinisherPoints, ns.Source.ObjectivesFromDB
    ns.Source.StarterPoints = function() return {P(0, 0, ZONE_B)} end
    ns.Source.ObjectivesFromDB = function() return {{points = {P(300, 0, ZONE_B), P(310, 0, ZONE_B), P(5000, 0, ZONE_FAR)}}} end
    ns.Source.FinisherPoints = function() return {P(0, 400, ZONE_B)} end
    local yards = Rec.ZoneQuestWalk(31, ZONE_B, nil, 1)
    check(math.abs(yards - (305 + math.sqrt(305 ^ 2 + 400 ^ 2))) < 1, "a quest's walk: giver, work, hand-in (" .. yards .. ")")
    -- Handed in on another continent: the trip there counts.
    ns.Source.FinisherPoints = function() return {P(0, 0, ZONE_FAR, 1)} end
    local away = Rec.ZoneQuestWalk(31, ZONE_B, nil, 1)
    check(math.abs(away - (305 + Rec.OTHER_CONTINENT_SECONDS)) < 1, "a hand-in elsewhere is a trip there (" .. away .. ")")
    ns.Source.FinisherPoints = function() return {P(0, 400, ZONE_B)} end
    local _, walked = Rec.ZoneRun({{questId = 31, qLevel = 6}}, 11, 20, ZONE_B)
    local _, still = Rec.ZoneRun({{questId = 31, qLevel = 6}}, 11, 20)
    check(walked > still, "a zone's time includes walking between its quests")
    ns.Source.StarterPoints, ns.Source.FinisherPoints, ns.Source.ObjectivesFromDB = savedStart, savedFinish, savedObj
    -- A quest that goes grey once the zone's earlier quests level you up isn't counted.
    ns.Source.IsTrivialAt = function(q, L) return L - q > 5 end
    xp, secs, endLevel = Rec.ZoneRun({{questId = 31, qLevel = 6}, {questId = 32, qLevel = 6}}, 11, 20)
    check(endLevel == 12 and xp == 9000, "a quest grey by the time you'd reach it is left out (" .. xp .. ")")
    ns.Source.IsTrivialAt = nil
    -- Ranking: a zone that levels you twice as fast wins, even with less XP in total.
    Rec.zoneSummary = {level = 11, zones = {
        {areaId = ZONE_B, count = 18, newCount = 0, minLevel = 6, maxLevel = 12, xp = 12000, seconds = 3 * 3600, weight = 12000},
        {areaId = ZONE_FAR, count = 9, newCount = 0, minLevel = 10, maxLevel = 14, xp = 10000, seconds = 3600, weight = 10000},
    }}
    local advice = Rec.ZoneAdvice({player = P(0, 0), stops = {}}, settings())
    check(advice.zones[1].areaId == ZONE_FAR and advice.zones[1].xpPerHour > advice.zones[2].xpPerHour,
        "where next ranks by XP per hour, not total XP")
    advice.zones[1].rank, advice.zones[2].rank = 1, 2
    Rec.SortZones(advice.zones, "xph")
    check(advice.zones[1].areaId == ZONE_FAR, "the XP/h sort follows the XP an hour shown")
    for _, z in ipairs(advice.zones) do
        if z.areaId == ZONE_FAR then check(z.travel == Rec.OTHER_CONTINENT_SECONDS, "a sea crossing is a flat time") end
    end
    check(advice.zones[1].travel > 0 and advice.zones[1].xpPerHour < 10000,
        "XP per hour counts getting there (" .. tostring(advice.zones[1].xpPerHour) .. ")")
    Rec.SortZones(advice.zones, "xp")
    check(advice.zones[1].areaId == ZONE_B, "sorted by total XP, most first")
    Rec.zoneIndex = nil
end

do
    -- Quests already in your log count in Where next, where their work is left.
    local quests = {
        [41] = {level = 10, req = 8, area = ZONE_A, inLog = true, xp = 1000, starter = {P(0, 0, ZONE_A)},
            objectives = {{points = {P(300, 0, ZONE_B), P(320, 0, ZONE_B)}}}, finisher = {P(0, 0, ZONE_A)}},
        [42] = {level = 10, req = 8, area = ZONE_A, inLog = true, xp = 700, finisher = {P(400, 0, ZONE_B)},
            objectives = {{points = {P(9000, 0, ZONE_C)}}},
            needs = {{kind = "kill", mobs = {{id = 1, maxLevel = 10}}}}, units = 10},
        [43] = {level = 20, req = 15, area = ZONE_B, inLog = true, xp = 5000, objectives = {{points = {P(300, 0, ZONE_B)}}}},
        [44] = {level = 10, req = 8, area = ZONE_B, xp = 900, starter = {P(500, 0, ZONE_B)}},
    }
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = quests,
        log = {{questId = 41, complete = 0}, {questId = 42, complete = 1}, {questId = 43, complete = 0}}}
    ns.Source = fakeSource(world)
    ns.Source.QuestXPAt = function(id) return quests[id].xp end
    Rec.zoneIndex = nil
    runCoroutine(Rec.BuildZoneIndexAsync)
    runCoroutine(Rec.BuildZoneSummaryAsync, 10, settings())
    local zones = {}
    for _, z in ipairs(Rec.zoneSummary.zones) do zones[z.areaId] = z end
    check(zones[ZONE_B] and zones[ZONE_B].count == 3 and zones[ZONE_B].logCount == 2,
        "quests in your log count in where next, with the ones you can pick up (" .. tostring(zones[ZONE_B] and zones[ZONE_B].count) .. ")")
    check(zones[ZONE_A] == nil, "a quest in your log counts where its work is left, not where you picked it up")
    check(zones[ZONE_B].xp == 1000 + 700 + 900, "their hand-ins count; a complete one has no kills left (" .. zones[ZONE_B].xp .. ")")
    local byId = {}
    for _, d in ipairs(zones[ZONE_B].details) do byId[d.questId] = d end
    check(byId[42].kills == 0 and byId[42].killXP == 0, "a complete quest needs no more kills")
    check(byId[41].walk < 400, "no walk to a giver for a quest you already have (" .. byId[41].walk .. ")")
    local left = Rec.zoneSummary.logLeftOut
    check(#left == 1 and left[1].questId == 43 and left[1].reason:find("red", 1, true),
        "a quest in your log that's too high isn't counted, and debug says why")
    check(Rec.zoneSummary.logKey == "41,42c,43", "where next remembers the quest log it was worked out from")
    Rec.zoneIndex = nil
    Rec.zoneSummary = nil
end

---------------------------------------------------------------------------------------------------
print("Dungeons for your level")
---------------------------------------------------------------------------------------------------
do
    local RFK, RFD, SM, TRAM, MC = 491, 722, 796, 2257, 2717
    local world = {
        dungeons = {
            [RFK] = {name = "Razorfen Kraul", alternatives = {1717}, entranceAreaId = 17},
            [RFD] = {name = "Razorfen Downs", alternatives = {}, entranceAreaId = 17},
            [SM] = {name = "Scarlet Monastery", alternatives = {}, entranceAreaId = 85},
            [TRAM] = {name = "Deeprun Tram", alternatives = {}, entranceAreaId = 1519},
            [MC] = {name = "Molten Core", alternatives = {}, entranceAreaId = 46},
        },
        quests = {
            -- Razorfen Kraul, filed under its alternative area id: levels 25-30
            [1] = {name = "Blueleaf Tubers", level = 26, req = 20, sort = 1717, dungeon = true, completed = true},
            [2] = {name = "Willix the Importer", level = 30, req = 23, sort = 1717, dungeon = true, inLog = true},
            [3] = {name = "Going, Going, Guano!", level = 33, req = 25, sort = RFK, dungeon = true},
            -- Razorfen Downs: 35-40, two you can pick up (one a bit above you), one for the other faction
            [4] = {name = "Bring the End", level = 37, req = 32, sort = RFD, dungeon = true},
            [5] = {name = "Extinguishing the Idol", level = 37, req = 32, sort = RFD, dungeon = true},
            [6] = {name = "A Host of Evil", level = 35, req = 28, sort = RFD, dungeon = true, unfriendly = true},
            [7] = {name = "Bring the Light", level = 39, req = 30, sort = RFD, dungeon = true},
            -- Scarlet Monastery: 40-45, too high for now
            [8] = {name = "In the Name of the Light", level = 45, req = 40, sort = SM, dungeon = true},
            -- Deeprun Tram: in Questie's list but no dungeon quests
            [9] = {name = "Deeprun Rat Roundup", level = 12, req = 10, sort = TRAM},
            -- Molten Core: raid quests are left out
            [10] = {name = "Attunement to the Core", level = 32, req = 30, sort = MC, dungeon = true, raid = true},
            -- An ordinary quest
            [11] = {name = "Field work", level = 32, req = 30, area = 17},
        },
    }
    for _, quest in pairs(world.quests) do quest.area = quest.area or 17; quest.starter = {P(0, 0, 17)} end
    ns.Source = fakeSource(world)
    Rec.dungeonIndex = nil
    check(Rec.DungeonAdvice(32, settings()) == nil, "no dungeon list before the index exists")
    runCoroutine(Rec.BuildZoneIndexAsync)
    check(Rec.dungeonIndex[RFK] and #Rec.dungeonIndex[RFK] == 3, "quests under a dungeon's alternative id count for the dungeon")
    check(Rec.dungeonIndex[TRAM] == nil, "a place with no dungeon quests is not a dungeon")
    check(Rec.dungeonIndex[MC] == nil, "raid quests are left out")
    -- Where next: dungeon quests are listed under their dungeon, not the zone you pick them up in.
    runCoroutine(Rec.BuildZoneSummaryAsync, 35, settings({includeDungeons = true}))
    local byArea = {}
    for _, z in ipairs(Rec.zoneSummary.zones) do byArea[z.areaId] = z end
    check(byArea[RFD] and byArea[RFD].dungeon and byArea[RFD].count == 3,
        "a dungeon is its own entry in where next, with the quests you can pick up for it")
    check(byArea[17] and byArea[17].maxLevel < 37, "its quests aren't counted again in the zone they're picked up in")
    -- With the Dungeon Journal, dungeons are split the way they're run: Lower and Upper Blackrock Spire.
    ns.Providers = {}
    ns.Providers.JournalDungeons = function()
        return {{name = "Lower Razorfen Downs", minLevel = 35, maxLevel = 40, quests = {{id = 4}, {id = 5}}},
            {name = "Upper Razorfen Downs", minLevel = 35, maxLevel = 40, quests = {{id = 7}, {id = 5}}},
            {name = "Nowhere Keep", minLevel = 30, maxLevel = 40, quests = {{id = 11}}}}
    end
    runCoroutine(Rec.BuildZoneSummaryAsync, 35, settings())
    local byName = {}
    for _, z in ipairs(Rec.zoneSummary.zones) do if z.name then byName[z.name] = z end end
    check(byName["Lower Razorfen Downs"] and byName["Lower Razorfen Downs"].count == 2
        and byName["Upper Razorfen Downs"] and byName["Upper Razorfen Downs"].count == 1
        and byName["Lower Razorfen Downs"].areaId == RFD,
        "the Journal's split dungeons are separate entries, in Questie's instance; a shared quest counts once")
    check(byName["Razorfen Kraul"] and byName["Razorfen Kraul"].count >= 1,
        "quests Questie files under a dungeon the Journal doesn't list still have an entry")
    check(byArea and byName["Nowhere Keep"] == nil, "a dungeon that can't be placed isn't listed")
    local zone17
    for _, z in ipairs(Rec.zoneSummary.zones) do if z.areaId == 17 and not z.dungeon then zone17 = z end end
    check(zone17 and zone17.count >= 1, "... and its quests still count in their zone")
    -- Goals: a Journal dungeon named unlike Questie's instance still has its area and entrance, so it can be
    -- planned as a run (Sunken Temple, Lower Blackrock Spire).
    local journalList = Rec.DungeonAdvice(36, settings()) or {}
    local lower
    for _, d in ipairs(journalList) do if d.name == "Lower Razorfen Downs" then lower = d end end
    check(lower and lower.areaId == RFD and lower.entranceAreaId == 17,
        "a Journal wing gets its instance's area and entrance, so Plan run is offered")
    Rec.DUNGEON_ALIASES["Sunken Kraul"] = "Razorfen Kraul"
    check(Rec.DungeonAreaByName("Sunken Kraul") == RFK, "a dungeon Questie names differently is found by its alias")
    Rec.DUNGEON_ALIASES["Sunken Kraul"] = nil
    check(Rec.DungeonAreaByName("Scarlet Monastery: Library") == SM and Rec.DungeonAreaByName("Razorfen Downs") == RFD
        and Rec.DungeonAreaByName("Nowhere Keep") == nil, "Journal wings use their instance; unknown names have none")
    ns.Providers = nil
    check(Rec.DungeonRunMinutes("Upper Blackrock Spire") == 55 and Rec.DungeonRunMinutes("Lower Blackrock Spire") == 90 and Rec.DungeonRunMinutes("Razorfen Downs") == 45
        and Rec.DungeonRunMinutes("Stratholme: Undead") == 45 and Rec.DungeonRunMinutes("Stratholme: Living") == 60
        and Rec.DungeonRunMinutes("Dire Maul: East") == 60 and Rec.DungeonRunMinutes("Blackrock Depths") == 180
        and Rec.DungeonRunMinutes("Dire Maul") == 180,
        "a dungeon run is 45 minutes, longer for the big late dungeons")
    Rec.zoneSummary = nil

    local list = Rec.DungeonAdvice(32, settings())
    local byId = {}
    for _, d in ipairs(list) do byId[d.areaId] = d end
    check(#list == 2 and list[1].areaId == RFK and list[2].areaId == RFD, "dungeons in your range, lowest first")
    check(byId[SM] == nil, "a dungeon still too high is not listed")
    local rfk = byId[RFK]
    check(rfk.minLevel == 26 and rfk.maxLevel == 33, "level range comes from the dungeon's quests")
    check(rfk.done == 1 and #rfk.inLog == 1 and rfk.inLog[1].questId == 2, "done and in-log quests counted")
    check(#rfk.available == 1 and rfk.available[1].questId == 3 and rfk.available[1].giverArea == 17,
        "a quest you can pick up is listed with where to get it")
    local rfd = byId[RFD]
    check(#rfd.available == 2, "dungeon quests up to 5 levels above you can be picked up, not 7")
    check(rfd.minLevel == 35 and rfd.maxLevel == 39, "the range still counts quests you cannot take yet")
    local hostile = false
    for _, q in ipairs(rfd.available) do if q.questId == 6 then hostile = true end end
    check(not hostile, "the other faction's quest is not offered")
    check(not rfk.lastChance, "not last chance while below the top of the range")
    list = Rec.DungeonAdvice(34, settings())
    for _, d in ipairs(list) do if d.areaId == RFK then rfk = d end end
    check(rfk.lastChance, "last chance once you reach its highest quest level")
    list = Rec.DungeonAdvice(36, settings())
    local stillRfk = false
    for _, d in ipairs(list) do if d.areaId == RFK then stillRfk = true end end
    check(not stillRfk, "a dungeon you have outlevelled drops off")
end

---------------------------------------------------------------------------------------------------
print("Suggest: XP per minute, low-level quests, new content")
---------------------------------------------------------------------------------------------------
do
    local function camp(x, y) return {P(x, y), P(x + 5, y), P(x, y + 5)} end
    local function quest(name, level, xp, giverX, workX, extra)
        local t = {name = name, level = level, req = level - 3, area = ZONE_A, xp = xp,
            starter = {P(giverX, 0)}, finisher = {P(giverX, 0)},
            objectives = {{text = "x", points = camp(workX, 0)}}}
        for k, v in pairs(extra or {}) do t[k] = v end
        return t
    end
    local world = {
        player = P(0, 0), currentArea = ZONE_A,
        quests = {
            [201] = quest("Big XP, short walk", 30, 2400, 0, 200),
            [202] = quest("Small XP, right here", 30, 600, 0, 20),
            [203] = quest("Big XP, long walk", 30, 2400, 0, 800),
            [204] = quest("Low level, right here", 23, 400, 0, 30),     -- 7 below: reduced XP, but nearly free
            [205] = quest("Low level, work off route", 23, 400, 0, 400), -- pickup and hand-in on route, work 400 yd out
            [210] = quest("Low level, just a delivery", 23, 400, 0, 0, {objectives = {}}),
            [211] = quest("Low level, ten kills nearby", 23, 400, 0, 30, {units = 10}),
            [208] = quest("Low level, hand-in away", 23, 400, 0, 30, {finisher = {P(400, 0)}}),
            [209] = quest("Low level, giver away", 23, 400, 400, 420),
            [206] = quest("Five below", 25, 1500, 0, 400),              -- 5 below still gives full XP on Forever
            [20207] = quest("New zone quest", 30, 2000, 0, 200),        -- same as 201 but new content, less XP
        },
    }
    ns.Source = fakeSource(world)
    Rec.zoneIndex = nil
    runCoroutine(Rec.BuildZoneIndexAsync)
    local out = Rec.Suggest({player = world.player, level = 30, stops = {}}, settings({maxSuggestions = 10}))
    local rank = {}
    for i, s in ipairs(out) do rank[s.questId] = i end
    check(rank[201] and rank[203] and rank[201] < rank[203], "same XP: the shorter detour wins")
    check(rank[201] and rank[202] and rank[201] < rank[202], "a bit more walking is worth it for four times the XP")
    check(rank[204] ~= nil, "a reduced-XP quest that costs almost nothing is still suggested")
    check(rank[205] == nil, "a reduced-XP quest whose work is 400 yd out (about 2 min there and back) is left out")
    check(rank[210] ~= nil, "a reduced-XP quest with no objectives, picked up and handed in on the route, stays")
    check(rank[211] == nil, "a reduced-XP quest with ten kills (about 2.5 min) is left out")
    local quick, secs = Rec.IsQuickDetour(204, {startDistance = 0, finishDistance = 0, objectiveDistance = 30}, settings())
    check(quick and secs < 30, string.format("one nearby objective takes about %.0f s", secs))
    check(rank[208] == nil, "a reduced-XP quest handed in 400 yd off the route is left out")
    check(rank[209] == nil, "a reduced-XP quest picked up 400 yd off the route is left out")
    check(rank[206] ~= nil, "a quest 5 levels below still gives full XP on Forever, so it stays")
    check(rank[20207] and rank[20207] < rank[201], "new Forever content outranks a similar original quest")
    check(out[rank[20207]].isNew and not out[rank[201]].isNew, "new content is marked")
    check(Rec.Score(1000, 0, false) > Rec.Score(1000, 700, false), "score falls as the detour grows")
end

---------------------------------------------------------------------------------------------------
print("Attunements and dungeon keys")
---------------------------------------------------------------------------------------------------
do
    -- A Horde chain that starts early and branches:
    --   301 (lvl 15, done) -> 302 (lvl 40, in log) -> 304 (needs 302 and 303) -> 305 goal
    --   303 (lvl 45, available)                    -/
    --   306 is the Alliance version of 305; 307 / 308 are "any one of" prerequisites of 302.
    local world = {
        player = P(0, 0), currentArea = ZONE_A,
        quests = {
            [301] = {name = "Early errand", level = 15, req = 10, area = ZONE_A, completed = true},
            [307] = {name = "Alliance start", level = 15, req = 10, area = ZONE_A, otherFaction = true},
            [308] = {name = "Horde start", level = 15, req = 10, area = ZONE_A, group = {301}},
            [302] = {name = "Warlord's Command", level = 40, req = 35, area = ZONE_A, inLog = true, single = {307, 308}},
            [303] = {name = "Far away lead", level = 45, req = 40, area = ZONE_B, starter = {P(5000, 0, ZONE_B)},
                     finisher = {P(5000, 0, ZONE_B)}},
            [304] = {name = "Proof of Valor", level = 50, req = 48, area = ZONE_A, group = {302, 303}},
            [305] = {name = "Blood of the Champion", level = 60, req = 55, area = ZONE_A, single = {304}},
            [306] = {name = "Drakefire Amulet", level = 60, req = 55, area = ZONE_A, otherFaction = true},
            [401] = {name = "Key quest", level = 30, req = 25, area = ZONE_A, completed = true},
        },
    }
    world.quests[308].completed = true
    ns.Source = fakeSource(world)
    ns.Attunements = {
        {name = "Onyxia's Lair", kind = "raid", unlocks = "Drakefire Amulet", goals = {306, 305}},
        {name = "Some Dungeon", kind = "dungeon", unlocks = "Key", goals = {401}},
        {name = "Not in this database", kind = "raid", unlocks = "attunement", goals = {999}},
    }
    local chain = Rec.ChainOf(305)
    local pos = {}
    for i, id in ipairs(chain) do pos[id] = i end
    check(#chain == 6 and pos[305] == 6, "whole chain found from the goal, goal last")
    check(pos[301] < pos[308] and pos[308] < pos[302] and pos[302] < pos[304] and pos[303] < pos[304],
        "prerequisites come before what they unlock")
    check(pos[307] == nil, "the other faction's alternative is skipped")

    local list = Rec.Attunements(42)
    check(#list == 2, "attunements missing from the database are skipped")
    local ony = list[1]
    check(ony.name == "Onyxia's Lair" and not ony.complete, "the goal meant for your faction is used")
    check(ony.done == 2 and ony.total == 6, "progress counts the steps already done")
    local states = {}
    for _, s in ipairs(ony.next) do states[s.questId] = s.state end
    check(states[302] == "log" and states[303] == "available", "next steps: one in your log, one to pick up")
    check(states[304] == nil, "locked steps are not listed while there is something to do")
    check(list[2].complete, "a finished key shows as done")
    check(Rec.attunementQuests[303] == "Onyxia's Lair" and Rec.attunementQuests[301] == nil,
        "open chain quests are known as attunement steps")

    world.quests[302].inLog, world.quests[302].completed = false, true
    world.quests[303].completed = true
    Rec.ClearCaches()
    list = Rec.Attunements(42)
    check(#list == 1 and list[1].name == "Some Dungeon",
        "a chain whose next step needs a higher level (48) is hidden until you get there")
    list = Rec.Attunements(48)
    check(list[1].name == "Onyxia's Lair" and list[1].next[1].questId == 304 and list[1].next[1].state == "available",
        "at level 48 it shows up again with the step you can now take")

    -- Suggestions: an available attunement step is suggested even far away and in another zone.
    world.quests[303].completed = false
    Rec.ClearCaches()
    world.quests[303].xp = 100
    Rec.zoneIndex = nil
    runCoroutine(Rec.BuildZoneIndexAsync)
    local plan = {player = world.player, level = 42, stops = {}, attunements = Rec.Attunements(42)}
    local out = Rec.Suggest(plan, settings({maxSuggestions = 0}))
    check(#out == 1 and out[1].questId == 303 and out[1].attunement == "Onyxia's Lair",
        "the attunement step is included beyond the detour limit, and never cut")
    world.quests[309] = {name = "Good XP nearby", level = 42, req = 40, area = ZONE_A, xp = 3000,
        starter = {P(20, 0)}, finisher = {P(20, 0)}}
    Rec.zoneIndex = nil
    runCoroutine(Rec.BuildZoneIndexAsync)
    out = Rec.Suggest(plan, settings())
    check(#out == 2 and out[1].questId == 309 and out[2].questId == 303,
        "the attunement step is ranked like any other quest, not forced first")

    -- Plan steps for attunement quests are marked.
    world.quests[302].inLog, world.quests[302].completed = true, false
    Rec.ClearCaches()
    world.quests[302].finisher = {P(100, 0)}
    world.log = {logEntry(302, "Warlord's Command", 1)}
    plan = Rec.Plan(settings())
    check(plan.stops[1].steps[1].task.attunement == "Onyxia's Lair", "your plan marks attunement steps")
    check(plan.attunements and #plan.attunements == 2, "the plan carries attunement progress")
    ns.Attunements = nil
end

---------------------------------------------------------------------------------------------------
print("Can you complete it?")
---------------------------------------------------------------------------------------------------
do
    local function mob(name, lvl, elite) return {name = name, minLevel = lvl, maxLevel = lvl, elite = elite or false} end
    local function kill(...) return {kind = "kill", mobs = {...}} end
    local function item(t)
        return {kind = "item", itemId = t.id or 1, name = t.name or "Thing", drops = t.drops or {},
            objects = t.objects or 0, vendors = t.vendors or {}, containers = 0}
    end
    local market = {recipes = {}, prices = {}}
    ns.Market = {
        CraftedBy = function(id) return market.recipes[id] end,
        AuctionPrice = function(id) return market.prices[id] end,
    }
    local s = settings()
    local J = function(need, lvl) return Rec.JudgeObjective(need, lvl or 36, s).status end

    check(J(kill(mob("Raptor", 38))) == "ok", "a mob 2 levels above you is fine")
    check(J(kill(mob("Raptor", 39))) == "hard", "a mob 3 levels above you is too hard")
    check(J(kill(mob("Deadmire", 45, true))) == "group", "a level 45 elite needs a group")
    check(J(kill(mob("Old elite", 33, true))) == "ok", "an elite 3 levels below you is soloable")
    check(J(kill(mob("Hard one", 41), mob("Easy one", 34))) == "ok", "any one of several mobs will do: the easiest decides")
    check(Rec.JudgeObjective(kill(mob("Deadmire", 45, true)), 36, settings({allowGroup = true})).status == "ok",
        "in a dungeon, elites are expected")
    check(J(item({drops = {mob("Ogre", 44)}})) == "hard", "an item only hard mobs drop is too hard")
    check(J(item({drops = {mob("Ogre", 44), mob("Kobold", 35)}})) == "ok", "an item an easy mob drops is fine")
    check(J(item({objects = 2})) == "ok", "an item from the ground is fine")
    check(J(item({vendors = {mob("Trader", 30)}})) == "ok", "an item a friendly vendor sells is fine")
    check(J(item({id = 77})) == "unknown", "an item with no known source can't be done")
    market.prices[77] = 25000
    local v = Rec.JudgeObjective(item({id = 77, name = "Silk Cloth"}), 36, s)
    check(v.status == "auction" and v.reason:find("2g 50s"), "seen on the Auction House: buy it (" .. tostring(v.reason) .. ")")
    market.recipes[77] = "Tailoring"
    v = Rec.JudgeObjective(item({id = 77, name = "Silk Cloth"}), 36, s)
    check(v.status == "craft" and v.reason:find("Tailoring"), "a recipe you know: craft it")
    check(J({kind = "reputation", factionId = 1}) == "unknown", "a reputation goal is not something to route to")
    check(J({kind = "object"}) == "ok" and J({kind = "event"}) == "ok" and J(nil) == "ok", "objects, events, unknown types are fine")

    local q = Rec.JudgeQuest(45, {kill(mob("Deadmire", 45, true))}, 36, s)
    check(q.status == "group" and #q.reasons == 2, "a quest 9 levels up with an elite target: both reasons given")

    -- The quest log: Deadmire stays off the route, a craftable quest is planned with a note.
    local world = {
        player = P(0, 0),
        quests = {
            [501] = {name = "Deadmire", finisher = {P(100, 0)}},
            [502] = {name = "Silk for the tailor", finisher = {P(200, 0)}},
            [503] = {name = "Wolves", finisher = {P(300, 0)}},
        },
    }
    world.log = {
        {questId = 501, name = "Deadmire", level = 45, complete = 0, objectives = {
            {index = 1, text = "Deadmire's Tooth", done = false, points = {P(500, 500)}, need = item({drops = {mob("Deadmire", 45, true)}})}}},
        {questId = 502, name = "Silk for the tailor", level = 34, complete = 0, objectives = {
            {index = 1, text = "Silk Cloth", done = false, points = {}, need = item({id = 77, name = "Silk Cloth"})}}},
        {questId = 503, name = "Wolves", level = 35, complete = 0, objectives = {
            {index = 1, text = "Wolf", done = false, points = {P(300, 300)}, need = kill(mob("Wolf", 35))}}},
    }
    ns.Source = fakeSource(world)
    local tasks, info = Rec.BuildTasks(world.log, world.player, 36, s)
    local t = byId(tasks)
    check(t["501:turnin"] == nil and t["501:obj1"] == nil, "Deadmire's Tooth is not routed, nor handed in")
    check(#info.notNow == 1 and info.notNow[1].quest.questId == 501 and info.notNow[1].status == "group",
        "it is listed under Not now, as needing a group")
    check(t["502:turnin"] and t["502:turnin"].offRoute and t["502:turnin"].offRoute[1]:find("craft"),
        "a quest you can craft for is handed in, with a note to craft first")
    check(t["503:obj1"] and t["503:turnin"], "an ordinary quest is planned as before")

    -- Quests you don't have yet: the same check decides suggestions and follow-ups.
    world.quests[601] = {name = "Elite camp", level = 36, req = 34, area = ZONE_A, starter = {P(10, 0)},
        finisher = {P(10, 0)}, objectives = {}, needs = {kill(mob("Ogre Lord", 38, true))}}
    world.quests[602] = {name = "Boars", level = 36, req = 34, area = ZONE_A, starter = {P(10, 0)},
        finisher = {P(10, 0)}, objectives = {}, needs = {kill(mob("Boar", 35))}}
    world.quests[503].followUps = {601, 602}
    world.log[3].complete = 1
    Rec.ClearCaches()
    check(not Rec.IsCandidate(601, 36, s) and Rec.IsCandidate(602, 36, s), "suggestions skip quests that need a group")
    t = byId((Rec.BuildTasks(world.log, world.player, 36, s)))
    check(t["601:pickup"] == nil and t["602:pickup"] ~= nil, "follow-ups you couldn't finish are not planned")
    ns.Market = nil
end

---------------------------------------------------------------------------------------------------
print("Data from other addons (Attune, Syndicator)")
---------------------------------------------------------------------------------------------------
do
    local world = {
        player = P(0, 0), currentArea = ZONE_A,
        quests = {
            [701] = {name = "Warlord's Command", level = 55, req = 50, area = ZONE_A, completed = true},
            [702] = {name = "Eitrigg's Wisdom", level = 55, req = 50, area = ZONE_A},
            [703] = {name = "For the Horde!", level = 60, req = 55, area = ZONE_A},
            [704] = {name = "Alliance only", level = 55, req = 50, area = ZONE_A, otherFaction = true},
            [801] = {name = "Willix the Importer", level = 30, req = 25, area = ZONE_A, inLog = true},
            [802] = {name = "Going, Going, Guano!", level = 33, req = 25, area = ZONE_A},
            [901] = {name = "Hall of Thanes errand", level = 18, req = 13, area = ZONE_A},
        },
    }
    ns.Source = fakeSource(world)
    local stored = {}
    ns.Providers = {
        Attunes = function()
            return {
                {name = "Onyxia's Lair", kind = "raid", quests = {701, 704, 702, 703}},
                {name = "Razorfen Kraul", kind = "dungeon", minLevel = 29, maxLevel = 38, quests = {801, 802}},
                {name = "The Hall of Thanes", kind = "dungeon", minLevel = 13, maxLevel = 20, quests = {901}},
            }
        end,
        StoredCount = function(itemId) return stored[itemId] or 0 end,
    }
    local list = Rec.Attunements(55)
    check(#list == 1 and list[1].name == "Onyxia's Lair", "attunement chains come from Attune")
    check(list[1].total == 3 and list[1].done == 1, "the other faction's step is dropped from Attune's chain")
    check(list[1].next[1].questId == 702 and list[1].next[1].state == "available", "next step from Attune's order")
    check(#Rec.Attunements(45) == 0, "a chain you are too low for is hidden, with Attune too")

    Rec.dungeonIndex = {}
    local dungeons = Rec.DungeonAdvice(34, settings())
    check(#dungeons == 1 and dungeons[1].name == "Razorfen Kraul", "dungeon list and level ranges come from Attune")
    check(#dungeons[1].inLog == 1 and #dungeons[1].available == 1, "with Attune's quest list for it")
    dungeons = Rec.DungeonAdvice(15, settings())
    check(#dungeons == 1 and dungeons[1].name == "The Hall of Thanes", "a dungeon new in Forever is listed at its level")

    local item = {kind = "item", itemId = 5801, name = "Kraul Guano", drops = {}, objects = 0, vendors = {}, containers = 0}
    check(Rec.JudgeObjective(item, 34, settings()).status == "unknown", "without it stored, nothing to go on")
    stored[5801] = 3
    local v = Rec.JudgeObjective(item, 34, settings())
    check(v.status == "bank" and v.reason:find("3 Kraul Guano"), "items in your bank or mailbox (Syndicator) count")

    -- Show Me the Money!: the coin drops from dungeon bosses and from Azuregos, a level 63 world boss.
    -- At 57 that's a raid's work, even with group quests allowed: only the dungeon bosses count.
    local coin = {kind = "item", itemId = 83934, name = "Tarnished Undermine Real", objects = 0, vendors = {}, containers = 0,
        drops = {{id = 1, name = "Lord Incendius", maxLevel = 60, elite = true},
                 {id = 2, name = "Azuregos", maxLevel = 63, elite = true}}}
    v = Rec.JudgeObjective(coin, 57, settings({allowGroup = true}))
    check(v.status == "ok" and v.mobs and #v.mobs == 1 and v.mobs[1].name == "Lord Incendius",
        "a world boss isn't where to farm it at 57; the dungeon boss is")
    local savedNpc = ns.Source.NpcPoints
    ns.Source.NpcPoints = function(id) return id == 2 and {P(9000, 0)} or {P(300, 0)} end
    local pts = Rec.ObjectivePoints(v, {need = coin, points = {P(300, 0), P(9000, 0)}}, 83934)
    check(#pts == 1 and pts[1].x == 300, "and the route only goes where the dungeon boss is")
    ns.Source.NpcPoints = savedNpc
    local onlyBoss = {kind = "kill", mobs = {{id = 2, name = "Azuregos", maxLevel = 63, elite = true}}}
    check(Rec.JudgeObjective(onlyBoss, 57, settings({allowGroup = true})).status == "raid", "killing it is a raid's work")

    -- Seeping Corruption: its empty vials are in your bank, not your bags: fetch them first.
    stored[3568] = 4
    ns.Source.QuestSourceItems = function(id) return id == 990 and {3568} or {} end
    ns.Source.BagCount = function() return 0 end
    ns.Source.Bankers = function() return {{id = 5, name = "Banker", loc = P(50, 0)}} end
    world.quests[990] = {name = "Seeping Corruption", finisher = {P(60, 0)}}
    local log = {{questId = 990, name = "Seeping Corruption", level = 52, complete = 0, objectives = {
        {index = 1, text = "Filled Vial", done = false, points = {P(2000, 0), P(2005, 0), P(2010, 0)}, need = {kind = "event"}}}}}
    local t = {}
    for _, task in ipairs((Rec.BuildTasks(log, world.player, 57, settings()))) do t[task.id] = task end
    check(t["990:bank"] and t["990:bank"].kind == "bank" and t["990:bank"].text:find("Item 3568", 1, true),
        "a stop at the bank for the vials")
    check(t["990:obj1"] and t["990:obj1"].after and t["990:obj1"].after[1] == "990:bank", "before going out to fill them")
    ns.Source.BagCount = function() return 4 end
    t = {}
    for _, task in ipairs((Rec.BuildTasks(log, world.player, 57, settings()))) do t[task.id] = task end
    check(t["990:bank"] == nil, "not when they're already in your bags")
    ns.Providers = nil
    Rec.dungeonIndex = nil
end

---------------------------------------------------------------------------------------------------
print("Gear rewards (Pawn, GearQuest)")
---------------------------------------------------------------------------------------------------
do
    local function camp(x, y) return {P(x, y), P(x + 5, y), P(x, y + 5)} end
    local function quest(name, rewards)
        return {name = name, level = 36, req = 34, area = ZONE_A, xp = 2000, rewards = rewards,
            starter = {P(10, 0)}, finisher = {P(10, 0)}, objectives = {{text = "x", points = camp(200, 0)}}}
    end
    local world = {
        player = P(0, 0), currentArea = ZONE_A,
        quests = {
            [1001] = quest("Plain reward", {5001}),
            [1002] = quest("Shield upgrade", {5002, 5003}),
            [1003] = quest("GearQuest pick", {5004}),
            [1004] = quest("Still loading", {5005}),
        },
    }
    ns.Source = fakeSource(world)
    local loading = {[5005] = true}
    ns.Providers = {
        Upgrade = function(itemId)
            if itemId == 5003 then return {percent = 0.12, scale = "Warrior: Protection"} end
        end,
        GearPick = function(itemId) if itemId == 5004 then return {slot = "Chest", rank = 1} end end,
        IsLoading = function(itemId) return loading[itemId] == true end,
        StoredCount = function() return 0 end,
    }
    Rec.zoneIndex = nil
    runCoroutine(Rec.BuildZoneIndexAsync)
    local out = Rec.Suggest({player = world.player, level = 36, stops = {}}, settings({maxSuggestions = 10}))
    local rank, byQuest = {}, {}
    for i, s in ipairs(out) do rank[s.questId] = i; byQuest[s.questId] = s end
    check(rank[1002] == 1, "the quest whose reward is a 12% upgrade for your Pawn build ranks first")
    check(byQuest[1002].gear.itemId == 5003 and byQuest[1002].gear.scale == "Warrior: Protection",
        "the best of its reward choices is the one shown")
    check(rank[1003] < rank[1001], "a GearQuest pick for your spec ranks above a plain reward")
    check(byQuest[1001].gear == nil and byQuest[1004].gear == nil, "no gear note without an upgrade")
    -- The loading item is asked about again on the next re-plan, and counts once it arrives.
    loading[5005] = nil
    local oldUpgrade = ns.Providers.Upgrade
    ns.Providers.Upgrade = function(itemId)
        if itemId == 5005 then return {percent = 0.30, scale = "Warrior: Protection"} end
        return oldUpgrade(itemId)
    end
    out = Rec.Suggest({player = world.player, level = 36, stops = {}}, settings({maxSuggestions = 10}))
    check(out[1].questId == 1004, "an item that was still loading is judged once it has loaded")
    ns.Providers = nil
end

---------------------------------------------------------------------------------------------------
print("Gathering skills (Mining, Herbalism)")
---------------------------------------------------------------------------------------------------
do
    local gns = {}
    assert(loadfile("Data/Gathering.lua"))("QuestLogRouter", gns)
    local skills = {Mining = 150, Blacksmithing = 160}
    GetNumSkillLines = function() return 4 end
    GetSkillLineInfo = function(i)
        local rows = {{"Professions", true}, {"Blacksmithing", false, nil, 160}, {"Mining", false, nil, 150},
            {"Secondary Skills", true}}
        local r = rows[i]
        return r[1], r[2], nil, r[4]
    end
    ns.Gathering = gns.Gathering
    local G = gns.Gathering
    check(G.PlayerSkill("Mining") == 150 and G.PlayerSkill("Herbalism") == nil, "your Mining skill is read, no Herbalism")
    check(select(2, G.NodeNeed("Liferoot")) == 150 and G.NodeNeed("Iron Deposit") == "Mining", "node skill table")
    check(G.NodeNeed("Ooze Covered Mithril Deposit") == "Mining", "ooze-covered veins count as the vein")

    local function gathered(name, objectNames)
        return {kind = "item", itemId = 1, name = name, drops = {}, objects = #objectNames, objectNames = objectNames,
            vendors = {}, containers = 0}
    end
    local s = settings()
    local v = Rec.JudgeObjective(gathered("Liferoot", {"Liferoot"}), 36, s)
    check(v.status == "skill" and v.reason == "Liferoot needs Herbalism 150", "an herb without Herbalism: " .. tostring(v.reason))
    local sold = gathered("Liferoot", {"Liferoot"})
    sold.vendors = {{id = 4878, name = "Montarr"}}
    v = Rec.JudgeObjective(sold, 36, s)
    check(v.status == "ok" and v.via == "vendor" and v.reason:find("Montarr", 1, true),
        "an herb you can't gather but a vendor sells: buy it (" .. tostring(v.reason) .. ")")
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {
        [2301] = {name = "Cyclonian", level = 37, finisher = {P(50, 0)}, objectives = {}}}}
    ns.Source = fakeSource(world)
    ns.Source.VendorPoints = function() return {P(3000, 0)} end
    local log = {logEntry(2301, "Cyclonian", 0, {{index = 1, text = "Liferoot", done = false, need = sold,
        remaining = 8, points = {P(200, 0)}}})}
    log[1].level = 37
    local tasks = byId(Rec.BuildTasks(log, world.player, 37, s))
    check(tasks["2301:obj1"] and tasks["2301:obj1"].candidates[1].x == 3000,
        "the route goes to the vendor, not to herbs you can't pick")
    check(Rec.JudgeObjective(gathered("Iron Ore", {"Iron Deposit"}), 36, s).status == "ok", "an Iron Deposit with Mining 150 is fine")
    v = Rec.JudgeObjective(gathered("Mithril Ore", {"Mithril Deposit"}), 36, s)
    check(v.status == "skill" and v.reason:find("you have 150"), "a Mithril Deposit at Mining 150 is too high: " .. tostring(v.reason))
    check(Rec.JudgeObjective(gathered("Crate", {"Supply Crate"}), 36, s).status == "ok", "a crate on the ground needs no skill")
    check(Rec.JudgeObjective(gathered("Ore", {"Mithril Deposit", "Iron Deposit"}), 36, s).status == "ok",
        "any one node you can gather is enough")
    ns.Market = {CraftedBy = function() end, AuctionPrice = function() return 5000 end}
    check(Rec.JudgeObjective(gathered("Liferoot", {"Liferoot"}), 36, s).status == "auction",
        "without the skill, the Auction House is still a way to get it")
    -- With auction houses known, it's a stop: the nearest one you can use, even over a vendor.
    local savedSource = ns.Source
    ns.Source = setmetatable({AuctionHouses = function() return {P(5000, 0)} end}, {__index = savedSource})
    local listed = gathered("Liferoot", {"Liferoot"})
    listed.vendors = {{id = 4878, name = "Montarr"}}
    v = Rec.JudgeObjective(listed, 36, s)
    check(v.status == "ok" and v.via == "auction" and v.reason:find("Auction House", 1, true),
        "listed on the Auction House: buy it there first, before a vendor (" .. tostring(v.reason) .. ")")
    check(Rec.ObjectivePoints(v, {need = listed, points = {P(1, 1)}})[1].x == 5000, "the stop is the auction house")
    local eight = Rec.JudgeObjective(listed, 36, s, 8)
    check(eight.count == 8 and eight.reason:find("buy 8 Liferoot", 1, true) and eight.reason:find("50s each", 1, true),
        "as many as the quest still needs, with the total and the price each (" .. tostring(eight.reason) .. ")")
    ns.Source.AuctionHouses = function() return {P(5000, 0), P(7000, 0, nil, 1)} end
    ns.Source.FinisherPoints = function() return {P(10, 10, nil, 1)} end
    check(Rec.ObjectivePoints(v, {need = listed}, 1)[1].x == 7000,
        "bought on the continent where the quest is handed in")
    ns.Source = savedSource
    ns.Market, ns.Gathering, GetNumSkillLines, GetSkillLineInfo = nil, nil, nil, nil
end

---------------------------------------------------------------------------------------------------
print("Suggestions woven into the plan")
---------------------------------------------------------------------------------------------------
do
    local function camp(x, y) return {P(x, y), P(x + 5, y), P(x, y + 5)} end
    local world = {
        player = P(0, 0), currentArea = ZONE_A,
        quests = {
            [1101] = {name = "In the log", finisher = {P(600, 0)}},
            [1102] = {name = "On the way", level = 10, req = 8, area = ZONE_A, starter = {P(300, 0)},
                      finisher = {P(300, 0)}, objectives = {{text = "Boars", points = camp(320, 20)}}},
            [1103] = {name = "Dungeon attunement", level = 10, req = 8, area = ZONE_A, starter = {P(500, 0)},
                      finisher = {P(500, 0)}, objectives = {}, needs = {{kind = "kill", mobs = {
                          {name = "Boss", minLevel = 14, maxLevel = 14, elite = true}}}}},
        },
    }
    world.log = {logEntry(1101, "In the log", 1)}
    ns.Source = fakeSource(world)
    local extra = {{questId = 1102, level = 10}, {questId = 1103, level = 10, attunement = "Some Raid"}}
    local plan = Rec.Plan(settings(), nil, world.log, extra)
    local pos, tasks = {}, {}
    local i = 0
    for _, stop in ipairs(plan.stops) do
        for _, step in ipairs(stop.steps) do
            i = i + 1
            pos[step.task.id] = i
            tasks[step.task.id] = step.task
        end
    end
    check(pos["1102:pickup"] and pos["1102:obj1"] and pos["1102:turnin"], "a suggested quest becomes pickup, objective and hand-in")
    check(pos["1102:pickup"] < pos["1102:obj1"] and pos["1102:obj1"] < pos["1102:turnin"], "in that order")
    check(pos["1102:turnin"] < pos["1101:turnin"], "and fitted into the route on the way to your own hand-in")
    check(tasks["1102:pickup"].suggested == extra[1], "its steps carry why it was suggested")
    check(pos["1103:pickup"] and not pos["1103:turnin"], "an attunement step needing a group: pick it up, no work routed")
end

---------------------------------------------------------------------------------------------------
print("XP and time to level")
---------------------------------------------------------------------------------------------------
do
    check(Rec.MobXP(36, 36) == 225, "a mob your level: 45 + 5 x 36 = 225 XP")
    check(Rec.MobXP(38, 36) == 247, "two levels up: 10% more")
    check(Rec.MobXP(30, 36) == 112, "six levels down at 36: half")
    check(Rec.MobXP(24, 36) == 0, "grey mobs give nothing")
    check(Rec.MobXP(36, 36, true) == 450, "elites give double")

    local mob = {name = "Raptor", minLevel = 36, maxLevel = 36, elite = false}
    local world = {quests = {[1201] = {xp = 3000}, [1202] = {xp = 2000}}}
    ns.Source = fakeSource(world)
    local plan = {stops = {
        {travel = 7 * 120, steps = {{task = {kind = "objective", questId = 1201, remaining = 8,
            need = {kind = "kill", mobs = {mob}}}}}},
        {eta = 60, steps = {
            {task = {kind = "objective", questId = 1202, remaining = 4,
                need = {kind = "item", drops = {mob}, objects = 0, vendors = {}, containers = 0}}},
            {task = {kind = "turnin", questId = 1201}},
            {task = {kind = "turnin", questId = 1202}}}},
    }}
    local est = Rec.EstimateXP(plan, {level = 36, xp = 10000, xpMax = 30000, rested = 500})
    check(est.questXP == 5000, "quest XP from both hand-ins")
    check(est.kills == 18 and est.mobXP == 18 * 225, "8 kills plus 4 drops at 2.5 kills each")
    check(est.restedBonus == 500 and est.totalXP == 5000 + 4050 + 500, "rested XP doubles kill XP until it runs out")
    local walk = (120 + 60) * Rec.TRAVEL_FACTOR -- ground travel takes longer than a straight run
    check(math.abs(est.seconds - (walk + 18 * 20 + 2 * 15)) < 0.01, "time: travel (at the real pace), kills and hand-ins")
    check(est.toLevel == 20000 and not est.reachesLevel and est.secondsToLevel > est.seconds,
        "time to level from the plan's XP rate")
    est = Rec.EstimateXP(plan, {level = 36, xp = 25000, xpMax = 30000, rested = 0})
    check(est.reachesLevel, "a plan worth more than what's left to level says so")
    local paced = Rec.EstimateXP(plan, {level = 36, xp = 0, xpMax = 1, pace = {secondsPerKill = 40}})
    check(math.abs(paced.seconds - (walk + 18 * 40 + 2 * 15)) < 0.01, "your measured kill time replaces the default")
    check(plan.stops[1].workSeconds == 8 * 40 and plan.stops[1].kills == 8
        and math.abs(plan.stops[1].travelSeconds - 120 * Rec.TRAVEL_FACTOR) < 0.01
        and plan.stops[2].workSeconds == 10 * 40 + 2 * 15,
        "each stop keeps its own time there (kills at your pace, hand-ins) apart from the walk")
    local measured = Rec.EstimateXP(plan, {level = 36, xp = 0, xpMax = 1, travelFactor = 1.2})
    check(math.abs(measured.seconds - ((120 + 60) * 1.2 + 18 * 20 + 2 * 15)) < 0.01, "your measured travel pace replaces the default")
    Rec.travelFactor = 2
    check(math.abs(Rec.TravelSeconds({travel = 700}) - 200) < 0.01, "a learned travel pace is used everywhere")
    Rec.travelFactor = nil
    check(math.abs(Rec.TravelSeconds({eta = 90, flight = {}}) - 90) < 0.01, "a flight is timed as it is")
    check(Rec.TravelSeconds({travel = 50000, crossing = true}) == Rec.OTHER_CONTINENT_SECONDS, "a sea crossing is a flat time")
    check(math.abs(Rec.TravelSeconds({eta = 25, steps = {{task = {kind = "hearth"}}}}) - 25) < 0.01, "a hearthstone too")
    local weak = {id = 1, name = "Weak dropper", minLevel = 34, maxLevel = 34}
    local good = {id = 2, name = "Good dropper", minLevel = 36, maxLevel = 36}
    local m, per = Rec.DropSource({drops = {weak, good}, dropRates = {[1] = 10, [2] = 50}}, 36)
    check(m == good and per == 2, "items: farm the mob with the best drop rate, 100 / 50% = 2 kills each")
    m, per = Rec.DropSource({drops = {weak}, dropRates = {[1] = 1}}, 36)
    check(per == Rec.MAX_KILLS_PER_ITEM, "a tiny recorded drop rate is capped")
    m, per = Rec.DropSource({drops = {weak, good}}, 36)
    check(m == weak and per == Rec.DROP_KILLS_PER_ITEM, "no drop rates: the lowest-level mob at the default")
end

---------------------------------------------------------------------------------------------------
print("Time to the next level and the next dungeon")
---------------------------------------------------------------------------------------------------
do
    local me = {level = 36, xp = 30000, xpMax = 58700}
    check(Rec.XPToReach(37, me) == 28700, "to the next level: what's left of this one")
    check(Rec.XPToReach(38, me) == 28700 + 62400, "two levels: plus the whole next level")
    local forever = {level = 36, xp = 0, xpMax = 58700 * 1.1}
    check(math.abs(Rec.XPToReach(38, forever) - (58700 * 1.1 + 62400 * 1.1)) < 0.01,
        "if Forever's levels are 10% longer, later levels are scaled the same")
    check(Rec.XPToReach(36, me) == 0, "a level you already have needs nothing")
    local est = {xpPerHour = 28700}
    check(math.abs(Rec.TimeToLevel(37, est, me) - 3600) < 0.01, "at 28,700 XP an hour the next level is an hour away")
    check(Rec.TimeToLevel(37, {xpPerHour = 0}, me) == nil, "no rate, no time")

    ns.Source = fakeSource({quests = {}})
    ns.Providers = {Attunes = function()
        return {
            {name = "Razorfen Kraul", kind = "dungeon", minLevel = 29, maxLevel = 38, quests = {}},
            {name = "Razorfen Downs", kind = "dungeon", minLevel = 37, maxLevel = 46, quests = {}},
            {name = "Uldaman", kind = "dungeon", minLevel = 41, maxLevel = 51, quests = {}},
        }
    end}
    local nextD = Rec.NextDungeon(36)
    check(nextD and nextD.name == "Razorfen Downs" and nextD.minLevel == 37, "the next dungeon you can't run yet")
    check(Rec.NextDungeon(40).name == "Uldaman", "after that, the next one up")
    ns.Providers = nil
end

---------------------------------------------------------------------------------------------------
print("Choosing the dungeon to run")
---------------------------------------------------------------------------------------------------
do
    local function d(name, minLevel, quests, lastChance, areaId)
        local list = {}
        for i = 1, quests do list[i] = {questId = i} end
        return {name = name, minLevel = minLevel, maxLevel = minLevel + 9, available = list, inLog = {},
            lastChance = lastChance, areaId = areaId == nil and 1 or areaId}
    end
    check(Rec.ChooseDungeon({d("RFK", 29, 1), d("RFD", 37, 3)}).name == "RFD", "the one with more quests for you")
    check(Rec.ChooseDungeon({d("RFK", 29, 1, true), d("RFD", 37, 3)}).name == "RFK", "unless you're about to outlevel the other")
    check(Rec.ChooseDungeon({d("Somewhere", 30, 5, false, false)}) == nil, "a dungeon with no known entrance can't be routed to")
    check(Rec.ChooseDungeon({}) == nil, "no dungeon at your level, nothing to run")
end

---------------------------------------------------------------------------------------------------
print("Dungeon overview")
---------------------------------------------------------------------------------------------------
do
    local world = {
        player = P(0, 0), currentArea = ZONE_A,
        quests = {
            [1301] = {name = "In my log", level = 37, req = 30, area = ZONE_A, inLog = true},
            [1302] = {name = "Pick me up", level = 38, req = 33, area = ZONE_A, starter = {P(10, 0)}},
            [1303] = {name = "Too high yet", level = 42, req = 40, area = ZONE_A},
            [1304] = {name = "Needs the first", level = 38, req = 33, area = ZONE_A, group = {1302}, notDoable = true},
            [1305] = {name = "Done already", level = 36, req = 30, area = ZONE_A, completed = true},
            [1306] = {name = "Next dungeon quest", level = 41, req = 39, area = ZONE_A},
        },
    }
    ns.Source = fakeSource(world)
    ns.Providers = {Attunes = function()
        return {
            {name = "Razorfen Downs", kind = "dungeon", minLevel = 37, maxLevel = 46, quests = {1301, 1302, 1303, 1304, 1305}},
            {name = "Krol'dok Stronghold", kind = "dungeon", minLevel = 40, maxLevel = 47, quests = {1306}},
            {name = "Razorfen Kraul", kind = "dungeon", minLevel = 29, maxLevel = 36, quests = {}},
            {name = "Far off", kind = "dungeon", minLevel = 50, maxLevel = 60, quests = {}},
        }
    end}
    Rec.dungeonIndex = {}
    local me = {level = 37, xp = 0, xpMax = 62400}
    local list = Rec.DungeonOverview(37, settings(), {xpPerHour = 31200}, me)
    check(#list == 2 and list[1].name == "Razorfen Downs" and list[2].name == "Krol'dok Stronghold",
        "now first, then coming up; outlevelled and far-off dungeons left out")
    local rfd = list[1]
    check(rfd.status == "now" and math.abs(rfd.outlevelIn - Rec.XPToReach(47, me) / 31200 * 3600) < 1,
        "how long until you outlevel it")
    check(list[2].status == "soon" and list[2].opensIn > 0, "how long until the next one opens")
    local byId = {}
    for _, q in ipairs(rfd.quests) do byId[q.questId] = q end
    check(byId[1301].state == "log" and byId[1302].state == "available" and byId[1305].state == "done",
        "quests in your log, to pick up, and done")
    check(byId[1303].state == "locked" and byId[1303].why == "level 40", "a quest you're too low for says the level")
    check(byId[1304].state == "chain" and byId[1304].why == "after Pick me up" and byId[1304].nextStep.questId == 1302
        and byId[1304].nextStep.state == "available", "a chain quest says what comes first, and that you can pick it up")
    check(rfd.quests[1].state == "log" and rfd.quests[#rfd.quests].state == "done", "sorted: log, pick up, later, done")
    ns.Providers, Rec.dungeonIndex = nil, nil
end

---------------------------------------------------------------------------------------------------
print("Dungeon Journal data: pickup spots and required chains")
---------------------------------------------------------------------------------------------------
do
    local world = {
        player = P(0, 0), currentArea = ZONE_A,
        quests = {
            [1401] = {name = "The Forgotten Pools", level = 18, req = 14, area = ZONE_A, completed = true},
            [1402] = {name = "The Stagnant Oasis", level = 19, req = 15, area = ZONE_A, starter = {P(10, 0)}},
            [1403] = {name = "Altered Beings", level = 20, req = 15, area = ZONE_A, notDoable = true},
            [1404] = {name = "Leaders of the Fang", level = 22, req = 18, area = ZONE_A, notDoable = true},
            [1405] = {name = "Deviate Hides", level = 20, req = 17, area = ZONE_A, starter = {P(20, 0)}},
            [1406] = {name = "Trouble at the Docks", level = 22, req = 21, area = ZONE_A},
        },
    }
    ns.Source = fakeSource(world)
    ns.Providers = {JournalDungeons = function()
        return {{name = "Wailing Caverns", minLevel = 15, maxLevel = 25, location = "The Barrens", quests = {
            {id = 1404, name = "Leaders of the Fang", pickup = "Nara Wildmane, Thunder Bluff",
             chain = {{id = 1401}, {id = 1402}, {id = 1403}}},
            {id = 1405, name = "Deviate Hides", pickup = "Nalpak, above the entrance", chain = {}},
            {id = 1406, name = "Trouble at the Docks", pickup = "Crane Operator Bigglefuzz, Ratchet", chain = {}},
        }}}
    end}
    Rec.dungeonIndex = {}
    local list = Rec.DungeonOverview(20, settings(), nil, nil)
    check(#list == 1 and list[1].journal and list[1].location == "The Barrens", "dungeons come from the Dungeon Journal")
    local byId = {}
    for _, q in ipairs(list[1].quests) do byId[q.questId] = q end
    local fang = byId[1404]
    check(fang.state == "chain" and fang.nextStep.questId == 1402 and fang.nextStep.state == "available",
        "a quest behind a chain shows the chain's next step you can pick up")
    check(fang.chainDone == 1 and fang.chainTotal == 3, "with how far along the chain you are")
    check(byId[1405].state == "available" and byId[1405].pickup == "Nalpak, above the entrance",
        "the Journal's pickup spot is kept")
    check(byId[1406].state == "locked" and byId[1406].why == "level 21", "a quest above your level waits")
    ns.Providers, Rec.dungeonIndex = nil, nil
end

---------------------------------------------------------------------------------------------------
print("Attune chains step by step")
---------------------------------------------------------------------------------------------------
do
    local world = {quests = {
        [1501] = {name = "Warlord's Command", level = 55, req = 50, area = ZONE_A, starter = {P(0, 0)}},
    }}
    ns.Source = fakeSource(world)
    ns.Source.NpcName = function(id) return "NPC " .. id end
    local function step(id, type, target, after, done)
        return {id = id, type = type, target = target, after = after or {}, done = done or false, location = "Somewhere"}
    end
    ns.Providers = {AttuneProgress = function()
        return {
            {id = "125", name = "Scarlet Key", group = "KEYS", percent = 25, done = 1, total = 4, steps = {
                step("10", "Level", 25, {}, true), step("20", "Kill", 6487, {"10"}), step("30", "Item", 7146, {"20"}),
                step("40", "End", 0, {"30"})}},
            {id = "30", name = "Onyxia's Lair", group = "RAIDS", percent = 0, done = 0, total = 3, steps = {
                step("10", "Level", 55), step("20", "Pick Up", 1501, {"10"}), step("99", "End", 0, {"20"})}},
            {id = "7", name = "Old thing", group = "MISC", percent = 100, done = 2, total = 2, steps = {
                step("1", "Quest", 1, {}, true), step("2", "Quest", 2, {"1"}, true)}},
        }
    end}
    local list = Rec.AttuneOverview(37)
    local byName = {}
    for _, a in ipairs(list) do byName[a.name] = a end
    local key = byName["Scarlet Key"]
    check(key.status == "ready" and #key.next == 1 and key.next[1].type == "Kill" and key.next[1].name == "NPC 6487",
        "the next step after a reached level is the kill, by name")
    local ony = byName["Onyxia's Lair"]
    check(ony.status == "later" and ony.opensAt == 55 and ony.waiting[1].name == "Reach level 55",
        "a chain gated by level waits, and says at which level")
    check(byName["Old thing"].status == "done", "a finished chain is done")
    check(#Rec.AttuneOverview(55) == 3 and byName["Onyxia's Lair"] ~= nil, "still listed at any level")
    local at55 = Rec.AttuneOverview(55)
    for _, a in ipairs(at55) do byName[a.name] = a end
    check(byName["Onyxia's Lair"].status == "ready" and byName["Onyxia's Lair"].next[1].state == "pickup",
        "at 55 the level step counts as done and the quest is next to pick up")
    ns.Providers = nil
end

---------------------------------------------------------------------------------------------------
print("Dungeon quests in your log")
---------------------------------------------------------------------------------------------------
do
    -- Ancient Gurubashi Idol: level 40 at 37, objective inside The Drowned City (no routable spot).
    local world = {player = P(0, 0), quests = {[1601] = {name = "Ancient Gurubashi Idol", finisher = {P(5000, 0)}, dungeon = true}}}
    world.log = {{questId = 1601, name = "Ancient Gurubashi Idol", level = 40, complete = 0, objectives = {
        {index = 1, text = "Ancient Gurubashi Idol", done = false, points = {},
         need = {kind = "item", itemId = 1, name = "Ancient Gurubashi Idol", drops = {}, objects = 0, vendors = {}, containers = 0}}}}}
    ns.Source = fakeSource(world)
    local tasks, info = Rec.BuildTasks(world.log, world.player, 37, settings())
    check(byId(tasks)["1601:turnin"] == nil, "no flying off to hand in a dungeon quest you haven't done")
    check(info.notNow[1] and info.notNow[1].quest.questId == 1601, "it waits under Not now")
end

do
    -- Objective spawns inside a dungeon map to its entrance: that's the dungeon run, not a stop.
    local entrance = P(300, 0); entrance.dungeon = 717
    local world = {player = P(0, 0), quests = {[1602] = {name = "In the Stockade", finisher = {P(100, 0)}}}}
    world.log = {{questId = 1602, name = "In the Stockade", level = 37, complete = 0, objectives = {
        {index = 1, text = "Targorr slain", done = false, points = {entrance}, need = {kind = "event"}}}}}
    ns.Source = fakeSource(world)
    local tasks, info = Rec.BuildTasks(world.log, world.player, 37, settings())
    local t = byId(tasks)
    check(t["1602:obj1"] == nil and t["1602:turnin"] == nil, "objectives inside a dungeon aren't routed, nor the hand-in")
    check(info.notNow[1] and info.notNow[1].status == "dungeon", "it waits for the dungeon run")
    check(info.notNow[1].reasons[1] == "done in Zone 717: Targorr slain", "and names the dungeon, not only the objective")
end

---------------------------------------------------------------------------------------------------
print("Pick up for later, and abandon what's outlevelled")
---------------------------------------------------------------------------------------------------
do
    local function mob(lvl) return {name = "Mob", minLevel = lvl, maxLevel = lvl, elite = false} end
    local function kill(lvl) return {{kind = "kill", mobs = {mob(lvl)}}} end
    local world = {
        player = P(0, 0), currentArea = ZONE_A, trivialBelow = 30,
        quests = {
            -- Giver at your stop; its mobs are level 41: too hard at 37, fine at 39.
            [1701] = {name = "Later on", level = 39, req = 35, area = ZONE_A, starter = {P(510, 0)},
                      finisher = {P(510, 0)}, objectives = {}, needs = kill(41), xp = 3000},
            -- Same, but its giver is 2,000 yd from the route.
            [1702] = {name = "Too far to grab", level = 39, req = 35, area = ZONE_A, starter = {P(2500, 0)},
                      finisher = {P(2500, 0)}, objectives = {}, needs = kill(41)},
            -- Mobs level 46: not within a few levels.
            [1703] = {name = "Way later", level = 39, req = 35, area = ZONE_A, starter = {P(510, 0)},
                      finisher = {P(510, 0)}, objectives = {}, needs = kill(46)},
            -- Can't even accept it yet.
            [1704] = {name = "Not offered", level = 42, req = 40, area = ZONE_A, starter = {P(510, 0)},
                      finisher = {P(510, 0)}, objectives = {}, needs = kill(41)},
        },
    }
    ns.Source = fakeSource(world)
    Rec.zoneIndex = nil
    runCoroutine(Rec.BuildZoneIndexAsync)
    local plan = {player = world.player, level = 37, stops = {{loc = P(500, 0)}}, log = {}}
    local out = Rec.Suggest(plan, settings({maxSuggestions = 6}))
    local byQuest = {}
    for _, s in ipairs(out) do byQuest[s.questId] = s end
    check(byQuest[1701] and byQuest[1701].later and byQuest[1701].readyAt == 39,
        "a quest on your route you can do at 39 is picked up for later")
    check(not byQuest[1702], "not if its giver is off your route")
    check(not byQuest[1703] and not byQuest[1704], "not if it's many levels off, or not offered to you yet")
    plan.log = {}
    for i = 1, 18 do plan.log[i] = {questId = 9000 + i} end
    out = Rec.Suggest(plan, settings())
    local any = false
    for _, s in ipairs(out) do if s.later then any = true end end
    check(not any, "no pickups for later when your quest log is nearly full")
    local tasks = Rec.BuildTasks({}, world.player, 37, settings(), {byQuest[1701]})
    local t = byId(tasks)
    check(t["1701:pickup"] and not t["1701:turnin"], "a for-later quest is only picked up")

    -- Abandon: a grey quest nothing needs; keep a grey attunement step.
    world.quests[1801] = {name = "Old errand", finisher = {P(0, 0)}}
    world.quests[1802] = {name = "Old attunement step", finisher = {P(0, 0)}}
    local log = {logEntry(1801, "Old errand", 0), logEntry(1802, "Old attunement step", 0)}
    log[1].level, log[2].level = 25, 25
    Rec.protectedQuests = {[1802] = true}
    local _, info = Rec.BuildTasks(log, world.player, 37, settings())
    check(#info.abandon == 1 and info.abandon[1].questId == 1801, "an outlevelled quest nothing needs: abandon it")
    Rec.protectedQuests = nil
end

---------------------------------------------------------------------------------------------------
print("Quests right on the way are always suggested; /qlr why explains")
---------------------------------------------------------------------------------------------------
do
    local quests = {}
    -- Three rich quests a short way off the route fill the two suggestion slots...
    for i = 1, 3 do
        quests[1900 + i] = {name = "Rich " .. i, level = 37, req = 30, area = ZONE_A, starter = {P(500, 300)},
            finisher = {P(500, 300)}, objectives = {{points = {P(500, 350)}}}, xp = 9000}
    end
    -- ...and a modest one picked up where you stand, done next to stop 1, beats nothing on XP.
    quests[1910] = {name = "Hand of Something", level = 38, req = 32, area = ZONE_A, starter = {P(0, 0)},
        finisher = {P(0, 0)}, objectives = {{points = {P(1000, 20)}}}, xp = 2850}
    quests[1911] = {name = "Too high", level = 45, req = 40, area = ZONE_A, starter = {P(0, 0)}, finisher = {P(0, 0)}}
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = quests}
    ns.Source = fakeSource(world)
    Rec.zoneIndex = nil
    runCoroutine(Rec.BuildZoneIndexAsync)
    local plan = {player = world.player, level = 37, stops = {{loc = P(1000, 0)}}, log = {}}
    local s = settings({maxSuggestions = 2, onTheWay = 150})
    local out = Rec.Suggest(plan, s)
    local got = {}
    for _, x in ipairs(out) do got[x.questId] = x end
    check(got[1910] and got[1910].onTheWay, "a quest picked up where you are and done at a stop is suggested")
    local rich = (got[1901] and 1 or 0) + (got[1902] and 1 or 0) + (got[1903] and 1 or 0)
    check(rich == 2, "and it doesn't take one of the limited suggestion slots")
    local text = table.concat(Rec.Explain(1911, plan, s), "\n")
    check(text:find("can't take it until level 40", 1, true), "/qlr why: a quest you're too low for says so")
    text = table.concat(Rec.Explain(1903, plan, s), "\n")
    local cutOne = not got[1903] and 1903 or (not got[1902] and 1902 or 1901)
    text = table.concat(Rec.Explain(cutOne, plan, s), "\n")
    check(text:find("suggestion slots", 1, true), "/qlr why: a quest left out for better ones says so")
    text = table.concat(Rec.Explain(1910, plan, s), "\n")
    check(text:find("suggested in the current plan", 1, true) and text:find("right on the way", 1, true),
        "/qlr why: a suggested quest says it is")
    check(#Rec.FindQuests("hand of", plan) == 1 and Rec.FindQuests("hand of", plan)[1] == 1910, "quests are found by part of their name")
end

print("The quest log's size comes from the game")
do
    local quests = {[1950] = {name = "Close by", level = 37, req = 30, area = ZONE_A, starter = {P(0, 0)},
        finisher = {P(0, 0)}, objectives = {}, xp = 2000}}
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = quests}
    ns.Source = fakeSource(world)
    Rec.zoneIndex = nil
    runCoroutine(Rec.BuildZoneIndexAsync)
    local log = {}
    for i = 1, 25 do log[i] = {questId = 8000 + i} end
    local plan = {player = world.player, level = 37, stops = {{loc = P(100, 0)}}, log = log}
    ns.Source.QuestLogMax = function() return 35 end
    local out = Rec.Suggest(plan, settings({questLogSize = 20}))
    check(#out == 1 and plan.questLogMax == 35, "a log of 25 with room for 35: still suggesting (the setting's 20 is ignored)")
    ns.Source.QuestLogMax = function() return 25 end
    out = Rec.Suggest(plan, settings())
    check(#out == 0 and plan.questLogRoom == 0, "a full log: nothing new suggested")
    local text = table.concat(Rec.Explain(1950, plan, settings()), "\n")
    check(text:find("quest log is full (25 of 25)", 1, true), "/qlr why says the log is full")
    ns.Source.QuestLogMax = function() return 20 end
    out = Rec.Suggest(plan, settings())
    check(#out == 1 and plan.questLogMax == nil, "more quests than the game's stated limit: the limit is wrong, so don't hold back")
end

print("Suggestions fill the free quest log; a second pass adds what's on the way of the new stops")
do
    local quests = {}
    for i = 1, 9 do
        quests[2000 + i] = {name = "Worth it " .. i, level = 37, req = 30, area = ZONE_A, starter = {P(400 + i * 10, 300)},
            finisher = {P(400 + i * 10, 300)}, objectives = {{points = {P(400, 350)}}}, xp = 3000 - i}
    end
    -- Given out and done next to where "Worth it 1" sends you, far from the route of your own quests.
    quests[2050] = {name = "Next door", level = 37, req = 30, area = ZONE_A, starter = {P(420, 330)},
        finisher = {P(420, 330)}, objectives = {{points = {P(430, 340)}}}, xp = 1000}
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = quests}
    ns.Source = fakeSource(world)
    ns.Source.QuestLogMax = function() return 20 end
    Rec.zoneIndex = nil
    runCoroutine(Rec.BuildZoneIndexAsync)
    local log = {}
    for i = 1, 10 do log[i] = {questId = 8100 + i} end
    local plan = {player = world.player, level = 37, stops = {{loc = P(0, 0)}}, log = log}
    local s = settings({maxSuggestions = 6, maxDetour = 2000})
    local out = Rec.Suggest(plan, s)
    -- Room for 10, keep 2 spare: 8, not maxSuggestions' 6. "Next door" is 500+ yd away, so it's ranked
    -- with the rest and cut.
    check(#out == 8, "with room for 10 quests (2 kept spare), 8 suggestions, not a fixed 6 (got " .. #out .. ")")
    -- Quests in the log that are already complete are handed in on the way: their slots count as room.
    local doneLog = {}
    for i = 1, 10 do doneLog[i] = {questId = 8100 + i, complete = i <= 4 and 1 or 0} end
    local withDone = Rec.Suggest({player = world.player, level = 37, stops = {{loc = P(0, 0)}}, log = doneLog}, s)
    check(#withDone == 10, "4 complete quests to hand in free their slots: all 10 suggested (got " .. #withDone .. ")")
    local cut
    for _, x in ipairs(Rec.lastSuggestions) do if x.questId == 2050 then cut = x.cut end end
    -- After weaving in, the route has a stop at the "Worth it" givers.
    local woven = {player = world.player, level = 37, stops = {{loc = P(0, 0)}, {loc = P(410, 300)}}, log = log,
        questLogRoom = 12}
    local more = Rec.SuggestMore(woven, s, {out[1], out[2]})
    local found
    for _, m in ipairs(more) do if m.questId == 2050 then found = m end end
    check(found and found.onTheWay and more[1].onTheWay, "the second pass weighs the rest against the new route, on-the-way first")

    -- The log at its fullest along the route: pickups add, hand-ins take away.
    local function step(kind) return {task = {kind = kind}} end
    local route = {log = {1, 2, 3}, stops = {
        {steps = {step("pickup"), step("pickup")}},      -- 5
        {steps = {step("turnin"), step("pickup")}},      -- 5
        {steps = {step("pickup"), step("turnin"), step("turnin")}}, -- 6, then 4
    }}
    check(Rec.LogPeak(route) == 6, "the log's fullest point along the route counts pickups before hand-ins")
    -- The dungeon's quests are picked up at the end, after three hand-ins have freed room.
    local dungeonRun = {log = {1, 2, 3, 4}, stops = {
        {steps = {step("turnin"), step("turnin"), step("turnin")}},
        {steps = {step("pickup"), step("pickup"), step("dungeon")}},
    }}
    check(Rec.LogPeak(dungeonRun) == 4, "quests picked up at the dungeon count only once you get there")
    dungeonRun.elsewhere = {{steps = {step("pickup"), step("pickup"), step("pickup"), step("pickup")}}}
    check(Rec.LogPeak(dungeonRun) == 7, "pickups on another continent come at the very end")
    local list = {{score = 5}, {score = 1, attunement = "MC"}, {score = 2}, {score = 9}}
    Rec.DropWorst(list, 2)
    check(#list == 2 and list[1].attunement and list[2].score == 9, "too full: the least worthwhile suggestions go, never attunement steps")
end

print("An item that is another quest's reward: do that quest first")
do
    local fishNeed = {kind = "item", itemId = 13546, name = "Bloodbelly Fish", drops = {}, objects = 0, vendors = {},
        containers = 0, rewardOf = {2102}}
    local shellNeed = {kind = "item", itemId = 13545, name = "Shellfish", drops = {}, objects = 1, vendors = {},
        containers = 0, rewardOf = {}}
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {
        [2101] = {name = "Catch of the Day", level = 37, req = 32, area = ZONE_A, starter = {P(800, 0)},
            finisher = {P(800, 0)}, units = 2, needs = {fishNeed},
            objectives = {{text = "Bloodbelly Fish", points = {P(100, 0)}, need = fishNeed}}},
        [2102] = {name = "Fish in a Bucket", level = 25, req = 25, area = ZONE_A, starter = {P(100, 0)},
            finisher = {P(100, 0)}, units = 5, repeatable = true, needs = {shellNeed},
            objectives = {{text = "Shellfish", points = {P(120, 30)}, need = shellNeed}}},
    }}
    ns.Source = fakeSource(world)
    local s = settings()
    check(Rec.CanComplete(2101, 37, s), "a quest needing another quest's reward can be done, through that quest")
    local tasks = Rec.BuildTasks({}, world.player, 37, s, {{questId = 2101}})
    local t = byId(tasks)
    check(t["src2102:pickup"] and t["src2102:obj1"] and t["src2102:turnin"], "the source quest is picked up, done and handed in")
    check(t["src2102:obj1"] and t["src2102:obj1"].remaining == 10, "two fish from a repeatable five-shellfish quest: ten shellfish")
    local waits = false
    for _, a in ipairs(t["2101:turnin"] and t["2101:turnin"].after or {}) do if a == "src2102:turnin" then waits = true end end
    check(waits, "the quest that needs the fish waits for the source quest's hand-in")
    check(t["src2102:turnin"].times == 2 and t["src2102:turnin"].source:find("Bloodbelly Fish", 1, true),
        "the steps say what they're for and how many times")
    check(not t["src2102:pickup"].after and t["src2102:turnin"].source:find("keep the Bloodbelly Fish for Catch of the Day", 1, true),
        "the source quest can be done before you have the quest that needs it: keep the fish for it")
    local route = ns.Planner.Plan(world.player, Rec.BuildTasks({}, world.player, 37, s, {{questId = 2101}}))
    check(route[1].task.id == "src2102:pickup", "passing by first, it's done first (" .. route[1].task.id .. ")")
    -- Already caught both fish (Fish in a Bucket done twice): Catch of the Day is just pick up and hand in.
    ns.Source.BagCount = function(itemId) return itemId == 13546 and 2 or 0 end
    t = byId(Rec.BuildTasks({}, world.player, 37, s, {{questId = 2101}}))
    check(not t["src2102:pickup"] and not t["src2102:turnin"] and t["2101:pickup"] and t["2101:turnin"],
        "with the fish in your bags, no more Fish in a Bucket")
    ns.Source.BagCount = function(itemId) return itemId == 13546 and 1 or 0 end
    t = byId(Rec.BuildTasks({}, world.player, 37, s, {{questId = 2101}}))
    check(t["src2102:turnin"] and not t["src2102:turnin"].times and t["src2102:obj1"].remaining == 5,
        "one fish in your bags: one more run")
    ns.Source.BagCount = nil
    -- Fish in a Bucket can't be accepted: bring the shellfish and hand it in. No pickup, no log slot.
    ns.Source.IsTurnInOnly = function(id) return id == 2102 end
    local tasksT = Rec.BuildTasks({}, world.player, 37, s, {{questId = 2101}})
    t = byId(tasksT)
    check(not t["src2102:pickup"] and t["src2102:obj1"] and not t["src2102:obj1"].after and t["src2102:turnin"].turnInOnly,
        "a turn-in-only quest: collect, then hand in, nothing to accept")
    local routeT = ns.Planner.Plan(world.player, tasksT)
    local peakPlan = {log = {}, stops = ns.Planner.GroupIntoStops(routeT, 90)}
    check(Rec.LogPeak(peakPlan) == 1, "it never takes a quest log slot (only Catch of the Day does)")
    ns.Source.IsTurnInOnly = nil
    -- The same with Catch of the Day already in your log, one fish still to get.
    world.quests[2101].inLog = true
    local log = {logEntry(2101, "Catch of the Day", 0, {{index = 1, text = "Bloodbelly Fish", done = false,
        need = fishNeed, remaining = 1, points = {P(100, 0)}}})}
    log[1].level = 37
    t = byId(Rec.BuildTasks(log, world.player, 37, s))
    check(t["src2102:turnin"] and not t["src2102:turnin"].times and t["src2102:obj1"].remaining == 5
        and not t["2101:obj1"], "in your log: one more fish is one more run of the source quest, not a farm")
end

print("Objective counts for quests not in your log come from Attune when it knows them")
do
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {
        [2201] = {name = "Essence of the Exile", level = 30, req = 30, units = 3, objectives = {}},
    }}
    ns.Source = fakeSource(world)
    local saved = ns.Providers
    ns.Providers = setmetatable({ItemCount = function(itemId) return itemId == 4480 and 8 or nil end}, {__index = saved})
    local charm = {need = {kind = "item", itemId = 4480}}
    local other = {need = {kind = "item", itemId = 1}}
    check(Rec.ObjectiveCount(2201, charm, 3) == 8, "8 Thundering Charms, from Attune's chain")
    check(Rec.ObjectiveCount(2201, other, 3) == 1, "unknown to Attune: the quest text's numbers shared out")
    ns.Providers = saved
end

print("Hand-ins ordered for XP when the route levels you up")
do
    local base = {[2401] = {32, 1000}, [2402] = {37, 2000}}
    local world = {player = P(0, 0), quests = {[2401] = {name = "Low"}, [2402] = {name = "High"}}}
    ns.Source = fakeSource(world)
    ns.Source.QuestXPAt = function(id, level)
        local q, b = base[id][1], base[id][2]
        return b * math.max(5, math.min(10, 2 * (q - level) + 20)) / 10
    end
    Rec.ClearCaches()
    local function turnin(id, x) return {task = {id = id .. ":turnin", kind = "turnin", questId = id}, loc = P(x, 0)} end
    local me = {level = 37, xp = 9000, xpMax = 10000}
    local route = {turnin(2402, 100), turnin(2401, 105)}
    local dist = function(a, b) return ns.Geo.Straight(a, b) end
    local xp1 = Rec.RouteXP(P(0, 0), route, me, 20, dist)
    check(xp1 == 2000 + 800, "the low quest handed in after the level-up pays 80%")
    route[3] = {task = {id = "x", kind = "pickup"}, loc = P(200, 0)}
    local _, moved = Rec.PolishForXP(P(0, 0), route, me, 20, 0.075)
    check(moved and route[1].task.questId == 2401, "handed in first instead: a little more walking, more XP an hour")
    check(Rec.RouteXP(P(0, 0), route, me, 20, dist) == 3000, "the full 1,000 for the low quest")
    -- Too far out of the way: keep the shortest.
    local far = {turnin(2402, 100), turnin(2401, 300), {task = {id = "y", kind = "pickup"}, loc = P(301, 0)}}
    local _, moved2 = Rec.PolishForXP(P(0, 0), far, me, 20, 0.075)
    check(not moved2, "not when it costs much more travel")
    -- The low quest's hand-in is on the other continent: never pulled into the middle of this one.
    local split = {turnin(2402, 100), {task = {id = "z", kind = "pickup"}, loc = P(200, 0)},
        {task = {id = "2401:turnin", kind = "turnin", questId = 2401}, loc = P(100, 0, nil, 1)}}
    local _, moved3 = Rec.PolishForXP(P(0, 0), split, me, 20, 0.075)
    check(not moved3 and split[3].task.questId == 2401, "a hand-in on another continent stays at the end")
    local est = Rec.EstimateXP({stops = {{travel = 100, steps = {route[1]}}, {travel = 5, steps = {route[2]}}}}, me)
    check(est.levelUps[1] and est.levelUps[1].level == 38 and est.levelUps[1].stop == 1, "the estimate says where you level up")
end

print("New flight paths near the route are learned on the way")
do
    local function step(id, x) return {task = {id = id, kind = "pickup"}, loc = P(x, 0)} end
    local plan = {player = P(0, 0), route = {step("a", 500), step("b", 1000)}}
    local added = Rec.AddFlightPaths(plan, settings({stopRadius = 90}), {
        {id = 1, name = "Near", loc = P(700, 100)},
        {id = 2, name = "Far", loc = P(700, 2000)},
    })
    check(added == 1 and plan.route[2].task.id == "fp:1" and plan.route[2].task.kind == "flightpath",
        "the near flight master goes between the stops it sits between; the far one is skipped")
    check(#plan.stops == 3, "and the stops are regrouped")
    -- Standing next to one (Gorrik at Kargath): learned now, not when the route comes back to that spot.
    plan = {player = P(0, 0), route = {step("a", 500), step("b", 10), step("c", 800), step("d", 15)}}
    plan.route[4].loc = P(15, 15)
    Rec.AddFlightPaths(plan, settings({stopRadius = 90}), {{id = 3, name = "Gorrik", loc = P(15, 15)}})
    check(plan.route[1].task.id == "fp:3", "the flight path you're standing at comes first (" .. plan.route[1].task.id .. ")")

    -- A quest giver beside a flight master you don't know (Valormok, in Azshara): the stop is about the
    -- quest, so the flight path goes after it and the stop isn't shown as "learn the flight path".
    plan = {player = P(0, 0), route = {step("pick", 3000), step("far", 6000)}}
    plan.route[1].loc = P(3000, 2)
    Rec.AddFlightPaths(plan, settings({stopRadius = 90, flightPathDetour = 900}),
        {{id = 4, name = "Kroum", loc = P(3000, 0), node = "Valormok"}})
    check(plan.route[1].task.id == "pick" and plan.route[2].task.id == "fp:4",
        "the pickup comes first at the stop, then the flight path (" .. plan.route[1].task.id .. ")")
    check(#plan.stops == 2 and plan.stops[1].steps[1].task.id == "pick", "and they share one stop, headed by the pickup")

    -- Once the route has you learn it, the trip back there flies to it (Thunder Bluff back to Azshara).
    Geo.SetFlightNetwork({{x = 0, y = 0, inst = 0, name = "Home"}})
    plan = {player = P(0, 0), route = {step("pick", 6000), step("home", 50), step("back", 6050)}}
    Rec.AddFlightPaths(plan, settings({stopRadius = 90, flightPathDetour = 900}),
        {{id = 5, name = "Kroum", loc = P(6000, 0), node = "Valormok"}})
    local back = plan.route[#plan.route]
    check(back.task.id == "back" and back.flight and back.flight.to.name == "Valormok" and back.flight.to.learned,
        "the leg back flies to the flight path learned earlier on the route")
    check(back.travel < 3000, "and costs a flight, not the long walk (" .. math.floor(back.travel) .. " yd)")
    check(#Geo.FlightNodes(0) == 1, "the flight paths you really know are left as they were")
    Geo.SetFlightNetwork({})
end

print("No walking through a zone far above your level (Redridge to Badlands by Burning Steppes, at 40)")
do
    -- Zone A (x < 800), zone C (800 to 1200, mobs level 53), zone B (x > 1200).
    local mobs = {}
    for i = 1, 5 do mobs[i] = {id = 900 + i, maxLevel = 53} end
    ns.Source = fakeSource({quests = {[901] = {name = "Steppes quest", level = 53, area = ZONE_C,
        needs = {{kind = "kill", mobs = mobs}}}}})
    ns.Source.AreaAt = function(p) return p.x < 800 and ZONE_A or p.x <= 1200 and ZONE_C or ZONE_B end
    Rec.zoneIndex = {[ZONE_C] = {901}}
    Rec.ClearZoneLevels()
    check(Rec.ZoneTooHigh(ZONE_C, 40) == 53 and not Rec.ZoneTooHigh(ZONE_C, 50), "Zone C is too dangerous at 40, not at 50")
    local area, zl = Rec.WalkDanger(P(0, 0), P(2000, 0, ZONE_B), 40)
    check(area == ZONE_C and zl == 53, "the straight walk from zone A to zone B goes through zone C")
    check(not Rec.WalkDanger(P(0, 0), P(700, 0), 40), "a walk inside zone A is safe")
    check(not Rec.WalkDanger(P(0, 0), P(1000, 0, ZONE_C), 40), "a walk that ends in zone C is the quest's own business")

    -- A flight master in zone C, or past it, is not a flight path to learn on the way.
    local function step(id, x, areaId) return {task = {id = id, kind = "pickup"}, loc = P(x, 0, areaId)} end
    local plan = {player = P(0, 0), level = 40, route = {step("a", 700), step("b", 1300, ZONE_B)}}
    local added = Rec.AddFlightPaths(plan, settings({stopRadius = 90}), {
        {id = 1, name = "Flame Crest", loc = P(1000, 100, ZONE_C)},
    })
    check(added == 0, "no walking to a flight master in a zone far above your level")
    plan = {player = P(0, 0), level = 40, route = {step("a", 100)}}
    added = Rec.AddFlightPaths(plan, settings({stopRadius = 90, flightPathDetour = 5000}), {
        {id = 2, name = "Kargath", loc = P(1300, 0, ZONE_B)},
    })
    check(added == 0, "nor to one whose walk runs through such a zone")
    plan = {player = P(0, 0), level = 50, route = {step("a", 700), step("b", 1300, ZONE_B)}}
    check(Rec.AddFlightPaths(plan, settings({stopRadius = 90}), {{id = 1, name = "Flame Crest", loc = P(1000, 100, ZONE_C)}}) == 1,
        "at level 50 it's fine")

    -- A walk through zone C flies around it when flight paths you know can.
    local function walkPlan()
        local p = {player = P(0, 0), level = 40, route = {step("b", 2000, ZONE_B)}}
        p.route[1].travel = 2000
        return p
    end
    Geo.SetFlightNetwork({{x = 0, y = 900, inst = 0, name = "Home"}, {x = 2000, y = 900, inst = 0, name = "There"}})
    plan = walkPlan()
    check(Rec.AvoidDangerousWalks(plan, settings({stopRadius = 90})) == 1 and plan.stops[1].flight
        and plan.stops[1].flight.from.name == "Home" and plan.stops[1].flight.to.name == "There" and not plan.stops[1].danger,
        "flies Home to There instead of walking through zone C")
    check(plan.stops[1].travel > 2000, "and the longer travel is counted")
    -- No flight path around it: the stop says so.
    Geo.SetFlightNetwork({})
    plan = walkPlan()
    Rec.AvoidDangerousWalks(plan, settings({stopRadius = 90}))
    check(plan.stops[1].danger and plan.stops[1].danger.areaId == ZONE_C and plan.stops[1].danger.level == 53
        and not plan.stops[1].flight, "no flight path around it: the stop warns about zone C")
    plan = walkPlan()
    plan.level = 50
    check(Rec.AvoidDangerousWalks(plan, settings({stopRadius = 90})) == 0, "at level 50 the walk is fine")
    Rec.zoneIndex = nil
    Rec.ClearZoneLevels()
end

print("Dead: the run back to your corpse comes first, except quests done as a ghost")
do
    local Planner = ns.Planner
    Geo.SetFlightNetwork({})
    local function turnin(id, x, questId) return {id = id, kind = "turnin", questId = questId, candidates = {P(x, 0)}} end
    local corpse = P(1000, 0)
    local function plan()
        local p = {player = corpse, route = Planner.Plan(corpse, {turnin("near", 1050, 5), turnin("far", 2000, 6),
            turnin("spirit", 10, 7)}), log = {}}
        Rec.GroupStops(p, settings({stopRadius = 90}))
        return p
    end
    local p = plan()
    check(Rec.AddCorpseRun(p, settings({stopRadius = 90}), {state = "ghost", corpse = corpse, here = P(0, 0)}), "added")
    local ids = {}
    for _, step in ipairs(p.route) do ids[#ids + 1] = step.task.id end
    check(ids[1] == "corpse", "the corpse first (" .. table.concat(ids, ",") .. ")")
    check(p.stops[1].steps[1].task.id == "corpse" and #p.stops[1].steps == 1 and p.stops[1].travel == 1000,
        "a stop of its own, a straight walk from where the ghost is, even with a hand-in 50 yd away")
    Rec.GHOST_QUESTS[7] = true
    p = plan()
    Rec.AddCorpseRun(p, settings({stopRadius = 90}), {state = "ghost", corpse = corpse, here = P(0, 0)})
    check(p.route[1].task.id == "spirit" and p.route[2].task.id == "corpse" and p.route[1].travel == 10
        and p.route[2].travel == 990, "a quest done as a ghost keeps its place before the corpse")
    Rec.GHOST_QUESTS[7] = nil
    p = plan()
    check(not Rec.AddCorpseRun(p, settings({stopRadius = 90}), {state = "ghost", here = P(0, 0)}) and p.death,
        "the corpse's place unknown: no stop, but the plan knows you're dead")
end

print("The hearthstone: taken when it saves real travel or empties the quest log sooner")
do
    local Planner = ns.Planner
    local function turnin(id, x) return {id = id, kind = "turnin", candidates = {P(x, 0)}} end
    local function planner(base, log)
        return function()
            local tasks = {}
            for i, t in ipairs(base) do tasks[i] = t end
            if Rec.hearth then tasks[#tasks + 1] = Rec.HearthTask(Rec.hearth) end
            local plan = {player = P(0, 0), route = Planner.Plan(P(0, 0), tasks), log = log or {}}
            Rec.GroupStops(plan, settings({stopRadius = 90}))
            return plan
        end
    end
    Geo.SetFlightNetwork({})
    local home = {name = "Rog'mar", loc = P(5000, 0)}
    -- Finished quests to hand in next to the inn, far away; one more close by.
    local base = {turnin("near", 100), turnin("a", 5000), turnin("b", 5010)}
    local replan = planner(base)
    local plan = Rec.ChooseHearth(replan(), home, 20, replan)
    local kinds = {}
    for _, step in ipairs(plan.route) do kinds[#kinds + 1] = step.task.id end
    check(Rec.hearth == home and table.concat(kinds, ",") == "near,hearth,a,b",
        "the close hand-in, then hearth home for the rest (" .. table.concat(kinds, ",") .. ")")
    check(plan.route[2].travel == Geo.HEARTH_SECONDS * Geo.groundSpeed, "the trip home costs the cast, not the walk")
    -- Home is out of the way: no hearth.
    replan = planner({turnin("near", 100), turnin("c", 300)})
    Rec.hearth = nil -- each re-plan starts without it (computePlan)
    plan = Rec.ChooseHearth(replan(), home, 20, replan)
    check(Rec.hearth == nil and #plan.route == 2, "not when everything is close by")
    -- A little shorter isn't enough to spend an hour's cooldown on.
    replan = planner({turnin("x", 700)})
    Rec.hearth = nil
    plan = Rec.ChooseHearth(replan(), {name = "Inn", loc = P(720, 0)}, 20, replan)
    check(Rec.hearth == nil, "not for a few hundred yards")
    -- The log over its limit counts: hearthing home to hand in first frees room before the pickups.
    local log = {}
    for i = 1, 20 do log[i] = {questId = i} end
    local function pickup(id, x) return {id = id, kind = "pickup", candidates = {P(x, 0)}} end
    local full = {pickup("p1", 50), pickup("p2", 60), pickup("p3", 70), turnin("h1", 900), turnin("h2", 910), turnin("h3", 920)}
    local noHearth = planner(full, log)()
    check(Rec.LogOverflow(noHearth, 20) > 0, "picking up first, the log goes over its limit")
    Rec.hearth = nil

    -- Home on another continent (Stranglethorn to Camp Mojache): a cast, not a boat ride.
    local away = {x = 100, y = 100, inst = 1, hearth = true}
    local plan = {player = P(0, 0), route = {{loc = away, travel = 0, task = {id = "hearth", kind = "hearth", name = "Home"}}}}
    Rec.GroupStops(plan, settings({stopRadius = 90}))
    check(not plan.stops[1].crossing and plan.stops[1].overseas, "hearthing to another continent isn't timed as a crossing")
end

print("Rare drops are farmed along the way, near the mobs, and finished at the last visit")
do
    local need = {kind = "item", name = "Infused Burning Gem", drops = {{id = 1, maxLevel = 38}}, dropRates = {[1] = 15}}
    local info = Rec.FarmInfo(need, 15, 37, {P(2000, 60), P(2010, 70), P(2005, 50)})
    check(info and info.perItem > 6 and #info.camps == 1, "a 15% drop needed 15 times is farmed along the way")
    check(Rec.FarmInfo({kind = "item", drops = {{id = 1}}, dropRates = {[1] = 60}}, 15, 37, {P(0, 0), P(1, 1)}) == nil,
        "a common drop is not")
    check(Rec.FarmInfo(need, 2, 37, {P(0, 0), P(1, 1)}) == nil, "nor two of a rare one")
    local function run(camps)
        local gem = {id = "1435:obj1", kind = "objective", questId = 1435, remaining = 15, need = need,
            candidates = {P(500, 600)}, farm = {perItem = 6.7, camps = camps}}
        local plan = {player = P(0, 0), route = {
            {task = gem, loc = P(500, 600)},
            {task = {id = "1435:turnin", kind = "turnin", questId = 1435, after = {"1435:obj1"}, candidates = {P(1000, 0)}}, loc = P(1000, 0)},
            {task = {id = "y", kind = "objective", questId = 2}, loc = P(2000, 0)},
            {task = {id = "w", kind = "turnin", questId = 3}, loc = P(1000, 20)},
        }}
        local n = Rec.FarmAlong(plan, settings({stopRadius = 90}))
        local ids = {}
        for _, step in ipairs(plan.route) do ids[#ids + 1] = step.task.id .. (step.task.farmPart and ("=" .. step.task.remaining) or "") end
        return n, table.concat(ids, ", "), plan
    end
    local n, ids = run({P(2000, 60)})
    check(n == 1 and ids:find("^y, 1435:obj1:farm1=15, ") and ids:find("1435:turnin"),
        "no trip just for the gems: farmed at the stop near their mobs, handed in after (" .. ids .. ")")
    n, ids = run({P(2000, 60), P(1000, 40)})
    check(n == 1 and ids == "y, 1435:obj1:farm1=8, w, 1435:obj1:farm2=7, 1435:turnin",
        "two stops near their mobs: about half at each, the rest finished at the last (" .. ids .. ")")
    local _, _, plan = run({P(2000, 60), P(1000, 40)})
    local turnin = plan.route[#plan.route].task
    check(#turnin.after == 3, "the hand-in waits for every share")
    do
        local gem = {id = "1435:obj1", kind = "objective", questId = 1435, remaining = 15, need = need,
            candidates = {P(500, 600)}, farm = {perItem = 6.7, camps = {P(2000, 60), P(5000, 40)}}}
        local plan = {player = P(0, 0), route = {
            {task = gem, loc = P(500, 600)},
            {task = {id = "1435:turnin", kind = "turnin", questId = 1435, after = {"1435:obj1"}, candidates = {P(1000, 0)}}, loc = P(1000, 0)},
            {task = {id = "y", kind = "objective", questId = 2}, loc = P(2000, 0)},
            {task = {id = "w", kind = "turnin", questId = 3}, loc = P(1000, 20)},
            {task = {id = "v", kind = "objective", questId = 4}, loc = P(5000, 0)},
        }}
        Rec.FarmAlong(plan, settings({stopRadius = 90}))
        local got = {}
        for _, step in ipairs(plan.route) do got[#got + 1] = step.task.id .. (step.task.farmPart and ("=" .. step.task.remaining) or "") end
        got = table.concat(got, ", ")
        check(got:find("^y, 1435:obj1:farm1=15, ") and got:find("v$") and not got:find("farm2"),
            "a last visit far past the hand-in is left out: finished at the one before (" .. got .. ")")
    end
    n, ids = run({P(9000, 0)})
    check(n == 0 and ids:find("^1435:obj1, 1435:turnin"), "no stop near its mobs: farmed in one go as before (" .. ids .. ")")
end

print("Quests you skip stay out of the plan: for now, or for good")
do
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {
        [7001] = {name = "Escort", level = 10, finisher = {P(100, 0)}},
        [7002] = {name = "Disliked", level = 10, finisher = {P(200, 0)}},
    }}
    world.log = {logEntry(7001, "Escort", 1, {}), logEntry(7002, "Disliked", 1, {})}
    ns.Source = fakeSource(world)
    local saved = ns.settings
    ns.settings = {}
    Rec.Skip(7001, "Escort", false)
    Rec.Skip(7002, "Disliked", true)
    local tasks, info = Rec.BuildTasks(world.log, world.player, 10, settings({followUpDepth = 0}))
    local t = byId(tasks)
    check(t["7001:turnin"] == nil and t["7002:turnin"] == nil and #info.skipped == 2, "neither is planned; both are listed as skipped")
    check(Rec.SkipState(7001) == "skipped" and Rec.SkipState(7002) == "excluded", "one for now, one for good")
    check(Rec.IsCandidate(7002, 10, settings()) == false, "a quest you never want to see isn't suggested")
    local list = Rec.SkippedList()
    check(#list == 2 and list[1].state == "skipped" and list[2].state == "excluded", "the skipped list, for-now ones first")
    -- For now runs out.
    ns.settings.skipped[7001].untilTime = os.time() - 1
    check(Rec.SkipState(7001) == nil, "a skip for now runs out")
    tasks = Rec.BuildTasks(world.log, world.player, 10, settings({followUpDepth = 0}))
    check(byId(tasks)["7001:turnin"] ~= nil, "and the quest is planned again")
    check(Rec.ClearExcluded() == 1 and Rec.SkipState(7002) == nil, "clearing the never-show list brings it back")
    Rec.Skip(7002, "Disliked", true)
    Rec.Unskip(7002)
    check(Rec.SkipState(7002) == nil, "or bring back just the one")
    ns.settings = saved
end

print("Escorts are done straight after they're picked up")
do
    check(Rec.IsEscort({text = "Escort Gizelton Caravan past Mannoroc Coven", need = {kind = "event"}}),
        "an escort objective is recognised")
    check(not Rec.IsEscort({text = "Explore the Ruins", need = {kind = "event"}}), "exploring isn't an escort")
    check(Rec.IsEscort({text = "Help Jom-Jom reach Bolder'ok", need = {kind = "event"}}), "and so is helping someone reach a place")
    check(Rec.IsEscort({text = "Galen's Escape", need = {kind = "event"}}), "and an event named for an escape")
end

print("Kodo Roundup: each kodo is a round trip to Smeed")
do
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {
        [5561] = {name = "Kodo Roundup", level = 34, finisher = {P(300, 0)}},
    }}
    world.log = {logEntry(5561, "Kodo Roundup", 0, {{index = 1, text = "Kodos Tamed", done = false, progress = "1/5",
        remaining = 4, need = {kind = "event"}, points = {P(0, 0), P(5, 5), P(10, 0)}}})}
    ns.Source = fakeSource(world)
    local t = byId((Rec.BuildTasks(world.log, world.player, 37, settings({followUpDepth = 0}))))
    local obj, turnin = t["5561:obj1"], t["5561:turnin"]
    check(obj and obj.shuttle and obj.shuttle.yards > 250, "its work is round trips to the quest's NPC")
    check(turnin and turnin.follows == "5561:obj1", "and it's handed in straight after the last one")
    local _, _, secs = Rec.StepXP(obj, 37, 20)
    check(secs >= 4 * 2 * 250 / 7, "four kodos to go: four round trips of walking (" .. math.floor(secs) .. " s)")
end

print("A hand-in in a zone whose mobs are far above you waits until you're closer to their level")
do
    local HIGH = 16651
    local function pt(x, y, area) local p = P(x, y); p.areaId = area; return p end
    local mobs = {}
    for i = 1, 7 do mobs[i] = {id = 900 + i, name = "Pylon Protector", maxLevel = 39 + i} end -- 40..46, middle 43
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {
        [93644] = {name = "Tattered Journal", level = 45, finisher = {pt(500, 0, HIGH)}},
        [8001] = {name = "Up there", level = 42, needs = {{kind = "kill", mobs = mobs}}},
    }}
    world.log = {logEntry(93644, "Tattered Journal", 1, {})}
    ns.Source = fakeSource(world)
    local savedIndex = Rec.zoneIndex
    Rec.zoneIndex = {[HIGH] = {8001}}
    Rec.ClearZoneLevels()
    check(Rec.ZoneMobLevel(HIGH) == 43, "the zone's mobs are around level 43 (" .. tostring(Rec.ZoneMobLevel(HIGH)) .. ")")
    local tasks, info = Rec.BuildTasks(world.log, world.player, 37, settings({followUpDepth = 0}))
    local held
    for _, n in ipairs(info.notNow) do if n.quest.questId == 93644 then held = n end end
    check(byId(tasks)["93644:turnin"] == nil and held and held.reasons[1]:find("level 43"),
        "at 37 its hand-in waits, saying why (" .. tostring(held and held.reasons[1]) .. ")")
    tasks = Rec.BuildTasks(world.log, world.player, 40, settings({followUpDepth = 0}))
    check(byId(tasks)["93644:turnin"] ~= nil, "at 40 it's planned")
    -- A town (a flight master close by) is safe to fly to.
    ns.Source.FlightMasters = function() return {{id = 1, name = "Town", loc = pt(520, 0, HIGH)}} end
    tasks = Rec.BuildTasks(world.log, world.player, 37, settings({followUpDepth = 0}))
    check(byId(tasks)["93644:turnin"] ~= nil, "a hand-in by a flight master is fine at any level")
    Rec.zoneIndex = savedIndex
    Rec.ClearZoneLevels()
end

print("A route across continents is shown whole, in order")
do
    local function step(id, x, inst, travel) return {task = {id = id, kind = "turnin"}, loc = P(x, 0, nil, inst), travel = travel} end
    local plan = {player = P(0, 0, nil, 1), route = {step("a", 100, 1, 100), step("badlands", 500, 0, 50000), step("crown", 10, 1, 50000)}}
    Rec.GroupStops(plan, settings({stopRadius = 90}))
    check(#plan.stops == 3 and plan.stops[2].crossing and plan.stops[2].overseas and plan.stops[3].crossing
        and not plan.stops[3].overseas and plan.stops[3].steps[1].task.id == "crown",
        "the whole route in order: the Badlands trip, then the hand-in back here, each crossing marked")
    check(plan.travel == 100, "travel counts the land legs only")
end

print("Your class trainer, when there's something new to learn")
do
    check(Rec.NeedsTraining(38, nil), "an even level, never seen at the trainer: due")
    check(not Rec.NeedsTraining(37, nil), "an odd level: nothing new")
    check(not Rec.NeedsTraining(38, 38), "trained at this level: not due")
    check(Rec.NeedsTraining(40, 38) and Rec.NeedsTraining(39, 37), "two levels on: due again")
    local plan = {player = P(0, 0), route = {{task = {id = "a", kind = "turnin"}, loc = P(1000, 0)}}}
    check(Rec.AddTrainer(plan, settings({stopRadius = 90}), {{id = 3354, name = "Sorek", loc = P(500, 30)}})
        and plan.route[1].task.kind == "trainer" and plan.route[1].task.who == "Sorek", "a stop at the trainer on the way")
    local empty = {player = P(0, 0), route = {}}
    check(Rec.AddTrainer(empty, settings({stopRadius = 90}), {{id = 3354, name = "Sorek", loc = P(500, 30)}})
        and #empty.stops == 1, "with nothing else to do, the trainer is the route")
end

print("The dungeon to head for: your choice first; one you've cleared with nothing left, never")
do
    local rfk = {areaId = 491, name = "Razorfen Kraul", available = {{questId = 1}, {questId = 3}}, inLog = {}, chain = {}, minLevel = 29}
    local sm = {areaId = 796, name = "Scarlet Monastery", available = {}, inLog = {}, chain = {}, minLevel = 30, cleared = true}
    local wc = {areaId = 718, name = "Wailing Caverns", available = {}, inLog = {}, chain = {{questId = 2}}, minLevel = 17}
    check(Rec.ChooseDungeon({rfk, sm, wc}).name == "Razorfen Kraul", "the one with the most to do")
    check(Rec.ChooseDungeon({sm}) == nil, "cleared, nothing left: not chosen")
    check(Rec.ChooseDungeon({rfk, sm, wc}, 718).name == "Wailing Caverns", "the one you chose to run, when you chose one")
end

print("A dungeon run you chose comes first, however much else there is to do")
do
    local function P1(x) return P(x, 0, nil, 1) end
    local function P0(x) return P(x, 0, nil, 0) end
    local sug = {dungeon = "Razorfen Kraul"}
    local tasks = {
        {id = "ek1:turnin", kind = "turnin", questId = 1, candidates = {P0(100)}},
        {id = "ek2:turnin", kind = "turnin", questId = 2, candidates = {P0(300)}},
        {id = "rfkq:pickup", kind = "pickup", questId = 3, candidates = {P1(800)}, suggested = sug},
        {id = "dungeon:491", kind = "dungeon", candidates = {P1(2000)}, after = {"rfkq:pickup"}},
        {id = "desolace:turnin", kind = "turnin", questId = 4, candidates = {P1(5000)}, after = {"ek1:turnin"}},
    }
    local route = Rec.PlanRunFirst(P1(0), tasks)
    local ids = {}
    for i, st in ipairs(route) do ids[i] = st.task.id end
    local got = table.concat(ids, ", ")
    check(#route == 5 and ids[1] == "rfkq:pickup" and ids[2] == "dungeon:491",
        "its quest, then its entrance, then the rest (" .. got .. ")")
end

print("A dungeon quest given out inside the dungeon is picked up during the run, not before")
do
    local inside = P(500, 0); inside.dungeon = 796
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {
        [1051] = {name = "Vorrel's Revenge", level = 33, starter = {inside}, finisher = {P(600, 0)}},
    }}
    ns.Source = fakeSource(world)
    ns.Source.DungeonEntrances = function() return {P(500, 0)} end
    local tasks = Rec.BuildTasks({}, world.player, 38, settings({followUpDepth = 0}),
        {{questId = 1051, dungeon = "Scarlet Monastery: Graveyard"}}, {areaId = 796, name = "Scarlet Monastery: Graveyard"})
    local t = byId(tasks)
    check(t["1051:pickup"] == nil, "no stop to pick it up before the run")
    local run = t["dungeon:796"]
    check(run and run.inside and run.inside[1] == "Vorrel's Revenge" and #run.after == 0,
        "the run says it's picked up inside, and doesn't wait for it")
end

print("A dungeon you'll never run: it isn't chosen, and its quests are left out")
do
    local saved, savedSources, savedDungeons = ns.settings, Rec.DungeonSources, Rec.dungeons
    ns.settings = {}
    Rec.dungeons = {}
    Rec.DungeonSources = function()
        return {{name = "Gnomeregan", ids = {2841, 2904}, details = {[2904] = {chain = {{id = 2903}}}}}}
    end
    Rec.SkipDungeon("Gnomeregan", true)
    check(Rec.DungeonSkipped("Gnomeregan"), "the dungeon is skipped")
    local state, _, from = Rec.SkipState(2841)
    check(state == "excluded" and from == "Gnomeregan", "its quests are left out like quests you never want to see")
    check(Rec.SkipState(2903) == "excluded", "and so is the chain that leads to them")
    check(Rec.SkipState(1) == nil, "other quests aren't")
    local list = Rec.SkippedList()
    check(list[#list] and list[#list].dungeon == "Gnomeregan", "it's listed with the quests you skipped, to bring back")
    Rec.SkipDungeon("Gnomeregan", false)
    check(Rec.SkipState(2841) == nil, "bringing it back brings its quests back")
    ns.settings, Rec.DungeonSources, Rec.dungeons = saved, savedSources, savedDungeons
end

print("An item comes from the mob that drops just it, not the ones that drop everything rarely")
do
    local kobold, k2, k3 = {id = 2572, name = "Drywhisker Kobold"}, {id = 2573, name = "Drywhisker Surveyor"}, {id = 2574, name = "Drywhisker Digger"}
    local function charm(itemId, exile) return {kind = "item", itemId = itemId, drops = {kobold, k2, k3, exile}, dropRates = {}} end
    local thundering = charm(4480, {id = 2762, name = "Thundering Exile"})
    local burning = charm(4479, {id = 2760, name = "Burning Exile"})
    local cresting = charm(4481, {id = 2761, name = "Cresting Exile"})
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {
        [1714] = {name = "Essence of the Exile", needs = {thundering, burning, cresting}},
    }}
    ns.Source = fakeSource(world)
    local main = Rec.MainDrops(thundering, 1714)
    check(main and #main == 1 and main[1].name == "Thundering Exile", "Thundering Charm: from the Thundering Exile")
    -- One item, drop rates known: mobs far below the best rate are left out.
    local fish = {kind = "item", itemId = 1, drops = {{id = 1, name = "Murloc"}, {id = 2, name = "Crab"}}, dropRates = {[1] = 40, [2] = 3}}
    world.quests[2] = {name = "Fish", needs = {fish}}
    local m2, how, left = Rec.MainDrops(fish, 2)
    check(m2 and #m2 == 1 and m2[1].name == "Murloc" and how == "rates" and left[1].name == "Crab",
        "a 3% drop next to a 40% one isn't where to go, and the debug text can say why")
    -- Rates win over the "drops just this one" hint when they're known.
    local charmRated = {kind = "item", itemId = 9, drops = {{id = 2572, name = "Drywhisker Kobold"}, {id = 2762, name = "Thundering Exile"}},
        dropRates = {[2572] = 30, [2762] = 20}}
    world.quests[3] = {name = "Rated", needs = {charmRated, {kind = "item", itemId = 10, drops = {{id = 2572}}}}}
    local m3, how3 = Rec.MainDrops(charmRated, 3)
    check(m3 == nil and how3 == nil, "with rates for both, both stay (20% is within 30% of the best), whatever the hint says")
    -- A rate too low to bother with is hidden even when it's the only kind of mob nearby... unless none does better.
    local rare = {kind = "item", itemId = 11, drops = {{id = 1, name = "Kobold"}, {id = 2, name = "Exile"}}, dropRates = {[1] = 4, [2] = 9}}
    world.quests[4] = {name = "Rare", needs = {rare}}
    local m4 = Rec.MainDrops(rare, 4)
    check(m4 and #m4 == 1 and m4[1].name == "Exile", "a 4% drop is hidden next to a 9% one (under 5%)")
    local allLow = {kind = "item", itemId = 12, drops = {{id = 1, name = "A"}, {id = 2, name = "B"}}, dropRates = {[1] = 2, [2] = 2}}
    world.quests[5] = {name = "AllLow", needs = {allLow}}
    check(Rec.MainDrops(allLow, 5) == nil, "when every mob is that rare, they all stay: it has to come from somewhere")
end

print("A quest done for another's item reward also goes where the item really drops")
do
    local kobold, exile = {id = 2572, name = "Drywhisker Kobold"}, {id = 2762, name = "Thundering Exile"}
    local charm = {kind = "item", itemId = 4480, name = "Thundering Charm", drops = {kobold, exile}, dropRates = {[2572] = 1, [2762] = 39}}
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {}}
    ns.Source = fakeSource(world)
    local savedObj, savedNpc = ns.Source.ObjectivesFromDB, ns.Source.NpcPoints
    ns.Source.ObjectivesFromDB = function() return {{text = "Thundering Charm", need = charm,
        points = {P(100, 0), P(105, 0), P(110, 0), P(900, 0)}}} end
    ns.Source.NpcPoints = function(id) return id == 2762 and {P(900, 0), P(905, 0), P(910, 0)} or {P(100, 0), P(105, 0), P(110, 0)} end
    local o = ns.Source.ObjectivesFromDB(1714)[1]
    local pts = Rec.ObjectivePoints({}, o, 1714)
    check(#pts == 3 and pts[1].x == 900, "only the Exile's spawns: the 1% kobolds are hidden")
    ns.Source.ObjectivesFromDB, ns.Source.NpcPoints = savedObj, savedNpc
end

print("A quest you skip isn't planned as another quest's source either")
do
    local saved = ns.settings
    ns.settings = {}
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {[1714] = {name = "Essence of the Exile"}}}
    ns.Source = fakeSource(world)
    ns.Source.IsRepeatable = function() return true end
    local need = {kind = "item", itemId = 1, rewardOf = {1714}, drops = {}}
    local canDo = Rec.CanComplete
    Rec.CanComplete = function() return true end
    check(Rec.SourceQuest(need, 39, settings()) == 1714, "a quest whose reward is the item is a way to get it")
    Rec.Skip(1714, "Essence of the Exile", true)
    check(Rec.SourceQuest(need, 39, settings()) == nil, "not once you've chosen never to see it")
    need.name, need.drops, need.objects, need.vendors, need.containers = "Essence of the Exile", {}, 0, {}, 0
    local v = Rec.JudgeObjective(need, 39, settings())
    check(v.status == "unknown" and v.reason == "Essence of the Exile: it comes from Essence of the Exile [1714], "
        .. "which you hid (show it again to plan this)", "and the quest needing it says which quest you hid (" .. tostring(v.reason) .. ")")
    Rec.CanComplete = canDo
    ns.settings = saved
end

print("Quests that open up as you level along the route")
do
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {
        [3001] = {name = "Dark Storms", level = 12, finisher = {P(600, 0)}, objectives = {}},
        [3002] = {name = "Big hand-in", level = 8, xp = 3000, finisher = {P(100, 0)}},
    }}
    ns.Source = fakeSource(world)
    ns.Source.QuestXPAt = function(id) return world.quests[id].xp or 0 end
    Rec.zoneIndex = nil
    Rec.ClearCaches()
    local q = logEntry(3001, "Dark Storms", 0, {{index = 1, text = "Fizzle Darkstorm slain", done = false,
        need = {kind = "kill", mobs = {{name = "Fizzle Darkstorm", minLevel = 12, maxLevel = 12}}}, remaining = 1,
        points = {P(500, 0)}}})
    q.level = 12
    local plan = {player = P(0, 0), level = 8, info = {notNow = {{quest = q, status = "hard", reasons = {}}}},
        route = {{task = {id = "3002:turnin", kind = "turnin", questId = 3002}, loc = P(100, 0)},
                 {task = {id = "x", kind = "pickup"}, loc = P(1000, 0)}}}
    local me = {level = 8, xp = 0, xpMax = 1000}
    local levels = Rec.LevelsAlong(plan.player, plan.route, me, 20)
    check(levels[1] == 10, "a big hand-in takes you from 8 to 10 (" .. tostring(levels[1]) .. ")")
    local added = Rec.AddLevelUnlocked(plan, settings({stopRadius = 90}), me, 20)
    local ids = {}
    for _, step in ipairs(plan.route) do ids[#ids + 1] = step.task.id end
    check(added == 1 and ids[1] == "3002:turnin" and ids[2] == "3001:obj1" and ids[3] == "3001:turnin",
        "too high at 8, fine at 10: planned right after you get there (" .. table.concat(ids, ", ") .. ")")
    check(#plan.info.notNow == 0 and plan.route[2].task.unlockedAt == 10, "it leaves Not now and says from which level")
    -- Doable at 10, but too far from the route by then: it stays under Not now and says why.
    local q2 = logEntry(3001, "Dark Storms", 0, {{index = 1, text = "Fizzle Darkstorm slain", done = false,
        need = {kind = "kill", mobs = {{name = "Fizzle Darkstorm", minLevel = 12, maxLevel = 12}}}, remaining = 1,
        points = {P(500, 3000)}}})
    q2.level = 12
    local far = {player = P(0, 0), level = 8, info = {notNow = {{quest = q2, status = "hard", reasons = {}}}},
        route = {{task = {id = "3002:turnin", kind = "turnin", questId = 3002}, loc = P(100, 0)},
                 {task = {id = "x", kind = "pickup"}, loc = P(1000, 0)}}}
    check(Rec.AddLevelUnlocked(far, settings({stopRadius = 90}), me, 20) == 0 and #far.info.notNow == 1
        and far.info.notNow[1].reasons[1]:find("you'll be level 10 on this route", 1, true),
        "too far by the time you can do it: stays under Not now, saying so")
    -- A quest nearby you can only take from level 9: picked up once you're there.
    world.quests[3003] = {name = "Opens at 9", level = 10, req = 9, area = ZONE_A, starter = {P(150, 0)},
        finisher = {P(150, 0)}, objectives = {}, xp = 900}
    Rec.ClearCaches()
    Rec.zoneIndex = nil
    runCoroutine(Rec.BuildZoneIndexAsync)
    local plan2 = {player = P(0, 0, ZONE_A), level = 8, info = {notNow = {}},
        route = {{task = {id = "3002:turnin", kind = "turnin", questId = 3002}, loc = P(100, 0)},
                 {task = {id = "y", kind = "pickup"}, loc = P(1000, 0)}}}
    local added2 = Rec.AddLevelUnlocked(plan2, settings({stopRadius = 90}), me, 20)
    local got
    for i, step in ipairs(plan2.route) do if step.task.id == "3003:pickup" then got = i end end
    check(added2 == 1 and got and got > 1, "a nearby quest you can take from level 9 is picked up after you get there")
    Rec.zoneIndex = nil
end

print("A dungeon run whose quests open from quests in your log: those come first (Krol'dok Stronghold)")
do
    -- Carving a Path and Break Their Chains (in your log) open Bring Me His Head, which opens A Token of
    -- Vengeance and It Is Time, Brother..., which opens Eye of Mugg. The Journal lists no chain for them.
    local KROLDOK = 16842
    local world = {player = P(0, 0), currentArea = ZONE_A, quests = {
        [94745] = {name = "Carving a Path", level = 44, req = 38, area = ZONE_A, inLog = true,
            finisher = {P(300, 0)}, followUps = {94768}},
        [94748] = {name = "Break Their Chains", level = 44, req = 38, area = ZONE_A, inLog = true,
            finisher = {P(300, 0)}, followUps = {94768}},
        [94768] = {name = "Bring Me His Head", level = 46, req = 38, area = ZONE_A, notDoable = true,
            group = {94745, 94748}, starter = {P(300, 0)}, finisher = {P(300, 0)},
            objectives = {{text = "Overlord Kilgar's Head", points = {P(350, 50)}}}, followUps = {94975, 95278}},
        [95278] = {name = "It Is Time, Brother...", level = 45, req = 38, area = ZONE_A, notDoable = true,
            single = {94768}, starter = {P(300, 0)}, finisher = {P(2500, 0)}},
        [94968] = {name = "Eye of Mugg", level = 45, req = 40, area = KROLDOK, notDoable = true, dungeon = true,
            single = {95278}, starter = {P(2500, 0)}, finisher = {P(2500, 0)},
            objectives = {{text = "Eye of Mugg", points = {P(1200, 900)}}}},
        [94975] = {name = "A Token of Vengeance", level = 42, req = 38, area = KROLDOK, notDoable = true, dungeon = true,
            single = {94768}, starter = {P(300, 0)}, finisher = {P(300, 0)}},
        [95431] = {name = "Rumblings of Discontent", level = 41, req = 38, area = ZONE_A, inLog = true,
            finisher = {P(1150, 0)}},
    }}
    ns.Source = fakeSource(world)
    ns.Source.DungeonEntrances = function() return {P(1200, 0)} end
    ns.Providers = {JournalDungeons = function()
        return {{name = "Krol'dok Stronghold", minLevel = 40, maxLevel = 47, location = "Riverglades", quests = {
            {id = 94968, name = "Eye of Mugg", chain = {}}, {id = 94975, name = "A Token of Vengeance", chain = {}},
        }}}
    end}
    Rec.dungeonIndex = {}
    Rec.dungeons = {[KROLDOK] = {name = "Krol'dok Stronghold"}}
    local list = Rec.DungeonAdvice(44, settings())
    local target = list and list[1]
    check(target and target.name == "Krol'dok Stronghold", "the dungeon is at your level")
    target.areaId = KROLDOK
    local inLog = {}
    for _, c in ipairs(target.chainInLog) do inLog[c.questId] = true end
    check(inLog[94745] and inLog[94748] and #target.chainInLog == 2,
        "the quests in your log that open its quests are linked to it, from the quest database's prerequisites")
    check(target.runQuests[94768] and target.runQuests[95278] and target.runQuests[94968] and target.runQuests[94975]
        and not target.runQuests[95431], "and so is every quest between them, but not unrelated ones nearby")
    check(Rec.ChooseDungeon({target}).name == "Krol'dok Stronghold", "it counts as a dungeon with quests for you")
    local overview = Rec.DungeonOverview(44, settings(), nil, nil)
    local mugg
    for _, q in ipairs(overview[1].quests) do if q.questId == 94968 then mugg = q end end
    check(mugg and mugg.state == "chain" and mugg.nextStep.state == "log",
        "the Dungeons tab shows the quest in your log that leads to it")

    local log = {
        logEntry(94745, "Carving a Path", 1), logEntry(94748, "Break Their Chains", 1),
        logEntry(95431, "Rumblings of Discontent", 1),
    }
    target.focused = true
    local tasks = Rec.BuildTasks(log, world.player, 44, settings({followUpDepth = 1}), {}, target)
    local t = byId(tasks)
    local head = t["94768:pickup"]
    local waitsForBoth = false
    for _, d in ipairs(head and head.after or {}) do
        if d == "94748:turnin" or d == "94745:turnin" then waitsForBoth = true end
    end
    check(head and #head.after == 2 and waitsForBoth,
        "a follow-up of two quests at once waits for both hand-ins")
    check(t["94768:turnin"] and t["95278:pickup"] and t["95278:turnin"],
        "the whole chain is planned, past the usual follow-up depth and however far its hand-in is")
    check(t["94975:pickup"] and t["94968:pickup"] and not t["94968:turnin"] and not t["94968:obj1"],
        "the dungeon's quests are picked up on the way; their work is the run")
    local run = t["dungeon:" .. KROLDOK]
    local waits = {}
    for _, d in ipairs(run.after) do waits[d] = true end
    check(waits["94968:pickup"] and waits["94975:pickup"] and waits["94745:turnin"],
        "the run waits for its quests and the hand-ins that open them")

    local route = Rec.PlanRunFirst(world.player, tasks, target)
    local at = {}
    for i, step in ipairs(route) do at[step.task.id] = i end
    local dungeonAt = at["dungeon:" .. KROLDOK]
    check(dungeonAt and at["94745:turnin"] < dungeonAt and at["94768:turnin"] < dungeonAt
        and at["95278:turnin"] < dungeonAt and at["94968:pickup"] < dungeonAt,
        "you hand in the chain and pick up the quests before you go in")
    check(at["95431:turnin"] > dungeonAt, "unrelated quests come after the run")

    -- Without Break Their Chains in your log, Bring Me His Head can't open: nothing past it is planned.
    world.quests[94748].inLog = false
    Rec.ClearCaches()
    local fewer = byId(Rec.BuildTasks({logEntry(94745, "Carving a Path", 1)}, world.player, 44,
        settings({followUpDepth = 1}), {}, target))
    check(fewer["94745:turnin"] and not fewer["94768:pickup"] and not fewer["94968:pickup"],
        "a follow-up that also needs a quest you won't hand in is left out, and what it opens too")
    ns.Providers, Rec.dungeonIndex, Rec.dungeons = nil, nil, nil
end

print("Preferring new content and gear can be turned off")
do
    local saved = ns.settings
    ns.settings = {}
    local on = Rec.Score(1000, 0, true)
    ns.settings = {preferNewContent = false}
    local off = Rec.Score(1000, 0, true)
    check(on > off and off == Rec.Score(1000, 0, false), "with it off, a new Forever quest scores like any other")
    ns.settings = saved
end

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
os.exit(failures == 0 and 0 or 1)
