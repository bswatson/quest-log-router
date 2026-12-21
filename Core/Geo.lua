-- Quest Log Router: geometry helpers. Pure Lua, no WoW API calls, so it can be tested outside the game.
-- A "point" is {x = yards, y = yards, inst = instance/continent id}.
local _, ns = ...

local Geo = {}
ns.Geo = Geo

-- Long computations call ns.Yield() as they go. Outside the game (tests) it does nothing; QuestLogRouter.lua
-- replaces it with one that pauses the background job once it has used its share of the frame.
ns.Yield = ns.Yield or function() end

-- Travelling between continents means boats, zeppelins or flights. We cannot measure that, so it
-- is given one large flat cost: always worse than anything on the current continent.
Geo.CROSS_CONTINENT_COST = 50000

local sqrt = math.sqrt

-- Flight paths. Every cost in Quest Log Router is in "ground yards": how far you could travel on foot (or
-- mounted) in the same time. A flight's cost is its time converted to ground yards.
Geo.FLY_SPEED = 31          -- yards per second on a flight path, in a straight line
Geo.FLIGHT_PATH_FACTOR = 1.3  -- flight routes bend around terrain and hop through nodes
Geo.FLIGHT_OVERHEAD = 25    -- seconds: talking to the flight master, take-off and landing
Geo.groundSpeed = 7         -- yards per second on the ground (running); raised when you are mounted
Geo.HEARTH_SECONDS = 25     -- a hearthstone: the cast and the loading screen

local function straight(a, b)
    local dx, dy = a.x - b.x, a.y - b.y
    return sqrt(dx * dx + dy * dy)
end
Geo.Straight = straight

-- [inst] = list of known flight masters {x, y, inst, name}
local network = {}
-- point -> {node1, node2}: the two closest flight masters, cached per point table
local nearCache = setmetatable({}, {__mode = "k"})

---Sets the flight masters you know. `nodes` is a list of points with a `name`.
---Pass nil or {} to plan on foot only.
function Geo.SetFlightNetwork(nodes)
    network = {}
    for _, n in ipairs(nodes or {}) do
        local list = network[n.inst]
        if not list then list = {}; network[n.inst] = list end
        list[#list + 1] = n
    end
    nearCache = setmetatable({}, {__mode = "k"})
end

---Adds one flight master to the ones you know: one the route has you learn, so legs after it can fly
---there. Take it away again with Geo.RemoveFlightNode.
function Geo.AddFlightNode(n)
    local list = network[n.inst]
    if not list then list = {}; network[n.inst] = list end
    list[#list + 1] = n
    nearCache = setmetatable({}, {__mode = "k"})
    return n
end

function Geo.RemoveFlightNode(n)
    local list = network[n.inst] or {}
    for i = #list, 1, -1 do
        if list[i] == n then table.remove(list, i) end
    end
    if #list == 0 then network[n.inst] = nil end
    nearCache = setmetatable({}, {__mode = "k"})
end

---The flight masters you know on continent `inst` (the list Geo.SetFlightNetwork was given).
function Geo.FlightNodes(inst)
    return network[inst] or {}
end

function Geo.SetGroundSpeed(yardsPerSecond)
    if yardsPerSecond and yardsPerSecond > 0 and yardsPerSecond ~= Geo.groundSpeed then
        Geo.groundSpeed = yardsPerSecond
        nearCache = setmetatable({}, {__mode = "k"})
    end
end

---Cost in ground yards of flying between two flight masters.
function Geo.FlightCost(from, to)
    local seconds = straight(from, to) * Geo.FLIGHT_PATH_FACTOR / Geo.FLY_SPEED + Geo.FLIGHT_OVERHEAD
    return seconds * Geo.groundSpeed
end

local function nearestNodes(p)
    local cached = nearCache[p]
    if cached then return cached end
    local list = network[p.inst]
    local best1, d1, best2, d2
    if list then
        for i = 1, #list do
            local n = list[i]
            local d = straight(p, n)
            if not d1 or d < d1 then
                best2, d2, best1, d1 = best1, d1, n, d
            elseif not d2 or d < d2 then
                best2, d2 = n, d
            end
        end
    end
    cached = {best1, best2}
    nearCache[p] = cached
    return cached
end

---The cheapest way from a to b: on foot, or walking to a flight master, flying, and walking on.
---@return number cost ground yards
---@return table? fromNode flight master to fly from, when flying is quicker
---@return table? toNode flight master to land at
function Geo.Leg(a, b)
    -- Your hearthstone's destination (a point marked `hearth`): the same short cast from anywhere.
    if b.hearth then return Geo.HEARTH_SECONDS * Geo.groundSpeed end
    if a.inst ~= b.inst then
        return Geo.CROSS_CONTINENT_COST
    end
    local best = straight(a, b)
    if not network[a.inst] or best < Geo.FLIGHT_OVERHEAD * Geo.groundSpeed then
        return best
    end
    local fromNode, toNode
    local na, nb = nearestNodes(a), nearestNodes(b)
    for i = 1, 2 do
        local x = na[i]
        if x then
            local toX = straight(a, x)
            if toX < best then
                for j = 1, 2 do
                    local y = nb[j]
                    if y and y ~= x then
                        local cost = toX + Geo.FlightCost(x, y) + straight(y, b)
                        if cost < best then best, fromNode, toNode = cost, x, y end
                    end
                end
            end
        end
    end
    return best, fromNode, toNode
end

---@return number ground yards (see Geo.Leg)
function Geo.Distance(a, b)
    return (Geo.Leg(a, b))
end

---Groups points that lie within `radius` yards of a cluster's centre.
---Returns clusters sorted by size (largest first): {x, y, inst, count}.
---Greedy single pass, which is plenty for a few hundred spawn points.
-- Spawn lists are cached by the data layer, so the same table comes back each time: cluster it once.
local clusterCache = setmetatable({}, {__mode = "k"})

function Geo.Cluster(points, radius)
    local byRadius = clusterCache[points]
    if byRadius and byRadius[radius] then return byRadius[radius] end
    local clusters = {}
    local r2 = radius * radius
    for i = 1, #points do
        local p = points[i]
        local home
        for c = 1, #clusters do
            local cl = clusters[c]
            if cl.inst == p.inst then
                local dx, dy = cl.x - p.x, cl.y - p.y
                if dx * dx + dy * dy <= r2 then
                    home = cl
                    break
                end
            end
        end
        if home then
            local n = home.count + 1
            home.x = home.x + (p.x - home.x) / n
            home.y = home.y + (p.y - home.y) / n
            home.count = n
        else
            clusters[#clusters + 1] = {x = p.x, y = p.y, inst = p.inst, count = 1, areaId = p.areaId, dungeon = p.dungeon}
        end
    end
    table.sort(clusters, function(a, b) return a.count > b.count end)
    if not byRadius then byRadius = {}; clusterCache[points] = byRadius end
    byRadius[radius] = clusters
    return clusters
end

---Picks the places worth considering for one objective: the densest clusters, plus the single
---spawn closest to `near` (so a lone nearby spawn is never ignored in favour of a big camp far away).
function Geo.CandidateLocations(points, near, radius, maxCandidates)
    if #points == 0 then return {} end
    local clusters = Geo.Cluster(points, radius or 120)
    local out = {}
    -- A cluster of one spawn is only interesting if nothing bigger exists.
    local biggest = clusters[1].count
    for i = 1, #clusters do
        if #out >= (maxCandidates or 3) then break end
        local c = clusters[i]
        if c.count >= math.min(3, biggest) then
            out[#out + 1] = c
        end
    end
    if near then
        local best, bestD
        for i = 1, #clusters do
            local d = Geo.Distance(near, clusters[i])
            if not bestD or d < bestD then best, bestD = clusters[i], d end
        end
        local already = false
        for i = 1, #out do if out[i] == best then already = true end end
        if best and not already then out[#out + 1] = best end
    end
    return out
end

---Nearest of `candidates` to point p, and its distance.
function Geo.Nearest(p, candidates)
    local best, bestD
    for i = 1, #candidates do
        local d = Geo.Distance(p, candidates[i])
        if not bestD or d < bestD then best, bestD = candidates[i], d end
    end
    return best, bestD
end
