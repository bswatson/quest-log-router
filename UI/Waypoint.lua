-- Quest Log Router: hands your route to the addons that draw the way there.
--
-- Shortest Path Forever: when you click a stop, Quest Log Router hands it the route from there on. Each stop is
-- held: reaching it doesn't move guidance on, finishing what's there does (the next plan drops it). While it is
-- guiding that route, every new plan is handed over again, so the route always matches the plan: stops
-- the plan adds (a follow-up quest you'll pick up on the way, a quest that just became doable) join it,
-- and stops it drops leave it. Shortest Path Forever keeps its place when nothing really moved. When you
-- reach the route's last stop, the route goes on with the next plan's stops. If you cancel it, or pick
-- somewhere else, Quest Log Router stops handing it routes until you click a stop again.
--
-- TomTom (optional): a waypoint on your next stop, moved on as stops are done. Only Quest Log Router's own
-- waypoint is ever removed: ones you set yourself are left alone.
local _, ns = ...

local Waypoint = {}
ns.Waypoint = Waypoint

local VERBS = {pickup = "Pick up", turnin = "Hand in", objective = "Do", dungeon = "Dungeon", trainer = "Train",
    flightpath = "Flight path", hearth = "Hearth to", bank = "Bank"}

---"Quest Log Router - Hand in: Wanted: Gnoll Leaders (+1 more)".
function Waypoint.Title(stop)
    local first = stop.steps and stop.steps[1]
    if not first then return "Quest Log Router: next stop" end
    local t = first.task
    if t.kind == "corpse" then return "Quest Log Router - " .. tostring(t.name) end
    local title = "Quest Log Router - " .. (VERBS[t.kind] or "Go") .. ": " .. tostring(t.name or "?")
    if #stop.steps > 1 then title = title .. " (+" .. (#stop.steps - 1) .. " more)" end
    return title
end

---A stop as a map id and 0-1 coordinates.
local function mapPoint(stop)
    if not stop or not stop.loc then return nil end
    local map = stop.map or ns.Source.UiMapFor(stop.loc.areaId)
    local x, y = stop.x, stop.y
    if not x then
        local zx, zy = ns.Source.ToZone(stop.loc)
        if zx then x, y = zx / 100, zy / 100 end
    end
    if map and x then return map, x, y end
end

---------------------------------------------------------------------------------------------------
-- Shortest Path Forever
---------------------------------------------------------------------------------------------------

local following = false -- you asked Quest Log Router to guide you, and haven't cancelled it
local sentKey           -- what was last handed over, so an unchanged plan isn't sent again
local anchorId          -- the first step of the stop you clicked, when it wasn't stop 1: guidance starts there

Waypoint.MAX_ROUTE = 64 -- the most stops Shortest Path Forever takes in one route
Waypoint.HOLD_RADIUS = 60 -- yards: within this of a stop you're there (when the game has no quest area for it)

---The plan's stops from `first` on (the whole route, up to MAX_ROUTE), as Shortest Path Forever takes them.
function Waypoint.Route(stops, first)
    local route = {}
    first = first or 1
    for i = first, math.min(#stops, first + Waypoint.MAX_ROUTE - 1) do
        local s = stops[i]
        -- A hearthstone trip isn't a place to walk to: guidance stops before it.
        if s.steps and s.steps[1] and s.steps[1].task.kind == "hearth" then break end
        local map, x, y = mapPoint(s)
        if not map then break end
        local questIDs, seen = {}, {}
        for _, step in ipairs(s.steps or {}) do
            local id = step.task.questId
            if id and not seen[id] then seen[id] = true; questIDs[#questIDs + 1] = id end
        end
        -- No quests (a flight master, a dungeon entrance): no list at all. Shortest Path Forever refuses
        -- the whole route over one empty list.
        -- hold: Shortest Path Forever stays on a stop when you reach it, instead of moving on as soon as you
        -- touch it. Quest Log Router moves it on: once the stop's work is done the plan drops it, and the new route
        -- is handed over. Inside the stop's quest area its guidance pauses while you work.
        route[#route + 1] = {map = map, x = x, y = y, title = Waypoint.Title(s), questIDs = #questIDs > 0 and questIDs or nil,
            hold = true, radius = Waypoint.HOLD_RADIUS}
    end
    return route
end

local function routeKey(route)
    local parts = {}
    for i, p in ipairs(route) do
        parts[i] = string.format("%d:%.3f:%.3f:%s:%s", p.map, p.x, p.y, p.title, table.concat(p.questIDs or {}, ","))
    end
    return table.concat(parts, "|")
end

local function send(route)
    if #route == 0 or not ns.Providers.Guide(route) then return false end
    sentKey = routeKey(route)
    return true
end

local function stepKey(step)
    local t = step and step.task
    if not t then return nil end
    return t.id or (tostring(t.kind) .. ":" .. tostring(t.questId) .. ":" .. tostring(t.name))
end

-- Which stop guidance starts at: the one you clicked, for as long as it's in the plan; stop 1 otherwise.
local function startIndex(stops, forget)
    if not anchorId then return 1 end
    for i, stop in ipairs(stops) do
        for _, step in ipairs(stop.steps or {}) do
            if stepKey(step) == anchorId then return i end
        end
    end
    -- Done (or no longer planned): back to the start of the route. Only a new plan decides that.
    if forget then anchorId = nil end
    return 1
end

---The stop guidance starts at now (1 unless you clicked a later one), or nil when not guiding.
function Waypoint.GuidedFrom(stops)
    if not following then return nil end
    return startIndex(stops or {})
end

---Guides you from stop `first` on (a click on a stop). Returns false when Shortest Path Forever isn't
---there to do it. Starting past stop 1 skips the stops before it, and says so.
function Waypoint.Guide(stops, first)
    first = first or 1
    if not send(Waypoint.Route(stops, first)) then return false end
    following = true
    local stop = stops[first]
    anchorId = first > 1 and stop and stop.steps and stepKey(stop.steps[1]) or nil
    if first > 1 then
        ns.Print(string.format("guiding from stop %d; %s skipped. Click stop 1 to guide the whole route.",
            first, first == 2 and "stop 1" or ("stops 1-" .. (first - 1))))
    end
    if ns.UI and ns.UI.Render then ns.UI.Render() end
    if ns.Guide and ns.Guide.Update then ns.Guide.Update() end
    return true
end

function Waypoint.Following() return following end

---After each plan: keep the route Shortest Path Forever is guiding the same as the plan.
function Waypoint.Sync(plan)
    if not following or not plan or plan.error or not plan.stops then return end
    local guided = ns.Providers.GuidedStop()
    if not guided then
        local reason = ns.Providers.GuideEnded()
        -- You reached the last stop: carry on with the new plan. Anything else ended it on purpose.
        if reason ~= "arrived" then
            following, sentKey = false, nil
            return
        end
        sentKey = nil
    end
    local route = Waypoint.Route(plan.stops, startIndex(plan.stops, true))
    if #route == 0 or routeKey(route) == sentKey then return end
    send(route)
end

---------------------------------------------------------------------------------------------------
-- TomTom
---------------------------------------------------------------------------------------------------

local current -- {uid = TomTom's handle, key = what it points at}

-- The real TomTom only: Shortest Path Forever's stand-in for it would turn this waypoint into a one-stop
-- journey that replaces the whole route Quest Log Router handed it.
local function tomtom() return ns.Providers.TomTom() end

function Waypoint.Clear()
    local tt = tomtom()
    if current and tt and type(tt.RemoveWaypoint) == "function" then
        pcall(tt.RemoveWaypoint, tt, current.uid)
    end
    current = nil
end

---Points TomTom at the plan's first stop. Does nothing when the stop hasn't changed.
function Waypoint.UpdateTomTom(plan)
    local tt = tomtom()
    if not tt then current = nil; return end
    if not ns.settings.tomtom or not plan or plan.error then return Waypoint.Clear() end
    local stop = plan.stops and plan.stops[1]
    if stop and stop.steps and stop.steps[1] and stop.steps[1].task.kind == "hearth" then return Waypoint.Clear() end
    local map, x, y = mapPoint(stop)
    if not map then return Waypoint.Clear() end
    local title = Waypoint.Title(stop)
    -- Reached by flight: point at the flight master first (the plan drops the flight once you're in the air).
    local from = stop.flight and stop.flight.from
    if from and from.map and from.mapX then
        map, x, y = from.map, from.mapX, from.mapY
        title = "Quest Log Router - Fly: " .. tostring(from.name) .. " to " .. tostring(stop.flight.to and stop.flight.to.name)
    end
    local key = string.format("%d:%.3f:%.3f:%s", map, x, y, title)
    if current and current.key == key then return end
    Waypoint.Clear()
    local ok, uid = pcall(tt.AddWaypoint, tt, map, x, y,
        {title = title, from = "Quest Log Router", persistent = false, minimap = true, world = true, crazy = true})
    if ok and uid then current = {uid = uid, key = key} end
end

---Called with every new plan.
function Waypoint.Update(plan)
    Waypoint.Sync(plan)
    Waypoint.UpdateTomTom(plan)
end
