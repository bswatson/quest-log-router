-- Quest Log Router: orders a set of quest tasks so that total travel is short, while respecting the order the
-- game forces on you (objectives before turn-in, turn-in before picking up the follow-up, ...).
-- Pure Lua, no WoW API calls.
--
-- A task: {
--   id         = unique string,
--   candidates = { point, ... }   -- places where the task can be done (point = {x, y, inst})
--   after      = { taskId, ... }  -- tasks that must come first (ids missing from the set are ignored)
--   follows    = taskId           -- must come straight after this one, nothing between (an escort
--                                    starts the moment you take the quest)
--   ...any other fields are carried through untouched
-- }
-- The result is an ordered array of steps:
--   { task = task, loc = chosenPoint, travel = groundYardsFromPrevious, flight = {from, to}? }.
local _, ns = ...

local Geo = ns.Geo
local Planner = {}
ns.Planner = Planner

-- Travel cost between two points. While a plan is being built this is a memoised version of
-- Geo.Distance: the optimiser asks for the same pairs thousands of times, and with flight paths each
-- answer is costly.
local dist = Geo.Distance

-- Going into a camp of mobs (a place marked `camp`, where an objective has you fighting) costs more
-- than the walk: you fight your way in each time. So a route that goes in once and does everything
-- there beats one that leaves and comes back, even when the yards are about the same. Moving between
-- places in the same camp, or starting in one, costs nothing extra.
Planner.CAMP_ENTRY = 250 -- yards' worth
local SAME_CAMP = 150

local distRows -- the memo's table while planning: rows[a][b] = dist(a, b), read directly in hot loops

local function memoDistance()
    local rows = {}
    distRows = rows
    local geoDistance = Geo.Distance
    return function(a, b)
        local row = rows[a]
        if not row then row = {}; rows[a] = row end
        local d = row[b]
        if not d then
            d = geoDistance(a, b)
            if b.camp and not (a.inst == b.inst and Geo.Straight(a, b) <= SAME_CAMP) then
                d = d + Planner.CAMP_ENTRY
            end
            row[b] = d
        end
        return d
    end
end

local function routeCost(start, route)
    local total, prev = 0, start
    for i = 1, #route do
        total = total + dist(prev, route[i].loc)
        prev = route[i].loc
    end
    return total
end
Planner.RouteCost = routeCost

local function isValid(route, present)
    local pos = {}
    for i = 1, #route do pos[route[i].task.id] = i end
    for i = 1, #route do
        local t = route[i].task
        local after = t.after
        if after then
            for _, dep in ipairs(after) do
                if present[dep] and pos[dep] > i then return false end
            end
        end
        if t.follows and present[t.follows] and pos[t.follows] ~= i - 1 then return false end
    end
    return true
end
Planner.IsValid = isValid

-- Fast checks for the optimiser's moves, without building and checking a whole new route: a move is
-- only invalid through the steps it carries past each other, and through steps that must follow
-- straight on (`follows`) at the places it cuts and joins. Each agrees with isValid on the result.
local function needs(t, set, present)
    if t.follows and present[t.follows] and set[t.follows] then return true end
    local after = t.after
    if after then
        for _, dep in ipairs(after) do
            if present[dep] and set[dep] then return true end
        end
    end
    return false
end

local function joinedAt(route, k, present)
    local s, prev = route[k], route[k - 1]
    return s ~= nil and prev ~= nil and s.task.follows ~= nil and present[s.task.follows] == true
        and s.task.follows == prev.task.id
end

---Moving route[i..e] into the gap before original position g (g < i or g > e + 1) keeps every rule.
local function moveValid(route, i, e, g, present)
    -- Cutting it out and putting it in mustn't separate a step from the one it follows straight on.
    local f = route[i].task.follows
    if f and present[f] then return false end
    if joinedAt(route, e + 1, present) or joinedAt(route, g, present) then return false end
    local seg = {}
    for k = i, e do seg[route[k].task.id] = true end
    if g > e + 1 then
        -- Moving later: the steps it jumps over now come first, so none may need it.
        for k = e + 1, g - 1 do if needs(route[k].task, seg, present) then return false end end
    else
        -- Moving earlier: it now comes before the steps it jumps over, so it mustn't need any of them.
        local over = {}
        for k = g, i - 1 do over[route[k].task.id] = true end
        for k = i, e do if needs(route[k].task, over, present) then return false end end
    end
    return true
end

---Reversing route[i..e] keeps every rule: nothing in it needs another step in it, and nothing at its
---ends must follow straight on.
local function reverseValid(route, i, e, present)
    if joinedAt(route, i, present) or joinedAt(route, e + 1, present) then return false end
    local seg = {}
    for k = i, e do
        local t = route[k].task
        if needs(t, seg, present) then return false end
        seg[t.id] = true
    end
    return true
end
Planner.MoveValid, Planner.ReverseValid = moveValid, reverseValid

---True when nothing may go between steps i-1 and i of `route` (step i must follow step i-1 straight away).
function Planner.Joined(route, i)
    local s, prev = route[i], route[i - 1]
    return s ~= nil and prev ~= nil and s.task.follows ~= nil and s.task.follows == prev.task.id
end

local function greedy(start, tasks, present, first)
    local done, route = {}, {}
    local current = start
    local remaining = #tasks
    local followers = {}
    for _, task in ipairs(tasks) do
        if task.follows and present[task.follows] then followers[task.follows] = task end
    end
    -- After a step something must follow straight away, that comes next.
    local function addFollower(id)
        local f = followers[id]
        while f and not done[f.id] do
            local loc = f.candidates[1]
            local bestD
            for _, c in ipairs(f.candidates) do
                local d = dist(current, c)
                if not bestD or d < bestD then loc, bestD = c, d end
            end
            route[#route + 1] = {task = f, loc = loc}
            done[f.id] = true
            current = loc
            remaining = remaining - 1
            f = followers[f.id]
        end
    end
    if first then
        route[1] = {task = first.task, loc = first.loc}
        done[first.task.id] = true
        current = first.loc
        remaining = remaining - 1
        addFollower(first.task.id)
    end
    while remaining > 0 do
        local bestTask, bestLoc, bestD
        for _, task in ipairs(tasks) do
            if not done[task.id] then
                local ready = true
                for _, dep in ipairs(task.after or {}) do
                    if present[dep] and not done[dep] then ready = false break end
                end
                -- A step that must follow another is placed with it, never on its own.
                if task.follows and present[task.follows] then ready = false end
                if ready then
                    for _, loc in ipairs(task.candidates) do
                        local d = dist(current, loc)
                        if not bestD or d < bestD then bestTask, bestLoc, bestD = task, loc, d end
                    end
                end
            end
        end
        if not bestTask then break end -- only possible with a dependency cycle; drop the rest
        route[#route + 1] = {task = bestTask, loc = bestLoc}
        done[bestTask.id] = true
        current = bestLoc
        remaining = remaining - 1
        addFollower(bestTask.id)
    end
    return route
end

-- Other places to begin the route: one task for each distinct place where something can be done
-- straight away (nothing it waits for), nearest first. Each costs a full improvement pass, so a
-- long route gets fewer.
local MAX_STARTS, MAX_STARTS_LONG, LONG_ROUTE = 3, 1, 60
local QUICK_PASSES = 3
local SAME_PLACE = 150
local function firstChoices(start, tasks, present)
    local limit = #tasks > LONG_ROUTE and MAX_STARTS_LONG or MAX_STARTS
    local options = {}
    for _, task in ipairs(tasks) do
        local ready = not (task.follows and present[task.follows])
        for _, dep in ipairs(task.after or {}) do
            if present[dep] then ready = false break end
        end
        if ready then
            for _, loc in ipairs(task.candidates) do
                options[#options + 1] = {task = task, loc = loc, d = dist(start, loc)}
            end
        end
    end
    table.sort(options, function(a, b)
        if a.d ~= b.d then return a.d < b.d end
        return a.task.id < b.task.id
    end)
    local chosen = {}
    for _, o in ipairs(options) do
        local fresh = true
        for _, c in ipairs(chosen) do
            if c.loc.inst == o.loc.inst and Geo.Straight(c.loc, o.loc) < SAME_PLACE then fresh = false break end
        end
        if fresh then chosen[#chosen + 1] = o end
        if #chosen >= limit + 1 then break end
    end
    table.remove(chosen, 1) -- the nearest is where nearest-first starts anyway
    return chosen
end

-- For each step, pick the candidate that best fits between its neighbours.
local function reselectCandidates(start, route)
    local improved = false
    for i = 1, #route do
        local prev = (i == 1) and start or route[i - 1].loc
        local nextLoc = route[i + 1] and route[i + 1].loc
        local step = route[i]
        local bestLoc, bestCost = step.loc, nil
        for _, c in ipairs(step.task.candidates) do
            local cost = dist(prev, c) + (nextLoc and dist(c, nextLoc) or 0)
            if not bestCost or cost < bestCost - 0.5 then bestLoc, bestCost = c, cost end
        end
        if bestLoc ~= step.loc then
            step.loc = bestLoc
            improved = true
        end
    end
    return improved
end

-- Or-opt: lift out a run of 1 to MAX_SEGMENT consecutive steps and put it back where it costs least.
-- (Whole areas left to the end of the route are fixed by trying other first stops, in Planner.Plan.)
-- Costs are computed as deltas, so a pass is O(n^2) instead of O(n^3). Every improving move found
-- in a pass is applied (not just the first), so few passes are needed.
local MAX_SEGMENT = 3
local function relocate(start, route, present)
    local n = #route
    local improved = false
    -- The route's places and the cost of each leg, kept up to date as moves are made: the inner loop
    -- below runs n times per segment, so it reads these (and the distance memo) directly.
    local L, E = {}, {}
    local function refresh()
        L[0] = start
        for k = 1, n do L[k] = route[k].loc end
        for k = 1, n do E[k] = dist(L[k - 1], L[k]) end
    end
    refresh()
    local rows = distRows
    for len = 1, MAX_SEGMENT do
        for i = 1, n - len + 1 do
            ns.Yield()
            local e = i + len - 1
            local before, first, last, after = L[i - 1], L[i], L[e], L[e + 1]
            local removeGain = E[i] + (after and (E[e + 1] - dist(before, after)) or 0)
            -- Gap g sits between original positions g-1 and g (g = 1..n+1), skipping the segment itself.
            local bestG, bestDelta
            for g = 1, n + 1 do
                if g < i or g > e + 1 then
                    local a, b = L[g - 1], L[g]
                    local ra = rows and rows[a]
                    local d = ra and ra[first] or dist(a, first)
                    if b then
                        local rl = rows and rows[last]
                        d = d + ((rl and rl[b] or dist(last, b)) - E[g])
                    end
                    -- (Summed in this order so equal moves compare exactly as before: the first wins.)
                    local delta = d - removeGain
                    if delta < -1 and (not bestDelta or delta < bestDelta) and moveValid(route, i, e, g, present) then
                        bestG, bestDelta = g, delta
                    end
                end
            end
            if bestG then
                local candidate = {}
                for k = 1, n do
                    if k == bestG then for s = i, e do candidate[#candidate + 1] = route[s] end end
                    if k < i or k > e then candidate[#candidate + 1] = route[k] end
                end
                if bestG == n + 1 then for s = i, e do candidate[#candidate + 1] = route[s] end end
                for k = 1, n do route[k] = candidate[k] end
                refresh()
                improved = true
            end
        end
    end
    return improved
end

-- Puts `step` back into `route` where it adds the least travel, after everything it waits for and before
-- everything that waits for it. False when there's no such place.
local function insertCheapest(start, route, step, present)
    local t = step.task
    local n = #route
    local earliest, latest = 1, n + 1
    local me, waitsFor = {[t.id] = true}, {}
    for _, dep in ipairs(t.after or {}) do waitsFor[dep] = true end
    if t.follows then waitsFor[t.follows] = true end
    for k = 1, n do
        local other = route[k].task
        if waitsFor[other.id] then earliest = k + 1 end
        if k < latest and needs(other, me, present) then latest = k end
    end
    local bestAt, bestLoc, bestCost
    for p = earliest, latest do
        if not joinedAt(route, p, present) then
            local prev = p == 1 and start or route[p - 1].loc
            local nextLoc = route[p] and route[p].loc
            for _, c in ipairs(t.candidates) do
                local cost = dist(prev, c) + (nextLoc and (dist(c, nextLoc) - dist(prev, nextLoc)) or 0)
                if not bestCost or cost < bestCost then bestAt, bestLoc, bestCost = p, c, cost end
            end
        end
    end
    if not bestAt then return false end
    table.insert(route, bestAt, {task = t, loc = bestLoc})
    return true
end

-- Move one step later, taking along the steps that wait for it. Or-opt can't do this when the steps
-- waiting for it are spread out: the hand-in of a bounty sits among four pickups at the same port, and
-- the bounty's kill comes before them, so its four quests' work at the same camp is a second trip
-- (Andre Firebeard, then back to the pirate cove for Southsea Shakedown and the rest). Moving the kill
-- to that second trip is only allowed with its hand-in moved after it too, wherever that costs least.
local function carry(start, route, present)
    local n = #route
    local improved = false
    local i = 1
    while i <= n do
        ns.Yield()
        local step = route[i]
        if not (step.task.follows and present[step.task.follows]) and not joinedAt(route, i + 1, present) then
            local before, here = i == 1 and start or route[i - 1].loc, step.loc
            local after = route[i + 1] and route[i + 1].loc
            local removeGain = dist(before, here) + (after and (dist(here, after) - dist(before, after)) or 0)
            -- The first step that waits for it: up to there, Or-opt already moves it.
            local me, blocker = {[step.task.id] = true}, nil
            for k = i + 1, n do
                if needs(route[k].task, me, present) then blocker = k break end
            end
            -- The gap past it where the step alone would save the most, if only what waits for it allowed.
            local bestG, bestDelta
            for g = (blocker or n + 1) + 1, n + 1 do
                local a, b = route[g - 1].loc, route[g] and route[g].loc
                local delta = dist(a, here) + (b and (dist(here, b) - dist(a, b)) or 0) - removeGain
                if delta < -1 and (not bestDelta or delta < bestDelta) then bestG, bestDelta = g, delta end
            end
            if bestG then
                -- The steps it jumps over that wait for it (or for one of those) come along.
                local moving, carried = {[step.task.id] = true}, {}
                for k = i + 1, bestG - 1 do
                    if needs(route[k].task, moving, present) then
                        moving[route[k].task.id] = true
                        carried[#carried + 1] = route[k]
                    end
                end
                local candidate = {}
                for k = 1, n do
                    if not moving[route[k].task.id] then candidate[#candidate + 1] = route[k] end
                    if k == bestG - 1 then candidate[#candidate + 1] = step end
                end
                local ok = true
                for _, c in ipairs(carried) do
                    if not insertCheapest(start, candidate, c, present) then ok = false break end
                end
                if ok and #candidate == n and routeCost(start, candidate) < routeCost(start, route) - 1
                    and isValid(candidate, present) then
                    for k = 1, n do route[k] = candidate[k] end
                    improved = true
                    i = i - 1 -- something new sits here now
                end
            end
        end
        i = i + 1
    end
    return improved
end

-- 2-opt: reverse a stretch of the route when that uncrosses it. This is what fixes a route that
-- heads off one way first and has to come all the way back for something it passed at the start
-- (Or-opt alone can't, when the skipped work is more than a few steps long). A reversal that would
-- put a step before something it needs is skipped.
local function reverse(start, route, present)
    local n = #route
    local improved = false
    local function loc(k) if k == 0 then return start end return route[k] and route[k].loc end
    for i = 1, n - 1 do
        ns.Yield()
        for e = i + 1, n do
            local a, first, last, b = loc(i - 1), loc(i), loc(e), loc(e + 1)
            local delta = dist(a, last) - dist(a, first)
            if b then delta = delta + dist(first, b) - dist(last, b) end
            if delta < -1 and reverseValid(route, i, e, present) then
                -- Costs can differ by direction (flight paths): add what walking the stretch backwards costs.
                for k = i, e - 1 do delta = delta + dist(loc(k + 1), loc(k)) - dist(loc(k), loc(k + 1)) end
                if delta < -1 then
                    for k = 0, math.floor((e - i - 1) / 2) do
                        route[i + k], route[e - k] = route[e - k], route[i + k]
                    end
                    improved = true
                end
            end
        end
    end
    return improved
end

-- A pickup, hand-in or objective where you're standing is done first: it costs nothing now, and leaving
-- it for later means coming back (or, for a pickup, not having the quest while you're among its mobs).
-- Standing on a quest's items while the route sends you 100 yd away first reads as a mistake (Threat
-- from Below), even when the yards come out about even.
local HERE = 100
local HERE_KINDS = {pickup = true, turnin = true, objective = true}

-- Where a step can be done within HERE of you: the place the route chose, else the nearest of its other
-- places. nil when none is that close.
local function hereSpot(start, step)
    if step.loc.inst == start.inst and Geo.Straight(start, step.loc) <= HERE then return step.loc end
    local best, bestD
    for _, c in ipairs(step.task.candidates or {}) do
        if c.inst == start.inst then
            local d = Geo.Straight(start, c)
            if d <= HERE and (not bestD or d < bestD) then best, bestD = c, d end
        end
    end
    return best
end

local function hereFirst(start, route, present)
    local moved = 0
    local i = 1
    while i <= #route do
        local step = route[i]
        local spot = HERE_KINDS[step.task.kind] and hereSpot(start, step)
        -- Not a quest you can only take at a level you reach later on the route.
        if spot and i > moved + 1 and not step.task.follows and not step.task.unlockedAt
            and not Planner.Joined(route, i + 1) then
            local candidate = {}
            for j = 1, moved do candidate[#candidate + 1] = route[j] end
            local here = step.loc == spot and step or {}
            if here ~= step then
                for k, v in pairs(step) do here[k] = v end
                here.loc = spot
            end
            candidate[#candidate + 1] = here
            for j = moved + 1, #route do if j ~= i then candidate[#candidate + 1] = route[j] end end
            if isValid(candidate, present) then
                route = candidate
                moved = moved + 1
            end
        elseif spot and i == moved + 1 then
            if step.loc ~= spot then
                local here = {}
                for k, v in pairs(step) do here[k] = v end
                here.loc = spot
                route[i] = here
            end
            moved = moved + 1
        end
        i = i + 1
    end
    return route
end

-- A quest that's complete, whose hand-in is a short walk from you, is handed in before the route leaves:
-- standing in Thunder Bluff with Un'Goro Soil done, the shortest route flew to Feralas first and came
-- back for it 36 stops later, because the yards came out about even either way. Handing in now costs a
-- short walk, and the XP (and the follow-ups it opens) come at once instead of hours later.
Planner.NEAR_READY = 400 -- yards from you

-- Where a ready hand-in can be done within NEAR_READY of you, or nil.
local function nearSpot(start, step)
    local best, bestD
    if step.loc.inst == start.inst then
        local d = Geo.Straight(start, step.loc)
        if d <= Planner.NEAR_READY then best, bestD = step.loc, d end
    end
    for _, c in ipairs(step.task.candidates or {}) do
        if c.inst == start.inst then
            local d = Geo.Straight(start, c)
            if d <= Planner.NEAR_READY and (not bestD or d < bestD) then best, bestD = c, d end
        end
    end
    return best
end

-- Moves the complete hand-ins near you to the front, nearest first from where you are, each with the
-- steps that must come straight after it (the follow-up you pick up from the same NPC). Returns the
-- route and how many steps now lead it that way (0 when none).
local function readyFirst(start, route, present)
    local blocks = {}
    for i, step in ipairs(route) do
        local t = step.task
        if t.kind == "turnin" and t.ready and not (t.follows and present[t.follows]) and not t.unlockedAt then
            local spot = nearSpot(start, step)
            if spot then blocks[#blocks + 1] = {id = t.id, spot = spot} end
        end
    end
    if #blocks == 0 then return route, 0 end
    local lead, cur = 0, start
    while #blocks > 0 do
        -- The nearest from where the last hand-in left you.
        local pick, pickD
        for k, b in ipairs(blocks) do
            local d = Geo.Straight(cur, b.spot)
            if not pickD or d < pickD then pick, pickD = k, d end
        end
        local b = table.remove(blocks, pick)
        local at
        for i = lead + 1, #route do if route[i].task.id == b.id then at = i break end end
        if at then
            local last = at
            while Planner.Joined(route, last + 1) do last = last + 1 end
            local candidate = {}
            for j = 1, lead do candidate[#candidate + 1] = route[j] end
            local step = route[at]
            if step.loc ~= b.spot then
                local moved = {}
                for k, v in pairs(step) do moved[k] = v end
                moved.loc = b.spot
                step = moved
            end
            candidate[#candidate + 1] = step
            for j = at + 1, last do candidate[#candidate + 1] = route[j] end
            for j = lead + 1, #route do
                if j < at or j > last then candidate[#candidate + 1] = route[j] end
            end
            if isValid(candidate, present) then
                route = candidate
                lead = lead + (last - at + 1)
                cur = b.spot
            end
        end
    end
    return route, lead
end

---hereFirst on a finished route: the steps added or moved after planning (XP order, farming, quests
---you level into) can leave a pickup, hand-in or objective where you stand further down. Returns the route and
---whether anything moved.
function Planner.HereFirst(start, route)
    local present = {}
    for _, step in ipairs(route) do present[step.task.id] = true end
    local before = {}
    for i, step in ipairs(route) do before[i] = step end
    local after = hereFirst(start, (readyFirst(start, route, present)), present)
    for i, step in ipairs(after) do if before[i] ~= step then return after, true end end
    return after, false
end

---@param start table point where the player is now
---@param tasks table[] tasks (see top of file); tasks without candidates are ignored
---@return table[] route
-- Where the last plan sent you first stays first unless the new plan is clearly better: as you move,
-- two nearly equal routes would otherwise swap places on every re-plan (Khan Dez'hepah, then Portals
-- of the Legion, then Khan Dez'hepah again).
-- The share is of the route's walking on this continent only: a hand-in on another continent counts as
-- a flat 50,000 yards, and 3% of that kept Kargath first while a hand-in 200 yd away waited until you
-- had crossed Badlands and come back. Never more than KEEP_FIRST_MAX extra, however long the route.
Planner.KEEP_FIRST_SLACK = 0.03 -- of the route's cost ...
Planner.KEEP_FIRST_MIN = 150    -- ... or this many yards, whichever is more
Planner.KEEP_FIRST_MAX = 300    -- ... but at most this many

-- The route's cost without the legs that cross to another continent.
local function landCost(start, route)
    local total, prev = 0, start
    for i = 1, #route do
        local loc = route[i].loc
        if loc.inst == prev.inst then total = total + dist(prev, loc) end
        prev = loc
    end
    return total
end

local function keepFirst(start, route, present, id)
    if not id or not route[1] or route[1].task.id == id then return route end
    local at
    for i, step in ipairs(route) do if step.task.id == id then at = i break end end
    if not at then return route end
    -- It and anything that must follow it straight away move together.
    local last = at
    while Planner.Joined(route, last + 1) do last = last + 1 end
    local candidate = {}
    for i = at, last do candidate[#candidate + 1] = route[i] end
    for i = 1, #route do if i < at or i > last then candidate[#candidate + 1] = route[i] end end
    if not isValid(candidate, present) then return route end
    local cost, other = routeCost(start, route), routeCost(start, candidate)
    local slack = math.min(Planner.KEEP_FIRST_MAX,
        math.max(Planner.KEEP_FIRST_MIN, landCost(start, route) * Planner.KEEP_FIRST_SLACK))
    if other <= cost + slack then return candidate end
    return route
end

Planner.SEED_NEW_SHARE = 0.2 -- more new steps than this share of the route: also plan from scratch
Planner.SEED_MOVED = 1000    -- yards from the old route's first step: also plan from scratch

-- The last plan's order as a starting route: its steps that are still there, in the same order, each at
-- its nearest place, and the new ones put in where they add the least travel (after what they wait
-- for). nil when nothing of it is left, or it no longer keeps every rule. Re-planning from it is much
-- quicker than from scratch: after a few yards walked or one quest done, most of the order still holds.
local function fromSeed(start, tasks, present, seed)
    local byId = {}
    for _, t in ipairs(tasks) do byId[t.id] = t end
    local route, placed = {}, {}
    local function nearest(t, from)
        local best, bestD = t.candidates[1], nil
        for _, c in ipairs(t.candidates) do
            local d = dist(from, c)
            if not bestD or d < bestD then best, bestD = c, d end
        end
        return best
    end
    local cur, kept = start, 0
    for _, id in ipairs(seed) do
        local t = byId[id]
        if t and not placed[id] then
            kept = kept + 1
            local loc = nearest(t, cur)
            route[#route + 1] = {task = t, loc = loc}
            placed[id] = true
            cur = loc
        end
    end
    if #route == 0 then return nil end
    local function insert(t)
        local n = #route
        local pos = {}
        for k = 1, n do pos[route[k].task.id] = k end
        local earliest, latest = 1, n + 1
        for _, dep in ipairs(t.after or {}) do
            if present[dep] and pos[dep] and pos[dep] + 1 > earliest then earliest = pos[dep] + 1 end
        end
        if t.follows and present[t.follows] then earliest, latest = pos[t.follows] + 1, pos[t.follows] + 1 end
        local me = {[t.id] = true}
        for k = 1, n do
            if needs(route[k].task, me, present) and k < latest then latest = k end
        end
        local bestAt, bestLoc, bestCost
        for p = earliest, latest do
            if (t.follows and present[t.follows]) or not joinedAt(route, p, present) then
                local prev = p == 1 and start or route[p - 1].loc
                local nextLoc = route[p] and route[p].loc
                for _, c in ipairs(t.candidates) do
                    local cost = dist(prev, c) + (nextLoc and (dist(c, nextLoc) - dist(prev, nextLoc)) or 0)
                    if not bestCost or cost < bestCost then bestAt, bestLoc, bestCost = p, c, cost end
                end
            end
        end
        if not bestAt then return false end
        table.insert(route, bestAt, {task = t, loc = bestLoc})
        return true
    end
    local pending = {}
    for _, t in ipairs(tasks) do if not placed[t.id] then pending[#pending + 1] = t end end
    while #pending > 0 do
        ns.Yield()
        local rest, progress = {}, false
        for _, t in ipairs(pending) do
            local ready = not (t.follows and present[t.follows] and not placed[t.follows])
            for _, dep in ipairs(t.after or {}) do
                if present[dep] and not placed[dep] then ready = false break end
            end
            if ready then
                if not insert(t) then return nil end
                placed[t.id], progress = true, true
            else
                rest[#rest + 1] = t
            end
        end
        if not progress then return nil end
        pending = rest
    end
    if not isValid(route, present) then return nil end
    return route, #tasks - kept
end

---@param keep string? the task id the last plan started with (kept first unless clearly worse)
---@param seed string[]? the last plan's task ids in order: planning starts from that order when it still fits
function Planner.Plan(start, tasks, keep, seed)
    local usable, present = {}, {}
    for _, t in ipairs(tasks) do
        if t.candidates and #t.candidates > 0 then
            usable[#usable + 1] = t
            present[t.id] = true
        end
    end
    -- Deterministic order so the same quest log always gives the same plan.
    table.sort(usable, function(a, b) return a.id < b.id end)

    dist = memoDistance()
    local function improve(route, passes, from, pres)
        from, pres = from or start, pres or present
        for _ = 1, passes or 25 do
            ns.Yield()
            local a = reselectCandidates(from, route)
            local b = relocate(from, route, pres)
            local c = reverse(from, route, pres)
            -- The costlier move, once the others have nothing left to try.
            if not a and not b and not c and not carry(from, route, pres) then break end
        end
        return route
    end
    -- Nearest-first, then improved. That can settle on a route that starts in the wrong place (the
    -- nearest work first, leaving a far area to cross back to later), so also try starting with
    -- work in each of the other places you could go first, and keep the shortest.
    local seeded, added
    if seed then seeded, added = fromSeed(start, usable, present, seed) end
    local route, best
    if seeded then
        -- From the last plan's order (which already had the other starts weighed), improved. When much
        -- has changed (many new steps, or you're somewhere else entirely: a hearthstone, a flight), a
        -- fresh nearest-first route too, quickly improved, in case that order no longer suits.
        route = improve(seeded)
        best = routeCost(start, route)
        if added > #usable * Planner.SEED_NEW_SHARE
            or (seeded[1] and (seeded[1].loc.inst ~= start.inst or Geo.Straight(start, seeded[1].loc) > Planner.SEED_MOVED)) then
            local fresh = improve(greedy(start, usable, present), QUICK_PASSES)
            local c = routeCost(start, fresh)
            if c < best - 1 then route, best = improve(fresh), c end
        end
    else
        route = improve(greedy(start, usable, present))
        best = routeCost(start, route)
        -- The other starts get a quick improvement only; the winner gets the full one.
        local winner
        for _, first in ipairs(firstChoices(start, usable, present)) do
            local other = improve(greedy(start, usable, present, first), QUICK_PASSES)
            local c = routeCost(start, other)
            if c < best - 1 then route, best, winner = other, c, true end
        end
        if winner then route = improve(route) end
    end
    route = keepFirst(start, route, present, keep)
    -- Complete hand-ins a short walk away first; the rest is improved again from where they leave you
    -- (a follow-up handed in nearby can now come next too).
    local lead
    route, lead = readyFirst(start, route, present)
    if lead > 0 and lead < #route then
        local rest, restPresent = {}, {}
        for i = lead + 1, #route do
            rest[#rest + 1] = route[i]
            restPresent[route[i].task.id] = true
        end
        rest = improve(rest, nil, route[lead].loc, restPresent)
        for i = 1, #rest do route[lead + i] = rest[i] end
    end
    dist, distRows = Geo.Distance, nil
    route = hereFirst(start, route, present)

    local prev = start
    for i = 1, #route do
        local cost, fromNode, toNode = Geo.Leg(prev, route[i].loc)
        route[i].travel = cost
        route[i].flight = fromNode and {from = fromNode, to = toNode} or nil
        prev = route[i].loc
    end
    return route
end

---Merges consecutive steps that happen in the same spot into "stops", which is what the player sees.
---@return table[] stops {loc, steps = {...}, travel, flight?, danger?}
function Planner.GroupIntoStops(route, radius)
    radius = radius or 90
    local stops = {}
    for _, step in ipairs(route) do
        local last = stops[#stops]
        -- A step marked `alone` (the run back to your corpse) is a stop of its own.
        if last and last.loc.inst == step.loc.inst and Geo.Straight(last.loc, step.loc) <= radius
            and not step.task.alone and not last.steps[1].task.alone then
            last.steps[#last.steps + 1] = step
        else
            stops[#stops + 1] = {loc = step.loc, steps = {step}, travel = step.travel, flight = step.flight,
                danger = step.danger}
        end
    end
    return stops
end
