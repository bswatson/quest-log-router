-- Quest Log Router: every read of Questie / QuestieDB goes through this file, so if either addon changes its
-- internals, this is the only place that needs fixing.
--
-- Static data (quests, NPCs, objects, items, spawns) comes from QuestieDB's public API (LibQuestieDB),
-- asked for by name with GetLibQuestieDB (see questieDB below).
-- Player state (quest log progress, completed quests, eligibility checks, zone and map helpers) comes
-- from Questie's own modules, because Questie already tracks it and keeps it correct.
local _, ns = ...

local Source = {}
ns.Source = Source

local DB          -- LibQuestieDB
local QDB         -- Questie's QuestieDB module (IsDoable, IsComplete, IsTrivial, IsFriendlyToPlayer)
local ZoneDB, HBD, ActiveQuests, QuestieLib, QuestiePlayer
local QuestXP     -- optional: quest XP rewards

local MAX_NPC_SOURCES = 12   -- an item can drop from dozens of mobs; the first dozen is enough to find camps
local MAX_POINTS = 200        -- cap per objective: enough to find the camps, and cheap to convert and cluster

-- QuestieDB 1.1.12 (contract 6) hands its library to each addon that asks for it by name with
-- GetLibQuestieDB; the LibQuestieDB global is going away, and QuestieDB will tell players to update
-- addons that still read it. An older QuestieDB has only the global.
local QUESTIEDB_CONTRACT = 6
local library

local function questieDB()
    if library then return library end
    if type(GetLibQuestieDB) == "function" then
        -- Notices about names going away go to the error log, not chat; QuestieDB still prints a
        -- refused contract itself.
        local ok, lib = pcall(GetLibQuestieDB, QUESTIEDB_CONTRACT, "QuestLogRouter", function(message)
            if ns.LogError then ns.LogError("QuestieDB", message) end
        end)
        library = ok and type(lib) == "table" and lib or nil
    elseif type(LibQuestieDB) == "table" then
        library = LibQuestieDB
    end
    return library
end

function Source.IsReady()
    return type(Questie) == "table" and type(Questie.API) == "table" and Questie.API.isReady == true
        and type(QuestieLoader) == "table" and questieDB() ~= nil
end

---@return boolean ok, string? problem
function Source.Init()
    if not Source.IsReady() then return false, "Questie is not loaded yet" end
    DB = questieDB()
    local ok, err = pcall(function()
        QDB = QuestieLoader:ImportModule("QuestieDB")
        ZoneDB = QuestieLoader:ImportModule("ZoneDB")
        HBD = QuestieLoader:ImportModule("HBD")
        ActiveQuests = QuestieLoader:ImportModule("ActiveQuests")
        QuestieLib = QuestieLoader:ImportModule("QuestieLib")
        QuestiePlayer = QuestieLoader:ImportModule("QuestiePlayer")
    end)
    -- XP only sharpens the ranking of suggestions; without it they fall back to travel alone.
    pcall(function() QuestXP = QuestieLoader:ImportModule("QuestXP") end)
    if not ok then return false, tostring(err) end
    for name, fn in pairs({
        ["QuestieDB.IsDoable"] = QDB.IsDoable,
        ["QuestieDB.IsComplete"] = QDB.IsComplete,
        ["ZoneDB:GetUiMapIdByAreaId"] = ZoneDB.GetUiMapIdByAreaId,
        ["HBD:GetWorldCoordinatesFromZone"] = HBD.GetWorldCoordinatesFromZone,
        ["HBD:GetPlayerWorldPosition"] = HBD.GetPlayerWorldPosition,
        ["ActiveQuests.Iterate"] = ActiveQuests.Iterate,
        ["QuestieLib.GetEffectiveQuestLevel"] = QuestieLib.GetEffectiveQuestLevel,
    }) do
        if type(fn) ~= "function" then
            return false, "this Questie version has no " .. name .. " (Quest Log Router needs updating)"
        end
    end
    return true
end

---------------------------------------------------------------------------------------------------
-- Positions
---------------------------------------------------------------------------------------------------

local uiMapByArea = {}

local function uiMapFor(areaId)
    if not areaId then return nil end
    local m = uiMapByArea[areaId]
    if m == nil then
        m = ZoneDB:GetUiMapIdByAreaId(areaId) or false
        uiMapByArea[areaId] = m
    end
    return m or nil
end
Source.UiMapFor = uiMapFor

---Zone percentages (0-100) to a world point, or nil when the zone has no map data.
function Source.ToWorld(areaId, x, y)
    local uiMapId = uiMapFor(areaId)
    if not uiMapId then return nil end
    local wx, wy, inst = HBD:GetWorldCoordinatesFromZone(x / 100, y / 100, uiMapId)
    if not wx then return nil end
    return {x = wx, y = wy, inst = inst, areaId = areaId}
end

---Fractions (0-1) on any UiMap (a continent's flight map, for instance) to a world point.
function Source.MapToWorld(uiMapId, x, y)
    local wx, wy, inst = HBD:GetWorldCoordinatesFromZone(x, y, uiMapId)
    if not wx then return nil end
    return {x = wx, y = wy, inst = inst}
end

---Appends world points for a spawn list ({[areaId] = {{x, y}, ...}}) to `out`.
---Spawns inside dungeons are stored as (-1, -1); they map to the dungeon entrance.
function Source.AddSpawns(spawns, out)
    if type(spawns) ~= "table" then return out end
    for areaId, coords in pairs(spawns) do
        local entrances = ZoneDB.GetDungeonLocation and ZoneDB:GetDungeonLocation(areaId)
        -- A dungeon's own area: every spawn in it is inside, even one given with real coordinates (some
        -- Forever bosses are), which would otherwise land on a map spot outside that means nothing.
        local inside = type(entrances) == "table" and #entrances > 0
        local atEntrance = false
        for _, c in ipairs(coords) do
            if #out >= MAX_POINTS then return out end
            if inside or c[1] == -1 or c[2] == -1 then
                -- One point per entrance stands for all of the spawns inside.
                if not atEntrance then
                    atEntrance = true
                    for _, e in ipairs(entrances or {}) do
                        local p = Source.ToWorld(e[1], e[2], e[3])
                        if p then p.dungeon = areaId; out[#out + 1] = p end
                    end
                end
            else
                local p = Source.ToWorld(areaId, c[1], c[2])
                if p then out[#out + 1] = p end
            end
        end
    end
    return out
end

---World points of a dungeon's entrances (Questie's dungeon list), or an empty list.
function Source.DungeonEntrances(areaId)
    local out = {}
    local entrances = areaId and ZoneDB.GetDungeonLocation and ZoneDB:GetDungeonLocation(areaId)
    for _, e in ipairs(entrances or {}) do
        local p = Source.ToWorld(e[1], e[2], e[3])
        if p then p.dungeon = areaId; out[#out + 1] = p end
    end
    return out
end

---World point back to zone percentages, for display. Returns x, y (0-100) or nil.
function Source.ToZone(point)
    local uiMapId = point.areaId and uiMapFor(point.areaId)
    if not uiMapId or not HBD.GetZoneCoordinatesFromWorld then return nil end
    local x, y = HBD:GetZoneCoordinatesFromWorld(point.x, point.y, uiMapId, true)
    if not x then return nil end
    return x * 100, y * 100
end

local CONTINENT_MAP = {[0] = 1415, [1] = 1414} -- Eastern Kingdoms, Kalimdor

---A world point as a continent map id and 0-1 coordinates (for Shortest Path Forever), or nil.
function Source.WorldToMap(point)
    local uiMapId = point and CONTINENT_MAP[point.inst]
    if not uiMapId or not HBD.GetZoneCoordinatesFromWorld then return nil end
    local x, y = HBD:GetZoneCoordinatesFromWorld(point.x, point.y, uiMapId, true)
    if not x then return nil end
    return uiMapId, x, y
end

local areaByUiMap = {}

---The zone (area id) a world point is in, from the continent map; nil when the game can't say.
function Source.AreaAt(point)
    if not (C_Map and C_Map.GetMapInfoAtPosition and ZoneDB.GetAreaIdByUiMapId) then return nil end
    local mapId, x, y = Source.WorldToMap(point)
    if not mapId or x < 0 or x > 1 or y < 0 or y > 1 then return nil end
    local info = C_Map.GetMapInfoAtPosition(mapId, x, y)
    local uiMapId = info and info.mapID
    if not uiMapId or uiMapId == mapId then return nil end
    local area = areaByUiMap[uiMapId]
    if area == nil then
        area = ZoneDB:GetAreaIdByUiMapId(uiMapId) or false
        areaByUiMap[uiMapId] = area
    end
    return area or nil
end

---The most quests your log can hold, from the game (nil if it doesn't say).
function Source.QuestLogMax()
    if C_QuestLog and C_QuestLog.GetMaxNumQuestsCanAccept then
        local n = C_QuestLog.GetMaxNumQuestsCanAccept()
        if type(n) == "number" and n > 0 then return n end
    end
    if type(MAX_QUESTLOG_QUESTS) == "number" then return MAX_QUESTLOG_QUESTS end
    return nil
end

function Source.PlayerPosition()
    local x, y, inst = HBD:GetPlayerWorldPosition()
    if not x then return nil end
    return {x = x, y = y, inst = inst}
end

---For `/qlr check`: the game's own map position next to Quest Log Router's world -> zone round trip.
---The two should match to within a fraction of a percent if the zone mapping is right.
---@return table? {areaId, uiMapId, gameX, gameY, routerX, routerY, worldX, worldY, inst}
function Source.PositionCheck()
    local areaId = Source.CurrentAreaId()
    local world = Source.PlayerPosition()
    if not areaId or not world then return nil end
    local out = {areaId = areaId, uiMapId = uiMapFor(areaId), worldX = world.x, worldY = world.y, inst = world.inst}
    local bestMap = C_Map.GetBestMapForUnit("player")
    local pos = bestMap and C_Map.GetPlayerMapPosition(bestMap, "player")
    if pos then
        out.gameMap = bestMap
        out.gameX, out.gameY = pos:GetXY()
        out.gameX, out.gameY = out.gameX * 100, out.gameY * 100
    end
    world.areaId = areaId
    out.routerX, out.routerY = Source.ToZone(world)
    return out
end

function Source.CurrentAreaId()
    return QuestiePlayer.GetCurrentZoneId and QuestiePlayer:GetCurrentZoneId()
end

function Source.ZoneName(areaId)
    if not areaId then return "?" end
    local uiMapId = uiMapFor(areaId)
    if uiMapId and C_Map and C_Map.GetMapInfo then
        local info = C_Map.GetMapInfo(uiMapId)
        if info and info.name then return info.name end
    end
    if C_Map and C_Map.GetAreaInfo then
        local name = C_Map.GetAreaInfo(areaId)
        if name then return name end
    end
    return "Zone " .. tostring(areaId)
end

---------------------------------------------------------------------------------------------------
-- Static quest data
---------------------------------------------------------------------------------------------------

function Source.QuestName(questId)
    return DB.Quest.Get(questId, "name") or ("Quest " .. questId)
end

---@return number level, number requiredLevel
function Source.QuestLevels(questId)
    -- pcall: Questie compares requiredLevel without a nil check for scaling (-1) quests.
    local ok, level, req = pcall(QuestieLib.GetEffectiveQuestLevel, questId)
    if not ok then return 0, 0 end
    return level or 0, req or 0
end

function Source.QuestExists(questId)
    return DB.Quest.Get(questId, "name") ~= nil
end

---XP the quest rewards you now (Questie's estimate, with your level and buffs applied). 0 if unknown.
function Source.QuestXP(questId)
    if not QuestXP or not QuestXP.GetQuestLogRewardXP then return 0 end
    local ok, xp = pcall(QuestXP.GetQuestLogRewardXP, QuestXP, questId)
    return ok and tonumber(xp) or 0
end

-- Questie's Forever rule (Database/QuestXP): the reward is scaled by 2 x (quest level - your level) + 20
-- tenths, kept between 5 and 10 (so 100%, 80%, 60%, 50%), then rounded the way the game rounds.
local function adjustedXP(base, questLevel, level)
    local m = math.max(5, math.min(10, 2 * (questLevel - level) + 20))
    local xp = base * m / 10
    if xp <= 100 then xp = 5 * math.floor((xp + 2) / 5)
    elseif xp <= 500 then xp = 10 * math.floor((xp + 5) / 10)
    elseif xp <= 1000 then xp = 25 * math.floor((xp + 12) / 25)
    else xp = 50 * math.floor((xp + 25) / 50) end
    return xp
end

---A quest's XP if you hand it in at `level` (it drops as you outlevel it). Any XP buff you have now is
---carried over. 0 at the level cap.
function Source.QuestXPAt(questId, level)
    local now = Source.QuestXP(questId)
    local row = QuestXP and type(QuestXP.db) == "table" and QuestXP.db[questId]
    if type(row) ~= "table" then return now end
    local questLevel, base = row[1], row[2]
    if not (questLevel and questLevel > 0 and base and base > 0) then return now end
    if GetMaxPlayerLevel and level >= GetMaxPlayerLevel() then return 0 end
    local current = adjustedXP(base, questLevel, UnitLevel("player"))
    local ratio = (current > 0 and now > 0) and now / current or 1
    return math.floor(adjustedXP(base, questLevel, level) * ratio)
end

---Does a quest of this level give less than full XP at your level? Uses Forever's rule from Questie's
---QuestXP: the reward drops below 100% once the quest is more than 5 levels under you.
function Source.IsReducedXP(questLevel, playerLevel)
    if not questLevel or questLevel <= 0 then return false end
    return 2 * (questLevel - playerLevel) + 20 < 10
end

---Content added after the original game: WoW Forever's new zones and quests (and the newer Era quests
---Forever carries). QuestieDB has no flag for this, but the original game's quest ids all sit below 10000,
---and everything newer in the Forever data (Mount Hyjal, Riverglades, ...) is numbered far above it.
function Source.IsNewContent(questId)
    return type(questId) == "number" and questId >= 10000
end

---Roughly how many things a quest asks you to kill, collect or use. The database has no counts, so
---they are read from the objective text ("Bring 10 Scorpid Stingers"); an objective with no number
---counts as one.
function Source.ObjectiveUnits(questId)
    local objectives = DB.Quest.Get(questId, "objectives") or {}
    local listed = 0
    for i = 1, 5 do
        if type(objectives[i]) == "table" then listed = listed + #objectives[i] end
    end
    if objectives[4] and type(objectives[4][1]) == "number" then listed = listed + 1 end -- reputation
    if DB.Quest.Get(questId, "triggerEnd") then listed = listed + 1 end
    if listed == 0 then return 0 end
    local units = 0
    for _, line in ipairs(DB.Quest.Get(questId, "objectivesText") or {}) do
        for n in tostring(line):gmatch("%f[%d](%d+)%f[%D]") do
            n = tonumber(n)
            if n and n > 0 and n <= 50 then units = units + n end
        end
    end
    return math.max(units, listed)
end

---Quests that must be done before this one: all of `group`, and any one of `single`.
function Source.Prerequisites(questId)
    return DB.Quest.Get(questId, "preQuestGroup") or {}, DB.Quest.Get(questId, "preQuestSingle") or {}
end

---Is this quest meant for your race and class (ignoring level and prerequisites)?
function Source.IsForPlayer(questId)
    return QuestiePlayer.HasRequiredRace(DB.Quest.Get(questId, "requiredRaces"))
        and QuestiePlayer.HasRequiredClass(DB.Quest.Get(questId, "requiredClasses"))
end

function Source.AllQuestIds()
    return DB.Quest.GetAllIds()
end

local function npcPoints(npcId, out)
    return Source.AddSpawns(DB.Npc.Get(npcId, "spawns"), out)
end

---World points of an NPC's spawns.
function Source.NpcPoints(npcId) return npcPoints(npcId, {}) end

local function objectPoints(objectId, out)
    return Source.AddSpawns(DB.Object.Get(objectId, "spawns"), out)
end

-- Spawn positions never change during a session, and turning them into world points is the most
-- expensive part of planning, so every list of points is computed once per quest.
local starterCache, finisherCache, objectiveCache, logPointCache = {}, {}, {}, {}

local function memo(cache, fn)
    return function(questId)
        local v = cache[questId]
        if v == nil then
            v = fn(questId)
            cache[questId] = v
        end
        return v
    end
end

---Where you can pick a quest up. Item-started quests have no fixed place.
function Source.StarterPoints(questId)
    local out = {}
    local startedBy = DB.Quest.Get(questId, "startedBy") or {}
    for _, npcId in ipairs(startedBy[1] or {}) do
        if QDB.IsFriendlyToPlayer(DB.Npc.Get(npcId, "friendlyToFaction")) then npcPoints(npcId, out) end
    end
    for _, objectId in ipairs(startedBy[2] or {}) do objectPoints(objectId, out) end
    return out
end

function Source.FinisherPoints(questId)
    local out = {}
    local finishedBy = DB.Quest.Get(questId, "finishedBy") or {}
    for _, npcId in ipairs(finishedBy[1] or {}) do npcPoints(npcId, out) end
    for _, objectId in ipairs(finishedBy[2] or {}) do objectPoints(objectId, out) end
    return out
end

---The NPC/object names that finish a quest, for display.
function Source.FinisherName(questId)
    local finishedBy = DB.Quest.Get(questId, "finishedBy") or {}
    local npc = finishedBy[1] and finishedBy[1][1]
    if npc then return DB.Npc.Get(npc, "name") end
    local obj = finishedBy[2] and finishedBy[2][1]
    if obj then return DB.Object.Get(obj, "name") end
end

function Source.StarterName(questId)
    local startedBy = DB.Quest.Get(questId, "startedBy") or {}
    local npc = startedBy[1] and startedBy[1][1]
    if npc then return DB.Npc.Get(npc, "name") end
    local obj = startedBy[2] and startedBy[2][1]
    if obj then return DB.Object.Get(obj, "name") end
end

local function itemPoints(itemId, out)
    local n = 0
    for _, npcId in ipairs(DB.Item.Get(itemId, "npcDrops") or {}) do
        n = n + 1
        if n > MAX_NPC_SOURCES then break end
        npcPoints(npcId, out)
    end
    for _, objectId in ipairs(DB.Item.Get(itemId, "objectDrops") or {}) do objectPoints(objectId, out) end
    if #out == 0 then
        for _, npcId in ipairs(DB.Item.Get(itemId, "vendors") or {}) do
            if QDB.IsFriendlyToPlayer(DB.Npc.Get(npcId, "friendlyToFaction")) then npcPoints(npcId, out) end
        end
    end
    return out
end

---World points for one objective, given its Questie type and id.
function Source.ObjectivePointsByType(objType, id)
    local out = {}
    if not id then return out end
    if objType == "monster" then
        if type(id) == "table" then for _, n in ipairs(id) do npcPoints(n, out) end else npcPoints(id, out) end
    elseif objType == "object" then
        objectPoints(id, out)
    elseif objType == "item" then
        itemPoints(id, out)
    end
    return out
end

---Objectives of any quest straight from the database (used for quests not in your log yet).
---@return table[] list of {text, points}
function Source.ObjectivesFromDB(questId)
    local list = {}
    local objectives = DB.Quest.Get(questId, "objectives") or {}
    for _, o in ipairs(objectives[1] or {}) do
        list[#list + 1] = {text = o[2] or DB.Npc.Get(o[1], "name"), points = npcPoints(o[1], {}),
            need = Source.Requirement("monster", o[1])}
    end
    for _, o in ipairs(objectives[2] or {}) do
        list[#list + 1] = {text = o[2] or DB.Object.Get(o[1], "name"), points = objectPoints(o[1], {}),
            need = Source.Requirement("object", o[1])}
    end
    for _, o in ipairs(objectives[3] or {}) do
        list[#list + 1] = {text = o[2] or DB.Item.Get(o[1], "name"), points = itemPoints(o[1], {}),
            need = Source.Requirement("item", o[1])}
    end
    if type(objectives[4]) == "table" and objectives[4][1] then
        list[#list + 1] = {text = "Reputation", points = {}, need = Source.Requirement("reputation", objectives[4][1])}
    end
    for _, o in ipairs(objectives[5] or {}) do
        local pts = {}
        for _, n in ipairs(o[1] or {}) do npcPoints(n, pts) end
        list[#list + 1] = {text = o[3] or DB.Npc.Get(o[2], "name"), points = pts,
            need = Source.Requirement("killcredit", o[1])}
    end
    local trigger = DB.Quest.Get(questId, "triggerEnd")
    if trigger then
        list[#list + 1] = {text = trigger[1], points = Source.AddSpawns(trigger[2], {}), need = {kind = "event"}}
    end
    return list
end

---------------------------------------------------------------------------------------------------
-- What an objective asks of you, for judging whether you can complete it (Core/Recommender.lua).
---------------------------------------------------------------------------------------------------

local ELITE_RANKS = {[1] = true, [2] = true, [3] = true} -- elite, rare elite, boss (4 is a plain rare)
local MAX_SOURCES = 12

local npcInfoCache = {}
---@return table? {id, name, minLevel, maxLevel, elite, friendly}
function Source.NpcInfo(npcId)
    local v = npcInfoCache[npcId]
    if v == nil then
        local name = DB.Npc.Get(npcId, "name")
        if name then
            local minL, maxL = DB.Npc.Get(npcId, "minLevel") or 0, DB.Npc.Get(npcId, "maxLevel") or 0
            v = {id = npcId, name = name, minLevel = minL, maxLevel = math.max(minL, maxL),
                elite = ELITE_RANKS[DB.Npc.Get(npcId, "rank") or 0] or false,
                friendly = QDB.IsFriendlyToPlayer(DB.Npc.Get(npcId, "friendlyToFaction")),
                -- Questie calls an NPC with no faction at all "friendly" (most hostile mobs have none);
                -- only one marked friendly to your side is a quest giver rather than something to fight.
                -- A quest giver or vendor (it has something to talk about), not just "friendly": Questie
                -- marks some hostile spirits friendly to both sides.
                friendlyNpc = (DB.Npc.Get(npcId, "npcFlags") or 0) > 0
                    and QDB.IsFriendlyToPlayer(DB.Npc.Get(npcId, "friendlyToFaction"))}
        else
            v = false
        end
        npcInfoCache[npcId] = v
    end
    return v or nil
end

local function npcList(ids)
    local out = {}
    for _, id in ipairs(ids or {}) do
        if #out >= MAX_SOURCES then break end
        local info = Source.NpcInfo(id)
        if info then out[#out + 1] = info end
    end
    return out
end

-- Every city's auctioneer (one each is enough to find the auction house), plus the neutral goblin
-- towns and Forever's own (Auctioneer Quickcoin). Only the ones friendly to you are used.
local AUCTIONEERS = {8719, 8720, 8721, 8722, 8723, 8724, 8661, 9857, 9858, 258878}
local auctionHouses
---World points of the auction houses you can use.
function Source.AuctionHouses()
    if auctionHouses then return auctionHouses end
    local houses = {}
    for _, id in ipairs(AUCTIONEERS) do
        local info = Source.NpcInfo(id)
        if info and info.friendly then npcPoints(id, houses) end
    end
    if #houses > 0 then auctionHouses = houses end
    return houses
end

---A repeatable quest you can't accept, only hand in once you carry its items (Fish in a Bucket,
---Bath'rah's Cauldron, reputation turn-ins). The database gives these no objective text: there's
---nothing to track in the quest log because they never sit in it.
function Source.IsTurnInOnly(questId)
    if not Source.IsRepeatable(questId) then return false end
    local text = DB.Quest.Get(questId, "objectivesText")
    if type(text) ~= "table" then return true end
    for _, line in ipairs(text) do
        if type(line) == "string" and line:match("%S") then return false end
    end
    return true
end

---How many of an item are in your bags.
function Source.BagCount(itemId)
    local f = (C_Item and C_Item.GetItemCount) or GetItemCount
    if not f or not itemId then return 0 end
    local ok, n = pcall(f, itemId)
    return ok and tonumber(n) or 0
end

-- Every flight master in the quest database (QuestieDB npcs with the FLIGHT_MASTER flag), except
-- Moonglade's druid-only ones. Their faction and place come from the database at run time.
local FLIGHT_MASTERS = {352, 523, 931, 1387, 1571, 1572, 1573, 2226, 2299, 2389, 2409, 2432, 2835, 2851, 2858,
    2859, 2861, 2941, 2995, 3305, 3310, 3615, 3838, 3841, 4267, 4312, 4314, 4317, 4319, 4321, 4407, 4551, 6026,
    6706, 6726, 7823, 7824, 8018, 8019, 8020, 8609, 8610, 10378, 10583, 10897, 11138, 11139, 11899, 11900, 11901,
    12577, 12578, 12596, 12616, 12617, 12636, 12740, 13177, 15177, 15178, 16227}
local flightMasters
---The flight masters of your side (and neutral ones): {id, name, loc} each.
function Source.FlightMasters()
    if flightMasters then return flightMasters end
    local list = {}
    for _, id in ipairs(FLIGHT_MASTERS) do
        local info = Source.NpcInfo(id)
        if info and info.friendly then
            local pts = npcPoints(id, {})
            if pts[1] then list[#list + 1] = {id = id, name = info.name, loc = pts[1]} end
        end
    end
    -- Keep it only once it found some: early on, your faction may not be known yet.
    if #list > 0 then flightMasters = list end
    return list
end

local bankers
---Bankers on your side: {id, name, loc} each (nil until Source.BuildTrainerIndexAsync ran).
function Source.Bankers() return bankers end

local BANKER_FLAG = 0x20000 -- UNIT_NPC_FLAG_BANKER (found in the same pass as the trainers)

local classTrainers
---Your class's trainers on your side: {id, name, loc} each (nil until Source.BuildTrainerIndexAsync ran).
function Source.ClassTrainers() return classTrainers end

---Coroutine body (calls ns.Yield): finds every NPC titled "<your class> Trainer" that's friendly to you.
function Source.BuildTrainerIndexAsync()
    local className = UnitClass and select(2, UnitClass("player"))
    if not className or type(DB.Npc.GetAllIds) ~= "function" then return end
    -- The class token (WARRIOR) as Questie's titles write it ("Warrior Trainer").
    local title = className:sub(1, 1) .. className:sub(2):lower() .. " Trainer"
    local list, banks = {}, {}
    local function add(to, id)
        local info = Source.NpcInfo(id)
        if info and info.friendly then
            local pts = npcPoints(id, {})
            if pts[1] then to[#to + 1] = {id = id, name = info.name, loc = pts[1]} end
        end
    end
    for i, id in ipairs(DB.Npc.GetAllIds() or {}) do
        if DB.Npc.Get(id, "subName") == title then add(list, id) end
        -- Bankers too, so a quest item put away in the bank can be fetched on the way.
        local flags = tonumber(DB.Npc.Get(id, "npcFlags")) or 0
        if flags % (BANKER_FLAG * 2) >= BANKER_FLAG then add(banks, id) end
        if i % 200 == 0 then ns.Yield() end
    end
    classTrainers, bankers = list, banks
end

---Items a quest gives you or needs you to carry to do its work (Seeping Corruption's empty vials),
---as Questie lists them: its source item and required source items. Item ids, no repeats.
function Source.QuestSourceItems(questId)
    local out, seen = {}, {}
    local function add(id)
        id = tonumber(id)
        if id and id > 0 and not seen[id] then seen[id] = true; out[#out + 1] = id end
    end
    add(DB.Quest.Get(questId, "sourceItemId"))
    local req = DB.Quest.Get(questId, "requiredSourceItems")
    if type(req) == "table" then for _, id in pairs(req) do add(id) end end
    return out
end

---The War Effort's quests (Ahn'Qiraj): Questie lists them apart. They're only given while the event
---runs, which it doesn't on WoW Forever, so they're never planned or suggested.
function Source.IsEventOnly(questId)
    local ok, list = pcall(function() return QuestieLoader:ImportModule("QuestieQuestBlacklist").AQWarEffortQuests end)
    return ok and type(list) == "table" and list[questId] and true or false
end

---Where the vendors that sell an item (Source.Requirement's `vendors`) stand.
function Source.VendorPoints(need)
    local out = {}
    for _, npc in ipairs(need and need.vendors or {}) do npcPoints(npc.id, out) end
    return out
end

---Percent chance that `npcId` drops `itemId`, or nil when Questie has no number.
function Source.DropRate(itemId, npcId)
    if not QDB or not QDB.GetItemDroprate then return nil end
    local ok, r = pcall(QDB.GetItemDroprate, itemId, npcId)
    local rate = ok and type(r) == "table" and tonumber(r[1]) or nil
    if rate and rate > 0 then return math.min(rate, 100) end
    return nil
end

local requirementCache = {}
---What one objective needs, from the quest database:
---  {kind = "kill", mobs = {npcInfo...}}            monster / kill credit
---  {kind = "item", itemId, name, drops = {npcInfo...}, objects = n, vendors = {npcInfo...}, containers = n}
---  {kind = "object"} / {kind = "event"}             interact with something / go somewhere
---  {kind = "reputation", factionId}
function Source.Requirement(objType, id)
    if not objType or not id then return nil end
    local key = objType .. ":" .. (type(id) == "table" and table.concat(id, ",") or tostring(id))
    local v = requirementCache[key]
    if v then return v end
    if objType == "monster" or objType == "killcredit" then
        local mobs = npcList(type(id) == "table" and id or {id})
        -- Questie lists "speak with Rawrk" the same way as "kill 10 boars": an NPC objective. One
        -- you talk to (a trainer or quest giver of your side) is a conversation, not a fight.
        local talk = #mobs > 0
        for _, m in ipairs(mobs) do
            if not m.friendlyNpc then talk = false break end
        end
        v = {kind = talk and "talk" or "kill", mobs = mobs}
    elseif objType == "item" then
        local vendors = {}
        for _, npc in ipairs(npcList(DB.Item.Get(id, "vendors"))) do
            if npc.friendly then vendors[#vendors + 1] = npc end
        end
        local objectNames = {}
        for _, objectId in ipairs(DB.Item.Get(id, "objectDrops") or {}) do
            local name = DB.Object.Get(objectId, "name")
            if name then objectNames[#objectNames + 1] = name end
        end
        -- Only mobs you can fight count as drops (the database also lists friendly quest givers who
        -- hand the item out, like Jinar'Zillen's Bloodbelly Fish).
        local drops = {}
        for _, npc in ipairs(npcList(DB.Item.Get(id, "npcDrops"))) do
            if not npc.friendlyNpc then drops[#drops + 1] = npc end
        end
        -- How often each mob drops it, in percent (Questie's drop tables: its own corrections, then
        -- private-server data for quest-only drops, then Wowhead's).
        local dropRates = {}
        for _, npc in ipairs(drops) do dropRates[npc.id] = Source.DropRate(id, npc.id) end
        v = {kind = "item", itemId = id, name = DB.Item.Get(id, "name"), drops = drops, dropRates = dropRates,
            rewardOf = DB.Item.Get(id, "questRewards") or {}, -- quests that give it as their reward
            objects = #(DB.Item.Get(id, "objectDrops") or {}), objectNames = objectNames, vendors = vendors,
            containers = #(DB.Item.Get(id, "itemDrops") or {})}
    elseif objType == "reputation" then
        v = {kind = "reputation", factionId = id}
    elseif objType == "object" then
        v = {kind = "object"}
    else
        v = {kind = "event"}
    end
    requirementCache[key] = v
    return v
end

---Is this quest tagged elite (a group quest)? Asks the game, so only call it for a handful of quests.
function Source.IsGroupQuest(questId)
    if not QDB.GetQuestTagInfo then return false end
    local ok, tag = pcall(QDB.GetQuestTagInfo, questId)
    return ok and tag == 1 or false
end

---What each of a quest's objectives asks for, without looking up where (cheap; for judging quests).
function Source.NeedsFromDB(questId)
    local needs = {}
    local objectives = DB.Quest.Get(questId, "objectives") or {}
    for _, o in ipairs(objectives[1] or {}) do needs[#needs + 1] = Source.Requirement("monster", o[1]) end
    for _, o in ipairs(objectives[2] or {}) do needs[#needs + 1] = Source.Requirement("object", o[1]) end
    for _, o in ipairs(objectives[3] or {}) do needs[#needs + 1] = Source.Requirement("item", o[1]) end
    if type(objectives[4]) == "table" and objectives[4][1] then
        needs[#needs + 1] = Source.Requirement("reputation", objectives[4][1])
    end
    for _, o in ipairs(objectives[5] or {}) do needs[#needs + 1] = Source.Requirement("killcredit", o[1]) end
    return needs
end
Source.NeedsFromDB = memo({}, Source.NeedsFromDB)

-- Quest -> reward items. The database stores it the other way round (item -> quests that reward it),
-- so it is turned around once, in the background.
local rewardIndex

---Coroutine body (calls ns.Yield): indexes every quest reward item by quest.
function Source.BuildRewardIndexAsync()
    local index = {}
    local ids = DB.Item.GetAllIds and DB.Item.GetAllIds() or {}
    for _, itemId in ipairs(ids) do
        local quests = DB.Item.Get(itemId, "questRewards")
        if quests then
            for _, questId in ipairs(quests) do
                local list = index[questId]
                if not list then list = {}; index[questId] = list end
                list[#list + 1] = itemId
            end
        end
        ns.Yield()
    end
    rewardIndex = index
end

---Items a quest can reward (any of its choices), or an empty list. Empty until the index is built.
function Source.RewardItems(questId)
    return rewardIndex and rewardIndex[questId] or {}
end

function Source.NpcName(npcId)
    return DB.Npc.Get(npcId, "name") or ("NPC " .. npcId)
end

function Source.ItemName(itemId)
    return DB.Item.Get(itemId, "name") or ("item " .. itemId)
end

Source.StarterPoints = memo(starterCache, Source.StarterPoints)
Source.FinisherPoints = memo(finisherCache, Source.FinisherPoints)
Source.ObjectivesFromDB = memo(objectiveCache, Source.ObjectivesFromDB)

---Is this a PvP, arena or battleground quest? Tagged PvP, or filed under a battleground or the
---Battlegrounds quest category.
local BATTLEGROUND_AREAS = {[2597] = true, [3277] = true, [3358] = true} -- Alterac Valley, Warsong Gulch, Arathi Basin
function Source.IsPvP(questId)
    if QDB.IsPvPQuest and QDB.IsPvPQuest(questId) then return true end
    local sort = DB.Quest.Get(questId, "zoneOrSort")
    return sort ~= nil and (BATTLEGROUND_AREAS[sort] or sort == -25) or false
end

---------------------------------------------------------------------------------------------------
-- Player state
---------------------------------------------------------------------------------------------------

function Source.IsCompleted(questId)
    return Questie.db and Questie.db.char and Questie.db.char.complete and Questie.db.char.complete[questId] and true or false
end

function Source.InLog(questId)
    return ActiveQuests.Get(questId) ~= nil
end

function Source.IsDoable(questId)
    if Source.IsEventOnly(questId) and not Source.InLog(questId) then return false end
    local ok, res = pcall(QDB.IsDoable, questId)
    return ok and res and true or false
end

function Source.IsTrivial(level)
    return QDB.IsTrivial and QDB.IsTrivial(level) or false
end

---Is a quest of `questLevel` grey (trivial) for a player of `playerLevel`, which can be a level you'll
---reach later? Source.IsTrivial only answers for the level you are now. Uses the game's trivial range
---(10 levels at 52 in Forever), else Questie's answer at your current level.
function Source.IsTrivialAt(questLevel, playerLevel)
    if not questLevel or questLevel <= 0 then return false end
    local range = C_QuestLog and C_QuestLog.GetTrivialRange and C_QuestLog.GetTrivialRange()
        or GetQuestGreenRange and GetQuestGreenRange("player")
    if type(range) ~= "number" then return Source.IsTrivial(questLevel) end
    return playerLevel - questLevel > range
end

---Would the player be offered this quest once `afterQuestId` is turned in?
---Checks race, class and the other prerequisites, but not the one that is about to be met.
local function eligibleAfter(questId, afterQuestId, playerLevel)
    if Source.IsCompleted(questId) or Source.InLog(questId) then return false end
    if not QuestiePlayer.HasRequiredRace(DB.Quest.Get(questId, "requiredRaces")) then return false end
    if not QuestiePlayer.HasRequiredClass(DB.Quest.Get(questId, "requiredClasses")) then return false end
    local _, req = Source.QuestLevels(questId)
    if req > playerLevel then return false end -- only follow-ups you can take at your level now
    -- Another quest it needs that's in your log counts: the route hands that in first (the planner
    -- leaves the follow-up out when it doesn't).
    for _, pre in ipairs(DB.Quest.Get(questId, "preQuestGroup") or {}) do
        if pre ~= afterQuestId and not Source.IsCompleted(pre) and not Source.InLog(pre) then return false end
    end
    return true
end

local function contains(list, value)
    for _, v in ipairs(list or {}) do if v == value then return true end end
    return false
end

---Quests that open up when `questId` is turned in.
function Source.FollowUps(questId, playerLevel)
    local found, out = {}, {}
    local function consider(id)
        if not id or found[id] then return end
        found[id] = true
        local linked = DB.Quest.Get(questId, "nextQuestInChain") == id
            or contains(DB.Quest.Get(id, "preQuestSingle"), questId)
            or contains(DB.Quest.Get(id, "preQuestGroup"), questId)
        if linked and eligibleAfter(id, questId, playerLevel) then out[#out + 1] = id end
    end
    consider(DB.Quest.Get(questId, "nextQuestInChain"))
    for _, id in ipairs(DB.Quest.Get(questId, "childQuests") or {}) do consider(id) end
    -- Follow-ups are usually offered by whoever you hand the quest in to.
    local finishedBy = DB.Quest.Get(questId, "finishedBy") or {}
    for _, npcId in ipairs(finishedBy[1] or {}) do
        for _, id in ipairs(DB.Npc.Get(npcId, "questStarts") or {}) do consider(id) end
    end
    for _, objectId in ipairs(finishedBy[2] or {}) do
        for _, id in ipairs(DB.Object.Get(objectId, "questStarts") or {}) do consider(id) end
    end
    return out
end

---The quests in your log, with live progress from Questie.
---@return table[] {questId, name, level, complete (1 done, 0 in progress, -1 failed), objectives = {{text, done, points}}}
function Source.QuestLog()
    local out = {}
    for questId, acceptance in ActiveQuests.Iterate() do
        local quest = acceptance and acceptance.quest
        local entry = {
            questId = questId,
            name = quest and quest.name or Source.QuestName(questId),
            level = quest and quest.level or 0,
            complete = QDB.IsComplete(questId),
            objectives = {},
            known = quest ~= nil,
        }
        if quest then
            for i, objective in pairs(quest.Objectives or {}) do
                local key = questId .. ":" .. i
                local points = logPointCache[key]
                if not points then
                    points = {}
                    for _, spawnData in pairs(objective.spawnList or {}) do
                        Source.AddSpawns(spawnData.Spawns, points)
                    end
                    if #points == 0 then
                        local data = quest.ObjectiveData and quest.ObjectiveData[i]
                        if data then
                            points = Source.ObjectivePointsByType(data.Type, data.Id)
                            if #points == 0 and data.Coordinates then Source.AddSpawns(data.Coordinates, points) end
                        end
                    end
                    -- Questie fills spawn lists in lazily, so only remember a result that found something.
                    if #points > 0 then logPointCache[key] = points end
                end
                local data = quest.ObjectiveData and quest.ObjectiveData[i]
                entry.objectives[#entry.objectives + 1] = {
                    index = i,
                    need = data and Source.Requirement(data.Type, data.Type == "killcredit" and data.IdList or data.Id),
                    text = objective.Description or "Objective " .. i,
                    done = objective.Completed == true,
                    progress = objective.Needed and objective.Needed > 0 and (objective.Collected or 0) .. "/" .. objective.Needed or nil,
                    remaining = objective.Needed and math.max(0, objective.Needed - (objective.Collected or 0)) or nil,
                    points = points,
                }
            end
            table.sort(entry.objectives, function(a, b) return a.index < b.index end)
        end
        out[#out + 1] = entry
        ns.Yield()
    end
    return out
end

---Where a quest is offered, as an area id (for the zone index).
function Source.StarterArea(questId)
    local startedBy = DB.Quest.Get(questId, "startedBy")
    if startedBy then
        local npc = startedBy[1] and startedBy[1][1]
        if npc then
            local z = DB.Npc.Get(npc, "zoneID")
            if z and z > 0 then return z end
        end
        local obj = startedBy[2] and startedBy[2][1]
        if obj then
            local z = DB.Object.Get(obj, "zoneID")
            if z and z > 0 then return z end
        end
    end
    local zos = DB.Quest.Get(questId, "zoneOrSort")
    if zos and zos > 0 then return zos end
end

---Has a fixed NPC/object to pick the quest up from (item-started quests don't).
function Source.HasWorldStarter(questId)
    local s = DB.Quest.Get(questId, "startedBy")
    return s and ((s[1] and s[1][1]) or (s[2] and s[2][1])) and true or false
end

function Source.IsStarterFriendly(questId)
    local s = DB.Quest.Get(questId, "startedBy")
    local npc = s and s[1] and s[1][1]
    if not npc then return true end
    return QDB.IsFriendlyToPlayer(DB.Npc.Get(npc, "friendlyToFaction"))
end

function Source.IsRepeatable(questId)
    return QDB.IsRepeatable and QDB.IsRepeatable(questId) or false
end

function Source.IsDungeonQuest(questId)
    return QDB.IsDungeonQuest and QDB.IsDungeonQuest(questId) or false
end

---Raid and battleground quests: not something to tank in a 5-man.
function Source.IsRaidOrPvP(questId)
    return (QDB.IsRaidQuest and QDB.IsRaidQuest(questId)) or (QDB.IsPvPQuest and QDB.IsPvPQuest(questId)) or false
end

---The zone (or dungeon) a quest is filed under in the database; negative values are quest categories.
function Source.QuestSortArea(questId)
    return DB.Quest.Get(questId, "zoneOrSort")
end

---Every dungeon and raid Questie knows, keyed by area id: {name, entranceAreaId, alternatives = {areaId...}}.
function Source.Dungeons()
    local out = {}
    local all = ZoneDB.GetDungeons and ZoneDB:GetDungeons() or {}
    for areaId, d in pairs(all) do
        local entrance = d[4] and d[4][1]
        out[areaId] = {name = d[1], alternatives = d[2] or {}, entranceAreaId = entrance and entrance[1] or d[3]}
    end
    return out
end

function Source.IsDungeonOrRaid(questId)
    return (QDB.IsDungeonQuest and QDB.IsDungeonQuest(questId)) or (QDB.IsRaidQuest and QDB.IsRaidQuest(questId)) or false
end
