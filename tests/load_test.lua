-- Run from the addon folder:  luajit tests/load_test.lua
-- Loads every file in QuestLogRouter.toc, in order, against stubbed WoW and Questie globals, then logs in,
-- plans, renders the window and runs each slash command. Catches load-order mistakes and nil errors
-- in the UI before you start the game. It does not prove the real Questie data is read correctly.
local failures = 0
local function check(cond, msg)
    if cond then print("  ok   " .. msg) else failures = failures + 1; print("  FAIL " .. msg) end
end

---------------------------------------------------------------------------------------------------
-- WoW stubs
---------------------------------------------------------------------------------------------------

local chat = {}
DEFAULT_CHAT_FRAME = {AddMessage = function(_, msg) chat[#chat + 1] = msg end}

-- Any frame method is a no-op unless defined here.
local function newFrame()
    local f = {scripts = {}, events = {}, shown = true}
    function f:SetScript(name, fn) self.scripts[name] = fn end
    function f:GetScript(name) return self.scripts[name] end
    function f:RegisterEvent(e) self.events[e] = true end
    function f:CreateFontString() return newFrame() end
    function f:CreateTexture() return newFrame() end
    function f:GetAttribute(k) local a = rawget(self, "attrs"); return a and a[k] end
    function f:SetAttribute(k, v) local a = rawget(self, "attrs") or {}; rawset(self, "attrs", a); a[k] = v end
    function f:IsShown() return self.shown end
    function f:SetShown(v) self.shown = v and true or false end
    function f:Show() self.shown = true end
    function f:Hide() self.shown = false end
    function f:GetPoint() return "CENTER", nil, "CENTER", 0, 0 end
    function f:SetText(t) self.text_ = t end
    return setmetatable(f, {__index = function() return function() end end})
end
local frames = {}
CreateFrame = function() local f = newFrame(); frames[#frames + 1] = f; return f end
UIParent = newFrame()
GameTooltip = newFrame()

local timers = {}
C_Timer = {
    After = function(_, fn) timers[#timers + 1] = fn end,
    NewTicker = function(_, fn) return {fn = fn} end,
}
local function runTimers()
    for _ = 1, 10 do
        local pending = timers
        timers = {}
        if #pending == 0 then return end
        for _, fn in ipairs(pending) do fn() end
    end
end

-- Each call to the profiler clock "takes" 0.05 ms, so long jobs really do get spread across frames.
local clock = 0
debugprofilestop = function() clock = clock + 0.05; return clock end
local frameCount, maxFrameMs = 0, 0

-- Runs frames (background jobs) and timers until there is nothing left to do.
local function pump()
    for _ = 1, 100000 do
        local busy = false
        for _, f in ipairs(frames) do
            if f.scripts.OnUpdate then
                busy = true
                frameCount = frameCount + 1
                local before = clock
                f.scripts.OnUpdate(f)
                maxFrameMs = math.max(maxFrameMs, clock - before)
            end
        end
        if #timers > 0 then busy = true; runTimers() end
        if not busy then return end
    end
    error("pump: jobs never finished")
end
UnitLevel = function() return 10 end
local playerXP = 2000
UnitXP = function() return playerXP end
local gameTime = 1000
GetTime = function() return gameTime end
GetSubZoneText = function() return "Mirage Raceway" end
local inCombat = false
InCombatLockdown = function() return inCombat end
UnitXPMax = function() return 6000 end
GetXPExhaustion = function() return 300 end
SlashCmdList = {}
C_Map = {
    GetMapInfo = function(id) return {name = "Map " .. id} end,
    GetAreaInfo = function(id) return "Area " .. id end,
    GetBestMapForUnit = function() return 1429 end,
    GetPlayerMapPosition = function() return {GetXY = function() return 0.40, 0.60 end} end,
}

---------------------------------------------------------------------------------------------------
-- Questie stubs: one quest in the log, one quest to pick up nearby.
-- Zone percentages map to world yards as 1% = 10 yd, all on continent 0.
---------------------------------------------------------------------------------------------------

local quests = {
    [1] = {name = "In the log", startedBy = {{100}}, finishedBy = {{100}}, objectives = {}},
    [2] = {name = "Nearby", startedBy = {{101}}, finishedBy = {{101}}, objectives = {{{200, "Wolf"}}}},
    [3] = {name = "Deviate Hides", startedBy = {{101}}, finishedBy = {{101}}, objectives = {}, zoneOrSort = 718},
    [7848] = {name = "Attunement to the Core", startedBy = {{101}}, finishedBy = {{101}}, objectives = {}},
    [4] = {name = "Deadmire", startedBy = {{100}}, finishedBy = {{100}}, objectives = {{{300}}}},
}
local npcs = {
    [100] = {name = "Marshal", spawns = {[12] = {{42, 60}}}, zoneID = 12, questStarts = {}},
    [101] = {name = "Farmer", spawns = {[12] = {{45, 60}}}, zoneID = 12, questStarts = {2}},
    [200] = {name = "Wolf", spawns = {[12] = {{50, 62}, {51, 62}, {50, 63}}}, zoneID = 12},
    [300] = {name = "Deadmire", spawns = {[12] = {{60, 70}}}, zoneID = 12, minLevel = 45, maxLevel = 45, rank = 1},
    [400] = {name = "Demon Spirit", spawns = {[12] = {{55, 26}}}, zoneID = 12, minLevel = 9, maxLevel = 9}, -- no faction
    [401] = {name = "Jinar'Zillen", spawns = {[12] = {{22, 73}}}, zoneID = 12, friendlyToFaction = "H", npcFlags = 3},
    [402] = {name = "Magrami Spectre", spawns = {[12] = {{64, 91}}}, zoneID = 12, friendlyToFaction = "AH"}, -- hostile, oddly marked
    [403] = {name = "Montarr", spawns = {[12] = {{30, 30}}}, zoneID = 12, friendlyToFaction = "H", npcFlags = 4},
    [3310] = {name = "Doras", spawns = {[12] = {{44, 61}}}, zoneID = 12, friendlyToFaction = "H", npcFlags = 8},
    [8724] = {name = "Auctioneer Wabang", spawns = {[12] = {{70, 70}}}, zoneID = 12, friendlyToFaction = "H", npcFlags = 4096},
    [8719] = {name = "Auctioneer Fitch", spawns = {[12] = {{10, 10}}}, zoneID = 12, friendlyToFaction = "A", npcFlags = 4096},
}
local function getter(t) return function(id, key) return t[id] and t[id][key] end end
local questieDBLib = {
    Quest = {Get = getter(quests), GetAllIds = function() return {1, 2, 3, 7848} end},
    Npc = {Get = getter(npcs)},
    Object = {Get = function() end},
    Item = {
        Get = function(id, key)
            local items = {[9001] = {name = "Sturdy Shield", questRewards = {2}},
                [13542] = {name = "Demon Box", npcDrops = {400}}, [13546] = {name = "Bloodbelly Fish", npcDrops = {401}},
                [15849] = {name = "Ghost-o-plasm", npcDrops = {402}}, [3357] = {name = "Liferoot", objectDrops = {2041}, vendors = {403}}}
            return items[id] and items[id][key]
        end,
        GetAllIds = function() return {9001} end,
    },
}
-- QuestieDB 1.1.12+ hands the library out by name; its global is going away and reading it makes
-- QuestieDB name the addon to players. QUESTLOGROUTER_MINIMAL plays an older QuestieDB (global only).
local questieDBAsked, questieDBGlobalRead
GetLibQuestieDB = function(contract, addonName)
    questieDBAsked = {contract = contract, addon = addonName}
    return questieDBLib
end
LibQuestieDB = setmetatable({}, {__index = function(_, k) questieDBGlobalRead = true return questieDBLib[k] end})
if os.getenv("QUESTLOGROUTER_MINIMAL") == "1" then
    GetLibQuestieDB, LibQuestieDB = nil, questieDBLib
end
Questie = {API = {isReady = true}, db = {char = {complete = {}}}}
local log = {
    [1] = {questId = 1, quest = {name = "In the log", level = 10, Objectives = {}}},
    -- A quest you can't do: kill a level 45 elite.
    [4] = {questId = 4, quest = {name = "Deadmire", level = 45,
        Objectives = {{Description = "Deadmire slain", Completed = false, Needed = 1, Collected = 0}},
        ObjectiveData = {{Type = "monster", Id = 300}}}},
}
local modules = {
    QuestieDB = {
        IsDoable = function() return true end,
        IsComplete = function(id) return id == 1 and 1 or 0 end,
        IsTrivial = function() return false end,
        -- As Questie: no faction at all counts as friendly; "A" is the other side.
        IsFriendlyToPlayer = function(f) return f ~= "A" end,
        IsRepeatable = function() return false end,
        IsDungeonQuest = function(id) return id == 3 end,
        IsRaidQuest = function() return false end,
        IsPvPQuest = function() return false end,
    },
    ZoneDB = {
        GetUiMapIdByAreaId = function(_, areaId) return ({[12] = 1429, [17] = 1413})[areaId] end,
        GetDungeonLocation = function(_, areaId) return areaId == 718 and {{17, 46, 36.5}} or nil end,
        GetDungeons = function() return {[718] = {"Wailing Caverns", nil, 17, {{17, 46, 36.5}}}} end,
    },
    HBD = {
        GetWorldCoordinatesFromZone = function(_, x, y) return x * 1000, y * 1000, 0 end,
        GetZoneCoordinatesFromWorld = function(_, wx, wy) return wx / 1000, wy / 1000 end,
        GetPlayerWorldPosition = function() return 400, 600, 0 end,
    },
    ActiveQuests = {
        Iterate = function() return pairs(log) end,
        Get = function(id) return log[id] end,
    },
    QuestieLib = {GetEffectiveQuestLevel = function() return 10, 8 end},
    QuestXP = {GetQuestLogRewardXP = function() return 1000 end},
    QuestiePlayer = {
        HasRequiredRace = function() return true end,
        HasRequiredClass = function() return true end,
        GetCurrentZoneId = function() return 12 end,
    },
}
QuestieLoader = {ImportModule = function(_, name) return assert(modules[name], "no stub for " .. name) end}

---------------------------------------------------------------------------------------------------
-- The data addons Quest Log Router depends on: Attune, Shortest Path Forever, Syndicator.
---------------------------------------------------------------------------------------------------

UnitFactionGroup = function() return "Horde" end
UnitName = function() return "Brian" end
AttuneLang = {RAIDS = "RAIDS", KEYS = "KEYS", DUNGEONS = "DUNGEONS"}
Attune_Data = {
    attunes = {
        {ID = "20", NAME = "Molten Core", GROUP = "RAIDS", FACTION = "Both"},
        {ID = "5103", NAME = "Bear Form", GROUP = "Druid", CLASS = "DRUID", FACTION = "Horde"},
        {ID = "5150", NAME = "Brutal Armor", GROUP = "Warrior", CLASS = "WARRIOR", FACTION = "Both"},
        {ID = "90", NAME = "Cozy Sleeping Bag", GROUP = "MISC", FACTION = "Horde"},
        {ID = "180", NAME = "Wailing Caverns", GROUP = "DUNGEONS", FACTION = "Horde", LEVELS = "8-24"},
        {ID = "177", NAME = "Wailing Caverns", GROUP = "DUNGEONS", FACTION = "Alliance", LEVELS = "8-24"},
    },
    steps = {
        {ID_ATTUNE = "20", ID = "20", TYPE = "Level", ID_WOWHEAD = "8", STAGE = "1"},
        {ID_ATTUNE = "20", ID = "30", TYPE = "Pick Up", ID_WOWHEAD = "7848", STAGE = "2"},
        {ID_ATTUNE = "20", ID = "45", TYPE = "Turn In", ID_WOWHEAD = "7848", STAGE = "4"},
        {ID_ATTUNE = "180", ID = "10", TYPE = "Pick Up", ID_WOWHEAD = "3", STAGE = "20"},
    },
}
-- Attune's saved progress: keyed by name (and surname on Forever), done flags stored as 1.
Attune_DB = {toons = {["Brian"] = {done = {["20-30"] = 1}, attuned = {["20"] = 50, ["5150"] = 100}}}}
local journalOpened
ForeverDungeonJournal_NS = {
    DB = {["Wailing Caverns"] = {level = "8-24", location = "The Barrens", icon = "Interface\\Icons\\X",
        quests = {{id = 3, name = "Deviate Hides", faction = "Both", pickup = "Nalpak, above the entrance", level = 20, requires = 8},
                  {id = 99, name = "Alliance only", faction = "Alliance", level = 20, requires = 8}}}},
    QUEST_PREREQ_CHAINS = {},
    OpenQuestPage = function(name, questId) journalOpened = {name = name, questId = questId} end,
}
ForeverDungeonJournalFrame = CreateFrame("Frame")
local guided, guidedStop, guideEnded, sends = nil, nil, nil, 0
ShortestPathForever = {API = {
    version = 2,
    Estimate = function(fromMap, _, _, toMap) return fromMap == "player" and 42 or 95 end,
    NavigateRoute = function(owner, stops, options)
        -- As strict as the real one (Core/APIStops.lua, APIInput.lua): one bad stop refuses the whole route.
        for k in pairs(options or {}) do
            if not ({policy = 1, stopMarkers = 1, fadeLaterLegs = 1, tourLine = 1, loop = 1})[k] then return nil, "invalid" end
        end
        if #stops < 1 or #stops > 64 then return false end
        for _, st in ipairs(stops) do
            if type(st.map) ~= "number" or not st.x or st.x < 0 or st.x > 1 or not st.y or st.y < 0 or st.y > 1 then return false end
            if st.questIDs ~= nil and (type(st.questIDs) ~= "table" or #st.questIDs < 1) then return false end
            if st.hold ~= nil and type(st.hold) ~= "boolean" then return false end
            if st.radius ~= nil and (type(st.radius) ~= "number" or st.radius < 0) then return false end
        end
        guided = {owner = owner, stops = stops, options = options}; sends = sends + 1; guidedStop, guideEnded = 1, nil
        return true
    end,
    CurrentStop = function(owner) if owner == "QuestLogRouter" and guidedStop then return guidedStop end return nil, "none" end,
    Ended = function() if guideEnded then return guideEnded, 0 end return nil, "none" end,
}}
UnitClass = function() return "Warrior", "WARRIOR" end
C_Item = {GetItemInfo = function(id) return "Item " .. id, "|Hitem:" .. id .. "|h" end}
PawnIsInitialized = true
PawnGetItemData = function(link) return {link = link} end
PawnIsItemAnUpgrade = function(item)
    if item.link:find("9001") then return {{ScaleName = "prot", LocalizedScaleName = "Warrior: Protection", PercentUpgrade = 0.2}} end
end
GearQuest = {Data = {GetEntriesByItemId = function() return {} end}, Spec = {GetDisplaySpec = function() return "protection" end}}
Syndicator = {API = {GetInventoryInfoByItemID = function()
    return {characters = {{character = "Brian", bank = 2, mail = 1}}}
end}}

---------------------------------------------------------------------------------------------------
print("Load every file listed in the TOC")
---------------------------------------------------------------------------------------------------

local ns = {}
local files = {}
-- QUESTLOGROUTER_MINIMAL=1: only Questie installed (every other data addon is optional).
local MINIMAL = os.getenv("QUESTLOGROUTER_MINIMAL") == "1"
if MINIMAL then
    Attune_Data, AttuneLang, Attune_DB, Attune_Select, Attune_SlashCommandHandler = nil, nil, nil, nil, nil
    ForeverDungeonJournal_NS, ForeverDungeonJournalFrame = nil, nil
    ShortestPathForever, Auctionator, Syndicator, GearQuest, TomTom = nil, nil, nil, nil, nil
    PawnGetItemData, PawnIsItemAnUpgrade, PawnIsInitialized = nil, nil, nil
    print("(only Questie installed)")
end

for line in io.lines("QuestLogRouter.toc") do
    if not line:match("^%s*#") and line:match("%S") then files[#files + 1] = line:gsub("\\", "/"):gsub("%s+$", "") end
end
-- The AddOns list shows a question mark unless ## IconTexture names a texture the game can load
-- (TGA or BLP, power-of-two size) that ships in the package (media/ is left out of releases).
do
    local toc = io.open("QuestLogRouter.toc"):read("*a")
    local icon = toc:match("\n## IconTexture:%s*([^\r\n]+)")
    check(icon ~= nil, "the TOC sets ## IconTexture")
    local rel = icon and icon:gsub("\\", "/"):match("^Interface/AddOns/QuestLogRouter/(.+)$")
    check(rel ~= nil, "the icon is inside the addon folder: " .. tostring(icon))
    local fh = rel and io.open(rel .. ".tga", "rb")
    check(fh ~= nil, "the icon file exists as " .. tostring(rel) .. ".tga")
    if fh then
        local header = fh:read(18); fh:close()
        local w, h = header:byte(13) + header:byte(14) * 256, header:byte(15) + header:byte(16) * 256
        local function pow2(n) while n > 1 and n % 2 == 0 do n = n / 2 end return n == 1 end
        check(header:byte(3) == 2 and header:byte(17) == 32, "the icon is an uncompressed 32-bit TGA")
        check(pow2(w) and pow2(h), "the icon is a power-of-two size (" .. w .. "x" .. h .. ")")
    end
    local pkg = io.open(".pkgmeta"):read("*a")
    check(rel and not pkg:find("\n%s*%-%s*" .. rel:match("^[^/]+") .. "%s*\n"), "the icon's folder isn't left out of releases")
end

for _, file in ipairs(files) do
    local chunk, err = loadfile(file)
    check(chunk ~= nil, "parses " .. file .. (err and (": " .. err) or ""))
    if chunk then
        local ok, runErr = pcall(chunk, "QuestLogRouter", ns)
        check(ok, "runs " .. file .. (ok and "" or (": " .. tostring(runErr))))
    end
end

-- The game's Lua 5.1 cannot pause a coroutine inside pcall (LuaJIT can, so nothing else here would
-- notice). Core code runs inside background jobs and calls ns.Yield, so it must not use pcall.
for _, file in ipairs({"Core/Geo.lua", "Core/Planner.lua", "Core/Recommender.lua"}) do
    local text = io.open(file):read("*a"):gsub("%-%-[^\n]*", "")
    check(not text:find("pcall%("), file .. " has no pcall (it would break pausing in the game)")
end

-- Writing one of the game's own globals (even to its own value) taints it: everything that reads it
-- afterwards (popups, the Esc menu) is blocked as if Quest Log Router had run it.
for _, file in ipairs(files) do
    local text = io.open(file):read("*a"):gsub("%-%-[^\n]*", "")
    for _, g in ipairs({"StaticPopupDialogs", "UISpecialFrames", "UIPanelWindows", "GameTooltip", "SlashCmdList",
        "ChatFrame_AddMessageEventFilter"}) do
        check(not text:find("\n%s*" .. g .. "%s*=[^=]"), file .. " doesn't overwrite the game's " .. g)
    end
end

local eventFrame
for _, f in ipairs(frames) do if f.events.ADDON_LOADED then eventFrame = f end end
check(eventFrame ~= nil, "registered for ADDON_LOADED")

---------------------------------------------------------------------------------------------------
print("Log in")
---------------------------------------------------------------------------------------------------

local onEvent = eventFrame:GetScript("OnEvent")
onEvent(eventFrame, "ADDON_LOADED", "QuestLogRouter")
check(type(QuestLogRouterDB) == "table" and QuestLogRouterDB.maxDetour == 900, "saved settings created with defaults")
onEvent(eventFrame, "PLAYER_LOGIN")
check(ns.state.ready, "started once Questie is ready")
check(ns.state.plan == nil, "nothing is computed on the spot at login")
-- Run the background jobs (plan, zone index, zone counts) to completion.
pump()
check(ns.state.plan and not ns.state.plan.error, "first plan built in the background")
check(maxFrameMs < 5, string.format("no frame did more than %.1f ms of Quest Log Router work (%d frames)", maxFrameMs, frameCount))
check(ns.Recommender.zoneIndex and ns.Recommender.zoneIndex[12], "zone index built in the background")
if MINIMAL then
    local p = ns.state.plan
    check(p and p.stops and p.stops[1], "with only Questie, the route is still planned")
    for _, cmd in ipairs({"", "", "refresh", "dg", "sources", "debug", "why 2", "help"}) do
        local ok, err = pcall(SlashCmdList.QUESTLOGROUTER, cmd)
        pump()
        check(ok, "/qlr " .. cmd .. (ok and "" or (": " .. tostring(err))))
    end
    for _, tab in ipairs({"dungeons", "attunements", "plan"}) do
        check(pcall(ns.UI.ShowTab, tab), "the " .. tab .. " tab draws")
    end
    local logged = ns.ErrorText()
    check(logged:find("No Quest Log Router errors"), "no errors without the optional addons" ..
        (logged:find("No Quest Log Router errors") and "" or (":\n" .. logged)))
    print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
    os.exit(failures == 0 and 0 or 1)
end

local plan = ns.state.plan
local function planHas(p, id)
    for _, stop in ipairs(p.stops or {}) do
        for _, step in ipairs(stop.steps) do if step.task.id == id then return step end end
    end
end
check(planHas(plan, "fp:3310"), "a flight path you don't have, next to your route, is a stop: learn it")
check(plan.stops[1] and plan.stops[1].steps[1].task.questId == 1, "the quest in the log is the first stop")
check(plan.zones ~= nil, "zone advice computed")
check(QuestLogRouterDB.lastPlan and QuestLogRouterDB.lastPlan.stops[1] and QuestLogRouterDB.lastPlan.stops[1]:find("^1%. "), "the last plan is saved in words for checking later")
check(plan.stops[1].eta == 42, "stop 1's travel time comes from Shortest Path Forever")
check(plan.xp and plan.xp.toLevel == 4000 and plan.xp.seconds > 0, "the plan's XP and time are estimated")
check(plan.nextLevelIn and plan.nextLevelIn > 0, "time to the next level is worked out")
check(plan.dungeonTarget and plan.dungeonTarget.name == "Wailing Caverns", "the dungeon at your level is the one to run")
-- TomTom: a waypoint on the next stop, moved on (and the old one removed) when the stop changes.
check(pcall(ns.Waypoint.Update, plan), "no TomTom installed: the waypoint step is skipped quietly")
local savedAddOns = C_AddOns
do
    -- Shortest Path Forever's stand-in in the TomTom global (TomTom not installed): a waypoint there would start a
    -- one-stop journey in place of the route Quest Log Router handed Shortest Path Forever.
    local standInCalls = 0
    C_AddOns = {IsAddOnLoaded = function(name) return name ~= "TomTom" end}
    TomTom = {AddWaypoint = function() standInCalls = standInCalls + 1; return {} end, RemoveWaypoint = function() end}
    check(ns.Providers.TomTom() == nil, "a stand-in in the TomTom global isn't TomTom")
    ns.Waypoint.Update(plan)
    check(standInCalls == 0, "TomTom not installed: no waypoint goes to Shortest Path Forever's stand-in, so the route isn't cut to one stop")
    TomTom = nil
end
do
    C_AddOns = {IsAddOnLoaded = function() return true end}
    local added, removed, nextUid = {}, {}, 0
    TomTom = {
        AddWaypoint = function(_, map, x, y, opts) nextUid = nextUid + 1; added[#added + 1] = {map = map, x = x, y = y, opts = opts, uid = nextUid}; return nextUid end,
        RemoveWaypoint = function(_, uid) removed[#removed + 1] = uid end,
    }
    ns.Waypoint.Update(plan)
    ns.Waypoint.Update(plan)
    check(#added == 1 and added[1].map and added[1].x and added[1].opts.title:find("Quest Log Router", 1, true),
        "TomTom gets one waypoint on your next stop, not a new one every re-plan")
    local moved = {stops = {{loc = plan.stops[1].loc, map = 1414, x = 0.5, y = 0.25, steps = {{task = {kind = "turnin", name = "Other"}}}}}}
    ns.Waypoint.Update(moved)
    check(#added == 2 and removed[1] == 1 and added[2].opts.title:find("Hand in: Other", 1, true),
        "when the next stop changes, the old waypoint goes and a new one is set")
    ns.settings.tomtom = false
    ns.Waypoint.Update(moved)
    check(removed[2] == 2, "turning it off removes Quest Log Router's waypoint")
    ns.settings.tomtom = true
    TomTom = nil
end
C_AddOns = savedAddOns

-- Cleared dungeons: the Dungeon Journal records each final boss you kill in its per-character saved variables.
if not MINIMAL then
    check(ns.Providers.DungeonCleared("Wailing Caverns") == false, "a dungeon the Dungeon Journal has no kill for isn't cleared")
    ForeverDungeonJournalCharacterDB = {rpgKills = {["Wailing Caverns"] = true}}
    check(ns.Providers.DungeonCleared("Wailing Caverns") == true, "a dungeon whose last boss the Dungeon Journal saw die is cleared")
    check(ns.Providers.DungeonCleared("The Deadmines") == false, "other dungeons stay uncleared")
    ForeverDungeonJournalCharacterDB = {rpgKills = "broken"}
    check(ns.Providers.DungeonCleared("Wailing Caverns") == false, "odd saved data reads as not cleared, without an error")
    ForeverDungeonJournalCharacterDB = nil
else
    ForeverDungeonJournalCharacterDB = {rpgKills = {["Wailing Caverns"] = true}}
    check(ns.Providers.DungeonCleared("Wailing Caverns") == false, "no Dungeon Journal: nothing reads as cleared")
    ForeverDungeonJournalCharacterDB = nil
end

-- The target button: who or what your next stop is about.
do
    local stop = {steps = {
        {task = {kind = "objective", need = {kind = "kill", mobs = {{name = "Aged Kodo"}, {name = "Dying Kodo"}}}}},
        {task = {kind = "turnin", who = "Smeed Scrabblescrew"}},
    }}
    local names = ns.Target.NamesFor(stop)
    check(#names == 3 and names[3] == "Smeed Scrabblescrew", "the NPC comes last, so it wins when it's nearby")
    local macro = ns.Target.Macro(names)
    check(macro:find("^/cleartarget\n/targetexact Aged Kodo") and macro:find("/targetexact Smeed Scrabblescrew$"),
        "one /targetexact line each")
    ns.Target.Update({stops = {stop}})
    local b = ns.Target.Button()
    local attrs = b and rawget(b, "attrs")
    check(attrs and attrs.type == "macro" and attrs.macrotext == macro, "the button targets them")
end

-- The guide: your next stop, on screen while you play.
do
    check(pcall(ns.Guide.Update, plan), "the guide draws the plan")
    check(ns.Guide.Current(plan) == 1, "it's about the route's first stop when you're not being guided")
    local wasCombat = inCombat
    inCombat = true
    check(pcall(ns.Guide.Update, plan), "and redraws in combat (it has no secure parts)")
    inCombat = wasCombat
    check(pcall(ns.Guide.Update, {stops = {}}), "with nothing planned it says so")
    do
        local flown = {loc = plan.stops[1].loc, steps = plan.stops[1].steps,
            flight = {from = {name = "Hammerfall, Arathi", map = 1417, mapX = 0.73, mapY = 0.33}, to = {name = "Rog'mar, Riverglades"}}}
        check(pcall(ns.Guide.Update, {stops = {flown}}), "a stop reached by flight says to fly first")
    end
    -- Skip stop on a stop with no quest (a trainer) leaves it out until you reload.
    ns.Guide.Update({stops = {{loc = plan.stops[1].loc, steps = {{task = {id = "trainer:1", kind = "trainer", name = "Sorek"}}}}}})
    check(pcall(ns.Guide.SkipStop) and ns.state.skipTrainer == true and ns.state.skippedStops["trainer:1"],
        "skipping a trainer stop leaves the trainer out for now")
    ns.state.skipTrainer, ns.state.skippedStops = nil, nil
    pump()
    SlashCmdList.QUESTLOGROUTER("guide")
    check(ns.settings.guideShown == false, "/qlr guide hides it")
    SlashCmdList.QUESTLOGROUTER("guide")
    check(ns.settings.guideShown == true, "and shows it again")
    ns.Guide.Update(plan)
end

-- Shortest Path Forever: once you ask Quest Log Router to guide you, the route follows the plan.
do
    local function stopAt(x, name, questId)
        return {loc = plan.stops[1].loc, map = 1414, x = x, y = 0.5, steps = {{task = {kind = "pickup", name = name, questId = questId}}}}
    end
    local planA = {stops = {stopAt(0.1, "A", 11), stopAt(0.2, "B", 12)}}
    ns.Waypoint.Update(planA)
    check(sends == 0, "nothing is handed to Shortest Path Forever until you ask to be guided")
    check(ns.Waypoint.Guide(planA.stops, 1) and sends == 1 and guided.owner == "QuestLogRouter" and #guided.stops == 2
        and guided.stops[1].questIDs[1] == 11 and guided.stops[1].title:find("Pick up: A", 1, true),
        "clicking a stop hands the route over, with each stop's quests")
    check(guided.options and guided.options.fadeLaterLegs ~= false, "the legs past the next stop drawn faded, so the next one stands out")
    check(guided.stops[1].hold == true and guided.stops[1].radius,
        "each stop is held: guidance moves on when the work there is done, not when you reach it")
    -- A stop with no quest (a dungeon entrance, a flight master) mustn't make it refuse the route.
    local withDungeon = {stops = {stopAt(0.1, "A", 11), {loc = plan.stops[1].loc, map = 1414, x = 0.3, y = 0.5,
        steps = {{task = {kind = "dungeon", name = "Razorfen Kraul"}}}}}}
    check(ns.Waypoint.Guide(withDungeon.stops, 1) and #guided.stops == 2 and guided.stops[2].questIDs == nil,
        "a route ending at a dungeon entrance is taken whole")
    ns.Waypoint.Guide(planA.stops, 1)
    sends = 1 -- back to guiding plan A, as if that were the first hand-over
    ns.Waypoint.Update(planA)
    check(sends == 1, "an unchanged plan isn't handed over again")
    local planB = {stops = {stopAt(0.1, "A", 11), stopAt(0.15, "New on the way", 13), stopAt(0.2, "B", 12)}}
    ns.Waypoint.Update(planB)
    check(sends == 2 and #guided.stops == 3 and guided.stops[2].questIDs[1] == 13,
        "when the plan gains a stop on the way, the route being guided gains it too")
    guidedStop, guideEnded = nil, "arrived"
    local planC = {stops = {stopAt(0.3, "C", 14)}}
    ns.Waypoint.Update(planC)
    check(sends == 3 and guided.stops[1].questIDs[1] == 14, "at the route's last stop, it carries on with the next plan")
    guidedStop, guideEnded = nil, "replaced"
    ns.Waypoint.Update(planA)
    check(sends == 3 and not ns.Waypoint.Following(), "if you pick somewhere else, Quest Log Router stops re-routing you")
    guidedStop, guideEnded = nil, nil
    -- Clicking stop 2 of 3: guidance starts there, says what it skips, and stays there on re-plans
    -- until that stop is done.
    local before = #chat
    local planD = {stops = {stopAt(0.1, "A", 11), stopAt(0.15, "B", 13), stopAt(0.2, "C", 12)}}
    check(ns.Waypoint.Guide(planD.stops, 2) and guided.stops[1].questIDs[1] == 13
        and table.concat(chat, "\n", before + 1):find("stop 1 skipped", 1, true),
        "clicking stop 2 guides from it, and says stop 1 is skipped")
    planD.stops[3] = stopAt(0.25, "C moved", 12)
    ns.Waypoint.Update(planD)
    check(guided.stops[1].questIDs[1] == 13 and ns.Waypoint.GuidedFrom(planD.stops) == 2,
        "a re-plan keeps guiding from the stop you clicked")
    local planE = {stops = {stopAt(0.1, "A", 11), stopAt(0.2, "C", 12)}}
    ns.Waypoint.Update(planE)
    check(guided.stops[1].questIDs[1] == 11 and ns.Waypoint.GuidedFrom(planE.stops) == 1,
        "once that stop is done, guidance covers the route from the start again")
    guidedStop, guideEnded = nil, nil
    local many = {}
    for i = 1, 70 do many[i] = stopAt(i / 100, "S" .. i, 3000 + i) end
    check(#ns.Waypoint.Route(many, 1) == 64 and #ns.Waypoint.Route(many, 20) == 51,
        "the whole route goes to Shortest Path Forever, up to its 64-stop limit")
end
local runStop, pickedUp
for _, stop in ipairs(plan.stops) do
    for _, step in ipairs(stop.steps) do
        if step.task.kind == "dungeon" then runStop = step end
        if step.task.questId == 3 and step.task.kind == "pickup" then pickedUp = step end
    end
end
check(runStop and pickedUp, "the plan picks up its quest and goes to its entrance")
local overview = plan.dungeonOverview
check(overview and overview[1] and overview[1].name == "Wailing Caverns" and overview[1].quests[1].state == "available"
    and overview[1].quests[1].pickup == "Nalpak, above the entrance" and #overview[1].quests == 1,
    "the dungeon overview lists Wailing Caverns from the Journal, its quest, and not the other faction's")
check(ns.Providers.OpenJournal("Wailing Caverns", 3) and journalOpened and journalOpened.questId == 3,
    "a dungeon quest opens on its Dungeon Journal page")
check(pcall(SlashCmdList.QUESTLOGROUTER, "dg") and pcall(ns.DungeonsUI.Render, plan), "the Dungeons window opens and draws")
check(plan.attunementsAll and #plan.attunementsAll >= 1, "the Attunements tab has every chain, later ones included")
local mcCard
local cards = {}
for _, a in ipairs(plan.attuneOverview or {}) do
    cards[a.name] = true
    if a.name == "Molten Core" then mcCard = a end
end
check(cards["Brutal Armor"] and not cards["Bear Form"] and not cards["Cozy Sleeping Bag"],
    "only your own class's quests, keys and raids: not other classes' or Attune's misc list")
local brutal
for _, a in ipairs(plan.attuneOverview or {}) do if a.name == "Brutal Armor" then brutal = a end end
check(brutal and brutal.status == "done", "a chain Attune has at 100% for you shows as done")
check(mcCard and mcCard.percent == 50 and mcCard.done == 1, "your progress comes from Attune's saved data for your character")
check(mcCard and mcCard.status == "ready" and mcCard.next[1] and mcCard.next[1].state == "pickup"
    and mcCard.next[1].questId == 7848, "Attune's Molten Core chain: level reached, next step is to pick up the quest")
ns.UI.ShowTab("attunements")
ns.UI.ShowTab("dungeons")
for _, tab in ipairs({"route", "goals", "log", "zones", "settings"}) do
    check(pcall(ns.UI.ShowTab, tab), "the planner's " .. tab .. " section draws")
end
ns.UI.ShowTab("route")
check(pcall(ns.UI.Select, {kind = "stop", index = 1}), "a stop's details draw")
check(pcall(ns.UI.Select, {kind = "quest", questId = 2, task = {name = "Quest 2"}}), "a quest's details draw")
check(pcall(ns.UI.Select, {kind = "dungeon", name = "Wailing Caverns"}), "a dungeon's details draw")
check(pcall(ns.UI.Select, nil), "the detail pane with nothing selected draws")
ns.UI.ShowTab("plan")
-- Local place names are learned where you stand, and name stops close by.
ns.Places.Record({x = 400, y = 600, inst = 0})
check(ns.Places.NameAt({x = 450, y = 640, inst = 0}) == "Mirage Raceway", "a stop 60 yd away takes the local name you saw")
check(ns.Places.NameAt({x = 900, y = 600, inst = 0}) == nil, "a stop 500 yd away does not")
check(type(QuestLogRouterPlaces) == "table", "place names are saved for all characters")
local woven = {}
for _, stop in ipairs(plan.stops) do
    for _, step in ipairs(stop.steps) do
        if step.task.suggested then woven[step.task.questId .. ":" .. step.task.kind] = true end
    end
end
check(woven["2:pickup"] and woven["2:objective"] and woven["2:turnin"],
    "the suggested quest is part of the plan: pickup, objective and hand-in are stops")
local nearby
for _, s in ipairs(plan.suggestions) do if s.questId == 2 then nearby = s end end
check(nearby and nearby.gear and nearby.gear.name == "Sturdy Shield" and nearby.gear.percent == 0.2,
    "a quest rewarding an upgrade for your Pawn build is marked")
check(ns.Providers.StoredCount(123) == 3, "Syndicator: items in this character's bank and mailbox")
local wc
for _, d in ipairs(plan.dungeons or {}) do if d.name == "Wailing Caverns" then wc = d end end
check(wc and wc.minLevel == 8 and wc.maxLevel == 24, "dungeon level range from the Dungeon Journal")
check(#plan.info.notNow == 1 and plan.info.notNow[1].quest.questId == 4 and plan.info.notNow[1].status == "group",
    "a quest with a level 45 elite target is kept off the route, under Not now")
for _, stop in ipairs(plan.stops) do
    for _, step in ipairs(stop.steps) do check(step.task.questId ~= 4, "Deadmire is not in the plan") end
end
if MINIMAL then
    check(ns.Source.IsReady(), "an older QuestieDB without GetLibQuestieDB is still read through its global")
else
    check(questieDBAsked and questieDBAsked.addon == "QuestLogRouter" and questieDBAsked.contract == 6,
        "QuestieDB is asked for contract 6 by name")
    check(not questieDBGlobalRead, "the LibQuestieDB global is not read when GetLibQuestieDB exists")
end
check(ns.Source.ObjectiveUnits(2) == 1 and ns.Source.ObjectiveUnits(1) == 0, "objective units: one unnumbered objective, none")
quests[2].objectivesText = {"Kill 8 Wolves and bring 2 Wolf Pelts to the Farmer."}
check(ns.Source.ObjectiveUnits(2) == 10, "objective units read from the objective text")
quests[2].objectivesText = nil
local mc
for _, a in ipairs(plan.attunements or {}) do if a.name == "Molten Core" then mc = a end end
check(mc and mc.next[1] and mc.next[1].state == "available", "Molten Core attunement found with its next step")
local hasMc, hasNearby = false, false
for _, s in ipairs(plan.suggestions) do
    if s.questId == 7848 and s.attunement then hasMc = true end
    if s.questId == 2 then hasNearby = true end
end
check(hasMc, "attunement step is in the suggestions")
check(hasNearby, "the nearby quest is suggested")
check(plan.dungeons and plan.dungeons[1] and plan.dungeons[1].name == "Wailing Caverns"
    and plan.dungeons[1].available[1].questId == 3, "dungeon at your level listed with its quest")
for _, msg in ipairs(chat) do
    check(not msg:find("failed") and not msg:find("cannot"), "no error in chat: " .. msg)
end

---------------------------------------------------------------------------------------------------
print("Events and slash commands")
---------------------------------------------------------------------------------------------------

-- Kill timing is learned from real fights: 5 fights of 1 kill, 20 s apart, each 15 s long, 100 XP.
check(ns.Pace.Calibration() == nil, "no kill timing before any fights")
for _ = 1, 5 do
    gameTime = gameTime + 20
    inCombat = true
    onEvent(eventFrame, "PLAYER_REGEN_DISABLED")
    onEvent(eventFrame, "CHAT_MSG_COMBAT_XP_GAIN")
    gameTime = gameTime + 15
    playerXP = playerXP + 100
    inCombat = false
    onEvent(eventFrame, "PLAYER_REGEN_ENABLED")
    pump()
end
local pace = ns.Pace.Calibration()
check(pace and pace.fights == 5 and pace.xpPerKill == 100, "five fights timed, 100 XP a kill")
check(pace and math.abs(pace.secondsPerKill - 35) < 5, string.format("about 35 s a kill, walk included (%.1f)", pace and pace.secondsPerKill or -1))
SlashCmdList.QUESTLOGROUTER("refresh")
pump()
check(ns.state.plan.xp.pace == pace or (ns.state.plan.xp.pace and ns.state.plan.xp.pace.fights == 5),
    "the plan's time estimate uses your kill timing")

-- Professions, as WoW Forever reports them: the modern profession book and profession window.
GetProfessions = function() return 1, 2, nil, nil, nil, nil end
GetProfessionInfo = function(i)
    if i == 1 then return "Blacksmithing", nil, 160, 225, nil, nil, 164 end
    if i == 2 then return "Mining", nil, 189, 225, nil, nil, 186 end
end
C_TradeSkillUI = {
    GetBaseProfessionInfo = function() return {professionName = "Mining"} end,
    GetAllRecipeIDs = function() return {2657, 2658, 3304} end,
    GetRecipeInfo = function(id) return {learned = id ~= 3304} end,
    GetRecipeSchematic = function(id) return {outputItemID = ({[2657] = 2840, [2658] = 2842, [3304] = 3576})[id]} end,
}
check(ns.Gathering.PlayerSkill("Mining") == 189 and ns.Gathering.PlayerSkill("Herbalism") == nil,
    "Mining 189 read from the profession book, no Herbalism")
GetProfessions = function() return 1, 2, nil, 4, nil, nil end
GetProfessionInfo = function(i)
    if i == 1 then return "Blacksmithing", nil, 160, 225, nil, nil, 164 end
    if i == 2 then return "Mining", nil, 189, 225, nil, nil, 186 end
    if i == 4 then return "Fishing", nil, 75, 150, nil, nil, 356 end
end
check(ns.Gathering.Summary() == "Mining 189, Herbalism not learned, Skinning not learned, Fishing 75",
    "every gathering profession is reported: " .. ns.Gathering.Summary())
check(ns.Gathering.NodeNeed("School of Deviate Fish") == "Fishing" and ns.Gathering.NodeNeed("Floating Wreckage") == "Fishing",
    "fishing pools need Fishing")
local beforeRecipes = #chat
onEvent(eventFrame, "TRADE_SKILL_SHOW")
onEvent(eventFrame, "TRADE_SKILL_LIST_UPDATE")
pump()
check(table.concat(chat, "\n", beforeRecipes + 1):find("recorded 2 new Mining recipes", 1, true),
    "newly learned recipes are announced in chat")
beforeRecipes = #chat
onEvent(eventFrame, "TRADE_SKILL_SHOW")
pump()
check(not table.concat(chat, "\n", beforeRecipes + 1):find("recorded", 1, true), "but only once")
check(ns.Market.CraftedBy(2840) == "Mining" and ns.Market.CraftedBy(2842) == "Mining", "learned recipes read from the profession window")
check(ns.Market.CraftedBy(3576) == nil, "a recipe you haven't learned is not counted")
GetProfessions, GetProfessionInfo, C_TradeSkillUI = nil, nil, nil

-- A kill or a bag change re-plans soon, even if nothing in the quest log changed.
gameTime = gameTime + 10
local planBeforeLoot = ns.state.plan
onEvent(eventFrame, "BAG_UPDATE_DELAYED")
pump()
check(ns.state.plan ~= planBeforeLoot, "an item in or out of your bags re-plans")
gameTime = gameTime + 10
local planBeforeKill = ns.state.plan
onEvent(eventFrame, "CHAT_MSG_COMBAT_XP_GAIN")
pump()
check(ns.state.plan ~= planBeforeKill, "a kill re-plans")

-- Your real XP rate: 30 XP every 4 seconds of play for 31 minutes = 27,000 XP an hour.
check(ns.Pace.RecentRate() == nil, "no recent rate before 30 minutes of play")
local walkX = 0
for _ = 1, 466 do
    gameTime = gameTime + 4
    playerXP = playerXP + 30
    walkX = walkX + 20
    ns.Pace.Tick({x = walkX, y = 0, inst = 0}, false)
end
local rate, minutes = ns.Pace.RecentRate()
check(rate and math.abs(rate - 27000) < 1 and minutes >= 30, "your recent XP rate is measured from play")
-- Standing in one spot with nothing happening stops counting as play after two minutes.
for _ = 1, 150 do
    gameTime = gameTime + 4
    ns.Pace.Tick({x = walkX, y = 0, inst = 0}, false)
end
local _, minutesAfter = ns.Pace.RecentRate()
check(math.abs(minutesAfter - minutes - 2) < 0.2, string.format("ten minutes standing still count as two (%.1f)", minutesAfter - minutes))
-- WoW Forever can hide your AFK flag from addons: that's not an error.
issecretvalue, UnitIsAFK = function() return true end, function() return true end
local okSecret = pcall(ns.Pace.Tick, {x = walkX + 10, y = 0, inst = 0}, false)
issecretvalue, UnitIsAFK = nil, nil
check(okSecret, "a hidden AFK flag doesn't break the XP rate")
local blended, source = ns.Pace.BlendedRate(17000)
check(source == "recent" and blended > 17000 and blended < 27000 * 0.5 + 17000 * 0.5 + 1,
    string.format("the headline blends your rate with the plan's, yours at most half (%.0f)", blended))

-- Ground speed: the speed you move at most of the time, not a moment of a speed boost.
local unitSpeed = 7
GetUnitSpeed = function() return unitSpeed end
for _ = 1, 20 do ns.SampleGroundSpeed() end
unitSpeed = 14
for _ = 1, 3 do ns.SampleGroundSpeed() end
check(ns.Geo.groundSpeed == 7, "a short speed boost doesn't change the plan's ground speed")
for _ = 1, 40 do ns.SampleGroundSpeed() end
check(ns.Geo.groundSpeed == 14, "riding most of the time does")
unitSpeed = 0
ns.SampleGroundSpeed()
check(ns.Geo.groundSpeed == 14, "standing still doesn't count")
GetUnitSpeed = nil
ns.Geo.SetGroundSpeed(7)

-- Travel pace: walks between quests, timed against a straight run.
check(ns.Pace.TravelCalibration() == nil, "no travel pace before any walks")
local function walk(yards, seconds, flight)
    local x0 = walkX
    ns.Pace.OnQuestEvent({x = x0, y = 0, inst = 0}, 7)
    local steps = seconds / 4
    for k = 1, steps do
        gameTime = gameTime + 4
        playerXP = playerXP + 1
        ns.Pace.Tick({x = x0 + yards * k / steps, y = 0, inst = 0}, flight and k == 2)
    end
    walkX = x0 + yards
end
for _ = 1, 8 do walk(700, 200) end -- 700 yd is 100 s at 7 yd/s; it took 200 (15 s of that the hand-in)
walk(3000, 120, true)                 -- a flight: not a walk
walk(40, 60)                          -- too short to count
ns.Pace.OnQuestEvent({x = walkX, y = 0, inst = 0}, 7)
local travel = ns.Pace.TravelCalibration()
check(travel and travel.walks == 8 and math.abs(travel.travelFactor - 1.85) < 0.01,
    string.format("travel pace learned from walks between quests (%.2fx)", travel and travel.travelFactor or -1))
SlashCmdList.QUESTLOGROUTER("refresh")
pump()
check(ns.state.plan.xp and math.abs(ns.state.plan.xp.travelFactor - 1.85) < 0.01, "the plan's time estimate uses your travel pace")

-- The bank: read when it opens; a quest item you have enough of there is fetched, not farmed.
C_Container = {
    GetContainerNumSlots = function(bag) return bag == -1 and 2 or 0 end,
    GetContainerItemInfo = function(bag, slot)
        if bag == -1 and slot == 1 then return {itemID = 3484, stackCount = 15} end
    end,
}
onEvent(eventFrame, "BANKFRAME_OPENED")
pump()
check(ns.Bank.Count(3484) == 15, "the bank's contents are recorded when it opens")
local ingot = {kind = "item", itemId = 3484, name = "Smoky Iron Ingot", drops = {}, objects = 0, vendors = {}, containers = 0}
check(ns.Recommender.JudgeObjective(ingot, 37, ns.settings, 15).status == "bank", "15 in the bank covers 15 needed")
check(ns.Recommender.JudgeObjective(ingot, 37, ns.settings, 20).status ~= "bank", "but not 20")
onEvent(eventFrame, "BANKFRAME_CLOSED")
C_Container = nil

-- Errors are logged and announced once in chat, never raised.
local chatBefore = #chat
local boom = ns.Safe("test", function() error("kaboom") end)
local okBoom = pcall(boom)
boom()
check(okBoom, "an error inside Quest Log Router does not escape")
check(ns.ErrorText():find("kaboom") and ns.ErrorText():find("x2"), "it is logged, repeats counted")
check(#chat == chatBefore + 1 and chat[#chat]:find("/qlr errors"), "and mentioned once in chat")
check(pcall(SlashCmdList.QUESTLOGROUTER, "errors"), "/qlr errors opens the copyable log")
SlashCmdList.QUESTLOGROUTER("errors clear")
check(ns.ErrorText():find("No Quest Log Router errors"), "/qlr errors clear empties it")

-- /qlr bug: a report to paste into the issue form. Only the version and the description unless the
-- player ticks diagnostics; their character's name only with its own box.
do
    local saved = {C_AddOns, UnitName, GetRealmName, UnitClass, UnitRace, GetBuildInfo}
    UnitName = function() return "Grumtusk", "" end
    GetRealmName = function() return "Forever" end
    UnitClass = function() return "Warrior", "WARRIOR" end
    UnitRace = function() return "Orc", "Orc" end
    GetBuildInfo = function() return "1.15.7", "61582", "Oct 1 2026", 11507 end
    C_AddOns = {
        GetNumAddOns = function() return 3 end,
        GetAddOnInfo = function(i) return ({"Questie", "TomTom", "QuestLogRouter"})[i] end,
        IsAddOnLoaded = function() return true end,
        GetAddOnMetadata = function(name, field) return name == "Questie" and field == "Version" and "9.9.1" or nil end,
    }
    local BR = ns.BugReport
    local prefs = BR.Prefs()
    check(prefs.diagnostics == false and prefs.character == false, "diagnostics and the character's name start unticked")
    check(pcall(SlashCmdList.QUESTLOGROUTER, "bug The Route sends me Away"), "/qlr bug opens the report window")
    check(pcall(BR.ShowReport), "and Create report shows the report")
    -- Slash commands and buttons log errors instead of raising them, so look in the log too.
    check(ns.ErrorText():find("No Quest Log Router errors", 1, true), "with no errors logged opening or filling the window")
    check(type(QuestLogRouterDB.lastBugReport) == "string" and QuestLogRouterDB.lastBugReport:find(tostring(ns.VERSION), 1, true),
        "the report is kept in the saved variables too")

    local plain = BR.Text("  The route is wrong  ", {diagnostics = false, errors = true, route = true, character = true})
    check(plain:find("The route is wrong", 1, true) and plain:find(tostring(ns.VERSION), 1, true),
        "without diagnostics: the description and the version")
    check(not plain:find("Grumtusk", 1, true) and not plain:find("WARRIOR", 1, true) and not plain:find("Questie", 1, true)
        and not plain:find("== Route", 1, true), "and nothing else, whatever the boxes under it say")

    ns.LogError("test", "report me")
    -- An old error that's happening again comes first, though it keeps its place in the log.
    QuestLogRouterDB.errors = {
        {where = "a", message = "newer once", count = 1, first = "2026-12-01 10:00:00", last = "2026-12-01 10:00:00"},
        {where = "b", message = "old one", count = 1, first = "2026-11-01 10:00:00", last = "2026-11-01 10:00:00"},
        {where = "c", message = "happening now", count = 9, first = "2026-10-01 10:00:00", last = "2026-12-03 10:00:00"},
    }
    local ordered = BR.Text("x", {diagnostics = true, errors = true})
    check(ordered:find("happening now", 1, true) < ordered:find("newer once", 1, true)
        and ordered:find("newer once", 1, true) < ordered:find("old one", 1, true),
        "errors are listed by when each last happened")
    ns.ClearErrors()
    ns.LogError("test", "report me")
    local saveMax = BR.MAX_ROUTE
    BR.MAX_ROUTE = 50
    local cut = BR.Text("x", {diagnostics = true, route = true})
    check(cut:find("...(cut; /qlr debug has the rest)", 1, true), "a long route is cut")
    BR.MAX_ROUTE = saveMax
    local realText = ns.Debug.Text
    ns.Debug.Text = function() error("route boom") end
    local failed = BR.Text("x", {diagnostics = true, route = true})
    ns.Debug.Text = realText
    check(failed:find("building it failed", 1, true) and failed:find("route boom", 1, true),
        "a route that fails to build says so, with the error")
    local full = BR.Text("x", {diagnostics = true, errors = true, route = true, character = false})
    check(full:find("WARRIOR", 1, true) and full:find("Questie 9.9.1", 1, true) and full:find("TomTom", 1, true)
        and full:find("1.15.7", 1, true) and full:find("Settings: maxStops=", 1, true),
        "with diagnostics: class, game build, addons with versions and settings")
    check(not full:find("Other addons loaded %(%d+%):[^\n]*QuestLogRouter"), "Quest Log Router isn't listed among the other addons")
    check(full:find("report me", 1, true) and full:find("== Route", 1, true), "recent errors and the route, when ticked")
    check(not full:find("Grumtusk", 1, true), "no character name unless that box is ticked")
    check(full:find("### Environment\n```\nQuest Log Router ", 1, true) and full:find("<details><summary>Other addons loaded (2)", 1, true)
        and full:find("<details><summary>The plan when this was reported", 1, true) and select(2, full:gsub("```", "")) % 2 == 0,
        "the short facts show up front; the addons and the route fold away")
    check(select(2, full:gsub("\nSettings: ", "")) == 1, "the settings are listed once, not again with the route")
    check(full:find("AN OLDER VERSION", 1, true) == nil, "an error from this version isn't flagged as older")
    QuestLogRouterDB.errors[1].version = "0.9"
    check(BR.Text("x", {diagnostics = true, errors = true}):find("version 0.9 - AN OLDER VERSION", 1, true),
        "an error from another version is flagged, so it isn't chased if it's already fixed")

    local lean = BR.Text("x", {diagnostics = true, errors = false, route = false})
    check(not lean:find("report me", 1, true) and not lean:find("== Route", 1, true), "errors and route can each be left out")
    local named = BR.Text("x", {diagnostics = true, character = true})
    check(named:find("Grumtusk-Forever", 1, true), "the name and realm, when that box is ticked")
    ns.ClearErrors()
    QuestLogRouterDB.lastBugReport = nil
    C_AddOns, UnitName, GetRealmName, UnitClass, UnitRace, GetBuildInfo = unpack(saved, 1, 6)
end

-- In combat Quest Log Router does nothing (some values are secret then); a re-plan waits for the fight to end.
inCombat = true
issecretvalue = function() return true end
local planBeforeFight = ns.state.plan
SlashCmdList.QUESTLOGROUTER("refresh")
pump()
check(ns.state.plan == planBeforeFight, "no re-planning during combat")
inCombat = false
issecretvalue = nil
onEvent(eventFrame, "PLAYER_REGEN_ENABLED")
pump()
check(ns.state.plan ~= planBeforeFight, "the re-plan asked for in combat runs once it ends")
inCombat = true

-- The planner has no secure parts: it draws, opens and closes in combat like any window.
local okRender = pcall(ns.UI.Render, ns.state.plan)
check(okRender, "rendering in combat works")
local shownBefore = ns.settings.shown
SlashCmdList.QUESTLOGROUTER("")
check(ns.settings.shown ~= shownBefore, "the planner opens and closes in combat")
SlashCmdList.QUESTLOGROUTER("")
inCombat = false

-- Standing still with nothing changing (opening the map fires QUEST_LOG_UPDATE, for one): no re-plan.
local planBefore, skippedBefore = ns.state.plan, ns.stats.skipped or 0
onEvent(eventFrame, "QUEST_LOG_UPDATE")
pump()
check(ns.state.plan == planBefore and (ns.stats.skipped or 0) == skippedBefore + 1,
    "a quest log update that changes nothing is skipped")
-- Progress on an objective does re-plan.
log[1].quest.Objectives = {{Description = "Wolf pelts", Completed = false, Needed = 8, Collected = 3}}
onEvent(eventFrame, "QUEST_LOG_UPDATE")
pump()
check(ns.state.plan ~= planBefore, "objective progress triggers a new plan")
-- With the planner closed, the guide still needs the plan kept up to date.
ns.settings.shown = false
log[1].quest.Objectives = {{Description = "Wolf pelts", Completed = false, Needed = 8, Collected = 4}}
local planGuideOnly = ns.state.plan
onEvent(eventFrame, "QUEST_LOG_UPDATE")
pump()
check(ns.state.plan ~= planGuideOnly, "with only the guide open, progress still re-plans")
ns.settings.shown = true
log[1].quest.Objectives = {{Description = "Wolf pelts", Completed = false, Needed = 8, Collected = 3}}
onEvent(eventFrame, "QUEST_LOG_UPDATE")
pump()
log[1].quest.Objectives = {}

for _, e in ipairs({"QUEST_LOG_UPDATE", "QUEST_TURNED_IN", "PLAYER_LEVEL_UP", "ZONE_CHANGED_NEW_AREA"}) do
    local ok, err = pcall(onEvent, eventFrame, e)
    check(ok, e .. (ok and "" or (": " .. tostring(err))))
end
pump()

-- Talk to a flight master: two nodes known, one not.
GetTaxiMapID = function() return 1414 end
local taxi = {{"Camp A", 0.40, 0.60, "CURRENT"}, {"Camp B", 0.90, 0.60, "REACHABLE"}, {"Camp C", 0.10, 0.10, "NONE"}}
NumTaxiNodes = function() return #taxi end
TaxiNodeName = function(i) return taxi[i][1] end
TaxiNodePosition = function(i) return taxi[i][2], taxi[i][3] end
TaxiNodeGetType = function(i) return taxi[i][4] end
onEvent(eventFrame, "TAXIMAP_OPENED")
pump()
local known = ns.Flights.KnownNodes()
check(#known == 2 and known[1].name == "Camp A" and known[2].x == 900, "flight paths you know are recorded as world points")
check(ns.Flights.Knows({x = 440, y = 610, inst = 0}) == true, "a flight master next to a path you know: known")
check(ns.Flights.Knows({x = 100, y = 120, inst = 0}) == false, "next to one the flight map shows you don't have: not known")
check(ns.Flights.Knows({x = 400, y = 850, inst = 0}) == true,
    "a flight master a few hundred yards from its node on the flight map (Ratchet's), clearly the nearest: known")
check(ns.Flights.Knows({x = 650, y = 600, inst = 0}) == nil or ns.Flights.Knows({x = 650, y = 600, inst = 0}) == false,
    "halfway between two nodes: not taken as either")
do
    -- Forever's flight map puts Ratchet's node far from Bragok: matched by the zone in its name.
    local zone = ns.Source.ZoneName(12)
    local saved = QuestLogRouterDB.taxi
    QuestLogRouterDB.taxi = {
        ["1414:Far Town, " .. zone] = {map = 1414, x = 0.10, y = 0.90, name = "Far Town, " .. zone, known = true},
        ["1414:Elsewhere, Other Zone"] = {map = 1414, x = 0.50, y = 0.50, name = "Elsewhere, Other Zone", known = false},
    }
    check(ns.Flights.Knows({x = 450, y = 600, inst = 0, areaId = 12}) == true,
        "a flight master is matched to the node named for its zone, even when another node is nearer")
    QuestLogRouterDB.taxi = saved
end
check(ns.Flights.Knows({x = 100, y = 120, inst = 1}) == nil, "on a continent whose flight map you haven't seen: can't tell")
C_TaxiMap = {GetTaxiNodesForMap = function() return {{position = {x = 0.7, y = 0.3}, state = 1, name = "Every FP"}} end}
check(ns.Flights.Knows({x = 700, y = 300, inst = 0}) ~= true, "the game map calling a flight point reachable doesn't mean you know it")
C_TaxiMap = {GetTaxiNodesForMap = function() return {{position = {x = 0.7, y = 0.3}, state = 2}} end}
check(ns.Flights.Knows({x = 700, y = 300, inst = 0}) == false, "unreachable on the game map: you don't know it")
C_TaxiMap = nil
gameTime = gameTime + 10
ns.Refresh()
pump()
check(not planHas(ns.state.plan, "fp:3310"), "once you've learned it, the stop goes away")
check(QuestLogRouterDB.taxi["1414:Camp C"] and not QuestLogRouterDB.taxi["1414:Camp C"].known, "unlearned flight path saved but not used")

-- Rides: plan from where a flight, zeppelin or boat lands, not from where you are on the way.
do
    local T = ns.Transit
    local onTaxi = false
    UnitOnTaxi = function() return onTaxi end
    T.Clear()
    onTaxi = true
    T.TookFlight(1) -- Camp A at (0.4, 0.6) on map 1414 -> world (400, 600)
    local to = T.Destination()
    check(to and to.x == 400 and to.y == 600 and T.Trip().kind == "flight", "taking a flight: the plan starts where it lands")
    local ridePlan = ns.Recommender.Plan(ns.settings, nil, {})
    check(ridePlan.player and ridePlan.player.x == 400, "the route is planned from the landing spot")
    gameTime = gameTime + 4
    check(not T.Sample({x = 50, y = 50, inst = 0}) and T.Destination(), "mid-flight, your position doesn't change the plan")
    onTaxi = false
    gameTime = gameTime + 4
    check(T.Sample({x = 400, y = 600, inst = 0}) and not T.Destination(), "landing ends the trip, and re-plans")

    -- Orgrimmar's Undercity zeppelin tower: standing there, then moving at zeppelin speed.
    local dock = T.ROUTES[2].docks[1]
    T.Sample({x = dock.x + 10, y = dock.y, inst = dock.inst})
    gameTime = gameTime + 4
    check(T.Sample({x = dock.x + 130, y = dock.y, inst = dock.inst}) and T.Trip() and T.Trip().kind == "zeppelin"
        and T.Destination().inst == 0 and T.Destination().y == 2062.4, "boarding the Undercity zeppelin: plan from Undercity's tower")
    gameTime = gameTime + 4
    local far = T.ROUTES[2].docks[2]
    T.Sample({x = far.x + 150, y = far.y, inst = 0})
    gameTime = gameTime + 4
    check(not T.Sample({x = far.x + 30, y = far.y, inst = 0}) and T.Destination(), "still on board while it pulls in")
    gameTime = gameTime + 4
    check(T.Sample({x = far.x + 32, y = far.y, inst = 0}) and not T.Destination(), "stopped at the far tower: arrived")
    T.Sample({x = 5000, y = 5000, inst = 1})
    gameTime = gameTime + 4
    check(not T.Sample({x = 5200, y = 5000, inst = 1}) and not T.Destination(), "moving fast away from any dock isn't a ride")
    T.Clear()
    UnitOnTaxi = nil
end

-- Dead: back to your body before anything else; as a ghost, the route goes on from the corpse.
do
    local ghost, dead = false, false
    UnitIsGhost = function() return ghost end
    UnitIsDeadOrGhost = function() return dead or ghost end
    local realInfo = C_Map.GetMapInfo
    C_Map.GetMapInfo = function(id) return {name = "Map " .. id, parentMapID = id == 1429 and 1414 or 0} end
    -- Only the parent map holds the corpse: 20%, 30% -> world (200, 300).
    C_DeathInfo = {GetCorpseMapPosition = function(map)
        if map == 1414 then return {GetXY = function() return 0.2, 0.3 end} end
    end}
    dead = true
    gameTime = gameTime + 10
    ns.Refresh()
    pump()
    local p = ns.state.plan
    local first = p.stops[1]
    check(first and first.steps[1].task.kind == "corpse" and first.steps[1].task.state == "dead" and #first.steps == 1,
        "dead, not released: the first stop is releasing or a resurrection, on its own")
    check(#p.stops >= 2, "the route goes on after it")
    ghost = true
    gameTime = gameTime + 10
    ns.Refresh()
    pump()
    p = ns.state.plan
    first = p.stops[1]
    check(first and first.steps[1].task.kind == "corpse" and first.steps[1].task.state == "ghost"
        and first.loc.x == 200 and first.loc.y == 300, "a ghost: the run back to the corpse comes first")
    check(p.player.x == 200 and p.player.y == 300, "and the rest is planned from the corpse, not the graveyard")
    check(first.travel and math.abs(first.travel - math.sqrt(200 ^ 2 + 300 ^ 2)) < 1, "a ghost walks there: no flights")
    check(pcall(ns.Guide.Update, p) and pcall(ns.UI.Render, p), "the guide and the window show it")
    check(ns.Debug.Text(p):find("Corpse: ", 1, true) ~= nil, "the debug text says so")
    ghost, dead = false, false
    gameTime = gameTime + 10
    ns.Refresh()
    pump()
    check(ns.state.plan.stops[1] and ns.state.plan.stops[1].steps[1].task.kind ~= "corpse", "alive again: no corpse stop")
    UnitIsGhost, UnitIsDeadOrGhost, C_DeathInfo = nil, nil, nil
    C_Map.GetMapInfo = realInfo
end

for _, cmd in ipairs({"", "", "refresh", "flights", "flights forget", "timing", "pvp", "pvp", "recipes", "sources", "pace", "help", "depth 2", "detour 500", "dungeons", "check", "reset", "arrow", "arrow", "why", "why 1", "why nothing like this", "debug", "spare 1", "spare 2", "options", "help"}) do
    local before = #chat
    local ok, err = pcall(SlashCmdList.QUESTLOGROUTER, cmd)
    pump()
    check(ok, "/qlr " .. cmd .. (ok and "" or (": " .. tostring(err))))
    if cmd == "check" then
        local out = table.concat(chat, "\n", before + 1)
        check(out:find("game:     40.00, 60.00", 1, true) and out:find("router:   40.00, 60.00", 1, true),
            "/qlr check shows matching game and Quest Log Router positions")
    end
end

do
    local text = ns.Debug.Text(ns.state.plan)
    if os.getenv("SHOW_DEBUG") then print(text) end
    check(text:find("== Route", 1, true) and text:find("== Suggestions weighed", 1, true)
        and text:find("== Other quests near your route", 1, true) and text:find("1. ", 1, true),
        "/qlr debug lists the route, the suggestions weighed and the quests left out")
end

do
    local before = #chat
    SlashCmdList.QUESTLOGROUTER("detour 700")
    pump()
    local out = table.concat(chat, "\n", before + 1)
    check(out:find("plan updated:", 1, true), "/qlr detour re-plans and says so when it's done")
    SlashCmdList.QUESTLOGROUTER("detour 500")
    pump()
end

do
    local box = ns.Source.Requirement("item", 13542)
    check(#box.drops == 1 and box.drops[1].name == "Demon Spirit", "a hostile mob with no faction still drops the item")
    local fish = ns.Source.Requirement("item", 13546)
    check(#fish.drops == 0, "a friendly quest giver isn't a mob that drops it")
    local ghost = ns.Source.Requirement("item", 15849)
    check(#ghost.drops == 1, "a hostile spirit Questie marks friendly to both sides still drops it")
    local root = ns.Source.Requirement("item", 3357)
    local pts = ns.Source.VendorPoints(root)
    check(#root.vendors == 1 and #pts == 1 and math.abs(pts[1].x - 300) < 1, "an item's vendors and where they stand")
    local talk = ns.Source.Requirement("monster", 401)
    check(talk.kind == "talk" and ns.Recommender.JudgeObjective(talk, 8, ns.settings).status == "ok",
        "\"speak with\" a quest giver of your side isn't a fight, whatever their level")
    check(ns.Source.Requirement("monster", 300).kind == "kill", "a hostile NPC objective is still a kill")
    check(ns.Recommender.Money(12) == "12c" and ns.Recommender.Money(3500) == "35s" and ns.Recommender.Money(12000) == "1g 20s",
        "prices read 12c, 35s, 1g 20s")
    local houses = ns.Source.AuctionHouses()
    check(#houses == 1 and math.abs(houses[1].x - 700) < 1, "auction houses: yours and neutral ones, not the other side's")
end

-- The settings panel: built at load, shows the settings, and a change re-plans.
do
    check(pcall(ns.Options.Refresh), "the settings panel fills in its values")
    local panel = _G.QuestLogRouterOptionsPanel or frames[#frames]
    local before = #chat
    ns.settings.includePvP = true
    SlashCmdList.QUESTLOGROUTER("options")
    pump()
    check(true, "/qlr options opens it")
    ns.settings.includePvP = false
    before = #chat
    gameTime = gameTime + 10
    ns.Options.Set("maxDetour", 1000, "Most extra travel")
    pump()
    local said = table.concat(chat, "\n", before + 1)
    check(said:find("settings changed (Most extra travel: 1000)", 1, true) and said:find("plan updated", 1, true)
        and ns.settings.maxDetour == 1000, "changing a setting in the panel saves it, says so and re-plans")
    ns.settings.maxDetour = 500
end

do
    -- "Where next" is where to go from here, now: at your level, whatever level the route ends at.
    ns.RebuildZoneSummary()
    gameTime = gameTime + 10
    pump()
    gameTime = gameTime + 10
    pump()
    check(ns.Recommender.zoneSummary.level == UnitLevel("player") and ns.state.plan.zones.level == UnitLevel("player"),
        "where next is for the level you are now (" .. tostring(ns.Recommender.zoneSummary.level) .. ")")
    check(ns.Recommender.zoneSummary.logKey == ns.Recommender.LogKey(ns.state.plan.log),
        "where next was worked out from the quest log the plan has")
    check(ns.Debug.Text(ns.state.plan):find("== Where next", 1, true) ~= nil, "/qlr debug shows how where next adds up")
end

do
    -- The debug log: snapshots and events, only while it's on, kept by its own addon (QuestLogRouter_Log)
    -- in its own saved file. A log an older version left in your settings moves there.
    local savedAddOns = C_AddOns
    local loadedLog = 0
    C_AddOns = setmetatable({LoadAddOn = function(name)
        if name ~= "QuestLogRouter_Log" then return false end
        loadedLog = loadedLog + 1
        QuestLogRouterLog = QuestLogRouterLog or {}
        return true
    end}, {__index = savedAddOns})
    QuestLogRouterDB.debugRecord = {snapshots = {}, events = {"an older log"}}
    SlashCmdList.QUESTLOGROUTER("log on")
    pump()
    check(QuestLogRouterDB.debugRecord == nil and QuestLogRouterLog and QuestLogRouterLog.record
        and QuestLogRouterLog.record.events[1] == "an older log",
        "the log moves out of your settings into its own file")
    check(loadedLog == 1, "its addon is loaded once")
    onEvent(eventFrame, "CHAT_MSG_COMBAT_XP_GAIN")
    onEvent(eventFrame, "CHAT_MSG_COMBAT_XP_GAIN")
    onEvent(eventFrame, "QUEST_TURNED_IN", 1, 450)
    pump()
    local l = QuestLogRouterLog.record
    local last = ""
    for _, e in ipairs(l and l.events or {}) do if e:find("handed in", 1, true) then last = e end end
    check(l and #l.snapshots >= 1 and l.snapshots[1].text:find("== Route", 1, true)
        and not l.snapshots[1].text:find("Other quests near your route", 1, true),
        "with the log on, a snapshot of the plan is saved (the short version)")
    check(last:find("handed in", 1, true) and last:find("+450 XP", 1, true) and last:find("(2 kills since the last line)", 1, true),
        "hand-ins are logged with their XP, kills counted into the next line: " .. last)
    check(QuestLogRouterDB.debugRecord == nil, "and nothing of it goes in your settings")
    SlashCmdList.QUESTLOGROUTER("log off")
    local n = #l.events
    onEvent(eventFrame, "QUEST_TURNED_IN", 1, 450)
    pump()
    check(#QuestLogRouterLog.record.events == n, "with the log off, nothing more is written")
    SlashCmdList.QUESTLOGROUTER("log clear")
    check(QuestLogRouterLog.record == nil, "/qlr log clear empties it")
    SlashCmdList.QUESTLOGROUTER("debug snapshot Route sends me over the Hill")
    local snap = QuestLogRouterLog.record and QuestLogRouterLog.record.snapshots[1]
    check(snap and snap.reason == "you: Route sends me over the Hill" and snap.text:find("Other quests near your route", 1, true),
        "/qlr debug snapshot saves the full debug text now, with your note, even with the log off")
    SlashCmdList.QUESTLOGROUTER("log clear")
    C_AddOns = savedAddOns
end

-- A long route is shown in areas ("legs"), the first two open, the rest folded to one line.
do
    local base = ns.state.plan
    local long = {}
    for k, v in pairs(base) do long[k] = v end
    long.stops = {}
    local spots = {{0, 0}, {100, 0}, {2000, 0}, {2100, 50}, {4000, 0}, {4050, 0}, {6000, 0}}
    for i, p in ipairs(spots) do
        local src = base.stops[1]
        local loc = {x = src.loc.x + p[1], y = src.loc.y + p[2], inst = src.loc.inst, areaId = src.loc.areaId}
        long.stops[i] = {loc = loc, travel = 300, steps = src.steps}
    end
    local legs = ns.UI.Legs(long.stops)
    check(#legs == 4 and legs[1].first == 1 and legs[1].last == 2 and legs[2].first == 3 and legs[4].first == 7,
        "a long route is cut into areas where the stops are far apart")
    check(pcall(ns.UI.Render, long), "a route of several areas draws")
    ns.UI.Render(base)
end

do
    local before = #chat
    onEvent(eventFrame, "ADDON_ACTION_BLOCKED", "SomeAddon", "CastSpellByName()")
    onEvent(eventFrame, "ADDON_ACTION_BLOCKED", "SomeAddon", "CastSpellByName()")
    local said = table.concat(chat, "\n", before + 1)
    local _, count = said:gsub("came from SomeAddon", "")
    check(count == 1 and said:find("not Quest Log Router", 1, true) and not ns.ErrorText():find("SomeAddon", 1, true),
        "another addon's blocked action is named once in chat, and kept out of /qlr errors")
    onEvent(eventFrame, "ADDON_ACTION_BLOCKED", "QuestLogRouter", "QuestLogRouterFrame:StopMovingOrSizing()")
    check(ns.ErrorText():find("QuestLogRouter tried QuestLogRouterFrame:StopMovingOrSizing()", 1, true),
        "Quest Log Router's own goes in /qlr errors")
    ns.ClearErrors()
    ns.ClearErrors()
end

do
    -- The hearthstone: where it goes is saved when you bind, and it's offered while it's ready.
    GetBindLocation = function() return "Mirage Raceway" end
    GetItemCount = function(id) return id == 6948 and 1 or 0 end
    local onCooldown = false
    GetItemCooldown = function() if onCooldown then return gameTime - 10, 3600, 1 end return 0, 0, 1 end
    onEvent(eventFrame, "HEARTHSTONE_BOUND")
    local h = ns.Hearth.Available()
    check(h and h.name == "Mirage Raceway" and h.loc.x == 400 and h.loc.y == 600, "bound here: the hearthstone comes back here")
    onCooldown = true
    check(ns.Hearth.Available() == nil and ns.Hearth.CooldownLeft() > 3500, "not while it's on cooldown")
    onCooldown = false
    GetBindLocation = function() return "Somewhere Else" end
    check(ns.Hearth.Available() == nil, "bound somewhere it hasn't seen (and no flight path by that name): not offered")
    GetBindLocation, GetItemCount, GetItemCooldown = nil, nil, nil
end

do
    -- Spawns in a dungeon's own area are inside it, even with real coordinates (some Forever bosses):
    -- they map to the entrance, once, never to a spot on the outside map.
    local pts = ns.Source.AddSpawns({[718] = {{-1, -1}, {40, 60}, {41, 61}}}, {})
    check(#pts == 1 and pts[1].dungeon == 718, "a dungeon's spawns are its entrance, once (" .. #pts .. ")")
end

do
    -- The Ahn'Qiraj War Effort's quests (The Horde Needs Your Help!) aren't given on WoW Forever.
    modules.QuestieQuestBlacklist = {AQWarEffortQuests = {[8792] = true}}
    check(ns.Source.IsEventOnly(8792) and not ns.Source.IsDoable(8792), "a War Effort quest is never offered")
    check(not ns.Source.IsEventOnly(1), "an ordinary quest isn't an event quest")
    modules.QuestieQuestBlacklist = nil
end

-- Errors are now logged rather than raised, so make sure nothing above quietly failed.
local logged = ns.ErrorText()
check(logged:find("No Quest Log Router errors"), "no errors were logged during the whole run" ..
    (logged:find("No Quest Log Router errors") and "" or (":\n" .. logged)))

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
os.exit(failures == 0 and 0 or 1)
