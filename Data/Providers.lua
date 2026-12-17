-- Quest Log Router: data from other well-maintained addons, so Quest Log Router does not keep its own copies.
--   Attune (Attune_Data)              dungeon quest lists and level ranges, keys and raid attunement chains,
--                                     including the dungeons new in WoW Forever
--   Shortest Path Forever (its API)   real travel times (paths, flight paths, boats, zeppelins, portals)
--                                     and turn-by-turn guidance when you click a stop
--   Syndicator (its API)              quest items already sitting in your bank or mailbox
--   Pawn (its public functions)       whether a quest reward is an upgrade for the build you chose in Pawn
--   GearQuest Forever (its data)      whether a quest reward is one of its leveling gear picks for your spec
--   Auctionator                       Auction House prices (read in Data/Market.lua)
-- Each one is read only here, and only through its public data or API, so a change in one of them
-- means fixing this file. All of them are optional (only Questie is required): when an addon is missing
-- or has changed, Quest Log Router falls back to its own data (Data/Attunements.lua, its own travel model) instead of breaking.
-- tests/run.sh checks this by running the load test again with only Questie installed.
local _, ns = ...

local Providers = {}
ns.Providers = Providers

---------------------------------------------------------------------------------------------------
-- Attune
---------------------------------------------------------------------------------------------------

local QUEST_STEPS = {["Pick Up"] = true, ["Turn In"] = true, ["Quest"] = true}

local function attuneGroups()
    local L = AttuneLang
    if type(L) ~= "table" then return nil end
    local ok, raids, keys, dungeons = pcall(function() return L["RAIDS"], L["KEYS"], L["DUNGEONS"] end)
    if not ok then return nil end
    return {[raids] = "raid", [keys] = "key", [dungeons] = "dungeon"}
end

local attuneCache

local itemCounts
---How many of an item a quest asks for, from Attune's chains (its "Item" steps carry a COUNT:
---8 Thundering Charms for Essence of the Exile). The quest database only says which items, not how
---many. nil when Attune doesn't list it.
function Providers.ItemCount(itemId)
    if not itemCounts then
        local data = Attune_Data
        if type(data) ~= "table" or type(data.steps) ~= "table" then return nil end
        itemCounts = {}
        for _, step in ipairs(data.steps) do
            local id, count = tonumber(step.ID_WOWHEAD), tonumber(step.COUNT)
            if step.TYPE == "Item" and id and count and count > (itemCounts[id] or 0) then itemCounts[id] = count end
        end
    end
    return itemCounts[itemId]
end

---Attune's dungeons, keys and raids for your faction, each with its quests in order.
---@return table[]? {name, kind = "raid"|"key"|"dungeon", minLevel?, maxLevel?, requiredLevel?, quests = {questId...}}
function Providers.Attunes()
    if attuneCache then return attuneCache end
    local data = Attune_Data
    local groups = attuneGroups()
    local faction = UnitFactionGroup and UnitFactionGroup("player")
    -- Not ready yet (Attune still loading, or your faction not known so early): try again next time
    -- rather than settling on Quest Log Router's own, rougher dungeon list for the whole session.
    if type(data) ~= "table" or type(data.attunes) ~= "table" or type(data.steps) ~= "table" or not groups
        or not faction then
        return nil
    end
    local byId = {}
    local out = {}
    for _, a in ipairs(data.attunes) do
        local kind = groups[a.GROUP]
        if kind and (a.FACTION == "Both" or a.FACTION == faction) then
            local entry = {name = a.NAME, kind = kind, icon = a.ICON, attuneId = a.ID, quests = {}, steps = {}}
            local lo, hi = tostring(a.LEVELS or ""):match("(%d+)%s*%-%s*(%d+)")
            entry.minLevel, entry.maxLevel = tonumber(lo), tonumber(hi)
            byId[a.ID] = entry
            out[#out + 1] = entry
        end
    end
    for _, s in ipairs(data.steps) do
        local entry = byId[s.ID_ATTUNE]
        if entry then entry.steps[#entry.steps + 1] = s end
    end
    for _, entry in ipairs(out) do
        table.sort(entry.steps, function(a, b)
            local sa, sb = tonumber(a.STAGE) or 0, tonumber(b.STAGE) or 0
            if sa ~= sb then return sa < sb end
            return (tonumber(a.ID) or 0) < (tonumber(b.ID) or 0)
        end)
        local seen = {}
        for _, s in ipairs(entry.steps) do
            local id = tonumber(s.ID_WOWHEAD)
            if QUEST_STEPS[s.TYPE] and id and id > 0 and not seen[id] then
                seen[id] = true
                entry.quests[#entry.quests + 1] = id
            elseif s.TYPE == "Level" and id then
                entry.requiredLevel = math.max(entry.requiredLevel or 0, id)
            end
        end
        entry.steps = nil
    end
    attuneCache = out
    return out
end

---The Attune chains that matter for you: your own class's quests, dungeon keys and raid attunements
---(not other classes', not dungeons, which are on the Dungeons tab, nor Attune's misc and progression
---lists), with your progress as Attune tracks it, step by step.
---@return table[]? {id, name, group, icon, description?, percent, done, total,
---  steps = {{id, type, target (quest/npc/item id or level), location, done, after = {stepId...}}}}
function Providers.AttuneProgress()
    local data, L = Attune_Data, AttuneLang
    if type(data) ~= "table" or type(data.attunes) ~= "table" or type(data.steps) ~= "table" or type(L) ~= "table" then
        return nil
    end
    local faction = UnitFactionGroup and UnitFactionGroup("player")
    -- Attune keys each character the way its own (private) Attune_CharacterKey does: on Forever the
    -- name and surname ("Name Surname"), elsewhere name-realm.
    local toons = type(Attune_DB) == "table" and type(Attune_DB.toons) == "table" and Attune_DB.toons or {}
    local name, extra = UnitName("player")
    local toon = (extra and extra ~= "" and toons[name .. " " .. extra]) or toons[name]
    if not toon and name then
        for k, t in pairs(toons) do
            if type(k) == "string" and (k:sub(1, #name + 1) == name .. " " or k:sub(1, #name + 1) == name .. "-") then
                toon = t
                break
            end
        end
    end
    toon = toon or {}
    local doneFlags, percents = toon.done or {}, toon.attuned or {}
    local _, myClass = UnitClass("player")
    local okGroups, raids, keys = pcall(function() return L["RAIDS"], L["KEYS"] end)
    local wanted = okGroups and {[raids] = true, [keys] = true} or {}
    local out, byId = {}, {}
    for _, a in ipairs(data.attunes) do
        local mine = (a.CLASS ~= nil and a.CLASS == myClass) or (a.CLASS == nil and wanted[a.GROUP])
        if mine and (a.FACTION == nil or a.FACTION == "Both" or a.FACTION == faction) then
            local entry = {id = a.ID, name = a.NAME, group = a.GROUP, icon = a.ICON, description = a.DESC,
                percent = tonumber(percents[a.ID]), steps = {}, done = 0, total = 0}
            byId[a.ID] = entry
            out[#out + 1] = entry
        end
    end
    for _, s in ipairs(data.steps) do
        local entry = byId[s.ID_ATTUNE]
        -- Attune's own filter for steps that belong to a game version or patch you aren't on.
        local shown = true
        if showPatchStep then
            local ok, show = pcall(showPatchStep, s)
            if ok and show == false then shown = false end
        end
        if entry and shown and s.TYPE ~= "Spacer" and not s.FOLLOW then
            local after = {}
            for id in tostring(s.FOLLOWS or ""):gmatch("[^,%s]+") do
                if id ~= "0" then after[#after + 1] = id end
            end
            local step = {id = s.ID, type = s.TYPE, target = tonumber(s.ID_WOWHEAD), location = s.LOCATION,
                text = s.STEP, done = (doneFlags[s.ID_ATTUNE .. "-" .. s.ID] or false) ~= false, after = after,
                stage = tonumber(s.STAGE) or 0}
            entry.steps[#entry.steps + 1] = step
            if s.TYPE ~= "End" then
                entry.total = entry.total + 1
                if step.done then entry.done = entry.done + 1 end
            end
        end
    end
    for _, entry in ipairs(out) do
        table.sort(entry.steps, function(x, y)
            if x.stage ~= y.stage then return x.stage < y.stage end
            return (tonumber(x.id) or 0) < (tonumber(y.id) or 0)
        end)
        entry.percent = entry.percent or (entry.total > 0 and math.floor(100 * entry.done / entry.total) or 0)
    end
    return out
end

---Opens Attune on one of its attunements (a dungeon's quest tree, a key, a raid).
function Providers.OpenAttune(attuneId)
    if not attuneId or not Attune_Select then return false end
    local ok = pcall(function()
        if not (AttuneFrame and AttuneFrame.IsShown and AttuneFrame:IsShown()) and Attune_SlashCommandHandler then
            Attune_SlashCommandHandler("")
        end
        Attune_Select(attuneId)
    end)
    return ok
end

---------------------------------------------------------------------------------------------------
-- Dungeon Journal (ForeverDungeonJournal)
---------------------------------------------------------------------------------------------------
-- Hand-kept data for every Forever dungeon: its level band and location, and each of its quests with
-- who gives it and where ("Scout Riell, Sentinel Hill tower, Westfall"), the level it needs, and the
-- quests that must be done first to unlock it (its QUEST_PREREQ_CHAINS: required steps only, optional
-- breadcrumbs left out).

local function journalNS()
    local NS = _G.ForeverDungeonJournal_NS
    if type(NS) == "table" and type(NS.DB) == "table" then return NS end
end

local journalCache

---@return table[]? {name, minLevel, maxLevel, location, icon, description,
---  quests = {{id, name, level, requires, pickup, turnin, note, chain = {{id, name}...}}}}
function Providers.JournalDungeons()
    if journalCache then return journalCache end
    local NS = journalNS()
    local faction = UnitFactionGroup and UnitFactionGroup("player")
    if not NS or not faction then return nil end
    local chains = type(NS.QUEST_PREREQ_CHAINS) == "table" and NS.QUEST_PREREQ_CHAINS or {}
    local out = {}
    local ok = pcall(function()
        for name, d in pairs(NS.DB) do
            local lo, hi = tostring(d.level or ""):match("(%d+)%s*%-%s*(%d+)")
            if lo and type(d.quests) == "table" then
                local quests = {}
                for _, q in ipairs(d.quests) do
                    if type(q) == "table" and q.id and (q.faction == nil or q.faction == "Both" or q.faction == faction) then
                        local chain = {}
                        for _, step in ipairs(type(chains[q.id]) == "table" and chains[q.id] or {}) do
                            if type(step) == "table" and step.id then chain[#chain + 1] = {id = step.id, name = step.name} end
                        end
                        quests[#quests + 1] = {id = q.id, name = q.name, level = q.level, requires = q.requires,
                            pickup = q.pickup, turnin = q.turnin, note = q.note, chain = chain}
                    end
                end
                out[#out + 1] = {name = name, minLevel = tonumber(lo), maxLevel = tonumber(hi), location = d.location,
                    icon = d.icon, description = d.description, quests = quests}
            end
        end
    end)
    if not ok then return nil end
    journalCache = out
    return out
end

---Have you cleared a dungeon (the Dungeon Journal saw its last boss die)? false when it can't tell.
---The Dungeon Journal has no function for this: it records each final boss this character kills in its
---per-character saved variables (ForeverDungeonJournalCharacterDB.rpgKills, by dungeon name, in either
---journal mode), and its RPG Mode reads the same table to unlock a dungeon's page.
function Providers.DungeonCleared(name)
    if not name or not journalNS() then return false end
    local ok, done = pcall(function()
        local db = _G.ForeverDungeonJournalCharacterDB
        local kills = type(db) == "table" and db.rpgKills
        return type(kills) == "table" and kills[name] == true
    end)
    return ok and done == true
end

---Is Forever Dungeon Journal there to open?
function Providers.HasJournal()
    return journalNS() ~= nil and _G.ForeverDungeonJournalFrame ~= nil
end

---Opens the Dungeon Journal on a dungeon's quests, on one quest if given.
function Providers.OpenJournal(dungeonName, questId)
    local NS = journalNS()
    local journal = _G.ForeverDungeonJournalFrame
    if not NS or not journal or not dungeonName then return false end
    local ok = pcall(function()
        if not journal:IsShown() then journal:Show() end
        if NS.OpenQuestPage then NS.OpenQuestPage(dungeonName, questId) end
    end)
    return ok
end

---------------------------------------------------------------------------------------------------
-- TomTom
---------------------------------------------------------------------------------------------------
-- Shortest Path Forever (and Polestar) put a stand-in in the TomTom global when TomTom isn't installed, so
-- guides that only know TomTom still get directions. A waypoint set there starts a one-stop journey that
-- replaces the route Quest Log Router handed Shortest Path Forever. So the global alone isn't enough: the
-- TomTom addon itself has to be loaded.

local function addonLoaded(addon)
    local fn = (type(C_AddOns) == "table" and C_AddOns.IsAddOnLoaded) or _G.IsAddOnLoaded
    if type(fn) ~= "function" then return nil end -- can't tell
    local ok, loaded = pcall(fn, addon)
    return ok and loaded and true or false
end

---The real TomTom, or nil when it isn't installed (a stand-in in its global doesn't count).
function Providers.TomTom()
    local tomtom = _G.TomTom
    if type(tomtom) ~= "table" or type(tomtom.AddWaypoint) ~= "function" then return nil end
    if addonLoaded("TomTom") == false then return nil end
    return tomtom
end

---------------------------------------------------------------------------------------------------
-- Shortest Path Forever
---------------------------------------------------------------------------------------------------

local OWNER = "QuestLogRouter"

local function spf()
    local api = ShortestPathForever and ShortestPathForever.API
    if type(api) ~= "table" then return nil end
    -- Version 1 and 2 are the ones this file was written against; refuse later ones (the API asks this).
    if api.version and api.version ~= 1 and api.version ~= 2 then return nil end
    return api
end

function Providers.HasTravel()
    local api = spf()
    return api ~= nil and type(api.Estimate) == "function"
end

---Travel time in seconds from where you stand to a map point (fractions 0-1), using every way of
---travelling you know. nil when Shortest Path Forever is missing or has no answer yet.
function Providers.TravelSeconds(toMap, toX, toY, fromMap, fromX, fromY)
    local api = spf()
    if not api or type(api.Estimate) ~= "function" then return nil end
    local ok, seconds
    if fromMap then
        ok, seconds = pcall(api.Estimate, fromMap, fromX, fromY, toMap, toX, toY)
    else
        ok, seconds = pcall(api.Estimate, "player", nil, nil, toMap, toX, toY)
    end
    if ok and type(seconds) == "number" then return seconds end
    return nil
end

---Hands the plan's stops to Shortest Path Forever, which guides you through them in order.
---@param stops table[] {map, x, y, title, questIDs?}
---@return boolean started
-- Shortest Path Forever's own drawing: the leg to the next stop strong, the legs past it faded, so the
-- next step stands out on the map. (Drawing the whole route at full strength made it hard to see.)
local ROUTE_OPTIONS = {fadeLaterLegs = true}

function Providers.Guide(stops)
    local api = spf()
    if not api or type(api.NavigateRoute) ~= "function" or #stops == 0 then return false end
    local ok, started = pcall(api.NavigateRoute, OWNER, stops, ROUTE_OPTIONS)
    if not (ok and started == true) then
        -- An older Shortest Path Forever that doesn't know the option.
        ok, started = pcall(api.NavigateRoute, OWNER, stops)
    end
    if ns.Debug and ns.Debug.LogEvent then
        ns.Debug.LogEvent("guide", string.format("%d stops to Shortest Path Forever: %s", #stops,
            ok and started == true and "started" or ("refused (" .. tostring(started) .. ")")))
    end
    return ok and started == true
end

---Which of Quest Log Router's stops Shortest Path Forever is guiding you to now (1, 2, ...), or nil when it
---isn't guiding a Quest Log Router route.
function Providers.GuidedStop()
    local api = spf()
    if not api or type(api.CurrentStop) ~= "function" then return nil end
    local ok, index = pcall(api.CurrentStop, OWNER)
    return ok and type(index) == "number" and index or nil
end

---Why Quest Log Router's route last ended: "arrived" (you reached its last stop), "cancelled", "replaced"
---(you or another addon chose somewhere else), "cleared", or nil.
function Providers.GuideEnded()
    local api = spf()
    if not api or type(api.Ended) ~= "function" then return nil end
    local ok, reason = pcall(api.Ended, OWNER)
    return ok and type(reason) == "string" and reason or nil
end

---------------------------------------------------------------------------------------------------
-- Syndicator
---------------------------------------------------------------------------------------------------

---How many of an item you (this character) have in the bank and the mailbox, per Syndicator.
---How many of an item you (this character) have put away: the bank as Quest Log Router last saw it
---(Data/Bank.lua), or Syndicator's bank and mailbox counts, whichever knows more.
function Providers.StoredCount(itemId)
    local own = ns.Bank and ns.Bank.Count(itemId) or 0
    local api = Syndicator and Syndicator.API
    if not api or type(api.GetInventoryInfoByItemID) ~= "function" then return own end
    local ok, info = pcall(api.GetInventoryInfoByItemID, itemId, true, true)
    if not ok or type(info) ~= "table" or type(info.characters) ~= "table" then return own end
    -- On Forever characters have a surname, and Syndicator names them "Name Surname".
    local name, extra = UnitName("player")
    local full = extra and extra ~= "" and (name .. " " .. extra) or name
    for _, c in ipairs(info.characters) do
        if c.character == full or c.character == name then
            return math.max(own, (c.bank or 0) + (c.mail or 0))
        end
    end
    return own
end

---------------------------------------------------------------------------------------------------
-- Gear: Pawn and GearQuest Forever
---------------------------------------------------------------------------------------------------

local upgradeCache = {}
local loading = {}   -- items asked of the game, not answered yet

---Forget gear answers (your equipped gear or Pawn build changed).
function Providers.ClearGear()
    upgradeCache = {}
end

function Providers.IsLoading(itemId)
    return loading[itemId] == true
end

---Call on GET_ITEM_INFO_RECEIVED. True when it was an item Pawn was waiting for.
function Providers.ItemLoaded(itemId)
    if loading[itemId] then
        loading[itemId] = nil
        return true
    end
    return false
end

---How much better the item is than what you wear, for your Pawn build: {percent, scale} or nil.
---nil also while the game is still loading the item; it is asked for, so a later re-plan has it.
function Providers.Upgrade(itemId)
    local cached = upgradeCache[itemId]
    if cached ~= nil then return cached or nil end
    if not PawnGetItemData or not PawnIsItemAnUpgrade or not PawnIsInitialized then return nil end
    local getInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
    local _, link = getInfo(itemId)
    if not link then
        loading[itemId] = true
        if C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(itemId) end
        return nil
    end
    local result = false
    local ok, item = pcall(PawnGetItemData, link)
    if ok and item then
        local okU, upgrades = pcall(PawnIsItemAnUpgrade, item, true)
        if okU and type(upgrades) == "table" and upgrades[1] and upgrades[1].PercentUpgrade then
            result = {percent = upgrades[1].PercentUpgrade, scale = upgrades[1].LocalizedScaleName or upgrades[1].ScaleName}
        end
    end
    upgradeCache[itemId] = result
    return result or nil
end

---Is the item one of GearQuest Forever's leveling picks for your class and spec around your level?
---@return table? {slot, rank}
function Providers.GearPick(itemId, level)
    local GQ = GearQuest
    if type(GQ) ~= "table" or type(GQ.Data) ~= "table" or type(GQ.Data.GetEntriesByItemId) ~= "function" then return nil end
    local ok, pick = pcall(function()
        local _, classFile = UnitClass("player")
        local spec = GQ.Spec and GQ.Spec.GetDisplaySpec and GQ.Spec:GetDisplaySpec(classFile)
        local faction = UnitFactionGroup("player")
        for _, e in ipairs(GQ.Data:GetEntriesByItemId(itemId)) do
            if (not e.classes or e.classes[classFile]) and (not e.specs or not spec or e.specs[spec])
                and (not e.factions or e.factions[faction])
                and (e.minLevel or 0) <= level + 3 and (e.maxLevel or 60) >= level then
                return {slot = e.slot, rank = e.curatedRank}
            end
        end
    end)
    return ok and pick or nil
end

---Which of the providers are loaded, for /qlr sources.
function Providers.Status()
    return {
        {"Dungeon Journal", Providers.JournalDungeons() ~= nil, "dungeon levels, quests, pickup spots and quest chains"},
        {"Attune", Providers.Attunes() ~= nil, "keys and raid attunements"},
        {"Shortest Path Forever", Providers.HasTravel(), "travel times and guidance"},
        {"Syndicator", (Syndicator and Syndicator.API) ~= nil, "quest items in your bank and mailbox"},
        {"Auctionator", (Auctionator and Auctionator.API) ~= nil, "Auction House prices"},
        {"Pawn", PawnIsItemAnUpgrade ~= nil, "quest rewards that upgrade your build"},
        {"GearQuest Forever", type(GearQuest) == "table", "quest rewards that are leveling gear picks"},
    }
end
