-- Run from the addon folder:  lua tests/planner_test.lua
local ns = {}
assert(loadfile("Core/Geo.lua"))("QuestLogRouter", ns)
assert(loadfile("Core/Planner.lua"))("QuestLogRouter", ns)
local Planner, Geo = ns.Planner, ns.Geo

local function P(x, y, inst) return {x = x, y = y, inst = inst or 0} end
local failures = 0
local function check(cond, msg)
    if cond then print("  ok   " .. msg) else failures = failures + 1; print("  FAIL " .. msg) end
end
local function order(route)
    local pos, ids = {}, {}
    for i, s in ipairs(route) do pos[s.task.id] = i; ids[#ids + 1] = s.task.id end
    return pos, table.concat(ids, " > ")
end

print("Scenario 1: the follow-up of quest A leads to where quest B already sends you")
-- You stand in town (0,0). Quest A is complete; its giver X is at (1000,0).
-- A's follow-up A2 sends you to (1100,60). Quest B's objectives are at (1080,90) and B turns in back in town.
local tasks = {
    {id = "A:turnin", candidates = {P(1000, 0)}},
    {id = "A2:pickup", candidates = {P(1000, 0)}, after = {"A:turnin"}},
    {id = "A2:obj1", candidates = {P(1100, 60)}, after = {"A2:pickup"}},
    {id = "A2:turnin", candidates = {P(1000, 0)}, after = {"A2:obj1"}},
    {id = "B:obj1", candidates = {P(1080, 90)}},
    {id = "B:turnin", candidates = {P(0, 0)}, after = {"B:obj1"}},
}
local route = Planner.Plan(P(0, 0), tasks)
local pos, text = order(route)
print("  plan: " .. text)
check(#route == 6, "all six steps planned")
check(pos["A:turnin"] < pos["A2:pickup"] and pos["A2:pickup"] < pos["A2:obj1"], "chain order respected")
check(pos["A2:obj1"] < pos["B:turnin"] and pos["B:obj1"] < pos["B:turnin"], "both quests' objectives done before walking back to town")
check(pos["B:turnin"] == 6, "town turn-in is the final step")
check(Planner.RouteCost(P(0, 0), route) < 2300, "total travel is close to a single round trip")

print("Scenario 2: greedy would zig-zag; the optimiser should fix it")
-- Points along a line, but the nearest-first pick bounces left and right.
tasks = {
    {id = "a", candidates = {P(-100, 0)}},
    {id = "b", candidates = {P(150, 0)}},
    {id = "c", candidates = {P(-300, 0)}},
    {id = "d", candidates = {P(400, 0)}},
    {id = "e", candidates = {P(-600, 0)}},
}
route = Planner.Plan(P(0, 0), tasks)
local _, t2 = order(route)
local cost = Planner.RouteCost(P(0, 0), route)
print("  plan: " .. t2 .. string.format("  (%.0f yd)", cost))
-- best possible: right first to 400 then left to -600 = 400 + 1000 = 1400
check(cost <= 1400 + 1, "optimal 1400 yd (greedy alone would be 1900)")

print("Scenario 3: an objective with several camps picks the camp that fits the route")
tasks = {
    {id = "kill", candidates = {P(-800, 0), P(900, 0)}},
    {id = "turnin", candidates = {P(1000, 0)}, after = {"kill"}},
}
route = Planner.Plan(P(0, 0), tasks)
check(route[1].loc.x == 900, "chose the camp on the way to the turn-in")

print("Scenario 4: another continent is always last")
tasks = {
    {id = "far", candidates = {P(10, 10, 1)}},
    {id = "near1", candidates = {P(300, 0)}},
    {id = "near2", candidates = {P(-300, 0)}},
}
route = Planner.Plan(P(0, 0), tasks)
check(route[3].task.id == "far", "cross-continent task placed last")

print("Scenario 5: dependency on a task that is not in the set is ignored; no candidates means skipped")
tasks = {
    {id = "x", candidates = {P(5, 5)}, after = {"missing"}},
    {id = "y", candidates = {}},
}
route = Planner.Plan(P(0, 0), tasks)
check(#route == 1 and route[1].task.id == "x", "planned only x")

print("Scenario 6: grouping into stops")
local stops = Planner.GroupIntoStops(Planner.Plan(P(0, 0), {
    {id = "t1", candidates = {P(500, 0)}},
    {id = "t2", candidates = {P(520, 10)}, after = {"t1"}},
    {id = "t3", candidates = {P(900, 0)}, after = {"t2"}},
}))
check(#stops == 2 and #stops[1].steps == 2, "two nearby steps merged into one stop")

print("Scenario 7: clustering")
local pts = {}
for i = 1, 10 do pts[#pts + 1] = P(100 + i, 100) end
pts[#pts + 1] = P(2000, 2000)
local clusters = Geo.Cluster(pts, 120)
check(#clusters == 2 and clusters[1].count == 10, "dense camp found first")
local cand = Geo.CandidateLocations(pts, P(1990, 1990), 120, 3)
local hasLone = false
for _, c in ipairs(cand) do if c.x == 2000 then hasLone = true end end
check(hasLone, "lone spawn next to the player is still a candidate")

print("Scenario 8: performance with 40 tasks")
math.randomseed(7)
tasks = {}
for i = 1, 20 do
    tasks[#tasks + 1] = {id = string.format("q%02d:obj", i), candidates = {P(math.random(-2000, 2000), math.random(-2000, 2000))}}
    tasks[#tasks + 1] = {id = string.format("q%02d:turnin", i), candidates = {P(math.random(-2000, 2000), math.random(-2000, 2000))}, after = {string.format("q%02d:obj", i)}}
end
local t0 = os.clock()
route = Planner.Plan(P(0, 0), tasks)
local elapsed = os.clock() - t0
print(string.format("  %d steps in %.0f ms", #route, elapsed * 1000))
check(#route == 40, "all planned")
local present = {}
for _, t in ipairs(tasks) do present[t.id] = true end
pos = order(route)
local valid = true
for i = 1, 20 do
    local k = string.format("q%02d", i)
    if pos[k .. ":obj"] > pos[k .. ":turnin"] then valid = false end
end
check(valid, "every turn-in after its objective")
check(elapsed < 1.0, "fast enough to run on a quest log update")

print("Scenario 9: flight paths")
-- Two flight masters 6000 yd apart. Walking that far takes ~14 min; flying ~4 min plus overhead.
local fmA, fmB = P(100, 0), P(6100, 0)
fmA.name, fmB.name = "Camp A", "Camp B"
Geo.SetFlightNetwork({fmA, fmB})
local cost, from, to = Geo.Leg(P(0, 0), P(6000, 0))
check(from == fmA and to == fmB, "a long trip uses the flight path")
check(cost < 6000 * 0.5, string.format("flying is much cheaper than walking (%.0f vs 6000 ground yd)", cost))
cost, from = Geo.Leg(P(0, 0), P(400, 0))
check(from == nil and cost == 400, "a short trip is walked")
cost, from = Geo.Leg(P(0, 0), P(6000, 0, 1))
check(from == nil and cost == Geo.CROSS_CONTINENT_COST, "no flight path between continents")
route = Planner.Plan(P(0, 0), {
    {id = "far", candidates = {P(6050, 50)}},
    {id = "near", candidates = {P(300, 0)}},
})
check(route[1].task.id == "near" and route[2].flight and route[2].flight.to == fmB, "the plan records which flight to take")
stops = Planner.GroupIntoStops(route)
check(stops[2].flight and stops[2].flight.from == fmA, "the stop carries the flight")
local walkingFlight = Geo.FlightCost(fmA, fmB)
Geo.SetGroundSpeed(14)
check(math.abs(Geo.FlightCost(fmA, fmB) - 2 * walkingFlight) < 0.01, "when mounted, a flight is worth twice the ground yards")
Geo.SetGroundSpeed(7)
Geo.SetFlightNetwork(nil)
cost, from = Geo.Leg(P(0, 0), P(6000, 0))
check(from == nil and cost == 6000, "with no known flight paths everything is walked")

print("Scenario 9: a whole area's work isn't left for the end of the route")
-- Near the start, to the east: a quest's 4 steps in order. To the west: another quest's 4 steps.
-- Then far east, one last thing. Nearest-first does east, then west, then walks all the way back
-- east; doing the west first and passing back through the east on the way is shorter.
do
    local function chain(prefix, xs)
        local out = {}
        for i, x in ipairs(xs) do
            out[i] = {id = prefix .. i, candidates = {P(x, 0)}, after = i > 1 and {prefix .. (i - 1)} or nil}
        end
        return out
    end
    local tasks9 = chain("E", {50, 60, 70, 80})
    for _, t in ipairs(chain("W", {-100, -200, -300, -400})) do tasks9[#tasks9 + 1] = t end
    tasks9[#tasks9 + 1] = {id = "far", candidates = {P(1000, 0)}}
    local r9 = Planner.Plan(P(0, 0), tasks9)
    local c9 = Planner.RouteCost(P(0, 0), r9)
    local _, t9 = order(r9)
    print("  plan: " .. t9 .. string.format("  (%.0f yd)", c9))
    check(c9 <= 1800 + 1, "west first, then east on the way out: 1800 yd (nearest-first: 1960)")
end

print("Scenario 10: Desolace, as played (2026-11-29): don't leave the far side of the zone for last")
-- The real route: coast first, Thunder Axe Fortress, then south, and only at the end back up to
-- the Hatefury camp beside the fortress (11,100 yd). Ghost Walker Post first, then the Hatefury
-- camp and the fortress together, then the coast, is about 9,800 yd.
do
    local W, H = 4300, 3000
    local function Z(x, y) return P(x / 100 * W, y / 100 * H) end
    local T = {}
    local function t(id, x, y, after) T[#T + 1] = {id = id, candidates = {Z(x, y)}, after = after} end
    t("clam", 30.1, 34.5); t("clam:in", 23.3, 72.9, {"clam"})
    t("myrm", 32.5, 22.8); t("naga", 35.5, 27.2); t("sorc", 35.5, 27.2); t("fish:in", 23.3, 72.9, {"myrm", "naga", "sorc"})
    t("box", 55.0, 26.6); t("hand:in", 25.8, 68.2, {"box"}); t("portals:pick", 25.8, 68.2, {"hand:in"})
    t("portals", 50.7, 70.7, {"portals:pick"}); t("portals:in", 25.3, 67.0, {"portals"})
    t("ar:in", 52.6, 54.4); t("ar2:pick", 52.6, 54.4, {"ar:in"}); t("ar2:in", 52.6, 54.4, {"ar2:pick"})
    t("bef:pick", 52.6, 54.4, {"ar:in"}); t("burn:pick", 52.6, 54.4, {"ar2:in"})
    t("gem", 54.9, 71.7, {"burn:pick"}); t("burn:in", 52.2, 53.4, {"gem"})
    t("bef1", 74.7, 12.9, {"bef:pick"}); t("bef2", 73.2, 17.6, {"bef:pick"}); t("bef:in", 52.2, 53.4, {"bef1", "bef2"})
    t("kolkar:in", 56.2, 59.6); t("family:in", 55.4, 55.8)
    t("hf1", 74.7, 26.4); t("hf2", 76.3, 24.5); t("hf3", 74.7, 12.9); t("hf4", 73.2, 17.6); t("hf5", 73.3, 23.4)
    t("hf:in", 25.3, 67.0, {"hf1", "hf2", "hf3", "hf4", "hf5"})
    local start = Z(26.2, 76.1)
    local r10 = Planner.Plan(start, T)
    local c10 = Planner.RouteCost(start, r10)
    print(string.format("  %.0f yd, first: %s", c10, r10[1].task.id))
    check(c10 < 10000, "the whole zone in under 10,000 yd (it was 11,100)")
end

print("Scenario 11: Desolace with eight suggestions woven in (50 steps)")
do
    local W, H = 4300, 3000
    local function Z(x, y) return P(x / 100 * W, y / 100 * H) end
    local T = {}
    local function t(id, x, y, after) T[#T + 1] = {id = id, candidates = {Z(x, y)}, after = after} end
    -- log quests
    t("clam", 30.1, 34.5); t("clam:in", 23.3, 72.9, {"clam"})
    t("myrm", 31.0, 18.1); t("naga", 35.9, 28.8); t("sorc", 35.9, 28.8); t("fish:in", 23.3, 72.9, {"myrm", "naga", "sorc"})
    t("box", 55.0, 26.6); t("hand:in", 25.8, 68.2, {"box"}); t("portals:pick", 25.8, 68.2, {"hand:in"})
    t("portals", 49.8, 75.9, {"portals:pick"}); t("portals:in", 25.3, 67.0, {"portals"})
    t("ar:in", 52.6, 54.4); t("ar2:pick", 52.6, 54.4, {"ar:in"}); t("ar2:in", 52.6, 54.4, {"ar2:pick"})
    t("bef:pick", 52.6, 54.4, {"ar:in"}); t("burn:pick", 52.6, 54.4, {"ar2:in"})
    t("gem", 54.9, 71.7, {"burn:pick"}); t("burn:in", 52.6, 54.4, {"gem"})
    t("bef1", 73.3, 23.4, {"bef:pick"}); t("bef2", 77.7, 23.9, {"bef:pick"}); t("bef3", 74.7, 26.4, {"bef:pick"})
    t("bef:in", 52.6, 54.4, {"bef1", "bef2", "bef3"})
    t("kolkar:in", 56.3, 59.7); t("family:in", 55.4, 55.8)
    t("hf1", 73.3, 23.4); t("hf2", 77.7, 23.9); t("hf3", 74.7, 26.4)
    t("hf:in", 25.3, 67.0, {"hf1", "hf2", "hf3"})
    -- suggestions
    t("rack:pick", 36.1, 30.4); t("rack1", 34.1, 31.6, {"rack:pick"}); t("rack2", 35.9, 28.8, {"rack:pick"}); t("rack:in", 30.0, 8.7, {"rack1", "rack2"})
    t("scep:pick", 38.9, 27.2); t("scep", 55.2, 30.1, {"scep:pick"}); t("scep:in", 38.9, 27.2, {"scep"})
    t("bone:pick", 62.3, 39.0); t("bone", 54.1, 60.9, {"bone:pick"}); t("bone:in", 62.3, 39.0, {"bone"})
    t("hw:pick", 47.5, 54.6); t("hw:in", 62.3, 39.0, {"hw:pick"})
    t("giz:pick", 45.4, 75.3); t("giz", 55.7, 67.8, {"giz:pick"}); t("giz:in", 60.9, 61.9, {"giz"})
    t("kodo:pick", 60.9, 61.9); t("kodo", 54.1, 60.9, {"kodo:pick"}); t("kodo:in", 60.9, 61.9, {"kodo"})
    t("tot:pick", 56.3, 59.7); t("tot", 70.2, 41.9, {"tot:pick"}); t("tot:in", 56.3, 59.7, {"tot"})
    t("catch:pick", 55.4, 55.8)
    local start = Z(26.3, 75.9)
    local r11 = Planner.Plan(start, T)
    local c11 = Planner.RouteCost(start, r11)
    print(string.format("  %.0f yd", c11))
    check(c11 < 13500, "about 13,400 yd (nearest-first alone: 15,500)")
end

print("An escort starts when you take it: nothing goes between the pickup and the escort")
do
    -- Gizelton Caravan: picked up at (0,0), the escort ends at (1000,0). Portals of the Legion's work sits
    -- at (300,200), right between them: the shortest route would do it in the middle.
    local tasks = {
        {id = "G:pickup", candidates = {P(0, 0)}},
        {id = "G:obj1", candidates = {P(1000, 0)}, after = {"G:pickup"}, follows = "G:pickup"},
        {id = "G:turnin", candidates = {P(1200, 0)}, after = {"G:obj1"}},
        {id = "P:obj1", candidates = {P(300, 200)}},
        {id = "P:turnin", candidates = {P(100, 100)}, after = {"P:obj1"}},
    }
    local route = Planner.Plan(P(50, 50), tasks)
    local pos, ids = order(route)
    check(#route == 5 and pos["G:obj1"] == pos["G:pickup"] + 1, "the escort straight after its pickup (" .. ids .. ")")
    local joined = false
    for i = 2, #route do if Planner.Joined(route, i) then joined = true end end
    check(joined, "and the route knows nothing may go between them")

    -- Jom-jom's Escape: picked up at (300, 300), it ends at Bolder'ok (0, 0), where it's handed in, and where
    -- Land of Giants (last plan's first stop) is handed in too. Pick up, escort, then hand both in.
    tasks = {
        {id = "L:turnin", candidates = {P(0, 0)}},
        {id = "J:pickup", candidates = {P(300, 300)}},
        {id = "J:obj1", candidates = {P(5, 5)}, after = {"J:pickup"}, follows = "J:pickup"},
        {id = "J:turnin", candidates = {P(5, 5)}, after = {"J:obj1"}, follows = "J:obj1"},
    }
    route = Planner.Plan(P(250, 450), tasks, "L:turnin")
    pos, ids = order(route)
    check(pos["J:pickup"] == 1 and pos["J:obj1"] == 2 and pos["J:turnin"] == 3 and pos["L:turnin"] == 4,
        "pick up the escort, walk it to its end, and hand in there with the quest you'd have gone there for (" .. ids .. ")")
end

print("A pickup where you're standing comes first")
do
    -- You stand by Smeed (Kodo Roundup) at (0,0). Its kodos are at (-300,0); Bone Collector's giver is
    -- far north at (100,-800), and its bones are by the kodos. The shortest route goes north first and
    -- comes back past Smeed for the pickup; you'd rather take it now.
    local tasks = {
        {id = "K:pickup", kind = "pickup", candidates = {P(40, 30)}},
        {id = "K:obj1", kind = "objective", candidates = {P(-300, 0)}, after = {"K:pickup"}},
        {id = "K:turnin", kind = "turnin", candidates = {P(40, 30)}, after = {"K:obj1"}},
        {id = "B:pickup", kind = "pickup", candidates = {P(100, -800)}},
        {id = "B:obj1", kind = "objective", candidates = {P(-320, 40)}, after = {"B:pickup"}},
        {id = "B:turnin", kind = "turnin", candidates = {P(100, -800)}, after = {"B:obj1"}},
    }
    local route = Planner.Plan(P(0, 0), tasks)
    local pos, ids = order(route)
    check(pos["K:pickup"] == 1, "Kodo Roundup is picked up before heading off (" .. ids .. ")")
    -- Even when the shortest route would pass by again later: take it while you're here.
    route = Planner.Plan(P(0, 0), {
        {id = "K:pickup", kind = "pickup", candidates = {P(60, 0)}},
        {id = "A:obj1", kind = "objective", candidates = {P(-500, 0)}},
        {id = "A:turnin", kind = "turnin", candidates = {P(700, 0)}, after = {"A:obj1"}},
    })
    pos, ids = order(route)
    check(pos["K:pickup"] == 1, "taken now, not on the way back (" .. ids .. ")")
    -- A finished route that later steps reordered (XP order) gets the same treatment.
    local moved = {
        {task = {id = "A:obj1", kind = "objective"}, loc = P(-500, 0)},
        {task = {id = "T:turnin", kind = "turnin"}, loc = P(30, 20)},
        {task = {id = "A:turnin", kind = "turnin", after = {"A:obj1"}}, loc = P(700, 0)},
    }
    local fixed, changed = Planner.HereFirst(P(0, 0), moved)
    check(changed and fixed[1].task.id == "T:turnin", "a hand-in where you stand, moved later after planning, comes first again")
    local gated = {
        {task = {id = "A:obj1", kind = "objective"}, loc = P(-500, 0)},
        {task = {id = "L:pickup", kind = "pickup", unlockedAt = 40}, loc = P(30, 20)},
    }
    local _, gatedMoved = Planner.HereFirst(P(0, 0), gated)
    check(not gatedMoved, "but not a pickup you can only take at a level you reach later")
    local same, again = Planner.HereFirst(P(0, 0), fixed)
    check(not again and same[1].task.id == "T:turnin", "and nothing moves when it's already first")
end

print("Quest items where you stand are looted first (Threat from Below, issue #3)")
do
    -- You stand among Threat from Below's three items on the Scuttle Coast. From The Wreckage's tools
    -- are 107 yd away and were first in the last plan; both hand in at Razor Hill.
    local tasks = {
        {id = "W:obj1", kind = "objective", candidates = {P(110, -25)}},
        {id = "W:turnin", kind = "turnin", candidates = {P(-450, 0)}, after = {"W:obj1"}},
        {id = "T:obj1", kind = "objective", candidates = {P(-66, 26)}},
        {id = "T:obj2", kind = "objective", candidates = {P(0, -40)}},
        {id = "T:obj3", kind = "objective", candidates = {P(2, 42)}},
        {id = "T:turnin", kind = "turnin", candidates = {P(-450, 0)}, after = {"T:obj1", "T:obj2", "T:obj3"}},
    }
    local route = Planner.Plan(P(0, 0), tasks, "W:obj1")
    local pos, ids = order(route)
    check(pos["T:obj1"] <= 3 and pos["T:obj2"] <= 3 and pos["T:obj3"] <= 3,
        "the items under your feet come before the tools 107 yd away (" .. ids .. ")")
    -- On a finished route too, and at the spawn of an item nearest you, not the one the route chose.
    local moved = {
        {task = {id = "W:obj1", kind = "objective"}, loc = P(110, -25)},
        {task = {id = "T:obj2", kind = "objective", candidates = {P(900, 0), P(0, -40)}}, loc = P(900, 0)},
        {task = {id = "T:turnin", kind = "turnin", after = {"T:obj2"}}, loc = P(-450, 0)},
    }
    local fixed, changed = Planner.HereFirst(P(0, 0), moved)
    check(changed and fixed[1].task.id == "T:obj2" and fixed[1].loc.x == 0,
        "an objective you can do where you stand comes first, at the place where you stand")
    -- Not one whose quest you haven't picked up yet.
    local locked = {
        {task = {id = "Q:pickup", kind = "pickup"}, loc = P(800, 0)},
        {task = {id = "Q:obj1", kind = "objective", after = {"Q:pickup"}}, loc = P(20, 0)},
    }
    local _, lockedMoved = Planner.HereFirst(P(0, 0), locked)
    check(not lockedMoved, "but not the work of a quest you still have to pick up")
end

print("A shuttle quest's hand-in comes straight after its work")
do
    local tasks = {
        {id = "K:obj1", kind = "objective", candidates = {P(-300, 0)}},
        {id = "K:turnin", kind = "turnin", candidates = {P(0, 0)}, after = {"K:obj1"}, follows = "K:obj1"},
        {id = "X:obj1", kind = "objective", candidates = {P(-250, 50)}},
    }
    local route = Planner.Plan(P(-400, 0), tasks)
    local pos, ids = order(route)
    check(pos["K:turnin"] == pos["K:obj1"] + 1, "the last kodo is walked in and handed in at once (" .. ids .. ")")
end

print("Once into a camp of mobs, everything there is done before leaving (Sceptre of Light)")
do
    -- Thunder Axe Fortress has Hand of Iruxos's Demon Box and the Sceptre of Light, but the Sceptre's quest
    -- is picked up far to the west. In yards, Demon Box first and back again later is a little shorter;
    -- fighting into the fortress twice is not.
    local function camp(x, y) local p = P(x, y); p.camp = true; return p end
    local tasks = {
        {id = "I:obj1", kind = "objective", candidates = {camp(550, -20)}},
        {id = "S:pickup", kind = "pickup", candidates = {P(0, 0)}},
        {id = "S:obj1", kind = "objective", candidates = {camp(552, 60)}, after = {"S:pickup"}},
        {id = "S:turnin", kind = "turnin", candidates = {P(0, 0)}, after = {"S:obj1"}},
        {id = "N:obj1", kind = "objective", candidates = {camp(100, -200)}},
    }
    local route = Planner.Plan(P(900, 250), tasks)
    local pos, ids = order(route)
    check(math.abs(pos["I:obj1"] - pos["S:obj1"]) == 1, "the fortress once, both quests together (" .. ids .. ")")
    -- Standing among the naga: kill them now, not on a later pass.
    route = Planner.Plan(P(420, -60), {
        {id = "N:obj1", kind = "objective", candidates = {camp(400, -40)}},
        {id = "B:pickup", kind = "pickup", candidates = {P(800, 0)}},
        {id = "B:turnin", kind = "turnin", candidates = {P(0, 0)}, after = {"B:pickup"}},
    })
    pos, ids = order(route)
    check(pos["N:obj1"] == 1, "the camp you're standing in comes first (" .. ids .. ")")
end

print("The stop you were sent to stays first while the alternative is barely better")
do
    -- Khan Dez'hepah east, Portals of the Legion west, you in between: either first is about as good.
    local tasks = {
        {id = "K:obj1", candidates = {P(1000, 0)}},
        {id = "P:obj1", candidates = {P(-980, 0)}},
    }
    local first = Planner.Plan(P(0, 0), tasks)[1].task.id
    local other = first == "K:obj1" and "P:obj1" or "K:obj1"
    local route = Planner.Plan(P(0, 0), tasks, other)
    check(route[1].task.id == other, "kept: the last plan's first stop (" .. route[1].task.id .. ")")
    -- But not when it's clearly worse: you've walked most of the way to the other one.
    route = Planner.Plan(P(-800, 0), tasks, "K:obj1")
    check(route[1].task.id == "P:obj1", "dropped when the other is clearly nearer now")

    -- Martek the Exiled: a long route that ends on another continent (a flat 50,000 yards) made 3% of
    -- it so big that Kargath stayed first while the hand-in 200 yd away waited for a trip back.
    local badlands = {
        {id = "Reagent:pickup", candidates = {P(-900, 0)}},
        {id = "Neeka:turnin", candidates = {P(-880, 40)}},
        {id = "Martek:turnin", candidates = {P(200, 50)}},
        {id = "Indurium:pickup", candidates = {P(200, 50)}, after = {"Martek:turnin"}},
        {id = "Pearl:pickup", candidates = {P(205, 50)}},
        {id = "Hillsbrad:obj1", candidates = {P(0, 6000)}},
        {id = "Arathi:obj1", candidates = {P(6000, 6000)}},
        {id = "Tanaris:turnin", candidates = {P(0, 0, 1)}},
    }
    route = Planner.Plan(P(0, 0), badlands, "Reagent:pickup")
    check(route[1].task.id ~= "Reagent:pickup" and route[1].loc.x > 0,
        "the hand-in close by comes first, not the last plan's first stop across the zone (" .. route[1].task.id .. ")")
end

print("The optimiser's quick move checks agree with checking the whole route")
do
    math.randomseed(11)
    local mismatches, checked = 0, 0
    for _ = 1, 300 do
        local n = math.random(4, 12)
        local route, present = {}, {}
        for k = 1, n do
            local t = {id = "t" .. k}
            if k > 1 and math.random() < 0.5 then t.after = {"t" .. math.random(1, n)} end
            if k > 1 and math.random() < 0.15 then t.follows = "t" .. (k - 1) end
            route[k] = {task = t, loc = P(0, 0)}
            present[t.id] = true
        end
        if Planner.IsValid(route, present) then
            for i = 1, n do
                for e = i, math.min(n, i + 2) do
                    for g = 1, n + 1 do
                        if g < i or g > e + 1 then
                            local c = {}
                            for k = 1, n do
                                if k == g then for x = i, e do c[#c + 1] = route[x] end end
                                if k < i or k > e then c[#c + 1] = route[k] end
                            end
                            if g == n + 1 then for x = i, e do c[#c + 1] = route[x] end end
                            checked = checked + 1
                            if Planner.IsValid(c, present) ~= Planner.MoveValid(route, i, e, g, present) then mismatches = mismatches + 1 end
                        end
                    end
                    if e > i then
                        local c = {}
                        for k = 1, n do c[k] = (k >= i and k <= e) and route[e - (k - i)] or route[k] end
                        checked = checked + 1
                        if Planner.IsValid(c, present) ~= Planner.ReverseValid(route, i, e, present) then mismatches = mismatches + 1 end
                    end
                end
            end
        end
    end
    check(checked > 1000 and mismatches == 0, string.format("%d moves checked, %d disagree", checked, mismatches))
end

print("A re-plan starts from the last plan's order")
do
    local tasks = {
        {id = "A:pickup", candidates = {P(100, 0)}},
        {id = "A:obj1", candidates = {P(400, 0)}, after = {"A:pickup"}},
        {id = "A:turnin", candidates = {P(100, 0)}, after = {"A:obj1"}},
        {id = "B:pickup", candidates = {P(0, 300)}},
        {id = "B:obj1", candidates = {P(0, 600)}, after = {"B:pickup"}, follows = "B:pickup"},
        {id = "B:turnin", candidates = {P(0, 300)}, after = {"B:obj1"}},
    }
    local first = Planner.Plan(P(0, 0), tasks)
    local seed = {}
    for i, st in ipairs(first) do seed[i] = st.task.id end
    -- One step done, a new quest whose pickup the old order never had.
    local next = {}
    for _, t in ipairs(tasks) do if t.id ~= seed[1] then next[#next + 1] = t end end
    next[#next + 1] = {id = "C:pickup", candidates = {P(50, 50)}}
    next[#next + 1] = {id = "C:obj1", candidates = {P(60, 60)}, after = {"C:pickup"}}
    next[#next + 1] = {id = "C:turnin", candidates = {P(50, 50)}, after = {"C:obj1"}}
    local present = {}
    for _, t in ipairs(next) do present[t.id] = true end
    local seeded = Planner.Plan(first[1].loc, next, nil, seed)
    local fresh = Planner.Plan(first[1].loc, next)
    check(#seeded == #next and Planner.IsValid(seeded, present), "every step is there, in a valid order")
    check(Planner.RouteCost(first[1].loc, seeded) <= Planner.RouteCost(first[1].loc, fresh) + 1,
        "and the route is as short as planning from scratch")
    local pos = order(seeded)
    check(pos["B:obj1"] == pos["B:pickup"] + 1, "an escort still comes straight after its pickup")
    -- A seed that breaks a rule the new tasks bring (B:pickup now waits for C:turnin) isn't used as is.
    next[#next + 1] = {id = "D:pickup", candidates = {P(10, 10)}}
    tasks[4].after = {"D:pickup"}
    present["D:pickup"] = true
    local fixed = Planner.Plan(first[1].loc, next, nil, seed)
    check(Planner.IsValid(fixed, present), "a new rule the old order breaks is kept all the same")
    tasks[4].after = nil
end

print("Andre Firebeard: the pickups for the same camp come before the first trip there, not after")
do
    -- Brian's route on 2026-12-09 in Tanaris, map % turned into yards (about 70 x 43 yd per %). The
    -- last plan sent him to Andre at the pirate cove, then to Steamwheedle Port to hand him in, where
    -- four quests for the same cove are given out: they were picked up there and sent him back.
    local function T(x, y) return P(x * 70.3, y * 42.7) end
    local here, cove, port, later = T(61.8, 38.2), T(73.4, 47.1), T(67.0, 22.4), T(63.4, 31.9)
    local tasks = {
        {id = "Andre:obj1", candidates = {cove}},
        {id = "Andre:turnin", candidates = {port}, after = {"Andre:obj1"}},
        {id = "Next:obj1", candidates = {later}},
        {id = "Home:turnin", candidates = {T(52.5, 28.4)}, after = {"Next:obj1"}},
    }
    local seed = {"Andre:obj1", "Andre:turnin", "Next:obj1", "Home:turnin"}
    -- The rest of a long route, elsewhere: few enough new steps that the re-plan starts from the old order.
    for k = 1, 60 do
        local id = string.format("Far%02d:obj1", k)
        tasks[#tasks + 1] = {id = id, candidates = {P(-6000 - 100 * k, 3000)}}
        seed[#seed + 1] = id
    end
    for _, q in ipairs({"Hats", "Shakedown", "Shipment", "Spirits"}) do
        tasks[#tasks + 1] = {id = q .. ":pickup", candidates = {port}}
        tasks[#tasks + 1] = {id = q .. ":obj1", candidates = {T(72.2, 46.8)}, after = {q .. ":pickup"}}
        tasks[#tasks + 1] = {id = q .. ":turnin", candidates = {port}, after = {q .. ":obj1"}}
    end
    local present = {}
    for _, t in ipairs(tasks) do present[t.id] = true end
    local route = Planner.Plan(here, tasks, "Andre:obj1", seed)
    local pos, text = order(route)
    print("  plan: " .. text)
    check(Planner.IsValid(route, present), "every rule kept")
    check(pos["Hats:pickup"] < pos["Andre:obj1"] and pos["Shipment:pickup"] < pos["Andre:obj1"],
        "the port's quests are picked up before going to the cove for Andre")
    local trips, last = 0, nil
    for _, s in ipairs(route) do
        local atCove = Geo.Straight(s.loc, cove) < 200
        if atCove and not last then trips = trips + 1 end
        last = atCove
    end
    check(trips == 1, "one trip to the cove, not two (" .. trips .. ")")
end

print("Complete hand-ins a short walk away come before the route leaves (Un'Goro Soil in Thunder Bluff)")
do
    -- You stand in town (0,0). Two quests are complete: R hands in 250 yd away (its follow-up R2 is
    -- picked up from the same NPC and handed in nearby), S 300 yd the other way. Work at F (-2000,0)
    -- and X (2500,0) makes "F first, town on the way to X" the shortest route by a little.
    local tasks = {
        {id = "F:obj1", kind = "objective", candidates = {P(-2000, 0)}},
        {id = "X:obj1", kind = "objective", candidates = {P(2500, 0)}},
        {id = "R:turnin", kind = "turnin", ready = true, candidates = {P(250, 0)}},
        {id = "R2:pickup", kind = "pickup", candidates = {P(250, 0)}, after = {"R:turnin"}, follows = "R:turnin"},
        {id = "R2:turnin", kind = "turnin", candidates = {P(200, 150)}, after = {"R2:pickup"}},
        {id = "S:turnin", kind = "turnin", ready = true, candidates = {P(-300, 0)}},
        {id = "Far:turnin", kind = "turnin", ready = true, candidates = {P(-1900, 0)}},
        {id = "Not:turnin", kind = "turnin", candidates = {P(150, 0)}, after = {"X:obj1"}},
    }
    local present = {}
    for _, t in ipairs(tasks) do present[t.id] = true end
    local route = Planner.Plan(P(0, 0), tasks, "F:obj1", {"F:obj1", "Far:turnin", "S:turnin", "R:turnin", "R2:pickup", "R2:turnin", "X:obj1", "Not:turnin"})
    local pos, ids = order(route)
    print("  plan: " .. ids)
    check(Planner.IsValid(route, present), "every rule kept")
    check(pos["R:turnin"] <= 4 and pos["S:turnin"] <= 4, "both nearby hand-ins come first (" .. ids .. ")")
    check(pos["R2:pickup"] == pos["R:turnin"] + 1, "the follow-up picked up from the same NPC comes with it")
    check(pos["R2:turnin"] < pos["F:obj1"], "and the follow-up handed in nearby is done before leaving town")
    check(pos["Far:turnin"] > pos["S:turnin"], "a complete hand-in far away is left to the route")
    check(pos["Not:turnin"] > pos["X:obj1"], "an unfinished quest's hand-in in town still waits for its work")
    -- On a finished route that later steps reordered, too.
    local moved = {
        {task = {id = "F:obj1", kind = "objective"}, loc = P(-2000, 0)},
        {task = {id = "R:turnin", kind = "turnin", ready = true}, loc = P(250, 0)},
        {task = {id = "R2:pickup", kind = "pickup", follows = "R:turnin"}, loc = P(250, 0)},
    }
    local fixed, changed = Planner.HereFirst(P(0, 0), moved)
    check(changed and fixed[1].task.id == "R:turnin" and fixed[2].task.id == "R2:pickup",
        "a nearby hand-in moved later after planning comes first again, with its follow-up")
    local _, again = Planner.HereFirst(P(0, 0), fixed)
    check(not again, "and nothing moves when it's already first")
end

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
os.exit(failures == 0 and 0 or 1)
