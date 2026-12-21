-- Quest Log Router: your hearthstone, as a way to travel.
-- Where it takes you: the game only names your bind location (GetBindLocation), so the spot is saved
-- when you bind at an innkeeper (HEARTHSTONE_BOUND) and again each time you land from a hearth. Until
-- then, a flight path named after it ("Rog'mar, Riverglades" for Rog'mar) stands in for it.
local _, ns = ...

local Hearth = {}
ns.Hearth = Hearth

Hearth.ITEM = 6948          -- Hearthstone
Hearth.SPELL = 8690         -- its cast
Hearth.SECONDS = 25         -- the 10 s cast plus the loading screen
local LANDED_AFTER = 5      -- seconds after the cast ends: you've landed (timers wait out the loading screen)
local MOVED = 200           -- yards: a cast that moved you this far took you home

local function store()
    QuestLogRouterDB.hearth = QuestLogRouterDB.hearth or {}
    return QuestLogRouterDB.hearth
end

function Hearth.BindName()
    local name = GetBindLocation and GetBindLocation()
    if type(name) == "string" and name ~= "" then return name end
    return nil
end

---Is a hearthstone in your bags?
function Hearth.Have()
    local count = (C_Item and C_Item.GetItemCount and C_Item.GetItemCount(Hearth.ITEM))
        or (GetItemCount and GetItemCount(Hearth.ITEM)) or 0
    return count > 0
end

---Seconds until it can be used again (0 when ready).
function Hearth.CooldownLeft()
    local getCooldown = (C_Container and C_Container.GetItemCooldown) or GetItemCooldown
    if not getCooldown then return 0 end
    local start, duration = getCooldown(Hearth.ITEM)
    if not start or start == 0 or not duration then return 0 end
    return math.max(0, start + duration - GetTime())
end

---Saves where you stand as your bind location.
function Hearth.Record()
    local pos, name = ns.Source.PlayerPosition(), Hearth.BindName()
    if not pos or not name then return end
    -- The zone at that spot, from the map: right after a loading screen the current zone can still be the
    -- one you left (Camp Mojache recorded as in Searing Gorge).
    local areaId = (ns.Source.AreaAt and ns.Source.AreaAt(pos)) or ns.Source.CurrentAreaId()
    store().bind = {name = name, x = pos.x, y = pos.y, inst = pos.inst, areaId = areaId}
end

---Where your hearthstone takes you, as a world point with a `name`; nil when it can't tell.
function Hearth.Location()
    local name = Hearth.BindName()
    if not name then return nil end
    local b = store().bind
    if b and b.name == name then
        -- Older records can carry the wrong zone (see Hearth.Record): the map says which it is.
        local areaId = (ns.Source.AreaAt and ns.Source.AreaAt(b)) or b.areaId
        return {x = b.x, y = b.y, inst = b.inst, areaId = areaId, name = name}
    end
    -- A flight path named after it.
    local prefix = name .. ", "
    for _, n in pairs(QuestLogRouterDB.taxi or {}) do
        local nodeName = n.name or ""
        if nodeName == name or nodeName:sub(1, #prefix) == prefix then
            local p = ns.Source.MapToWorld(n.map, n.x, n.y)
            if p then
                p.areaId = p.areaId or (ns.Source.AreaAt and ns.Source.AreaAt(p))
                p.name = name
                return p
            end
        end
    end
    return nil
end

---Your hearthstone, when it's in your bags, ready, and Quest Log Router knows where it goes: {loc, name}.
function Hearth.Available()
    if not Hearth.Have() or Hearth.CooldownLeft() > 0 then return nil end
    local loc = Hearth.Location()
    if not loc then return nil end
    return {loc = loc, name = loc.name}
end

local castFrom
---UNIT_SPELLCAST_SUCCEEDED for the player.
function Hearth.Cast(spellId)
    if spellId ~= Hearth.SPELL then return end
    castFrom = ns.Source.PlayerPosition()
    C_Timer.After(LANDED_AFTER, ns.Safe("hearth", function()
        local here = ns.Source.PlayerPosition()
        if here and (not castFrom or castFrom.inst ~= here.inst or ns.Geo.Straight(castFrom, here) > MOVED) then
            Hearth.Record()
        end
        castFrom = nil
        ns.ScheduleRefresh(0)
    end))
end
