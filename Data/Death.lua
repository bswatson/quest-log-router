-- Quest Log Router: dead or a ghost.
-- Dead, nothing on the route can be done until you're alive again: the route starts with getting back to
-- your body. As a ghost, the plan starts from your corpse (that's where you'll be alive again), not from
-- the graveyard, and the first stop is the run back.
local _, ns = ...

local Death = {}
ns.Death = Death

local MAX_PARENT_MAPS = 4 -- zone -> continent: where to look for the corpse when it isn't in your zone

---"ghost" (released, running back), "dead" (lying there, not released yet), or nil when alive.
function Death.State()
    if UnitIsGhost and UnitIsGhost("player") then return "ghost" end
    if UnitIsDeadOrGhost and UnitIsDeadOrGhost("player") then
        -- A Hunter's Feign Death isn't death.
        if UnitIsFeignDeath and UnitIsFeignDeath("player") then return nil end
        return "dead"
    end
    return nil
end

---Where your corpse lies, as a world point, while you're a ghost; nil otherwise or when the game won't
---say (it only gives the corpse on a map that holds it: your zone, then the maps above it).
function Death.Corpse()
    if Death.State() ~= "ghost" then return nil end
    if not (C_DeathInfo and C_DeathInfo.GetCorpseMapPosition and C_Map and C_Map.GetBestMapForUnit) then return nil end
    local map = C_Map.GetBestMapForUnit("player")
    for depth = 0, MAX_PARENT_MAPS do
        if not map then break end
        local pos = C_DeathInfo.GetCorpseMapPosition(map)
        local x, y
        if pos and pos.GetXY then x, y = pos:GetXY() end
        if x and y and (x > 0 or y > 0) then
            local world = ns.Source.MapToWorld(map, x, y)
            if world then
                -- Found on your own zone's map: it's in your zone.
                world.areaId = ns.Source.AreaAt and ns.Source.AreaAt(world)
                    or (depth == 0 and ns.Source.CurrentAreaId()) or nil
                return world
            end
        end
        local info = C_Map.GetMapInfo and C_Map.GetMapInfo(map)
        map = info and info.parentMapID ~= 0 and info.parentMapID or nil
    end
    return nil
end

---What the planner needs: {state, corpse?, here?}, or nil when you're alive.
function Death.Info()
    local state = Death.State()
    if not state then return nil end
    local here = ns.Source.PlayerPosition()
    if here then here.areaId = ns.Source.CurrentAreaId() end
    if state == "dead" then return {state = state, corpse = here, here = here} end
    return {state = state, corpse = Death.Corpse(), here = here}
end
