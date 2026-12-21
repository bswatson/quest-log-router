-- Quest Log Router: turns the quest log into a plan, and finds quests and zones worth adding.
-- Reads data only through ns.Source, so it can be tested with a fake source.
local _, ns = ...

local Geo, Planner = ns.Geo, ns.Planner
local Rec = {}
ns.Recommender = Rec

local CAMP_RADIUS = 120         -- yards: spawns this close together count as one camp
local MAX_CANDIDATES = 3        -- camps considered per objective

local function S() return ns.Source end

local function candidatesFor(points, near)
    return Geo.CandidateLocations(points, near, CAMP_RADIUS, MAX_CANDIDATES)
end

-- An objective's places are camps (Planner.CAMP_ENTRY) when it has you fighting there.
local function markCamps(candidates, need, bought)
    if bought or not need then return candidates end
    if need.kind == "kill" or (need.kind == "item" and need.drops and #need.drops > 0) then
        for _, c in ipairs(candidates) do c.camp = true end
    end
    return candidates
end

---------------------------------------------------------------------------------------------------
-- Places too dangerous to go yet
---------------------------------------------------------------------------------------------------
-- A quest giver or hand-in can sit in a zone whose mobs are far above you (Tattered Journal, handed
-- in at Shen'dralas among level 42s, at level 37): the walk there is the danger, not the quest. A
-- zone's level is the middle level of the mobs its quests send you after. Places by a flight master
-- (towns) are safe to fly to.

Rec.DANGER_LEVELS_ABOVE = 4 -- a zone whose mobs are this many levels above you, or more, is too dangerous
Rec.SAFE_NEAR_FLIGHT = 200  -- yards: a place this close to a flight master is a town

local zoneLevelCache = {}
local areaAtCache = {}
function Rec.ClearZoneLevels() zoneLevelCache = {}; areaAtCache = {} end

---The typical (middle) level of the mobs a zone's quests send you after, or nil when too few are known.
function Rec.ZoneMobLevel(areaId)
    if not areaId or not Rec.zoneIndex then return nil end
    local v = zoneLevelCache[areaId]
    if v == nil then
        local src, levels, seen = ns.Source, {}, {}
        for _, questId in ipairs(Rec.zoneIndex[areaId] or {}) do
            for _, need in ipairs(src.NeedsFromDB and src.NeedsFromDB(questId) or {}) do
                local mobs = (need.kind == "kill" and need.mobs) or (need.kind == "item" and need.drops) or nil
                for _, m in ipairs(mobs or {}) do
                    if m.id and not seen[m.id] and not m.friendlyNpc and not m.elite and (m.maxLevel or 0) > 0 then
                        seen[m.id] = true
                        levels[#levels + 1] = m.maxLevel
                    end
                end
            end
        end
        table.sort(levels)
        v = #levels >= 5 and levels[math.ceil(#levels / 2)] or false
        zoneLevelCache[areaId] = v
    end
    return v or nil
end

local function nearFlightMaster(p)
    local src = ns.Source
    for _, fm in ipairs(src.FlightMasters and src.FlightMasters() or {}) do
        if fm.loc and fm.loc.inst == p.inst and Geo.Straight(fm.loc, p) <= Rec.SAFE_NEAR_FLIGHT then return true end
    end
    return false
end

---Is a place too dangerous to go to at `level`? Returns the zone's mob level when it is.
function Rec.DangerAt(p, level)
    if not p or not p.areaId or not level then return nil end
    local zl = Rec.ZoneMobLevel(p.areaId)
    if zl and zl >= level + Rec.DANGER_LEVELS_ABOVE and not nearFlightMaster(p) then return zl end
    return nil
end

---When every one of `points` is too dangerous at `level`: why ("in Shen'dralas, where the mobs are
---level 42"). nil when at least one is safe (or there are none).
function Rec.AllDangerous(points, level)
    if not points or #points == 0 then return nil end
    local worst, area
    for _, p in ipairs(points) do
        local zl = Rec.DangerAt(p, level)
        if not zl then return nil end
        if not worst or zl < worst then worst, area = zl, p.areaId end
    end
    return string.format("in %s, where the mobs are around level %d", tostring(ns.Source.ZoneName(area)), worst)
end

---The mob level of `areaId` when that whole zone is too dangerous at `level` (no town exemption: for
---walking through it, or to a flight master you can't fly to yet).
function Rec.ZoneTooHigh(areaId, level)
    local zl = level and Rec.ZoneMobLevel(areaId)
    if zl and zl >= level + Rec.DANGER_LEVELS_ABOVE then return zl end
    return nil
end

-- The walk between two stops can be the danger too: from the north of Redridge to Kargath, the straight
-- way runs through Burning Steppes (mobs around 53) at level 40. Points along the walk are checked for
-- the zone they're in (Source.AreaAt; when it can't say, the walk counts as safe).
Rec.DANGER_SAMPLE = 80 -- yards between the points checked along a walk
local AREA_CELL = 40   -- yards: points this close share one zone lookup

local function areaAt(p)
    local key = p.inst .. ":" .. math.floor(p.x / AREA_CELL) .. ":" .. math.floor(p.y / AREA_CELL)
    local v = areaAtCache[key]
    if v == nil then
        v = ns.Source.AreaAt and ns.Source.AreaAt(p) or false
        areaAtCache[key] = v
    end
    return v or nil
end

---The first too-dangerous zone a straight walk from a to b goes through (not one it starts or ends in,
---which the quest's own checks already weighed). Returns areaId, mob level; nil when it's safe.
function Rec.WalkDanger(a, b, level)
    if not level or not ns.Source.AreaAt or not a or not b or a.inst ~= b.inst then return nil end
    local startArea, endArea = areaAt(a), areaAt(b)
    local n = math.ceil(Geo.Straight(a, b) / Rec.DANGER_SAMPLE)
    for i = 1, n - 1 do
        local f = i / n
        local area = areaAt({x = a.x + (b.x - a.x) * f, y = a.y + (b.y - a.y) * f, inst = a.inst})
        if area and area ~= startArea and area ~= endArea then
            local zl = Rec.ZoneTooHigh(area, level)
            if zl then return area, zl end
        end
    end
    return nil
end

---Last of all: each walk through a zone too dangerous for you goes around it by flight when a flight
---path you know can (walking safely to and from it); otherwise its stop says so (stop.danger).
---@return integer changed walks that now fly or carry a warning
function Rec.AvoidDangerousWalks(plan, settings)
    local route, level = plan.route, plan.level
    if not route or not plan.player or not level or not ns.Source.AreaAt then return 0 end
    local changed, prev = 0, plan.player
    for _, step in ipairs(route) do
        step.danger = nil
        if not step.flight then
            local area, zl = Rec.WalkDanger(prev, step.loc, level)
            if area then
                local nodes = Geo.FlightNodes(prev.inst)
                local fromOk, toOk = {}, {}
                for _, n in ipairs(nodes) do
                    fromOk[n] = not Rec.WalkDanger(prev, n, level)
                    toOk[n] = not Rec.WalkDanger(n, step.loc, level)
                end
                local best, from, to
                for _, x in ipairs(nodes) do
                    if fromOk[x] then
                        for _, y in ipairs(nodes) do
                            if y ~= x and toOk[y] then
                                local cost = Geo.Straight(prev, x) + Geo.FlightCost(x, y) + Geo.Straight(y, step.loc)
                                if not best or cost < best then best, from, to = cost, x, y end
                            end
                        end
                    end
                end
                if best then
                    step.travel, step.flight = best, {from = from, to = to}
                else
                    step.danger = {areaId = area, level = zl}
                end
                changed = changed + 1
            end
        end
        prev = step.loc
    end
    if changed > 0 then Rec.GroupStops(plan, settings) end
    return changed
end

---------------------------------------------------------------------------------------------------
-- Can you complete it?
---------------------------------------------------------------------------------------------------
-- Every open objective is checked against what it asks for (see Source.Requirement):
--   kill            the mob's level and rank: too far above you is too hard, an elite needs a group
--   loot from mobs  the easiest mob that drops it decides, by the same rule
--   ground objects  fine (you go and pick it up)
--   vendor items    fine if a vendor friendly to you sells it (the plan routes you to the vendor)
--   anything else   craftable if you know the recipe, buyable if the Auction House has it lately,
--                   otherwise not something you can do now
-- A quest is "ok" when all its open objectives are; "hard", "group" or "unknown" otherwise. Results
-- with "craft" or "auction" are doable, but off the route.

Rec.MOB_LEVELS_ABOVE = 2      -- normal mobs up to this many levels above you are fine solo
Rec.ELITE_LEVELS_BELOW = 3    -- an elite is soloable once it is at least this many levels below you
Rec.RAID_BOSS_LEVEL = 63       -- a "??" elite (Azuregos, Kazzak, raid bosses) needs a raid, not a group:
                               -- "allow group quests" doesn't cover it

local SEVERITY = {ok = 0, bank = 1, craft = 1, auction = 1, hard = 2, skill = 2, group = 3, raid = 3, unknown = 4}

local function M() return ns.Market end

local function judgeMob(mob, level)
    if mob.elite and mob.maxLevel >= Rec.RAID_BOSS_LEVEL and level < Rec.RAID_BOSS_LEVEL then
        return {status = "raid", reason = string.format("%s is a level %d elite: a raid's work", mob.name, mob.maxLevel)}
    end
    if mob.elite and mob.maxLevel > level - Rec.ELITE_LEVELS_BELOW then
        return {status = "group", reason = string.format("%s is a level %d elite", mob.name, mob.maxLevel)}
    end
    if mob.maxLevel > level + Rec.MOB_LEVELS_ABOVE then
        return {status = "hard", reason = string.format("%s is level %d", mob.name, mob.maxLevel)}
    end
    return {status = "ok"}
end

---The easiest of several mobs that would do (any one of them counts).
local function easiestMob(mobs, level)
    local best
    for _, mob in ipairs(mobs) do
        local v = judgeMob(mob, level)
        if v.status == "ok" then return v end
        if not best or (SEVERITY[v.status] < SEVERITY[best.status]) then best = v end
    end
    return best
end

-- The mobs of `mobs` you can take on (in a group, when that's allowed): nil when that's all of them.
local function usableMobs(mobs, level, settings)
    local out = {}
    for _, mob in ipairs(mobs or {}) do
        local v = judgeMob(mob, level)
        if v.status == "ok" or (v.status == "group" and settings.allowGroup) then out[#out + 1] = mob end
    end
    if #out == 0 or #out == #(mobs or {}) then return nil end
    return out
end

---@param need table? what the objective asks for (Source.Requirement)
---@return table {status, reason?}
---@param remaining number? how many are still needed (quests in your log): stored items only count
---  when you have enough of them put away
function Rec.JudgeObjective(need, level, settings, remaining)
    if not need then return {status = "ok"} end
    if need.kind == "talk" then return {status = "ok"} end -- speaking with someone of your side
    if need.kind == "kill" then
        if #need.mobs == 0 then return {status = "ok"} end
        local v = easiestMob(need.mobs, level)
        if v.status == "group" and settings.allowGroup then v = {status = "ok"} end
        -- Only where the ones you can take on are: not the world boss that also counts.
        if v.status == "ok" then v.mobs = usableMobs(need.mobs, level, settings) end
        return v
    elseif need.kind == "item" then
        local name = need.name or ("item " .. tostring(need.itemId))
        -- Already have some put away? Fetch those before farming more.
        local stored = ns.Providers and ns.Providers.StoredCount and ns.Providers.StoredCount(need.itemId) or 0
        if stored > 0 and stored >= (remaining or 1) then
            return {status = "bank", reason = string.format("take %d %s from your bank or mailbox", stored, name)}
        end
        local fromMobs = #need.drops > 0 and easiestMob(need.drops, level) or nil
        if fromMobs and fromMobs.status == "group" and settings.allowGroup then fromMobs = {status = "ok"} end
        if fromMobs and fromMobs.status == "ok" then
            -- Farmed only from the mobs you can take on (Show Me the Money!: not Azuregos at 57).
            fromMobs.mobs = usableMobs(need.drops, level, settings)
            return fromMobs
        end
        -- The reward of another quest you can do (Bloodbelly Fish from Fish in a Bucket): do that one.
        local via, viaWhy = Rec.SourceQuest(need, level, settings)
        if via then return {status = "ok", viaQuest = via} end
        local blocked
        if need.objects > 0 then
            -- Herb and ore nodes need Herbalism or Mining, high enough; anything else on the ground is free.
            local gathering = ns.Gathering
            for _, objectName in ipairs(gathering and need.objectNames or {}) do
                local profession, skill = gathering.NodeNeed(objectName)
                if not profession then return {status = "ok"} end
                local mine = gathering.PlayerSkill(profession)
                if mine and mine >= skill then return {status = "ok"} end
                blocked = blocked or {status = "skill", reason = mine
                    and string.format("%s needs %s %d (you have %d)", objectName, profession, skill, mine)
                    or string.format("%s needs %s %d", objectName, profession, skill)}
            end
            if not blocked then return {status = "ok"} end
        end
        -- Listed on the Auction House (Auctionator has seen it): buy it there, with a stop at the nearest
        -- auction house you can use. Quicker than a vendor across the map or farming what you can't.
        local market = M()
        local price = market and market.AuctionPrice(need.itemId)
        local houses = price and S().AuctionHouses and S().AuctionHouses()
        -- As many as the quest still needs, and what that costs in all.
        local count = math.max(1, remaining or 1)
        if houses and #houses > 0 then
            return {status = "ok", via = "auction", count = count,
                reason = count > 1
                    and string.format("buy %d %s at the Auction House (about %s, %s each)", count, name,
                        Rec.Money(price * count), Rec.Money(price))
                    or string.format("buy %s at the Auction House (about %s)", name, Rec.Money(price))}
        end
        -- Sold by a vendor of your side: go and buy it (the route goes to the vendor, not the herbs).
        if #need.vendors > 0 then
            return {status = "ok", via = "vendor", count = count,
                reason = "buy " .. (count > 1 and (count .. " ") or "") .. name .. " from " .. tostring(need.vendors[1].name)}
        end
        if need.containers > 0 then return {status = "ok"} end
        if blocked then fromMobs = fromMobs or blocked end
        local profession = market and market.CraftedBy(need.itemId)
        if profession then return {status = "craft", reason = "craft " .. name .. " (" .. profession .. ")"} end
        if price then
            return {status = "auction",
                reason = string.format("buy %s on the Auction House (about %s)", name, Rec.Money(price))}
        end
        if fromMobs then return fromMobs end
        return {status = "unknown", reason = viaWhy and (name .. ": " .. viaWhy) or ("no known way to get " .. name)}
    elseif need.kind == "reputation" then
        return {status = "unknown", reason = "needs reputation"}
    end
    return {status = "ok"}
end

---How many of an item you have: in your bags, plus the bank and mailbox as last seen.
function Rec.ItemsOwned(itemId)
    local src = S()
    local bags = src.BagCount and src.BagCount(itemId) or 0
    local stored = ns.Providers and ns.Providers.StoredCount and ns.Providers.StoredCount(itemId) or 0
    return bags + stored
end

---Where an objective is done: at a vendor or an auction house when that's how you'll get it
---(JudgeObjective's `via`), else where its mobs and objects are.
---`questId`: buy it on the continent where the quest is handed in, when you can (Liferoot for
---Cyclonian from Undercity's auction house, not a trip to Thunder Bluff while you're in Desolace).
-- Where an item really comes from. Questie lists every mob that has ever dropped it, so the drop
-- rates decide: a mob whose rate is under MAIN_DROP_SHARE of the best mob's is left out (a 3% drop
-- next to a 40% one isn't where to go). Without rates, a quest that asks for several items gives a
-- hint: mobs that drop all of them (the Drywhisker kobolds, for Essence of the Exile's three charms)
-- are incidental, and the mob that drops just this one (each charm's own Exile) is where to go.
Rec.MAIN_DROP_SHARE = 0.3
Rec.MIN_DROP_RATE = 5 -- percent: a mob that drops it less often than this is hidden, unless none does better

local mainDropsCache, mainPointsCache = {}, {}
---The mobs to farm for an item objective, or nil to use them all. Also returns how it decided
---("rates" or "only this item") and the mobs it left out, for the debug text.
function Rec.MainDrops(need, questId)
    if not need or need.kind ~= "item" or not need.drops or #need.drops < 2 then return nil end
    local key = tostring(questId) .. ":" .. tostring(need.itemId)
    local cached = mainDropsCache[key]
    if cached then return cached.main, cached.how, cached.left end
    local main, how, left
    -- Drop rates first.
    local best, rated = 0, 0
    for _, m in ipairs(need.drops) do
        local r = need.dropRates and need.dropRates[m.id]
        if r then
            rated = rated + 1
            if r > best then best = r end
        end
    end
    if best > 0 then
        local keep, out = {}, {}
        local floor = math.max(best * Rec.MAIN_DROP_SHARE, math.min(Rec.MIN_DROP_RATE, best))
        for _, m in ipairs(need.drops) do
            local r = need.dropRates[m.id]
            if r and r >= floor then keep[#keep + 1] = m
            elseif r then out[#out + 1] = m end
            -- A mob with no known rate stays out once others have rates: it can't be shown to be better.
        end
        if #keep > 0 and #keep < #need.drops then main, how, left = keep, "rates", out end
    else
        -- No rates: the "drops just this one" hint.
        local src = S()
        local counts, items = {}, 0
        for _, other in ipairs(questId and src.NeedsFromDB and src.NeedsFromDB(questId) or {}) do
            if other.kind == "item" and other.drops then
                items = items + 1
                for _, m in ipairs(other.drops) do counts[m.id] = (counts[m.id] or 0) + 1 end
            end
        end
        if items >= 2 then
            local dedicated, out = {}, {}
            for _, m in ipairs(need.drops) do
                if (counts[m.id] or 1) == 1 then dedicated[#dedicated + 1] = m else out[#out + 1] = m end
            end
            if #dedicated > 0 and #out > 0 then main, how, left = dedicated, "only this item", out end
        end
    end
    mainDropsCache[key] = {main = main, how = how, left = left}
    return main, how, left
end

function Rec.ObjectivePoints(verdict, o, questId)
    local src = S()
    local points
    if verdict.via == "vendor" and src.VendorPoints then points = src.VendorPoints(o.need)
    elseif verdict.via == "auction" and src.AuctionHouses then points = src.AuctionHouses()
    else
        -- An item from mobs: the spawns of the mobs it really comes from (Rec.MainDrops), leaving out the
        -- ones too strong for you (JudgeObjective's `mobs`).
        local main = Rec.MainDrops(o.need, questId)
        if verdict.mobs and src.NpcPoints then
            local ok = {}
            for _, m in ipairs(verdict.mobs) do ok[m.id] = true end
            local kept = {}
            for _, m in ipairs(main or verdict.mobs) do if ok[m.id] then kept[#kept + 1] = m end end
            if #kept == 0 then kept = verdict.mobs end
            local ids = {}
            for _, m in ipairs(kept) do ids[#ids + 1] = tostring(m.id) end
            local key = tostring(questId) .. ":" .. tostring(o.need and (o.need.itemId or o.need.kind)) .. ":"
                .. table.concat(ids, ",")
            local pts = mainPointsCache[key]
            if not pts then
                pts = {}
                for _, m in ipairs(kept) do
                    for _, p in ipairs(src.NpcPoints(m.id)) do pts[#pts + 1] = p end
                end
                mainPointsCache[key] = pts
            end
            if #pts > 0 then return pts end
        end
        if main and src.NpcPoints then
            local key = tostring(questId) .. ":" .. tostring(o.need.itemId)
            local pts = mainPointsCache[key]
            if not pts then
                pts = {}
                for _, m in ipairs(main) do
                    for _, p in ipairs(src.NpcPoints(m.id)) do pts[#pts + 1] = p end
                end
                mainPointsCache[key] = pts -- the same table each time, so clustering is cached too
            end
            if #pts > 0 then return pts end
        end
        return o.points
    end
    local finish = questId and src.FinisherPoints(questId)
    local inst = finish and finish[1] and finish[1].inst
    if inst then
        local same = {}
        for _, p in ipairs(points) do if p.inst == inst then same[#same + 1] = p end end
        if #same > 0 then return same end
    end
    return points
end

---"1g 20s", "35s", "12c".
function Rec.Money(copper)
    copper = math.floor(copper or 0)
    local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
    if g > 0 then return s > 0 and string.format("%dg %ds", g, s) or (g .. "g") end
    if s > 0 then return s .. "s" end
    return c .. "c"
end

local sourceDepth = 0
---The quest to do to earn an item, when the item is another quest's reward and you can do that quest
---(take it, or have it, and finish it). Repeatable quests count even if you've done them before.
---@return integer? questId
function Rec.SourceQuest(need, level, settings)
    if not need or need.kind ~= "item" or not need.rewardOf or #need.rewardOf == 0 then return nil end
    if sourceDepth > 2 then return nil end -- a chain of quests rewarding each other's items: stop
    local src = S()
    sourceDepth = sourceDepth + 1
    local found, why
    for _, rq in ipairs(need.rewardOf) do
        local repeatable = src.IsRepeatable(rq)
        local skip = Rec.SkipState(rq)
        -- A quest you skipped (for now or for good) is no way to get it.
        if not skip and (repeatable or not src.IsCompleted(rq)) and (src.InLog(rq) or repeatable or src.IsDoable(rq))
            and Rec.CanComplete(rq, level, settings) then
            found = rq
            break
        end
        -- Why not, for the quest that needs it: a quest you hid says so, rather than "no known way".
        if skip and not why then
            why = string.format("it comes from %s [%d], which you %s", tostring(src.QuestName(rq)), rq,
                skip == "excluded" and "hid (show it again to plan this)" or "skipped for now")
        end
    end
    sourceDepth = sourceDepth - 1
    return found, why
end

---Judges a quest from its open objectives (`needs`, a list of Source.Requirement) and its level.
---@return table {status, reasons = {...}, offRoute = {...}} status is the worst objective's
function Rec.JudgeQuest(questLevel, needs, level, settings)
    local verdict = {status = "ok", reasons = {}, offRoute = {}}
    if questLevel and questLevel > level + settings.maxLevelAbove then
        verdict.status = "hard"
        verdict.reasons[#verdict.reasons + 1] = "the quest is level " .. questLevel
    end
    for _, n in ipairs(needs) do
        -- Either a requirement, or {need, remaining} for a quest in your log.
        local need, remaining = n, nil
        if not n.kind then need, remaining = n.need, n.remaining end
        local v = Rec.JudgeObjective(need, level, settings, remaining)
        if v.status == "craft" or v.status == "auction" or v.status == "bank" then
            verdict.offRoute[#verdict.offRoute + 1] = v.reason
            if verdict.status == "ok" then verdict.status = v.status end
        elseif v.status ~= "ok" then
            verdict.reasons[#verdict.reasons + 1] = v.reason
            if SEVERITY[v.status] > SEVERITY[verdict.status] then verdict.status = v.status end
        end
    end
    return verdict
end

---A stop at a banker for the items a quest in your log needs you to carry (Source.QuestSourceItems)
---when they're in your bank and not your bags. nil when there's nothing to fetch, or no banker known.
function Rec.BankFetchTask(questId, questName, player)
    local src = S()
    if not src.QuestSourceItems or not src.Bankers then return nil end
    local stored = ns.Providers and ns.Providers.StoredCount
    if not stored then return nil end
    local names = {}
    for _, itemId in ipairs(src.QuestSourceItems(questId)) do
        local bags = src.BagCount and src.BagCount(itemId) or 0
        if bags == 0 and (stored(itemId) or 0) > 0 then
            names[#names + 1] = src.ItemName and src.ItemName(itemId) or ("item " .. itemId)
        end
    end
    if #names == 0 then return nil end
    local pts = {}
    for _, b in ipairs(src.Bankers() or {}) do pts[#pts + 1] = b.loc end
    if #pts == 0 then return nil end
    return {id = questId .. ":bank", kind = "bank", questId = questId, name = questName,
        text = "Take " .. table.concat(names, ", ") .. " from your bank", items = names,
        candidates = candidatesFor(pts, player)}
end

---Can you do this quest (one you do not have yet) at your level? Uses its database objectives.
function Rec.CanComplete(questId, level, settings)
    local v = Rec.JudgeQuest((S().QuestLevels(questId)), S().NeedsFromDB(questId), level, settings)
    return SEVERITY[v.status] <= 1, v
end

---------------------------------------------------------------------------------------------------
-- Building tasks
---------------------------------------------------------------------------------------------------

-- Earning an item from another quest's reward: that quest's pickup, its objectives (times `times`
-- for a repeatable one: five Shellfish a fish, two fish = ten) and its hand-in. Returns the hand-in's
-- task id, which the quest that needs the item waits for. Done once per source quest.
---How many of one objective a quest you don't have yet asks for: Attune's count for its item when it
---has one, else the numbers in the quest's objective text shared out over its objectives.
function Rec.ObjectiveCount(questId, o, objectiveCount)
    local itemId = o.need and o.need.itemId
    local known = itemId and ns.Providers and ns.Providers.ItemCount and ns.Providers.ItemCount(itemId)
    if known then return known end
    return math.max(1, math.floor(S().ObjectiveUnits(questId) / math.max(1, objectiveCount) + 0.5))
end

local function addSourceQuest(tasks, ctx, rq, times, forName, itemName, afterId)
    if Rec.SkipState(rq) then return nil end -- skipped: never planned, not even as another quest's source
    ctx.sources = ctx.sources or {}
    if ctx.sources[rq] then return ctx.sources[rq] end
    local src = S()
    local name = src.QuestName(rq)
    local turninId = "src" .. rq .. ":turnin"
    ctx.sources[rq] = turninId
    local note = string.format("keep the %s for %s", tostring(itemName or "item"), forName or "a later quest")
    local deps = {}
    -- A turn-in-only quest (Fish in a Bucket, Bath'rah's Cauldron) can't be accepted: you bring the
    -- items and it completes on the spot. So no pickup, no quest log slot: collect, then hand in.
    local turnInOnly = src.IsTurnInOnly and src.IsTurnInOnly(rq)
    if not src.InLog(rq) then
        local pickupId
        if not turnInOnly then
            pickupId = "src" .. rq .. ":pickup"
            tasks[#tasks + 1] = {
                id = pickupId, kind = "pickup", questId = rq, name = name, projected = true, source = note,
                candidates = candidatesFor(src.StarterPoints(rq), ctx.player), after = afterId and {afterId} or nil,
                who = src.StarterName(rq), times = times > 1 and times or nil,
            }
            deps[1] = pickupId
        end
        local objectives = src.ObjectivesFromDB(rq)
        for i, o in ipairs(objectives) do
            local perRun = Rec.ObjectiveCount(rq, o, #objectives)
            -- Where it really drops (Rec.MainDrops), like any other objective.
            local c = markCamps(candidatesFor(Rec.ObjectivePoints({}, o, rq), ctx.player), o.need)
            -- Charms already in your bags count toward the next run.
            local itemId = o.need and o.need.kind == "item" and o.need.itemId
            local left = perRun * times - (itemId and Rec.ItemsOwned(itemId) or 0)
            if #c > 0 and left > 0 then
                local tid = "src" .. rq .. ":obj" .. i
                tasks[#tasks + 1] = {
                    id = tid, kind = "objective", questId = rq, name = name, text = o.text, projected = true,
                    candidates = c, after = pickupId and {pickupId} or nil, need = o.need, remaining = left, source = note,
                    mainDrops = Rec.MainDrops(o.need, rq),
                }
                deps[#deps + 1] = tid
            end
        end
    end
    tasks[#tasks + 1] = {
        id = turninId, kind = "turnin", questId = rq, name = name, projected = true, source = note,
        candidates = candidatesFor(src.FinisherPoints(rq), ctx.player), after = deps,
        who = src.FinisherName(rq), times = times > 1 and times or nil, turnInOnly = turnInOnly or nil,
    }
    return turninId
end

-- Adds the tasks for a quest you do not have yet (a follow-up, or a suggested pickup), chained after
-- `afterId` when given. `pickupOnly` plans just the pickup: an attunement step you should collect now
-- even though its work (a dungeon, say) is not something to route through solo.
-- Quests whose objective is done one unit at a time, each taken back to the quest's NPC: Kodo
-- Roundup tames one kodo, walks it to Smeed Scrabblescrew, and goes back for the next (5 times).
-- The work time counts every round trip, and the hand-in comes straight after (you end there).
Rec.SHUTTLE_QUESTS = {[5561] = true}

-- Marks a shuttle quest's objective (see above) and ties its hand-in to it.
local function markShuttle(tasks, questId, turnin)
    if not Rec.SHUTTLE_QUESTS[questId] or not turnin then return end
    local objs = {}
    for _, t in ipairs(tasks) do
        if t.kind == "objective" and t.questId == questId and t.candidates and t.candidates[1] then objs[#objs + 1] = t end
    end
    for _, t in ipairs(objs) do
        local from, to = t.candidates[1], turnin.candidates[1]
        t.shuttle = {yards = (from and to and from.inst == to.inst) and Geo.Straight(from, to) or 0, to = turnin.who}
    end
    if #objs == 1 then turnin.follows = objs[1].id end
end

Rec.ESCORT_HANDIN_NEAR = 150 -- yards: an escort ending this close to its hand-in is handed in straight away

---Is this objective an escort (or anything else that starts when you take the quest)?
function Rec.IsEscort(o)
    if not o or not o.need or o.need.kind ~= "event" then return false end
    local text = (o.text or ""):lower()
    return text:find("escort", 1, true) ~= nil or text:find("^protect") ~= nil or text:find("^lead ") ~= nil
        or text:find("^guide ") ~= nil or text:find("^accompany ") ~= nil or text:find("safely", 1, true) ~= nil
        -- "Help Jom-Jom reach Bolder'ok"
        or text:find("^help .+ reach ") ~= nil
        -- "Galen's Escape": an event named for someone's escape is walking them out
        or text:find("escape", 1, true) ~= nil
end

-- The quests that open when `questId` is handed in: its follow-ups (all of them when `all`, else only
-- those on the way to the dungeon you're running), and the quests of that dungeon it opens.
local function nextSteps(ctx, questId, all)
    local src = S()
    local out, seen = {}, {}
    for _, id in ipairs(src.FollowUps(questId, ctx.level)) do
        if (all or (ctx.run and ctx.run[id])) and not seen[id] then seen[id] = true; out[#out + 1] = id end
    end
    for _, id in ipairs(ctx.unlocks and ctx.unlocks[questId] or {}) do
        if not seen[id] and src.QuestExists(id) and not src.IsCompleted(id) and not src.InLog(id) then
            local _, req = src.QuestLevels(id)
            if req <= ctx.level then seen[id] = true; out[#out + 1] = id end
        end
    end
    return out
end

-- Every place for it is a dungeon entrance standing in for spawns inside (Source.AddSpawns).
local function allInDungeon(c)
    for _, loc in ipairs(c) do
        if not loc.dungeon then return false end
    end
    return true
end

local function addProjected(tasks, ctx, questId, afterId, fromQuestName, depth, pickupOnly, fromQuestId)
    if ctx.projected[questId] then return end
    ctx.projected[questId] = true
    if Rec.SkipState(questId) then return end
    -- A quest of the dungeon you're heading for: picked up on the way, its work is the run.
    if ctx.dungeonQuests and ctx.dungeonQuests[questId] then pickupOnly = true end
    -- Only plan follow-ups you could actually finish now.
    if not pickupOnly and not Rec.CanComplete(questId, ctx.level, ctx.settings) then return end
    local src = S()
    local name = src.QuestName(questId)
    local starters = src.StarterPoints(questId)
    if Rec.AllDangerous(starters, ctx.level) then return end
    local firstTask = #tasks + 1
    local pickupId = questId .. ":pickup"
    -- A follow-up of two quests at once (Bring Me His Head, after Carving a Path and Break Their Chains)
    -- waits for the other's hand-in too, and isn't planned if that hand-in isn't.
    local requires
    if fromQuestId and src.Prerequisites then
        local group = src.Prerequisites(questId)
        for _, pre in ipairs(group or {}) do
            if pre ~= fromQuestId and not src.IsCompleted(pre) then
                requires = requires or {}
                requires[#requires + 1] = pre .. ":turnin"
            end
        end
    end
    local after = afterId and {afterId} or nil
    for _, r in ipairs(requires or {}) do after = after or {}; after[#after + 1] = r end
    local pickup = {
        id = pickupId, kind = "pickup", questId = questId, name = name, projected = true,
        candidates = candidatesFor(starters, ctx.player),
        after = after, requires = requires,
        who = src.StarterName(questId), from = fromQuestName,
    }
    tasks[#tasks + 1] = pickup
    if #pickup.candidates == 0 or pickupOnly then return end

    -- Only plan the follow-up's work if it happens roughly in the same area; otherwise just note it.
    local anchor = pickup.candidates[1]
    local objectives = src.ObjectivesFromDB(questId)
    local finisherPoints = src.FinisherPoints(questId)
    if Rec.AllDangerous(finisherPoints, ctx.level) then
        -- Its hand-in is somewhere too dangerous for you yet: leave the whole quest out.
        for i = #tasks, firstTask, -1 do tasks[i] = nil end
        return
    end
    local finishers = candidatesFor(finisherPoints, anchor)
    local objTasks, far = {}, false
    local inDungeon
    local viaDeps = {}
    for i, o in ipairs(objectives) do
        -- Items you already carry (or have put away) count before you even have the quest: two
        -- Bloodbelly Fish in your bags mean Catch of the Day needs no more fishing.
        local itemId = o.need and o.need.kind == "item" and o.need.itemId
        local have = itemId and Rec.ItemsOwned(itemId) or 0
        local wanted = Rec.ObjectiveCount(questId, o, #objectives)
        local jv = o.need and o.need.kind == "item"
            and Rec.JudgeObjective(o.need, ctx.level, ctx.settings, math.max(1, wanted - have)) or nil
        local c = markCamps(candidatesFor(jv and Rec.ObjectivePoints(jv, o, questId) or o.points, anchor), o.need,
            jv and (jv.via == "vendor" or jv.via == "auction"))
        if have >= wanted then
            -- Nothing left to get for this one.
        elseif jv and jv.viaQuest then
            local units = wanted - have
            -- Not chained to this quest's pickup: Fish in a Bucket can be done before you have Catch of
            -- the Day, so the route does it whenever it passes by, and you keep the fish.
            viaDeps[#viaDeps + 1] = addSourceQuest(tasks, ctx, jv.viaQuest, units, name, o.need.name)
        elseif #c > 0 and allInDungeon(c) then
            -- Its work is inside a dungeon (Egg Freezing in Upper Blackrock Spire): like a quest in your
            -- log whose work is there, it's picked up and noted, not routed to the entrance and back.
            far = true
            inDungeon = inDungeon or c[1].dungeon
        elseif #c > 0 then
            local _, d = Geo.Nearest(anchor, c)
            -- A follow-up whose work is far away is only noted. A suggestion already passed the
            -- detour test, so its work is always planned.
            if d > ctx.settings.followUpRange and fromQuestName and not (ctx.run and ctx.run[questId]) then far = true end
            -- Something you buy can be bought before you have the quest (keep it for later); what
            -- you farm usually only drops once you're on it.
            local bought = jv and (jv.via == "vendor" or jv.via == "auction")
            local after = {pickupId}
            if bought then after = nil end
            local escort = Rec.IsEscort(o)
            objTasks[#objTasks + 1] = {
                id = questId .. ":obj" .. i, kind = "objective", questId = questId, name = name,
                text = o.text, projected = true, candidates = c, after = after, need = o.need,
                source = jv and jv.via and (jv.reason .. ", keep it for " .. name) or nil, bought = bought or nil,
                remaining = wanted - have,
                mainDrops = Rec.MainDrops(o.need, questId),
                -- An escort starts the moment you take the quest: nothing can come between.
                escort = escort or nil, follows = escort and pickupId or nil,
            }
        end
    end
    if #finishers > 0 and fromQuestName then
        local _, d = Geo.Nearest(anchor, finishers)
        if d > ctx.settings.followUpRange and not (ctx.run and ctx.run[questId]) then far = true end
    end
    if far then
        pickup.leadsAway = true
        local dest = (objTasks[1] and objTasks[1].candidates[1]) or finishers[1]
        pickup.leadsTo = (type(inDungeon) == "number" and inDungeon) or (dest and dest.areaId)
        return
    end
    local deps = {}
    for _, t in ipairs(objTasks) do tasks[#tasks + 1] = t; deps[#deps + 1] = t.id end
    for _, v in ipairs(viaDeps) do deps[#deps + 1] = v end
    if #deps == 0 then deps[1] = pickupId end
    local turninId = questId .. ":turnin"
    if #finishers > 0 then
        tasks[#tasks + 1] = {
            id = turninId, kind = "turnin", questId = questId, name = name, projected = true,
            candidates = finishers, after = deps, who = src.FinisherName(questId),
        }
        markShuttle(tasks, questId, tasks[#tasks])
        -- An escort that ends where it's handed in: picked up, walked and handed in as one piece, so the
        -- route weighs where it starts and where it ends together (Jom-jom's Escape ends at Bolder'ok).
        local escort = #objTasks == 1 and #viaDeps == 0 and objTasks[1].escort and objTasks[1]
        if escort then
            local turnin = tasks[#tasks]
            local _, d = Geo.Nearest(escort.candidates[1], finishers)
            if d and d <= Rec.ESCORT_HANDIN_NEAR then turnin.follows = escort.id end
        end
    end
    -- Further along the chain while there's depth left; on the way to your dungeon run, to its end.
    if #finishers > 0 then
        for _, nextId in ipairs(nextSteps(ctx, questId, depth > 1)) do
            addProjected(tasks, ctx, nextId, turninId, name, math.max(depth - 1, 1), nil, questId)
        end
    end
end

---@return table[] tasks, table info
---@param extra table[]? suggestions (Rec.Suggest) to weave into the plan as quests to pick up and do
---@param dungeonTarget table? the dungeon to steer toward (Rec.ChooseDungeon): its entrance becomes a stop
function Rec.BuildTasks(log, player, level, settings, extra, dungeonTarget)
    local src = S()
    local tasks = {}
    local ctx = {player = player, level = level, settings = settings, projected = {},
        -- The dungeon you're heading for: its quests, and the quests on the way to them.
        run = dungeonTarget and dungeonTarget.runQuests, unlocks = dungeonTarget and dungeonTarget.unlocks,
        dungeonQuests = dungeonTarget and dungeonTarget.questIds}
    local info = {failed = {}, unlocated = {}, noFinisher = {}, notNow = {}, abandon = {}, skipped = {}}
    local planned = {}
    for _, q in ipairs(log) do
        ctx.projected[q.questId] = true
        -- Quests you skipped stay out of the route (their follow-ups too).
        local skipState, skipUntil = Rec.SkipState(q.questId)
        if skipState then
            info.skipped[#info.skipped + 1] = {quest = q, state = skipState, untilTime = skipUntil}
        else
            planned[#planned + 1] = q
        end
    end

    for _, q in ipairs(planned) do
        ns.Yield()
        local id = q.questId
        local firstTask = #tasks + 1
        -- Can you finish what is left of it? A quest that is too hard, needs a group, or needs
        -- something you have no way to get stays off the route (its hand-in too) until you can.
        local verdict = {status = "ok", reasons = {}, offRoute = {}}
        if q.complete ~= 1 and q.complete ~= -1 then
            local needs = {}
            for _, o in ipairs(q.objectives) do
                if not o.done and o.need then needs[#needs + 1] = {need = o.need, remaining = o.remaining} end
            end
            verdict = Rec.JudgeQuest(q.level, needs, level, settings)
        end
        local outlevelled = q.complete ~= 1 and q.complete ~= -1 and q.level and q.level > 0 and src.IsTrivial(q.level)
        if q.complete == -1 then
            info.failed[#info.failed + 1] = q
        elseif outlevelled and not (Rec.protectedQuests and Rec.protectedQuests[id]) then
            -- Grey now, so it gives next to nothing, and no attunement or dungeon chain needs it.
            info.abandon[#info.abandon + 1] = q
        elseif verdict.status == "hard" or verdict.status == "skill" or verdict.status == "group" or verdict.status == "raid"
            or verdict.status == "unknown" then
            info.notNow[#info.notNow + 1] = {quest = q, status = verdict.status, reasons = verdict.reasons}
        else
            local deps = {}
            local stuck = {} -- open objectives the route can't take you to
            -- An item the quest's work needs you to carry (Seeping Corruption's empty vials) that's in
            -- your bank, not your bags: a stop at a banker first, before going out to do it.
            local fetch
            if q.complete ~= 1 then fetch = Rec.BankFetchTask(id, q.name, player) end
            if fetch then tasks[#tasks + 1] = fetch end
            if q.complete ~= 1 then
                for _, o in ipairs(q.objectives) do
                    if not o.done then
                        local jv = Rec.JudgeObjective(o.need, level, settings, o.remaining)
                        local judged = jv.status
                        local points = Rec.ObjectivePoints(jv, o, id)
                        local c = markCamps(candidatesFor(points, player), o.need, jv.via == "vendor" or jv.via == "auction")
                        local inDungeon = #c > 0
                        for _, loc in ipairs(c) do
                            if not loc.dungeon then inDungeon = false break end
                        end
                        if jv.viaQuest then
                            -- Earned as another quest's reward: do that quest first.
                            deps[#deps + 1] = addSourceQuest(tasks, ctx, jv.viaQuest, o.remaining or 1, q.name,
                                o.need and o.need.name)
                        elseif judged == "craft" or judged == "auction" or judged == "bank" then
                            -- Done off the route (crafted, bought, fetched): the hand-in says so.
                        elseif inDungeon then
                            -- Its spawns are inside a dungeon: the work is the dungeon run, not a stop.
                            stuck[#stuck + 1] = o.text or "an objective"
                            stuck.dungeon = stuck.dungeon or c[1].dungeon or true
                        elseif #c > 0 then
                            local tid = id .. ":obj" .. o.index
                            tasks[#tasks + 1] = {
                                id = tid, kind = "objective", questId = id, name = q.name,
                                after = fetch and {fetch.id} or nil,
                                text = o.text, progress = o.progress, candidates = c,
                                need = o.need, remaining = o.remaining,
                                source = jv.via and jv.reason or nil, -- "buy Liferoot from Kixxle"
                                bought = (jv.via == "vendor" or jv.via == "auction") or nil,
                                mainDrops = Rec.MainDrops(o.need, id),
                            }
                            tasks[#tasks].farm = Rec.FarmInfo(o.need, o.remaining, level, points, tasks[#tasks].bought,
                                tasks[#tasks].mainDrops)
                            deps[#deps + 1] = tid
                        else
                            info.unlocated[#info.unlocated + 1] = {quest = q, objective = o}
                            stuck[#stuck + 1] = o.text or "an objective"
                        end
                    end
                end
            end
            local finisherPoints = src.FinisherPoints(id)
            local finishers = candidatesFor(finisherPoints, player)
            local turninId = id .. ":turnin"
            local danger = Rec.AllDangerous(finisherPoints, level)
            if danger then
                -- The hand-in is somewhere too dangerous for you yet: nothing of it is planned until then.
                for i = #tasks, firstTask, -1 do tasks[i] = nil end
                info.notNow[#info.notNow + 1] = {quest = q, status = "hard", danger = true,
                    reasons = {"its hand-in is " .. danger .. " (you're " .. level .. ")"}}
            elseif #stuck > 0 then
                -- Its work can't be routed (inside a dungeon, or nowhere known): handing it in would send
                -- you somewhere for nothing. Keep it off the route until the objectives are done.
                local dungeon = stuck.dungeon or (src.IsDungeonQuest and src.IsDungeonQuest(id))
                -- Name the dungeon, not just the objective ("Beginnings of the Undead Threat" is a book).
                local where = type(stuck.dungeon) == "number" and ("done in " .. tostring(src.ZoneName(stuck.dungeon)) .. ": ")
                    or "done in a dungeon: "
                info.notNow[#info.notNow + 1] = {quest = q, status = dungeon and "dungeon" or "unknown",
                    reasons = {(dungeon and where or "no known place for: ") .. table.concat(stuck, ", ")}}
            elseif #finishers > 0 then
                tasks[#tasks + 1] = {
                    id = turninId, kind = "turnin", questId = id, name = q.name, ready = q.complete == 1,
                    candidates = finishers, after = deps, who = src.FinisherName(id),
                    offRoute = #verdict.offRoute > 0 and verdict.offRoute or nil,
                }
                markShuttle(tasks, id, tasks[#tasks])
                for _, nextId in ipairs(nextSteps(ctx, id, settings.followUpDepth > 0)) do
                    addProjected(tasks, ctx, nextId, turninId, q.name, math.max(settings.followUpDepth, 1), nil, id)
                end
            else
                info.noFinisher[#info.noFinisher + 1] = q
            end
        end
    end
    -- Quests worth picking up become part of the route, like follow-ups: pick up, do, hand in.
    -- Dungeon quests are only picked up: their work is the dungeon run.
    local dungeonPickups, insidePickups = {}, {}
    local function allInside(questId)
        local pts = src.StarterPoints(questId) or {}
        if #pts == 0 then return false end
        for _, p in ipairs(pts) do if not p.dungeon then return false end end
        return true
    end
    for _, s in ipairs(extra or {}) do
        ns.Yield()
        local before = #tasks
        if s.dungeon and allInside(s.questId) then
            -- Its giver is inside the dungeon (Vorrel Sengutz, in the Graveyard): you pick it up during
            -- the run, not on the way.
            insidePickups[#insidePickups + 1] = src.QuestName(s.questId)
            ctx.projected[s.questId] = true
        end
        local pickupOnly = s.dungeon ~= nil or s.later
            or (s.attunement ~= nil and not Rec.CanComplete(s.questId, level, settings))
        addProjected(tasks, ctx, s.questId, nil, nil, 1, pickupOnly)
        for i = before + 1, #tasks do
            tasks[i].suggested = s
            if s.dungeon and tasks[i].kind == "pickup" then dungeonPickups[#dungeonPickups + 1] = tasks[i].id end
        end
    end
    tasks = Rec.DropUnopened(tasks)
    -- The dungeon to run: its entrance is a stop, after its quests are picked up and the quests that
    -- open them are handed in.
    local target = dungeonTarget
    if target and target.areaId then
        local entrances = candidatesFor(src.DungeonEntrances(target.areaId), player)
        if #entrances > 0 then
            local waits, have = {}, {}
            for _, t in ipairs(tasks) do have[t.id] = true end
            for _, id in ipairs(dungeonPickups) do if have[id] then waits[#waits + 1] = id end end
            for _, t in ipairs(tasks) do
                local q = t.questId
                if q and t.kind == "pickup" and target.questIds and target.questIds[q] and not t.suggested then
                    waits[#waits + 1] = t.id
                elseif q and t.kind == "turnin" and target.runQuests and target.runQuests[q]
                    and not (target.questIds and target.questIds[q]) then
                    waits[#waits + 1] = t.id
                end
            end
            tasks[#tasks + 1] = {
                id = "dungeon:" .. target.areaId, kind = "dungeon", name = target.name, dungeon = target,
                candidates = entrances, after = waits, projected = true,
                inside = #insidePickups > 0 and insidePickups or nil,
            }
        end
    end
    return tasks, info
end

---Leaves out tasks that wait for a hand-in that isn't planned (`requires`), and whatever waits on those.
function Rec.DropUnopened(tasks)
    local have, gone, any = {}, {}, false
    for _, t in ipairs(tasks) do have[t.id] = true end
    local changed = true
    while changed do
        changed = false
        for _, t in ipairs(tasks) do
            if not gone[t.id] then
                local drop = false
                for _, r in ipairs(t.requires or {}) do if not have[r] or gone[r] then drop = true end end
                for _, d in ipairs(t.after or {}) do if gone[d] then drop = true end end
                if drop then gone[t.id], changed, any = true, true, true end
            end
        end
    end
    if not any then return tasks end
    local out = {}
    for _, t in ipairs(tasks) do if not gone[t.id] then out[#out + 1] = t end end
    return out
end

---------------------------------------------------------------------------------------------------
-- Plan
---------------------------------------------------------------------------------------------------

---@param mark fun(phase: string)? called after each phase, for /qlr timing
---@param log table[]? the quest log, if the caller already read it
---@param extra table[]? suggestions to include in the route (see Rec.BuildTasks)
---@param dungeonTarget table? see Rec.BuildTasks
function Rec.Plan(settings, mark, log, extra, dungeonTarget)
    mark = mark or function() end
    local src = S()
    -- On a flight, zeppelin or boat: plan from where it lands. A ghost: from your corpse (Rec.AddCorpseRun).
    local player = (ns.Transit and ns.Transit.Destination()) or (ns.Death and ns.Death.Corpse())
        or src.PlayerPosition()
    if not player then return {error = "Your position is unknown here (instance or unmapped area)."} end
    local level = UnitLevel and UnitLevel("player") or 1
    log = log or src.QuestLog()
    mark("quest log")
    -- No pcall around anything that calls ns.Yield: the game's Lua cannot pause inside a pcall.
    local attunements = Rec.Attunements(level)
    Rec.protectedQuests = Rec.ProtectedQuests()
    mark("attunements")
    local tasks, info = Rec.BuildTasks(log, player, level, settings, extra, dungeonTarget)
    for _, t in ipairs(tasks) do
        t.attunement = t.questId and Rec.attunementQuests and Rec.attunementQuests[t.questId]
        t.isNew = src.IsNewContent(t.questId)
        if t.questId then t.level = (src.QuestLevels(t.questId)) end
        if t.kind == "turnin" then t.gear = Rec.RewardValue(t.questId, level) end
    end
    -- Your hearthstone, when this plan may use it (Rec.hearth, see Rec.ChooseHearth): one step that takes
    -- you to your bind location from wherever the route puts it.
    if Rec.hearth then tasks[#tasks + 1] = Rec.HearthTask(Rec.hearth) end
    mark("quest steps")
    local route
    if dungeonTarget and dungeonTarget.focused then
        route = Rec.PlanRunFirst(player, tasks, dungeonTarget)
    else
        route = Planner.Plan(player, tasks, Rec.lastFirstId, Rec.lastOrder)
        -- The next plan (the next round of suggestions, or the next re-plan) starts from this order.
        local order = {}
        for i, step in ipairs(route) do order[i] = step.task.id end
        Rec.lastOrder = order
    end
    mark("route")
    local plan = {player = player, level = level, log = log, info = info, attunements = attunements,
        route = route, taskCount = #route}
    Rec.GroupStops(plan, settings)
    return plan
end

---A dungeon run you chose comes first: its quests to pick up, the chains that open more of them,
---then its entrance. Everything else is planned after, from the entrance.
function Rec.PlanRunFirst(player, tasks, target)
    local byId, run = {}, {}
    for _, t in ipairs(tasks) do byId[t.id] = t end
    local runQuests = {}
    for _, t in ipairs(tasks) do
        local sug = t.suggested
        -- Quests in your log and their follow-ups that open the dungeon's quests are part of the run too.
        if t.kind == "dungeon" or (sug and (sug.dungeon or sug.chainFor))
            or (t.questId and target and target.runQuests and target.runQuests[t.questId]) then
            run[t.id] = true
            if t.questId then runQuests[t.questId] = true end
        end
    end
    -- Every step of those quests, and whatever they wait for.
    for _, t in ipairs(tasks) do if t.questId and runQuests[t.questId] then run[t.id] = true end end
    local changed = true
    while changed do
        changed = false
        for id in pairs(run) do
            for _, dep in ipairs(byId[id] and byId[id].after or {}) do
                if byId[dep] and not run[dep] then run[dep] = true; changed = true end
            end
        end
    end
    local first, rest = {}, {}
    for _, t in ipairs(tasks) do
        if run[t.id] then first[#first + 1] = t else rest[#rest + 1] = t end
    end
    local route = Planner.Plan(player, first, Rec.lastFirstId)
    local last = route[#route]
    local after = Planner.Plan(last and last.loc or player, rest)
    for _, step in ipairs(after) do route[#route + 1] = step end
    -- Travel of the first step after the run is from the entrance (Planner.Plan measured it so).
    return route
end

-- Stops from the route's steps, across continents too.
function Rec.GroupStops(plan, settings)
    local stops = Planner.GroupIntoStops(plan.route, settings.stopRadius)
    -- The whole route, in order, across continents too: a stop reached by crossing the sea is marked
    -- (`crossing`, timed as a boat or zeppelin ride), and the stops past it as `overseas` until you're
    -- back. Travel in yards counts only the legs on land.
    local travel, inst = 0, plan.player.inst
    for _, stop in ipairs(stops) do
        if stop.loc.inst ~= inst then
            -- A hearthstone home to another continent is the same short cast, not a boat ride.
            if not stop.loc.hearth then
                stop.crossing = true
                stop.travelSeconds = Rec.OTHER_CONTINENT_SECONDS
            end
            inst = stop.loc.inst
        else
            travel = travel + (stop.travel or 0)
        end
        stop.overseas = stop.loc.inst ~= plan.player.inst or nil
    end
    plan.stops, plan.elsewhere = stops, {}
    plan.travel = travel
end

---------------------------------------------------------------------------------------------------
-- Quests that open up as you level along the route
---------------------------------------------------------------------------------------------------
-- A quest a level or two too high now may be fine by the time the route gets you there. Once the
-- route is known, the levels you'll reach along it are too (Rec.RouteXP): a quest that becomes doable
-- at one of them is fitted in after that point, when it's still close to the route.

Rec.MAX_UNLOCKED = 4 -- quests added this way, at most, per plan

---The level you'll be after each step of the route.
function Rec.LevelsAlong(start, route, player, perKill)
    local levels = {}
    local level, xp, xpMax = player.level, player.xp or 0, player.xpMax
    for i, step in ipairs(route) do
        local q, m = Rec.StepXP(step.task, level, perKill)
        xp = xp + q + m
        while xpMax and xpMax > 0 and xp >= xpMax and level < 60 do
            xp, level = xp - xpMax, level + 1
            xpMax = Rec.NextLevelMax(level, player)
        end
        levels[i] = level
    end
    return levels
end

local function straightOrFar(a, b)
    if a.inst ~= b.inst then return Geo.CROSS_CONTINENT_COST end
    return Geo.Straight(a, b)
end

-- Fits `tasks` (in dependency order) into the route, none before index `from`, each where it adds the
-- least travel and after what it waits for. Returns the travel added, or nil if a task can't be placed;
-- the route is changed in place only when the caller keeps the result (it gets the inserted steps back).
local function insertTasks(start, route, tasks, from)
    local work = {}
    for i, s in ipairs(route) do work[i] = s end
    local added = 0
    for _, t in ipairs(tasks) do
        local pos = {}
        for i, s in ipairs(work) do pos[s.task.id] = i end
        local earliest = from
        for _, dep in ipairs(t.after or {}) do
            if pos[dep] and pos[dep] + 1 > earliest then earliest = pos[dep] + 1 end
        end
        local latest = #work + 1
        if t.follows and pos[t.follows] then earliest, latest = pos[t.follows] + 1, pos[t.follows] + 1 end
        local bestAt, bestLoc, bestCost
        for i = earliest, latest do
            -- Not between a step and the one that must follow it.
            if t.follows or not Planner.Joined(work, i) then
                local prev = i == 1 and start or work[i - 1].loc
                local nextLoc = work[i] and work[i].loc
                for _, loc in ipairs(t.candidates or {}) do
                    local c = straightOrFar(prev, loc) + (nextLoc and (straightOrFar(loc, nextLoc) - straightOrFar(prev, nextLoc)) or 0)
                    if not bestCost or c < bestCost then bestAt, bestLoc, bestCost = i, loc, c end
                end
            end
        end
        if not bestAt then return nil end
        table.insert(work, bestAt, {task = t, loc = bestLoc})
        added = added + bestCost
    end
    return added, work
end

---Fits in quests that become doable at a level you'll reach along the route: ones in your log that
---are under Not now for being too high, and ones nearby you can't take or do yet.
---@return integer added quests
function Rec.AddLevelUnlocked(plan, settings, player, perKill)
    local route = plan.route
    if not route or #route == 0 or not player or not player.xpMax then return 0 end
    local levels = Rec.LevelsAlong(plan.player, route, player, perKill)
    local endLevel = levels[#levels]
    if not endLevel or endLevel <= player.level then return 0 end
    local src = S()
    local function firstIndexAt(l)
        for i, lv in ipairs(levels) do if lv >= l then return i + 1 end end
    end
    local limit = settings.maxDetour or 900
    local quiet = setmetatable({followUpDepth = 0}, {__index = settings})
    local added = 0

    -- Quests in your log that wait under Not now only because of their level or their mobs' levels.
    local stillNotNow = {}
    for _, n in ipairs(plan.info and plan.info.notNow or {}) do
        local q, done = n.quest, false
        if n.status == "hard" and added < Rec.MAX_UNLOCKED then
            local needs = {}
            for _, o in ipairs(q.objectives or {}) do
                if not o.done and o.need then needs[#needs + 1] = {need = o.need, remaining = o.remaining} end
            end
            for l = player.level + 1, endLevel do
                local v = Rec.JudgeQuest(q.level, needs, l, settings)
                if v.status == "ok" then
                    local at = firstIndexAt(l)
                    local tasks = at and Rec.BuildTasks({q}, plan.player, l, quiet)
                    if tasks and #tasks > 0 then
                        for _, t in ipairs(tasks) do t.unlockedAt = l end
                        local cost, newRoute = insertTasks(plan.player, route, tasks, at)
                        if cost and cost <= limit then
                            for i, step in ipairs(newRoute) do route[i] = step end
                            levels = Rec.LevelsAlong(plan.player, route, player, perKill)
                            added, done = added + 1, true
                        else
                            -- Say why it still waits: doable from that level, but too far from the route then.
                            n.reasons = n.reasons or {}
                            table.insert(n.reasons, 1, string.format(
                                "you'll be level %d on this route, but by then it's about %d yd out of the way (the limit is %d)",
                                l, math.floor(cost or 0), limit))
                            n.unlockLevel = l
                        end
                    end
                    break
                end
            end
        end
        if not done then stillNotNow[#stillNotNow + 1] = n end
    end
    if plan.info then plan.info.notNow = stillNotNow end

    -- Nearby quests you'll be able to take and do later on this route.
    if added < Rec.MAX_UNLOCKED and Rec.zoneIndex and settings.questLogSize ~= 0 then
        local inRoute, zones = {}, {}
        for _, step in ipairs(route) do
            if step.task.questId then inRoute[step.task.questId] = true end
            if step.loc.areaId then zones[step.loc.areaId] = true end
        end
        -- Cheap first: only quests whose giver is within the detour limit of a route stop are checked
        -- further (asking Questie whether a quest is doable is the costly part).
        local function nearRoute(questId)
            for _, p in ipairs(src.StarterPoints(questId) or {}) do
                for _, step in ipairs(route) do
                    if straightOrFar(p, step.loc) <= limit then return true end
                end
            end
            return false
        end
        local found = {}
        for area in pairs(zones) do
            for _, questId in ipairs(Rec.zoneIndex[area] or {}) do
                if not inRoute[questId] and not src.InLog(questId) and not src.IsCompleted(questId) then
                    local qLevel, req = src.QuestLevels(questId)
                    if (req > player.level and req <= endLevel or (req <= player.level and qLevel > player.level + settings.maxLevelAbove
                        and qLevel <= endLevel + settings.maxLevelAbove)) and nearRoute(questId) then
                        for l = math.max(req, player.level + 1), endLevel do
                            if Rec.IsCandidate(questId, l, settings) then
                                found[#found + 1] = {questId = questId, level = l, xp = src.QuestXP(questId) or 0}
                                break
                            end
                        end
                    end
                end
            end
        end
        table.sort(found, function(x, y) if x.xp ~= y.xp then return x.xp > y.xp end return x.questId < y.questId end)
        for _, c in ipairs(found) do
            if added >= Rec.MAX_UNLOCKED then break end
            local at = firstIndexAt(c.level)
            if at then
                local tasks = Rec.BuildTasks({}, plan.player, c.level, quiet, {{questId = c.questId}})
                if #tasks > 0 then
                    for _, t in ipairs(tasks) do t.unlockedAt = c.level; t.isNew = src.IsNewContent(c.questId) end
                    local cost, newRoute = insertTasks(plan.player, route, tasks, at)
                    if cost and cost <= limit then
                        for i, step in ipairs(newRoute) do route[i] = step end
                        levels = Rec.LevelsAlong(plan.player, route, player, perKill)
                        added = added + 1
                    end
                end
            end
        end
    end

    if added > 0 then
        Rec.Retime(plan.player, route)
        Rec.GroupStops(plan, settings)
    end
    return added
end

---Measures each leg of the route again (travel, and the flight it takes). A flight path the route has
---you learn counts as known from that step on: the trip back flies there instead of walking from the
---last flight path you had.
function Rec.Retime(start, route)
    local learned = {}
    local prev = start
    for i = 1, #route do
        local s = route[i]
        local c, fromNode, toNode = Geo.Leg(prev, s.loc)
        s.travel = c
        s.flight = fromNode and {from = fromNode, to = toNode} or nil
        prev = s.loc
        if s.task.kind == "flightpath" then
            learned[#learned + 1] = Geo.AddFlightNode({x = s.loc.x, y = s.loc.y, inst = s.loc.inst,
                areaId = s.loc.areaId, name = s.task.node or s.task.name, learned = true})
        end
    end
    for _, n in ipairs(learned) do Geo.RemoveFlightNode(n) end
end

---Where a stop at `loc` would add the least travel to the route, and how much: index, yards.
---With `early`, the first place that adds at most that many yards more than the least.
function Rec.InsertionCost(start, route, loc, early)
    local function d(a, b)
        if a.inst ~= b.inst then return Geo.CROSS_CONTINENT_COST end
        return Geo.Straight(a, b)
    end
    local bestAt, bestCost
    local costs = {}
    for i = 1, #route + 1 do
        if not Planner.Joined(route, i) then
            local prev = i == 1 and start or route[i - 1].loc
            local nextLoc = route[i] and route[i].loc
            local cost = d(prev, loc) + (nextLoc and (d(loc, nextLoc) - d(prev, nextLoc)) or 0)
            costs[i] = cost
            if not bestCost or cost < bestCost then bestAt, bestCost = i, cost end
        end
    end
    if early and bestAt then
        for i = 1, bestAt - 1 do
            if costs[i] and costs[i] <= bestCost + early then return i, costs[i] end
        end
    end
    return bestAt, bestCost
end

Rec.FLIGHT_PATH_DETOUR = 300 -- yards: learn a new flight path when it costs at most this much extra walking
-- A new flight path is learned at the first chance that costs nearly nothing more than the cheapest: you
-- standing next to Gorrik at Kargath learn it now, not at the fourth time the route comes back there.
Rec.FLIGHT_PATH_EARLY = 50

---Adds a "learn the flight path" step for each flight master you don't know yet that's close to the
---route (each one opens faster ways to every later quest). It goes where it adds the least walking.
---@param masters table[] {id, name, loc} you don't know
---@return integer added
function Rec.AddFlightPaths(plan, settings, masters)
    local route = plan.route
    if not route or #masters == 0 then return 0 end
    local limit = settings.flightPathDetour or Rec.FLIGHT_PATH_DETOUR
    local function d(a, b)
        if a.inst ~= b.inst then return Geo.CROSS_CONTINENT_COST end
        return Geo.Straight(a, b)
    end
    local added = 0
    for _, fm in ipairs(masters) do
        -- You walk to a flight path you don't have yet: not into a zone too dangerous for you, nor
        -- through one (Vahgruk at Flame Crest, in Burning Steppes, at level 40).
        local bestAt, bestCost
        if not Rec.ZoneTooHigh(fm.loc.areaId, plan.level) then
            bestAt, bestCost = Rec.InsertionCost(plan.player, route, fm.loc, Rec.FLIGHT_PATH_EARLY)
        end
        if bestCost and bestCost <= limit then
            local before = bestAt == 1 and plan.player or route[bestAt - 1].loc
            local after = route[bestAt] and route[bestAt].loc
            if Rec.WalkDanger(before, fm.loc, plan.level) or (after and Rec.WalkDanger(fm.loc, after, plan.level)) then
                bestCost = nil
            end
        end
        if bestCost and bestCost <= limit then
            -- At a stop with other work (a quest giver beside the flight master), it goes after that work:
            -- the stop is about the quest, and learning the flight path is what you do while there.
            local radius = settings.stopRadius or 90
            local j = bestAt
            while route[j] and route[j].loc.inst == fm.loc.inst and Geo.Straight(route[j].loc, fm.loc) <= radius
                and route[j].task.kind ~= "flightpath" do
                j = j + 1
                if not Planner.Joined(route, j) then bestAt = j end
            end
            table.insert(route, bestAt, {loc = fm.loc, task = {id = "fp:" .. fm.id, kind = "flightpath", name = fm.name,
                who = fm.name, node = fm.node}})
            added = added + 1
        end
    end
    if added > 0 then
        Rec.Retime(plan.player, route)
        Rec.GroupStops(plan, settings)
    end
    return added
end

---------------------------------------------------------------------------------------------------
-- Rare drops, farmed along the way
---------------------------------------------------------------------------------------------------
-- An item that drops rarely (15 Infused Burning Gems at about 15% each) is meant to be collected
-- over time, while you do other quests where its mobs are, not in one long grind. So when the route
-- already takes you to its mobs' camps for other work, the item is farmed a share at a time at each
-- of those stops, and the last of them is where you finish it. Its hand-in moves after that, when
-- that keeps the route within FARM_TRAVEL_SLACK of what it was.

Rec.FARM_KILLS_PER_ITEM = 4   -- kills per item (a 25% drop or rarer): farmed along the way
Rec.FARM_MIN_KILLS = 20       -- ... when all of it takes at least this many kills
Rec.FARM_RADIUS = 150         -- yards from a camp of its mobs: a stop this close is a chance to farm
Rec.FARM_TRAVEL_SLACK = 300   -- yards the route may grow by to farm along the way

---For an objective's step: whether it's a rare drop to farm along the way, and where its mobs are.
---@return table? {perItem = kills per item, camps = {point, ...}}
function Rec.FarmInfo(need, remaining, level, points, bought, mainDrops)
    if bought or not need or need.kind ~= "item" or not need.drops or #need.drops == 0 then return nil end
    local _, perItem = Rec.DropSource(need, level, mainDrops)
    if not perItem or perItem < Rec.FARM_KILLS_PER_ITEM or (remaining or 1) * perItem < Rec.FARM_MIN_KILLS then
        return nil
    end
    local camps = {}
    for _, c in ipairs(Geo.Cluster(points or {}, CAMP_RADIUS)) do
        if c.count >= 2 then camps[#camps + 1] = c end
    end
    if #camps == 0 then return nil end
    return {perItem = perItem, camps = camps}
end

local function routeLength(start, route)
    local total, prev = 0, start
    for _, s in ipairs(route) do total = total + straightOrFar(prev, s.loc); prev = s.loc end
    return total
end

-- The stops in `route` close to one of `camps`: one visit for each run of steps in the same place.
local function farmVisits(route, camps)
    local visits = {}
    for i, s in ipairs(route) do
        local near = false
        if s.task.kind ~= "flightpath" then
            for _, c in ipairs(camps) do
                if c.inst == s.loc.inst and Geo.Straight(c, s.loc) <= Rec.FARM_RADIUS then near = true break end
            end
        end
        if near then
            local last = visits[#visits]
            if last and last.last == i - 1 and Geo.Straight(last.loc, s.loc) <= Rec.FARM_RADIUS then
                last.last = i
            else
                visits[#visits + 1] = {first = i, last = i, loc = s.loc}
            end
        end
    end
    return visits
end

-- Puts a share of `step`'s items after each visit (the visits' indexes are into `route`).
-- Returns the new route and the index of the last share.
local function addShares(route, step, visits)
    local t = step.task
    local n = t.remaining or 1
    local k = math.min(#visits, n)
    local shares = {}
    for i = 1, k do
        local share = math.floor(n / k) + (i <= n % k and 1 or 0)
        local part = {}
        for key, v in pairs(t) do part[key] = v end
        part.id = t.id .. ":farm" .. i
        part.remaining = share
        part.farmPart = {index = i, of = k, total = n, finish = i == k}
        part.candidates = {visits[i].loc}
        shares[i] = {task = part, loc = visits[i].loc}
    end
    local out, lastAt, pending = {}, 0, {}
    for i, s in ipairs(route) do
        out[#out + 1] = s
        for j = 1, k do
            if visits[j].last == i then pending[#pending + 1] = shares[j] end
        end
        -- Not between a step and the one that must follow it (an escort after its pickup).
        if not Planner.Joined(route, i + 1) then
            for _, sh in ipairs(pending) do
                out[#out + 1] = sh
                lastAt = #out
            end
            pending = {}
        end
    end
    return out, lastAt, shares
end

---Spreads rare drops over the stops near their mobs (see above). Returns how many were spread.
function Rec.FarmAlong(plan, settings)
    local route = plan.route
    if not route or #route < 2 then return 0 end
    local start = plan.player
    local spread = 0
    local farmIds = {}
    for _, s in ipairs(route) do
        if s.task.farm and s.task.kind == "objective" and not s.task.farmPart then farmIds[#farmIds + 1] = s.task.id end
    end
    for _, id in ipairs(farmIds) do
        local at
        for i, s in ipairs(route) do if s.task.id == id then at = i break end end
        local step = at and route[at]
        local turninId = step and step.task.questId and (step.task.questId .. ":turnin")
        local before = routeLength(start, route)
        local base = {}
        for i, s in ipairs(route) do if i ~= at then base[#base + 1] = s end end
        local tAt
        for i, s in ipairs(base) do if s.task.id == turninId then tAt = i break end end
        local best, bestShares
        if step and tAt then
            -- Shares at the visits, the hand-in (and what waits for it) after the last share. The most
            -- visits that keep the route within the slack: a last visit far from the hand-in can be
            -- left out, and the item finished at the one before.
            local moving, rest, order = {[turninId] = true}, {}, {}
            for _, s in ipairs(base) do
                local waits = false
                for _, dep in ipairs(s.task.after or {}) do if moving[dep] then waits = true break end end
                if s.task.id == turninId or waits then
                    moving[s.task.id] = true
                    order[#order + 1] = s.task
                else
                    rest[#rest + 1] = s
                end
            end
            local visits = farmVisits(rest, step.task.farm.camps)
            for j = math.min(#visits, step.task.remaining or 1), 1, -1 do
                local used = {}
                for v = 1, j do used[v] = visits[v] end
                local withShares, lastAt, shares = addShares(rest, step, used)
                local _, placed = insertTasks(start, withShares, order, lastAt + 1)
                if placed and routeLength(start, placed) <= before + Rec.FARM_TRAVEL_SLACK then
                    best, bestShares = placed, shares
                    break
                end
            end
        end
        if best then
            for i = 1, math.max(#route, #best) do route[i] = best[i] end
            -- The hand-in waits for every share (later re-orders keep it that way).
            for _, s in ipairs(route) do
                if s.task.id == turninId then
                    local after = {}
                    for _, dep in ipairs(s.task.after or {}) do after[#after + 1] = dep end
                    for _, sh in ipairs(bestShares) do after[#after + 1] = sh.task.id end
                    s.task.after = after
                end
            end
            spread = spread + 1
        end
    end
    if spread > 0 then
        Rec.Retime(start, route)
        Rec.GroupStops(plan, settings)
    end
    return spread
end

---------------------------------------------------------------------------------------------------
-- Your class trainer
---------------------------------------------------------------------------------------------------
-- New abilities come at every even level. Until Quest Log Router has seen you at your trainer with nothing
-- left to learn (`trainedLevel`), an even level means a visit is due.

---Is a visit to your class trainer due?
function Rec.NeedsTraining(level, trainedLevel)
    if not level or level < 2 then return false end
    if not trainedLevel then return level % 2 == 0 end
    return level > trainedLevel and (level % 2 == 0 or level - trainedLevel >= 2)
end

---Adds a stop at the class trainer that fits the route best (on this continent). Returns true when added.
function Rec.AddTrainer(plan, settings, trainers)
    local route = plan.route
    if not route or not trainers or #trainers == 0 then return false end
    local best, bestAt, bestCost
    for _, t in ipairs(trainers) do
        if t.loc.inst == plan.player.inst then
            local at, cost = Rec.InsertionCost(plan.player, route, t.loc)
            if at and (not bestCost or cost < bestCost) then best, bestAt, bestCost = t, at, cost end
        end
    end
    if not best then return false end
    table.insert(route, bestAt, {loc = best.loc, task = {id = "trainer:" .. best.id, kind = "trainer", name = best.name,
        who = best.name}})
    Rec.Retime(plan.player, route)
    Rec.GroupStops(plan, settings)
    return true
end

---Last of all: a pickup, hand-in or objective where you're standing goes first, whatever the steps after
---planning moved. Returns true when it changed the route.
function Rec.HereFirst(plan, settings)
    if not plan.route or #plan.route < 2 or not plan.player then return false end
    local route, moved = Planner.HereFirst(plan.player, plan.route)
    if not moved then return false end
    for i = 1, #route do plan.route[i] = route[i] end
    Rec.Retime(plan.player, route)
    Rec.GroupStops(plan, settings)
    return true
end

---------------------------------------------------------------------------------------------------
-- Dead
---------------------------------------------------------------------------------------------------
-- Dead, nothing on the route can be done until you're alive again. The plan starts from your corpse
-- (Rec.Plan), and the run back is put in front of it as a stop of its own. Quests that are done as a
-- ghost (Rec.GHOST_QUESTS) keep their place ahead of it: everything else waits.

---Quest ids whose steps can only be done, or are also done, while dead: [questId] = true.
Rec.GHOST_QUESTS = {}

---The step that gets you back to your body: at the corpse, or where you lie when you haven't released.
function Rec.CorpseStep(death)
    local loc = death.corpse
    if not loc then return nil end
    local name = death.state == "ghost" and "Run back to your corpse" or "Release your spirit, or wait for a resurrection"
    return {task = {id = "corpse", kind = "corpse", name = name, state = death.state, alone = true},
        loc = {x = loc.x, y = loc.y, inst = loc.inst, areaId = loc.areaId}}
end

---Puts the run back to your corpse first on a finished plan. `death` is ns.Death.Info().
---@return boolean added
function Rec.AddCorpseRun(plan, settings, death)
    if plan.error or not plan.route or not death then return false end
    plan.death = death
    local step = Rec.CorpseStep(death)
    if not step then return false end
    local from = death.here or step.loc
    -- Steps of quests done as a ghost, where you are now, come before the corpse; the rest after.
    local ghost, rest = {}, {}
    for _, s in ipairs(plan.route) do
        local id = s.task.questId
        if death.state == "ghost" and id and Rec.GHOST_QUESTS[id] then ghost[#ghost + 1] = s else rest[#rest + 1] = s end
    end
    local route = {}
    for _, s in ipairs(ghost) do route[#route + 1] = s end
    route[#route + 1] = step
    for _, s in ipairs(rest) do route[#route + 1] = s end
    -- A ghost walks (no flight paths): straight-line travel up to the corpse. The steps after it were
    -- planned from the corpse, so only the first of them is measured again (ghost steps may have gone first).
    local prev = from
    for i = 1, math.min(#route, #ghost + 2) do
        local s = route[i]
        if i <= #ghost + 1 then
            s.travel = s.loc.inst ~= prev.inst and Geo.CROSS_CONTINENT_COST or Geo.Straight(prev, s.loc)
            s.flight, s.danger = nil, nil
        else
            local c, fromNode, toNode = Geo.Leg(prev, s.loc)
            s.travel = c
            s.flight = fromNode and {from = fromNode, to = toNode} or nil
        end
        prev = s.loc
    end
    plan.route = route
    Rec.GroupStops(plan, settings)
    return true
end

---Once the plan is final: if its route levels you up, order hand-ins for the most XP per hour
---(within a little more travel). Done once per re-plan, on the finished plan only: it's the costly part.
function Rec.OrderForXP(plan, settings, me, perKill)
    if not plan.route or not me or not me.xpMax then return false end
    local route = plan.route
    local _, moved = Rec.PolishForXP(plan.player, route, me, perKill, settings.xpTravelSlack)
    if not moved then return false end
    -- Travel and flights follow the new order.
    Rec.Retime(plan.player, route)
    Rec.GroupStops(plan, settings)
    return true
end

---A fingerprint of everything in the quest log that a plan depends on: which quests, finished or
---not, and each objective's progress. Equal fingerprints mean the quest log gave no reason to re-plan.
function Rec.LogSignature(log)
    local parts = {}
    for _, q in ipairs(log) do
        local p = {q.questId, q.complete}
        for _, o in ipairs(q.objectives or {}) do
            p[#p + 1] = (o.done and "d" or "") .. (o.progress or "") .. "#" .. #(o.points or {})
        end
        parts[#parts + 1] = table.concat(p, ",")
    end
    table.sort(parts)
    return table.concat(parts, ";")
end

---Quests worth keeping however far you outlevel them: steps of an attunement or dungeon key chain
---(Quest Log Router's and Attune's), and dungeon quests and the chains that unlock them (Dungeon Journal).
function Rec.ProtectedQuests()
    local set = {}
    for questId in pairs(Rec.attunementQuests or {}) do set[questId] = true end
    local providers = ns.Providers
    local attune = providers and providers.AttuneProgress and providers.AttuneProgress()
    for _, a in ipairs(attune or {}) do
        for _, s in ipairs(a.steps) do
            if s.target and (s.type == "Pick Up" or s.type == "Turn In" or s.type == "Quest") then set[s.target] = true end
        end
    end
    local journal = providers and providers.JournalDungeons and providers.JournalDungeons()
    for _, d in ipairs(journal or {}) do
        for _, q in ipairs(d.quests) do
            set[q.id] = true
            for _, step in ipairs(q.chain or {}) do set[step.id] = true end
        end
    end
    for _, ids in pairs(Rec.dungeonIndex or {}) do
        for _, questId in ipairs(ids) do set[questId] = true end
    end
    return set
end

---------------------------------------------------------------------------------------------------
-- Zone index (built once, in the background)
---------------------------------------------------------------------------------------------------

Rec.zoneIndex = nil   -- [areaId] = {questId, ...}

---Coroutine body: indexes every quest by the zone it is picked up in.
Rec.dungeonIndex = nil  -- [dungeon areaId] = {questId, ...}: quests filed under that dungeon

local function push(index, key, value)
    local bucket = index[key]
    if not bucket then bucket = {}; index[key] = bucket end
    bucket[#bucket + 1] = value
end

---Coroutine body: indexes every quest by the zone it is picked up in, and dungeon quests by dungeon.
function Rec.BuildZoneIndexAsync()
    local src = S()
    local index, dungeonIndex, dungeonTagged = {}, {}, {}
    Rec.dungeons = src.Dungeons()
    local dungeonOf = {}
    for areaId, d in pairs(Rec.dungeons) do
        dungeonOf[areaId] = areaId
        for _, alt in ipairs(d.alternatives) do dungeonOf[alt] = areaId end
    end
    local ids = src.AllQuestIds()
    for i, questId in ipairs(ids) do
        local area = src.StarterArea(questId)
        if area then push(index, area, questId) end
        local dungeon = dungeonOf[src.QuestSortArea(questId) or 0]
        if dungeon and not src.IsRaidOrPvP(questId) then
            push(dungeonIndex, dungeon, questId)
            if src.IsDungeonQuest(questId) then dungeonTagged[dungeon] = true end
        end
        ns.Yield()
    end
    -- Places like the Deeprun Tram are in Questie's dungeon list but hold no dungeon-tagged quests.
    for areaId in pairs(dungeonIndex) do
        if not dungeonTagged[areaId] then dungeonIndex[areaId] = nil end
    end
    Rec.zoneIndex = index
    Rec.dungeonIndex = dungeonIndex
    zoneLevelCache = {}; areaAtCache = {}
end

-- Answers that only change when you accept, hand in or abandon a quest or level up (QuestLogRouter.lua calls
-- Rec.ClearCaches then). Asking Questie whether a quest is doable is slow, and the same few hundred
-- quests are asked about on every re-plan.
local candidateCache, xpCache, chainCache = {}, {}, {}

Rec.cacheGeneration = 0

function Rec.ClearCaches()
    candidateCache, xpCache, chainCache = {}, {}, {}
    if Rec.ClearGear then Rec.ClearGear() end
    if Rec.ClearXPAt then Rec.ClearXPAt() end
    Rec.cacheGeneration = Rec.cacheGeneration + 1 -- what you can do may have changed: plan again
end

---------------------------------------------------------------------------------------------------
-- Quests you skip
---------------------------------------------------------------------------------------------------
-- "Skip for now" leaves a quest out for SKIP_MINUTES (an escort whose NPC isn't there yet comes back
-- once it has respawned); "Never show" leaves it out for good, until you bring it back from the
-- Plan tab or clear the list in the settings. Kept per character in the saved settings.

Rec.SKIP_MINUTES = 30

local function clock() return (time and time()) or os.time() end

local function skipStore()
    local s = ns.settings
    if not s then return nil end
    s.skipped = s.skipped or {}
    s.excluded = s.excluded or {}
    return s
end

---"skipped" (for now), "excluded" (for good) or nil.
function Rec.SkipState(questId)
    local s = ns.settings
    if not s or not questId then return nil end
    if s.excluded and s.excluded[questId] then return "excluded" end
    local dungeonQuests = Rec.SkippedDungeonQuests()
    if dungeonQuests[questId] then return "excluded", nil, dungeonQuests[questId] end
    local sk = s.skipped and s.skipped[questId]
    if sk then
        if sk.untilTime and sk.untilTime > clock() then return "skipped", sk.untilTime end
        s.skipped[questId] = nil
    end
    return nil
end

---Leaves a quest out: `forGood` for good, otherwise for SKIP_MINUTES.
function Rec.Skip(questId, name, forGood)
    local s = skipStore()
    if not s or not questId then return end
    name = name or (S() and S().QuestName and S().QuestName(questId)) or ("quest " .. questId)
    if forGood then
        s.excluded[questId] = name
        s.skipped[questId] = nil
    else
        s.skipped[questId] = {name = name, untilTime = clock() + Rec.SKIP_MINUTES * 60}
    end
    -- Other quests' verdicts may have leaned on it (as the source of an item): judge them again.
    if Rec.ClearCaches then Rec.ClearCaches() end
end

---Brings a skipped or excluded quest back.
function Rec.Unskip(questId)
    local s = skipStore()
    if not s then return end
    s.skipped[questId], s.excluded[questId] = nil, nil
    if Rec.ClearCaches then Rec.ClearCaches() end
end

---Every quest left out now: {questId, name, state, untilTime?}, skipped ones first.
function Rec.SkippedList()
    local s = skipStore()
    local out = {}
    if not s then return out end
    for id in pairs(s.skipped) do
        local state, untilTime = Rec.SkipState(id)
        if state == "skipped" then out[#out + 1] = {questId = id, name = s.skipped[id].name, state = state, untilTime = untilTime} end
    end
    for id, name in pairs(s.excluded) do out[#out + 1] = {questId = id, name = name, state = "excluded"} end
    for name in pairs(s.skippedDungeons or {}) do out[#out + 1] = {name = name, state = "dungeon", dungeon = name} end
    local rank = {skipped = 1, excluded = 2, dungeon = 3}
    table.sort(out, function(a, b)
        if a.state ~= b.state then return rank[a.state] < rank[b.state] end
        return tostring(a.name) < tostring(b.name)
    end)
    return out
end

-- Dungeons you'll never run: the dungeon is no longer suggested or chosen, and its quests (and the
-- chains that lead to them) are left out like quests you chose never to see.
local dungeonSkipCache
local NONE = {}

---Is this dungeon (by name, as the Dungeon Journal or Questie calls it) one you skip?
function Rec.DungeonSkipped(name)
    local s = ns.settings
    return s and s.skippedDungeons and name and s.skippedDungeons[name] == true or false
end

---questId -> dungeon name, for every quest of a dungeon you skip.
function Rec.SkippedDungeonQuests()
    if dungeonSkipCache then return dungeonSkipCache end
    local s = ns.settings
    local skipped = s and s.skippedDungeons
    if not skipped or not next(skipped) then return NONE end
    if not Rec.dungeons then return NONE end -- the dungeon list isn't read yet: try again next time
    local set = {}
    for _, dg in ipairs(Rec.DungeonSources()) do
        if skipped[dg.name] then
            for _, id in ipairs(dg.ids or {}) do
                set[id] = dg.name
                local info = dg.details and dg.details[id]
                for _, step in ipairs(info and info.chain or {}) do set[step.id] = dg.name end
            end
        end
    end
    dungeonSkipCache = set
    return set
end

---Skips a dungeon for good (`skip` true) or brings it back.
function Rec.SkipDungeon(name, skip)
    local s = ns.settings
    if not s or not name then return end
    s.skippedDungeons = s.skippedDungeons or {}
    s.skippedDungeons[name] = skip and true or nil
    if s.dungeonFocusName == name then s.dungeonFocus, s.dungeonFocusName = nil, nil end
    dungeonSkipCache = nil
    if Rec.ClearCaches then Rec.ClearCaches() end
end

---Forgets every quest you chose never to see. Returns how many there were.
function Rec.ClearExcluded()
    local s = skipStore()
    if not s then return 0 end
    local n = 0
    for _ in pairs(s.excluded) do n = n + 1 end
    s.excluded = {}
    return n
end

local function checkCandidate(questId, level, settings)
    local src = S()
    if src.InLog(questId) or src.IsCompleted(questId) then return false end
    local qLevel, req = src.QuestLevels(questId)
    if req > level then return false end
    if qLevel > level + settings.maxLevelAbove then return false end
    if src.IsTrivial(qLevel) then return false end
    if src.IsRepeatable(questId) then return false end
    if not settings.includeDungeons and src.IsDungeonOrRaid(questId) then return false end
    if not settings.includePvP and src.IsPvP(questId) then return false end
    if not src.HasWorldStarter(questId) or not src.IsStarterFriendly(questId) then return false end
    if not Rec.CanComplete(questId, level, settings) then return false end
    if Rec.AllDangerous(src.StarterPoints(questId), level) or Rec.AllDangerous(src.FinisherPoints(questId), level) then
        return false
    end
    return src.IsDoable(questId)
end

---Is this a quest the player could and would sensibly pick up now?
function Rec.IsCandidate(questId, level, settings)
    if Rec.SkipState(questId) then return false end
    local sig = level .. ":" .. tostring(settings.includeDungeons) .. ":" .. tostring(settings.includePvP)
        .. ":" .. settings.maxLevelAbove .. ":" .. tostring(settings.allowGroup)
    local cache = candidateCache[sig]
    if not cache then cache = {}; candidateCache[sig] = cache end
    local v = cache[questId]
    if v == nil then
        v = checkCandidate(questId, level, settings)
        cache[questId] = v
    end
    return v
end

local function questXP(questId)
    local v = xpCache[questId]
    if v == nil then
        v = S().QuestXP(questId)
        xpCache[questId] = v
    end
    return v
end

---------------------------------------------------------------------------------------------------
-- Quests worth picking up because they fit the route
---------------------------------------------------------------------------------------------------

-- A suggestion is a short side trip from the route, so its cost is measured on foot: flight paths
-- don't help over a few hundred yards, and checking them for every candidate is costly.
local function walk(a, b)
    if a.inst ~= b.inst then return Geo.CROSS_CONTINENT_COST end
    return Geo.Straight(a, b)
end

local function nearestStop(p, anchors)
    local best, bestD
    for _, a in ipairs(anchors) do
        local d = walk(p, a.loc)
        if not bestD or d < bestD then best, bestD = a, d end
    end
    return best, bestD
end

-- How a suggestion is weighed. A quest's value is the XP it gives for the time it costs: the extra
-- travel to fit it in, plus a few minutes to actually do it.
Rec.QUEST_MINUTES = 3              -- rough time to do a quest's objectives once you are there
Rec.NEW_CONTENT_BONUS = 1.5        -- new (Forever) quests count as worth this much more XP

-- Both preferences can be turned off in the settings (preferNewContent, preferGear).
local function newBonus(isNew)
    if not isNew or (ns.settings and ns.settings.preferNewContent == false) then return 1 end
    return Rec.NEW_CONTENT_BONUS
end
local function gearCounts() return not (ns.settings and ns.settings.preferGear == false) end

---Estimates how much extra travel a quest adds to the plan (ground yards), and where it fits.
---Each leg is one way (the walk back to the route is not counted), so a quest whose work is off the
---route reads as roughly half its real cost. It ranks quests fairly against each other.
---@return table? estimate {detour, startAnchor, startDistance, objAnchor, areaId}, nil without a fixed giver
local function estimateDetour(questId, anchors, player, limit)
    local src = S()
    local startC = candidatesFor(src.StarterPoints(questId), player)
    if #startC == 0 then return nil end
    local bestStart, startAnchor, dStart
    for _, c in ipairs(startC) do
        local a, d = nearestStop(c, anchors)
        if not dStart or d < dStart then bestStart, startAnchor, dStart = c, a, d end
    end
    -- The giver alone is already too far: skip the (much costlier) objectives.
    if limit and dStart >= limit then return {detour = dStart, startDistance = dStart, areaId = bestStart.areaId} end
    local dObj, objAnchor = 0, nil
    for _, o in ipairs(src.ObjectivesFromDB(questId)) do
        local c = candidatesFor(Rec.ObjectivePoints({}, o, questId), bestStart)
        local bestD, bestA
        for _, loc in ipairs(c) do
            local a, d = nearestStop(loc, anchors)
            local viaStart = walk(loc, bestStart)
            if viaStart < d then a, d = nil, viaStart end
            if not bestD or d < bestD then bestD, bestA = d, a end
        end
        if bestD and bestD > dObj then dObj, objAnchor = bestD, bestA end
    end
    local fin = candidatesFor(src.FinisherPoints(questId), bestStart)
    local dFin, finishDistance = 0, nil
    if #fin > 0 then
        local _, d = nearestStop(fin[1], anchors)
        finishDistance = d
        dFin = math.min(d, walk(fin[1], bestStart))
    end
    return {
        detour = dStart + dObj + dFin, startAnchor = startAnchor, startDistance = dStart, objectiveDistance = dObj,
        finishDistance = finishDistance, objAnchor = objAnchor, areaId = bestStart.areaId,
    }
end

Rec.SECONDS_PER_UNIT = 15          -- per mob to kill or item to collect, for the quick-quest test

---For quests that give reduced XP: worth it only when the pickup and hand-in are on the route
---(within lowLevelMaxDetour) and the objectives, if any, take a minute or two at most: walking out to
---them and back, plus SECONDS_PER_UNIT for each thing to kill or collect.
---@return boolean quick, number seconds estimated time for the objectives
function Rec.IsQuickDetour(questId, est, settings)
    if est.startDistance > settings.lowLevelMaxDetour then return false, 0 end
    if (est.finishDistance or 0) > settings.lowLevelMaxDetour then return false, 0 end
    local units = S().ObjectiveUnits(questId)
    if units == 0 then return true, 0 end
    local seconds = 2 * (est.objectiveDistance or 0) / Geo.groundSpeed + units * Rec.SECONDS_PER_UNIT
    return seconds <= settings.lowLevelMaxSeconds, seconds
end

---------------------------------------------------------------------------------------------------
-- Gear rewards
---------------------------------------------------------------------------------------------------

Rec.GEAR_UPGRADE_WEIGHT = 5   -- a reward 10% better than what you wear (your Pawn build) makes a quest worth 50% more
Rec.GEAR_PICK_BONUS = 0.5     -- a GearQuest pick for your spec makes it worth 50% more

local rewardCache = {}

---The best gear reward a quest offers you: an upgrade for your Pawn build, or a GearQuest pick.
---@return table? {itemId, name, percent?, scale?, pick? = {slot}}
function Rec.RewardValue(questId, level)
    local cached = rewardCache[questId]
    if cached ~= nil then return cached or nil end
    local providers = ns.Providers
    if not providers then return nil end
    local best, pending = nil, false
    for _, itemId in ipairs(S().RewardItems(questId)) do
        local up = providers.Upgrade and providers.Upgrade(itemId)
        local pick = providers.GearPick and providers.GearPick(itemId, level)
        if up == nil and providers.IsLoading and providers.IsLoading(itemId) then pending = true end
        if up or pick then
            local value = (up and up.percent or 0) * Rec.GEAR_UPGRADE_WEIGHT + (pick and Rec.GEAR_PICK_BONUS or 0)
            if not best or value > best.value then
                best = {itemId = itemId, name = S().ItemName(itemId), percent = up and up.percent, scale = up and up.scale,
                    pick = pick, value = value}
            end
        end
    end
    -- Keep the answer unless an item was still loading: then ask again on the next re-plan.
    if not pending then rewardCache[questId] = best or false end
    return best
end

function Rec.ClearGear()
    rewardCache = {}
end

---XP per minute, with the new-content bonus. With no XP data (or at max level) every quest is worth
---the same, so the ranking falls back to the cheapest detour.
local suggestionEntry
local function score(xp, detour, isNew)
    local minutes = detour / Geo.groundSpeed / 60 + Rec.QUEST_MINUTES
    local value = (xp > 0 and xp or 1) * newBonus(isNew)
    return value / minutes
end
Rec.Score = score

---One suggestion: the quest, what it's worth, and how far off the route it takes you (`est`).
suggestionEntry = function(questId, est, attunement, playerLevel)
    local src = S()
    local level = src.QuestLevels(questId)
    local xp = questXP(questId)
    local isNew = src.IsNewContent(questId)
    local entry = {
        questId = questId, name = src.QuestName(questId), level = level, xp = xp, isNew = isNew,
        attunement = attunement, giver = src.StarterName(questId), detour = Geo.CROSS_CONTINENT_COST,
    }
    if est then
        for k, v in pairs(est) do entry[k] = v end
    else
        entry.areaId = src.StarterArea(questId)
    end
    entry.score = score(xp, entry.detour, isNew)
    entry.gear = Rec.RewardValue(questId, playerLevel)
    if entry.gear and gearCounts() then entry.score = entry.score * (1 + entry.gear.value) end
    return entry
end

---Quests worth picking up now, best first by XP per minute of extra time (new Forever content counts
---extra). Quests near your route, plus the next steps of your dungeon and raid attunement chains,
---which are always included wherever they are, but ranked like any other quest.
---Quests far enough below you to give reduced XP only make it in when both their pickup and their
---hand-in are within lowLevelMaxDetour of your route.
---@return table[] suggestions
function Rec.Suggest(plan, settings)
    if not Rec.zoneIndex or not plan.player then return {} end
    local src = S()
    local anchors = {{loc = plan.player, label = "you"}}
    local zones = {}
    local current = src.CurrentAreaId()
    if current then zones[current] = true end
    for i, stop in ipairs(plan.stops) do
        anchors[#anchors + 1] = {loc = stop.loc, label = "stop " .. i, stop = i}
        if stop.loc.areaId then zones[stop.loc.areaId] = true end
    end

    local out, seen = {}, {}
    local function add(questId, est, attunement)
        out[#out + 1] = suggestionEntry(questId, est, attunement, plan.level)
        seen[questId] = true
    end

    -- The quests of the dungeon you're heading for are always picked up on the way, however far away,
    -- as long as they're given out on the dungeon's continent: one across the sea would have the run
    -- wait for a trip there and back.
    local target = plan.dungeonTarget
    local entranceInst
    if target and target.areaId then
        local e = src.DungeonEntrances and src.DungeonEntrances(target.areaId)
        entranceInst = e and e[1] and e[1].inst
    end
    local function sameContinent(questId)
        if not entranceInst then return true end
        for _, p in ipairs(src.StarterPoints(questId) or {}) do
            if p.inst == entranceInst then return true end
        end
        return false
    end
    for _, q in ipairs(target and target.available or {}) do
        if not seen[q.questId] and sameContinent(q.questId) then
            add(q.questId, estimateDetour(q.questId, anchors, plan.player))
            out[#out].dungeon = target.name
        end
    end
    -- Chains that open more of its quests: done in full on the way (they aren't dungeon quests).
    for _, q in ipairs(target and target.chain or {}) do
        if not seen[q.questId] and sameContinent(q.questId) then
            add(q.questId, estimateDetour(q.questId, anchors, plan.player))
            out[#out].chainFor = target.name
            out[#out].chainQuest = q.forQuest
        end
    end

    -- Attunement steps you can take now are always suggested, however far away.
    for _, a in ipairs(plan.attunements or {}) do
        for _, step in ipairs(a.next or {}) do
            if step.state == "available" and not seen[step.questId] then
                add(step.questId, estimateDetour(step.questId, anchors, plan.player), a.name)
            end
        end
    end

    for area in pairs(zones) do
        for _, questId in ipairs(Rec.zoneIndex[area] or {}) do
            ns.Yield()
            if not seen[questId] and Rec.IsCandidate(questId, plan.level, settings) then
                local est = estimateDetour(questId, anchors, plan.player, settings.maxDetour)
                if est and est.detour < settings.maxDetour then
                    local qLevel = src.QuestLevels(questId)
                    if not src.IsReducedXP(qLevel, plan.level) or Rec.IsQuickDetour(questId, est, settings) then
                        add(questId, est)
                    end
                end
            end
        end
    end

    table.sort(out, function(a, b)
        if math.abs(a.score - b.score) > 1e-6 then return a.score > b.score end
        if math.abs(a.detour - b.detour) > 1 then return a.detour < b.detour end
        return a.questId < b.questId
    end)
    -- Attunement and dungeon steps never get cut, nor quests that are right on the way (picked up
    -- and done next to stops you already go to: they cost almost nothing), as long as your quest log
    -- has room. The rest fill up to maxSuggestions.
    local keep, others = {}, 0
    local logMax, fromGame = Rec.QuestLogSize(settings)
    local logRoom = logMax - #(plan.log or {})
    -- More quests than the limit we know of: that limit is wrong (a server can raise it), so don't
    -- hold suggestions back on it.
    if logRoom < 0 then logMax, logRoom = nil, math.huge end
    plan.questLogMax, plan.questLogRoom = logMax, logRoom
    -- How many ordinary suggestions: as many as your quest log has room for (keeping questLogSpare
    -- free), or maxSuggestions when the game doesn't say how big the log is.
    -- Quests already complete are handed in along the route, so their slots count as room too (if a
    -- hand-in comes too late, Rec.LogPeak catches it and the weakest suggestions are dropped).
    local complete = 0
    for _, q in ipairs(plan.log or {}) do if q.complete == 1 then complete = complete + 1 end end
    if logRoom ~= math.huge then logRoom = logRoom + complete end
    local cap = (fromGame and logMax) and math.max(0, logRoom - (settings.questLogSpare or 2)) or settings.maxSuggestions
    plan.suggestionCap = cap
    -- Quests picked up on another continent, or at the dungeon you're heading for, don't use log
    -- room now: you take them when you get there, and by then the route's hand-ins have freed room.
    -- (Rec.LogPeak checks the whole route in order, so they're counted where they're picked up.)
    local used = 0
    local function take(s)
        keep[#keep + 1] = s
        if (s.detour or 0) < Geo.CROSS_CONTINENT_COST and not s.dungeon then used = used + 1 end
    end
    -- Attunement and dungeon steps take the room first.
    for _, s in ipairs(out) do
        s.onTheWay = Rec.IsOnTheWay(s, settings)
        if not s.startDistance then
            s.cut, s.unknownGiver = true, true -- nobody knows where to pick it up: it can't be routed
        elseif (s.attunement or s.dungeon or s.chainFor) and used < logRoom then
            take(s)
            s.priority = true
        end
    end
    for _, s in ipairs(out) do
        if s.priority or s.unknownGiver then -- placed above
        elseif s.attunement or s.dungeon or s.chainFor then
            s.cut = true
        elseif s.onTheWay and used < logRoom then
            take(s)
        elseif others < cap and used < logRoom then
            take(s)
            others = others + 1
        else
            s.cut = true
        end
    end
    -- Back in ranked order: attunement steps get room first, but aren't forced to the top.
    local rank = {}
    for i, x in ipairs(out) do rank[x] = i end
    table.sort(keep, function(x, y) return rank[x] < rank[y] end)
    Rec.lastSuggestions = out

    -- Pick up for later: quests whose giver is right on your route, that you can take now but not yet
    -- do, and will be able to within a few levels. You're unlikely to pass this way again, so grab them
    -- while you're here, as long as your quest log has room.
    local room = logRoom - #keep - (settings.questLogSpare or 2)
    if room > 0 then
        local later = {}
        for area in pairs(zones) do
            for _, questId in ipairs(Rec.zoneIndex[area] or {}) do
                ns.Yield()
                if not seen[questId] and Rec.IsLaterCandidate(questId, plan.level, settings) then
                    local est = estimateDetour(questId, anchors, plan.player, 0) -- the pickup leg only
                    if est and est.startDistance <= (settings.laterPickupRange or 200) then
                        add(questId, est)
                        out[#out].later = true
                        out[#out].readyAt = Rec.ReadyLevel(questId, plan.level, settings)
                        later[#later + 1] = out[#out]
                    end
                end
            end
        end
        table.sort(later, function(a, b)
            if a.score ~= b.score then return a.score > b.score end
            return a.questId < b.questId
        end)
        for i = 1, math.min(room, settings.maxLater or 3, #later) do keep[#keep + 1] = later[i] end
    end
    return keep
end

---After the suggestions are woven in, the route goes places it didn't before, so quests that were
---too far from the first route may be close to this one. Every quest not already chosen is weighed
---again against the new route (the full detour limit), best first.
---@param plan table the plan with suggestions woven in
---@param chosen table[] the suggestions already in it
---@return table[] candidates, best first (the caller takes as many as the quest log allows)
Rec.MORE_ROUNDS = 3 -- rounds of Rec.SuggestMore while the quest log has room along the route

function Rec.SuggestMore(plan, settings, chosen)
    if not Rec.zoneIndex or not plan.player or not plan.stops then return {} end
    local src = S()
    local seen, anchors, zones = {}, {{loc = plan.player, label = "you"}}, {}
    for _, c in ipairs(chosen) do seen[c.questId] = true end
    for i, stop in ipairs(plan.stops) do
        anchors[#anchors + 1] = {loc = stop.loc, label = "stop " .. i, stop = i}
        if stop.loc.areaId then zones[stop.loc.areaId] = true end
    end
    local more = {}
    for area in pairs(zones) do
        for _, questId in ipairs(Rec.zoneIndex[area] or {}) do
            ns.Yield()
            if not seen[questId] and Rec.IsCandidate(questId, plan.level, settings) then
                seen[questId] = true
                local est = estimateDetour(questId, anchors, plan.player, settings.maxDetour)
                if est and est.detour < settings.maxDetour then
                    local qLevel = src.QuestLevels(questId)
                    if not src.IsReducedXP(qLevel, plan.level) or Rec.IsQuickDetour(questId, est, settings) then
                        local entry = suggestionEntry(questId, est, nil, plan.level)
                        entry.onTheWay, entry.secondRound = Rec.IsOnTheWay(est, settings), true
                        more[#more + 1] = entry
                    end
                end
            end
        end
    end
    table.sort(more, function(x, y)
        if x.onTheWay ~= y.onTheWay then return x.onTheWay end -- nearly free: first
        if x.score ~= y.score then return x.score > y.score end
        return x.questId < y.questId
    end)
    return more
end

---Adds the second-round candidates to what /qlr debug shows: kept or cut.
function Rec.RecordWeighed(more, taken)
    Rec.lastSuggestions = Rec.lastSuggestions or {}
    for i, m in ipairs(more) do
        m.cut = i > taken or nil
        Rec.lastSuggestions[#Rec.lastSuggestions + 1] = m
    end
end

---Removes the `n` least worthwhile ordinary suggestions (never attunement or dungeon steps).
function Rec.DropWorst(suggestions, n)
    for _ = 1, n do
        local worst, at
        for i, s in ipairs(suggestions) do
            if not (s.attunement or s.dungeon or s.chainFor) and (not worst or (s.score or 0) < (worst.score or 0)) then
                worst, at = s, i
            end
        end
        if not at then return end
        table.remove(suggestions, at)
        worst.cut, worst.logFull = true, true
    end
end

---How far over `limit` your quest log is along the route, added up step by step: a quest over the limit
---for ten steps counts ten. 0 when it always fits.
function Rec.LogOverflow(plan, limit)
    local count, over = #(plan.log or {}), 0
    local all = {}
    for _, stop in ipairs(plan.stops or {}) do all[#all + 1] = stop end
    for _, stop in ipairs(plan.elsewhere or {}) do all[#all + 1] = stop end
    for _, stop in ipairs(all) do
        for _, step in ipairs(stop.steps) do
            local kind = step.task.kind
            if kind == "pickup" then
                count = count + 1
            elseif kind == "turnin" and not step.task.turnInOnly then
                count = count - 1
            end
            if limit and count > limit then over = over + (count - limit) end
        end
    end
    return over
end

-- The hearthstone has an hour's cooldown, so it's only worth using for a real saving: the route with it
-- must come out at least HEARTH_MIN_SAVING yards shorter, counting each quest over the log's limit at
-- each step as LOG_OVER_YARDS (a hearth home to hand in a batch of finished quests frees room sooner).
Rec.HEARTH_MIN_SAVING = 600
Rec.LOG_OVER_YARDS = 100

---The planner task for a hearthstone trip to `hearth.loc`: done from anywhere, at the cast's cost.
function Rec.HearthTask(hearth)
    local l = hearth.loc
    return {id = "hearth", kind = "hearth", name = hearth.name,
        candidates = {{x = l.x, y = l.y, inst = l.inst, areaId = l.areaId, hearth = true}}}
end

---What a plan costs to follow, in yards: its travel, plus the quest log overflowing along the way.
function Rec.PlanCost(plan, limit)
    if plan.error or not plan.route then return math.huge end
    return Planner.RouteCost(plan.player, plan.route) + Rec.LogOverflow(plan, limit) * Rec.LOG_OVER_YARDS
end

---Plans once more with your hearthstone in, and keeps it (Rec.hearth stays set, for the plans that follow)
---only when that's clearly better. Returns the plan to go on with.
function Rec.ChooseHearth(plan, hearth, limit, replan)
    Rec.hearth = nil
    if not hearth or plan.error then return plan end
    local order = Rec.lastOrder
    Rec.hearth = hearth
    local with = replan()
    if not with.error and Rec.PlanCost(with, limit) <= Rec.PlanCost(plan, limit) - Rec.HEARTH_MIN_SAVING then
        return with
    end
    Rec.hearth = nil
    Rec.lastOrder = order
    return plan
end

---The most quests your log will hold at any point along the route: every pickup adds one, every
---hand-in takes one away. Follow-ups and suggestions are picked up on the way, so a route can need
---more room than the quests you have now plus what's suggested.
function Rec.LogPeak(plan)
    local count = #(plan.log or {})
    local peak = count
    local all = {}
    for _, stop in ipairs(plan.stops or {}) do all[#all + 1] = stop end
    for _, stop in ipairs(plan.elsewhere or {}) do all[#all + 1] = stop end -- another continent: last
    for _, stop in ipairs(all) do
        for _, step in ipairs(stop.steps) do
            local kind = step.task.kind
            if kind == "pickup" then
                count = count + 1
                if count > peak then peak = count end
            elseif kind == "turnin" and not step.task.turnInOnly then
                count = count - 1
            end
        end
    end
    return peak
end

Rec.LATER_LEVELS = 4   -- "for later" quests must be doable within this many levels

---How many quests your log holds: the game's own limit when it says, else the setting.
function Rec.QuestLogSize(settings)
    local src = S()
    local max = src.QuestLogMax and src.QuestLogMax()
    if type(max) == "number" and max > 0 then return max, true end
    return settings.questLogSize or 20, false
end

---Picked up and done right next to where the route already goes: the giver within onTheWay yards
---of you or a stop, and every objective within onTheWay yards of a stop (or of the giver).
function Rec.IsOnTheWay(s, settings)
    local near = settings.onTheWay or 150
    return s.startDistance ~= nil and s.startDistance <= near and (s.objectiveDistance or 0) <= near
end

---The level at which you could do this quest (its objectives and its own level), or nil if not within
---LATER_LEVELS.
function Rec.ReadyLevel(questId, level, settings)
    for l = level, level + Rec.LATER_LEVELS do
        if Rec.CanComplete(questId, l, settings) then return l end
    end
end

---A quest you can accept now but can't do yet, and will be able to within a few levels.
function Rec.IsLaterCandidate(questId, level, settings)
    if Rec.SkipState(questId) then return false end
    local src = S()
    if src.InLog(questId) or src.IsCompleted(questId) then return false end
    local qLevel, req = src.QuestLevels(questId)
    if req > level or qLevel > level + Rec.LATER_LEVELS + settings.maxLevelAbove then return false end
    if src.IsRepeatable(questId) or src.IsDungeonOrRaid(questId) then return false end
    if not settings.includePvP and src.IsPvP(questId) then return false end
    if not src.HasWorldStarter(questId) or not src.IsStarterFriendly(questId) then return false end
    if Rec.CanComplete(questId, level, settings) then return false end -- doable now: a normal suggestion
    local ready = Rec.ReadyLevel(questId, level, settings)
    if not ready then return false end
    return src.IsDoable(questId)
end

---------------------------------------------------------------------------------------------------
-- Why (or why not): /qlr why <quest>
---------------------------------------------------------------------------------------------------

---Finds quests by id, or by name (whole or part, any case) among the quests near you and in your log.
---@return integer[] questIds
function Rec.FindQuests(text, plan)
    local id = tonumber(text)
    if id then return {id} end
    local src, needle, out, seen = S(), text:lower(), {}, {}
    local function try(questId)
        if seen[questId] then return end
        seen[questId] = true
        local name = src.QuestName(questId)
        if name and name:lower():find(needle, 1, true) then out[#out + 1] = questId end
    end
    for _, q in ipairs(plan and plan.log or {}) do try(q.questId) end
    for _, list in pairs(Rec.zoneIndex or {}) do
        for _, questId in ipairs(list) do try(questId) end
    end
    table.sort(out)
    return out
end

---Every check a quest goes through to be suggested, with the first one it fails.
---@return string[] lines
function Rec.Explain(questId, plan, settings)
    local src = S()
    local level = plan and plan.level or (UnitLevel and UnitLevel("player")) or 1
    local lines = {}
    local function say(text) lines[#lines + 1] = text end
    local qLevel, req = src.QuestLevels(questId)
    say(string.format("%s (%d): level %d, you can take it from %d. You're %d.",
        tostring(src.QuestName(questId)), questId, qLevel or 0, req or 0, level))
    local function no(text) say("Not suggested: " .. text); return lines end
    if src.IsCompleted(questId) then return no("you've done it") end
    local skip, skipUntil = Rec.SkipState(questId)
    if skip == "excluded" then return no("you chose never to see it (bring it back from the Plan tab or the settings)") end
    if skip then
        return no(string.format("you skipped it for now (back in %d min)", math.ceil((skipUntil - clock()) / 60)))
    end
    local giverDanger = Rec.AllDangerous(src.StarterPoints(questId), level)
    local handinDanger = Rec.AllDangerous(src.FinisherPoints(questId), level)
    if handinDanger then say("Its hand-in is " .. handinDanger .. ": too dangerous at your level, so it waits.") end
    if giverDanger then say("Its quest giver is " .. giverDanger .. ": too dangerous at your level, so it waits.") end
    local inLog = src.InLog(questId)
    if inLog then say("It's in your quest log, so it's planned as one of your quests. Checks as if it weren't:") end
    if req > level then return no("you can't take it until level " .. req) end
    if qLevel > level + settings.maxLevelAbove then
        return no(string.format("it's more than %d levels above you", settings.maxLevelAbove))
    end
    if src.IsTrivial(qLevel) then return no("it's grey for you") end
    if src.IsRepeatable(questId) then return no("it's repeatable") end
    if not settings.includeDungeons and src.IsDungeonOrRaid(questId) then return no("it's a dungeon quest (/qlr dungeons)") end
    if not settings.includePvP and src.IsPvP(questId) then return no("it's a PvP quest (/qlr pvp)") end
    if not src.HasWorldStarter(questId) then return no("it isn't started by someone in the world") end
    if not src.IsStarterFriendly(questId) then return no("its giver isn't friendly to you") end
    local can, verdict = Rec.CanComplete(questId, level, settings)
    if not can then return no("you can't do it yet: " .. table.concat(verdict.reasons, "; ")) end
    if not src.IsDoable(questId) then return no("Questie says it isn't available to you (an earlier quest, race, class, reputation or profession)") end
    say("It passes every check: you can take it and do it.")
    if not plan or not plan.stops then return lines end
    local area = src.StarterArea(questId)
    local zones = {}
    local current = src.CurrentAreaId()
    if current then zones[current] = true end
    local anchors = {{loc = plan.player, label = "you"}}
    for i, stop in ipairs(plan.stops) do
        anchors[#anchors + 1] = {loc = stop.loc, label = "stop " .. i, stop = i}
        if stop.loc.areaId then zones[stop.loc.areaId] = true end
    end
    if not (area and zones[area]) then
        return no("its giver is in " .. tostring(src.ZoneName(area)) .. ", a zone your route doesn't go through")
    end
    local est = estimateDetour(questId, anchors, plan.player)
    if not est then return no("Quest Log Router doesn't know where its giver is") end
    local function from(anchor) return anchor and anchor.label or "the giver" end
    say(string.format("Giver: %d yd from %s. Objectives: %d yd from %s. Hand-in: %s.",
        math.floor(est.startDistance), from(est.startAnchor), math.floor(est.objectiveDistance or 0), from(est.objAnchor),
        est.finishDistance and string.format("%d yd from your route", math.floor(est.finishDistance)) or "unknown"))
    say(string.format("Extra travel: about %d yd (the most for a suggestion is %d).", math.floor(est.detour), settings.maxDetour))
    if Rec.IsOnTheWay(est, settings) then say("It's right on the way, so it isn't held back by the suggestion limit.") end
    if est.detour >= settings.maxDetour and not inLog then return no("it's too far off your route") end
    for _, s in ipairs(Rec.lastSuggestions or {}) do
        if s.questId == questId then
            if s.cut then
                if plan.questLogRoom and plan.questLogRoom <= 0 then
                    return no(string.format("your quest log is full (%d of %d)", #(plan.log or {}), plan.questLogMax))
                end
                return no(string.format("better quests filled the %d suggestion slots",
                    plan.suggestionCap or settings.maxSuggestions))
            end
            say("It's suggested in the current plan.")
            return lines
        end
    end
    if not inLog and plan.logPeak and plan.questLogMax
        and plan.logPeak >= plan.questLogMax - (settings.questLogSpare or 2) then
        return no(string.format("your quest log is full at the busiest point of this route (%d of %d)",
            plan.logPeak, plan.questLogMax))
    end
    if not inLog then say("The last plan didn't consider it (Refresh to plan again).") end
    return lines
end

---------------------------------------------------------------------------------------------------
-- XP and time
---------------------------------------------------------------------------------------------------
-- What the plan is worth: XP from hand-ins plus XP from the mobs its objectives make you kill, and
-- how long it takes: travel plus the work at each stop. From that, XP per hour and the time to your
-- next level. These are estimates; the inputs below are the assumptions.

Rec.SECONDS_PER_KILL = 20        -- find, pull and kill one mob your level
Rec.SECONDS_PER_PICKUP = 15      -- gather or interact with one thing on the ground
Rec.SECONDS_PER_TALK = 15        -- each pickup and hand-in
Rec.SECONDS_PER_ESCORT = 240     -- walking alongside an escort to where it ends
Rec.DROP_KILLS_PER_ITEM = 2.5    -- kills per quest item that drops from mobs (about a 40% drop rate)
-- Travel on the ground takes longer than a straight run at your speed: paths around hills and water,
-- finding the next spawn, looting, eating. Measured on real play (Dec 2026, levels 38-45: about 4 yd/s
-- in a straight line against 7 running) and learned from yours once there's enough (Data/Pace.lua).
-- Only the time estimates use it; routing still compares straight-line costs.
Rec.TRAVEL_FACTOR = 1.7
Rec.travelFactor = nil -- your measured factor, set before each plan; nil uses TRAVEL_FACTOR

function Rec.TravelFactor()
    return Rec.travelFactor or Rec.TRAVEL_FACTOR
end

-- Mob XP in the original game: 45 + 5 x your level for a mob your level, more for higher mobs,
-- less for lower ones down to grey (no XP). "Zero difference" is how many levels below you a mob
-- turns grey-ish, by your level.
local function zeroDifference(level)
    if level < 8 then return 5 elseif level < 10 then return 6 elseif level < 12 then return 7
    elseif level < 16 then return 8 elseif level < 20 then return 9 elseif level < 30 then return 11
    elseif level < 40 then return 12 elseif level < 45 then return 13 elseif level < 50 then return 14
    elseif level < 55 then return 15 else return 16 end
end

---XP for one kill of a mob of `mobLevel` at your `level` (doubled for elites; rested not included).
function Rec.MobXP(mobLevel, level, elite)
    local base = 45 + 5 * level
    local xp
    if mobLevel >= level then
        xp = base * (1 + 0.05 * math.min(mobLevel - level, 4))
    else
        local zd = zeroDifference(level)
        if level - mobLevel >= zd then return 0 end
        xp = base * (1 - (level - mobLevel) / zd)
    end
    return math.floor(xp * (elite and 2 or 1))
end

local function lowestLevelMob(mobs, level)
    local best
    for _, m in ipairs(mobs or {}) do
        if not best or m.maxLevel < best.maxLevel then best = m end
    end
    return best
end

---Which mob to farm for a quest item, and how many kills each item takes: the mob with the best
---known drop rate (Questie's drop tables), else the lowest-level one at DROP_KILLS_PER_ITEM.
---@return table? mob, number killsPerItem
function Rec.DropSource(need, level, drops)
    drops = drops or need.drops
    local best, bestRate
    for _, m in ipairs(drops or {}) do
        local rate = need.dropRates and need.dropRates[m.id]
        if rate and (not bestRate or rate > bestRate or (rate == bestRate and m.maxLevel < best.maxLevel)) then
            best, bestRate = m, rate
        end
    end
    if best then
        -- Very low rates (Wowhead counts loot from players not on the quest) would claim hundreds of
        -- kills; cap it.
        return best, math.min(Rec.MAX_KILLS_PER_ITEM, math.max(1, 100 / bestRate))
    end
    return lowestLevelMob(drops, level), Rec.DROP_KILLS_PER_ITEM
end
Rec.MAX_KILLS_PER_ITEM = 10

local xpAtCache = {}
function Rec.ClearXPAt() xpAtCache = {} end

---A quest's XP handed in at `level` (cached: asked thousands of times while ordering a route).
function Rec.QuestXPAt(questId, level)
    local row = xpAtCache[questId]
    if not row then row = {}; xpAtCache[questId] = row end
    local v = row[level]
    if v == nil then
        local src = S()
        v = src.QuestXPAt and src.QuestXPAt(questId, level) or questXP(questId)
        row[level] = v
    end
    return v
end

-- What one step is worth at `level`: quest XP for a hand-in (at the level you'll be when you hand
-- it in: a quest 6 levels under you gives 80%), XP from the mobs its objective makes you kill (less as
-- they fall below you), the seconds it takes, and the kills.
---@return number questXP, number mobXP, number seconds, integer kills
function Rec.StepXP(t, level, perKill)
    if t.kind == "turnin" then
        local xp = Rec.QuestXPAt(t.questId, level)
        return xp * (t.times or 1), 0, Rec.SECONDS_PER_TALK * (t.times or 1), 0
    elseif t.kind == "pickup" then
        return 0, 0, Rec.SECONDS_PER_TALK, 0
    elseif t.kind == "dungeon" then
        return 0, 0, 0, 0 -- the run itself depends on the group: not part of the plan's time or XP
    end
    local need, n = t.need, t.remaining or 1
    if need and need.kind == "talk" then return 0, 0, Rec.SECONDS_PER_TALK, 0 end
    if t.bought then return 0, 0, Rec.SECONDS_PER_TALK, 0 end -- from a vendor or the Auction House
    if t.escort then return 0, 0, Rec.SECONDS_PER_ESCORT, 0 end
    if t.shuttle then
        -- Each one is a round trip to the quest's NPC.
        return 0, 0, n * (2 * t.shuttle.yards / Geo.groundSpeed * Rec.TravelFactor() + Rec.SECONDS_PER_PICKUP), 0
    end
    if need and need.kind == "kill" then
        local mob = lowestLevelMob(need.mobs, level)
        return 0, mob and n * Rec.MobXP(mob.maxLevel, level, mob.elite) or 0, n * perKill, n
    elseif need and need.kind == "item" and #need.drops > 0 then
        local mob, perItem = Rec.DropSource(need, level, t.mainDrops)
        local k = math.ceil(n * perItem)
        return 0, mob and k * Rec.MobXP(mob.maxLevel, level, mob.elite) or 0, k * perKill, k
    end
    return 0, 0, n * Rec.SECONDS_PER_PICKUP, 0
end

-- The XP the next level needs, given what this one needs in Forever (player.xpMax) and the original
-- game's table: later levels are scaled by the same ratio.
local function nextLevelMax(level, player)
    local base = Rec.XP_TO_LEVEL[player.level]
    local scale = (base and player.xpMax and player.xpMax > 0) and player.xpMax / base or 1
    local raw = Rec.XP_TO_LEVEL[level]
    return raw and raw * scale or nil
end
Rec.NextLevelMax = nextLevelMax

---------------------------------------------------------------------------------------------------
-- XP-aware ordering
---------------------------------------------------------------------------------------------------
-- The shortest route isn't always the one that earns the most: when the route levels you up, a
-- hand-in done before the level gives more than the same hand-in after it (a quest 6 levels under you
-- pays 80%), and mobs pay less as you outlevel them. So once the shortest route is found, hand-ins are
-- tried earlier or later, and a move is kept when it raises the route's XP per hour, as long as the
-- route's travel stays within xpTravelSlack (7.5%) of the shortest. Without a level-up along the way
-- the order doesn't change the XP, and the shortest route is already the best.

Rec.XP_TRAVEL_SLACK = 0.075

---XP and time of a route (planner steps) from `start`, levelling up as it goes.
---@return number xp, number seconds, integer endLevel
function Rec.RouteXP(start, route, player, perKill, dist)
    local level, xp, xpMax = player.level, player.xp or 0, player.xpMax
    local total, seconds, prev = 0, 0, start
    for _, step in ipairs(route) do
        -- A change of continent counts in full (CROSS_CONTINENT_COST): a reorder that adds one is
        -- never worth it, and one that keeps the same crossings is judged on the rest.
        seconds = seconds + dist(prev, step.loc) / Geo.groundSpeed
        prev = step.loc
        local q, m, secs = Rec.StepXP(step.task, level, perKill)
        total, seconds, xp = total + q + m, seconds + secs, xp + q + m
        while xpMax and xpMax > 0 and xp >= xpMax and level < 60 do
            xp, level = xp - xpMax, level + 1
            xpMax = nextLevelMax(level, player)
        end
    end
    return total, seconds, level
end

---Reorders hand-ins for the most XP per hour within the travel slack. Returns the route (changed in
---place) and whether anything moved.
function Rec.PolishForXP(start, route, player, perKill, slack)
    local n = #route
    if n < 3 or not player or not player.xpMax or player.xpMax <= 0 then return route, false end
    local memo = {}
    local function dist(a, b)
        local row = memo[a]
        if not row then row = {}; memo[a] = row end
        local d = row[b]
        if not d then
            d = a.inst ~= b.inst and Geo.CROSS_CONTINENT_COST or Geo.Straight(a, b)
            row[b] = d
        end
        return d
    end
    local function cost(r)
        local c, prev = 0, start
        for _, step in ipairs(r) do
            c = c + dist(prev, step.loc)
            prev = step.loc
        end
        return c
    end
    local xp, seconds, endLevel = Rec.RouteXP(start, route, player, perKill, dist)
    if endLevel == player.level or seconds <= 0 then return route, false end
    local limit = cost(route) * (1 + (slack or Rec.XP_TRAVEL_SLACK))
    local bestRate = xp / seconds
    local moved = false
    local movable = {}
    for i = 1, n do
        local t = route[i].task
        if t.kind == "turnin" and t.questId
            and Rec.QuestXPAt(t.questId, player.level) ~= Rec.QuestXPAt(t.questId, endLevel) then
            movable[t.id] = true
        end
    end
    local present = {}
    for k = 1, n do present[route[k].task.id] = true end
    for i = 1, n do
        if movable[route[i].task.id] then
            ns.Yield()
            local step = route[i]
            local bestR, bestOrder
            -- Travel of the route with step i taken out; then each place it could go is priced from
            -- its new neighbours alone, and only a move within the slack that keeps every rule is
            -- built and has its XP counted.
            local function at(k) if k == 0 then return start end return route[k] and route[k].loc end
            local here, before, after = step.loc, at(i - 1), at(i + 1)
            local without = cost(route) - dist(before, here) + (after and (dist(here, after) - dist(before, after)) or 0)
            local function reduced(k) if k == 0 then return start end if k < i then return at(k) end return at(k + 1) end
            for j = 1, n do
                if j ~= i then
                    local p, q = reduced(j - 1), reduced(j)
                    local c = without + dist(p, here) + (q and (dist(here, q) - dist(p, q)) or 0)
                    -- In the route with i taken out, place j is the gap before original step j (moving
                    -- earlier) or j + 1 (moving later).
                    if c <= limit + 0.01 and Planner.MoveValid(route, i, i, j < i and j or j + 1, present) then
                        local cand = {}
                        for k = 1, n do if k ~= i then cand[#cand + 1] = route[k] end end
                        table.insert(cand, j, step)
                        if cost(cand) <= limit then
                            local x, sec = Rec.RouteXP(start, cand, player, perKill, dist)
                            local rate = sec > 0 and x / sec or 0
                            if rate > (bestR or bestRate) * 1.002 then bestR, bestOrder = rate, cand end
                        end
                    end
                end
            end
            if bestOrder then
                for k = 1, n do route[k] = bestOrder[k] end
                bestRate, moved = bestR, true
            end
        end
    end
    return route, moved
end

---Seconds to reach a stop from the one before. A walk or ride on the ground takes `factor` (default
---Rec.TravelFactor()) times the straight run, whether the straight run comes from Quest Log Router or from
---Shortest Path Forever (whose times are straight lines too). A flight, a boat or a hearthstone is
---timed as it is.
function Rec.TravelSeconds(stop, factor)
    factor = factor or Rec.TravelFactor()
    local travel = stop.eta or (stop.travel or 0) / Geo.groundSpeed
    if stop.crossing and not stop.eta then return Rec.OTHER_CONTINENT_SECONDS end
    if (stop.travel or 0) >= Geo.CROSS_CONTINENT_COST and not stop.eta then return 0 end
    if stop.crossing or stop.flight then return travel end
    local first = stop.steps and stop.steps[1]
    if first and first.task and first.task.kind == "hearth" then return travel end
    return travel * factor
end

---@param plan table with stops (Rec.Plan)
---@param player table {level, xp, xpMax, rested} from the game
---@return table {questXP, mobXP, restedBonus, totalXP, seconds, xpPerHour, toLevel, secondsToLevel?, levelUps}
---player.pace (optional): your measured numbers (Data/Pace.lua); its secondsPerKill replaces the default.
---player.travelFactor (optional): how much longer ground travel takes than a straight run (Rec.TravelFactor()).
---Levels are counted as you go: each step is worth what it gives at the level you'll be by then.
function Rec.EstimateXP(plan, player)
    local level = player.level
    local est = {questXP = 0, mobXP = 0, restedBonus = 0, seconds = 0, kills = 0, pace = player.pace, levelUps = {}}
    local perKill = player.pace and player.pace.secondsPerKill or Rec.SECONDS_PER_KILL
    local factor = player.travelFactor or Rec.TravelFactor()
    est.travelFactor = factor
    local xp, xpMax = player.xp or 0, player.xpMax
    for i, stop in ipairs(plan.stops or {}) do
        local travel = Rec.TravelSeconds(stop, factor)
        est.seconds = est.seconds + travel
        -- The time spent at the stop itself: talking, killing, collecting. Kept on the stop so the
        -- window can show how long each area of the route takes, not just the walk there.
        local work, kills = 0, 0
        for _, step in ipairs(stop.steps) do
            local q, m, secs, k = Rec.StepXP(step.task, level, perKill)
            est.questXP, est.mobXP = est.questXP + q, est.mobXP + m
            work, kills = work + secs, kills + k
            xp = xp + q + m
            while xpMax and xpMax > 0 and xp >= xpMax and level < 60 do
                xp = xp - xpMax
                level = level + 1
                xpMax = nextLevelMax(level, player)
                est.levelUps[#est.levelUps + 1] = {level = level, stop = i}
            end
        end
        stop.travelSeconds, stop.workSeconds, stop.kills = travel, work, kills
        est.seconds = est.seconds + work
        est.kills = est.kills + kills
    end
    est.endLevel = level
    -- Rested XP doubles kill XP until it runs out; quest XP is not affected.
    est.restedBonus = math.min(player.rested or 0, est.mobXP)
    est.totalXP = est.questXP + est.mobXP + est.restedBonus
    est.xpPerHour = est.seconds > 0 and est.totalXP / est.seconds * 3600 or 0
    est.toLevel = math.max(0, (player.xpMax or 0) - (player.xp or 0))
    if est.xpPerHour > 0 then est.secondsToLevel = est.toLevel / est.xpPerHour * 3600 end
    est.reachesLevel = est.totalXP >= est.toLevel and est.toLevel > 0
    return est
end

-- XP needed to go from each level to the next in the original game. Forever's own number for your
-- current level comes from the game (UnitXPMax); later levels are scaled from this table by the
-- same ratio.
Rec.XP_TO_LEVEL = {
    400, 900, 1400, 2100, 2800, 3600, 4500, 5400, 6500, 7600, 8700, 9800, 11000, 12300, 13600, 15000, 16400,
    17800, 19300, 20800, 22400, 24000, 25500, 27200, 28900, 30500, 32200, 33900, 36300, 38800, 41600, 44600,
    48000, 51400, 55000, 58700, 62400, 66200, 70200, 74300, 78500, 82800, 87100, 91600, 96300, 101000, 105800,
    110700, 115700, 120900, 126100, 131500, 137000, 142500, 148200, 154000, 159900, 165800, 172000,
}

---XP still needed to reach `target` level, from where you are now.
function Rec.XPToReach(target, player)
    if target <= player.level then return 0 end
    local need = math.max(0, (player.xpMax or 0) - (player.xp or 0))
    local base = Rec.XP_TO_LEVEL[player.level]
    local scale = (base and player.xpMax and player.xpMax > 0) and player.xpMax / base or 1
    for l = player.level + 1, target - 1 do
        need = need + (Rec.XP_TO_LEVEL[l] or 0) * scale
    end
    return need
end

---Time (seconds) to reach `target` level at the plan's XP rate, or nil with no rate.
function Rec.TimeToLevel(target, est, player)
    if not est or not est.xpPerHour or est.xpPerHour <= 0 then return nil end
    return Rec.XPToReach(target, player) / est.xpPerHour * 3600
end

---------------------------------------------------------------------------------------------------
-- Dungeon keys and raid attunements
---------------------------------------------------------------------------------------------------

---The full chain of quests leading to `goal`, prerequisites first. For "any one of" prerequisites the
---one you already did is followed, else the first one meant for your character.
local function chainOf(goal)
    if chainCache[goal] then return chainCache[goal] end
    local src = S()
    local order, seen = {}, {}
    local function visit(questId, depth)
        if seen[questId] or depth > 60 then return end
        seen[questId] = true
        local group, single = src.Prerequisites(questId)
        for _, pre in ipairs(group) do
            if src.QuestExists(pre) and src.IsForPlayer(pre) then visit(pre, depth + 1) end
        end
        if #single > 0 then
            local chosen
            for _, pre in ipairs(single) do
                if src.IsCompleted(pre) then chosen = pre; break end
            end
            if not chosen then
                for _, pre in ipairs(single) do
                    if src.QuestExists(pre) and src.IsForPlayer(pre) then chosen = pre; break end
                end
            end
            if chosen then visit(chosen, depth + 1) end
        end
        order[#order + 1] = questId
    end
    visit(goal, 0)
    chainCache[goal] = order
    return order
end
Rec.ChainOf = chainOf

---The attunement chains to follow: from the Attune addon when it is loaded (its keys and raids,
---already for your faction, quests in order), else from Quest Log Router's own list (ns.Attunements), whose
---chains are found by walking each goal quest's prerequisites.
---@return table[] {name, kind, unlocks, chain = {questId...}, complete}
local function attunementChains()
    local src = S()
    local list = {}
    local provided = ns.Providers and ns.Providers.Attunes and ns.Providers.Attunes()
    if provided then
        for _, a in ipairs(provided) do
            if a.kind ~= "dungeon" then
                local chain = {}
                for _, id in ipairs(a.quests) do
                    if src.QuestExists(id) and src.IsForPlayer(id) then chain[#chain + 1] = id end
                end
                if #chain > 0 then
                    local complete = src.IsCompleted(chain[#chain])
                    list[#list + 1] = {name = a.name, kind = a.kind == "key" and "dungeon" or a.kind, icon = a.icon,
                        unlocks = a.kind == "key" and "key" or "attunement", chain = chain, complete = complete}
                end
            end
        end
        return list
    end
    for _, a in ipairs(ns.Attunements or {}) do
        local goals, complete = {}, false
        for _, id in ipairs(a.goals) do
            if src.QuestExists(id) and src.IsForPlayer(id) then
                goals[#goals + 1] = id
                if src.IsCompleted(id) then complete = true end
            end
        end
        if #goals > 0 then
            list[#list + 1] = {name = a.name, kind = a.kind, unlocks = a.unlocks, complete = complete,
                chain = not complete and chainOf(goals[1]) or {}}
        end
    end
    return list
end

---Where you stand on every dungeon key and raid attunement.
---@return table[] {name, kind, unlocks, done, total, complete, next = {{questId, name, level, req, state, giver, giverArea}}}
---state: "log" (in your quest log) or "available" (pick it up now). Steps you cannot take yet are not
---listed, and a chain with nothing you can do right now is left out until you can.
---@param includeLater boolean? also return chains with nothing to do yet (for the Attunements tab), with
---  `opensAt`, the level its next step needs
function Rec.Attunements(level, includeLater)
    local src = S()
    local out = {}
    local marks = {}
    for _, a in ipairs(attunementChains()) do
        do
            local complete = a.complete
            local entry = {name = a.name, kind = a.kind, unlocks = a.unlocks, icon = a.icon, complete = complete,
                next = {}, done = 0, total = 0}
            if not complete then
                ns.Yield()
                local chain = a.chain
                entry.total = #chain
                for _, questId in ipairs(chain) do
                    if src.IsCompleted(questId) then
                        entry.done = entry.done + 1
                    else
                        local qLevel, req = src.QuestLevels(questId)
                        local step = {questId = questId, name = src.QuestName(questId), level = qLevel, req = req}
                        if src.InLog(questId) then
                            step.state = "log"
                        elseif req <= level and src.IsDoable(questId) then
                            step.state = "available"
                            step.giver = src.StarterName(questId)
                            step.giverArea = src.StarterArea(questId)
                        else
                            step.state = "locked"
                        end
                        if step.state ~= "locked" then
                            entry.next[#entry.next + 1] = step
                        elseif not entry.opensAt then
                            entry.opensAt = math.max(req, level)
                            entry.waitingOn = step
                        end
                        if step.state ~= "locked" or not includeLater then marks[questId] = a.name end
                    end
                end
            else
                entry.done, entry.total = 1, 1
            end
            if complete or #entry.next > 0 or includeLater then out[#out + 1] = entry end
        end
    end
    -- Which open chain quests count as attunement steps (the plan marks them). The full view doesn't
    -- change what the plan marks.
    if not includeLater then Rec.attunementQuests = marks end
    return out
end

---------------------------------------------------------------------------------------------------
-- Attune's chains, step by step (the Attunements tab)
---------------------------------------------------------------------------------------------------

local QUEST_TYPES = {["Pick Up"] = true, ["Turn In"] = true, ["Quest"] = true}

---Every Attune chain but the dungeons, with what to do next. Uses Attune's own progress: a step is
---done when Attune says so, and the next steps are those whose earlier steps are all done.
---@return table[]? {id, name, group, icon, percent, done, total, status = "ready"|"later"|"done", opensAt?,
---  next = {{type, name, target, location, state = "do"|"log"|"pickup"|"handin", level?}}, waiting = {...}}
function Rec.AttuneOverview(level)
    local provided = ns.Providers and ns.Providers.AttuneProgress and ns.Providers.AttuneProgress()
    if not provided then return nil end
    local src = S()
    local out = {}
    for _, a in ipairs(provided) do
        ns.Yield()
        local doneById = {}
        for _, s in ipairs(a.steps) do
            -- A level step you have reached counts as done even before Attune notices.
            if s.done or (s.type == "Level" and s.target and s.target <= level) then doneById[s.id] = true end
        end
        local entry = {id = a.id, name = a.name, group = a.group, icon = a.icon, percent = a.percent,
            done = a.done, total = a.total, next = {}, waiting = {}}
        local allDone = true
        for _, s in ipairs(a.steps) do
            if s.type ~= "End" and not doneById[s.id] then
                allDone = false
                local ready = true
                for _, dep in ipairs(s.after) do
                    if not doneById[dep] then ready = false break end
                end
                if ready then
                    local step = {type = s.type, target = s.target, location = s.location}
                    if s.type == "Level" then
                        step.name, step.gate = "Reach level " .. (s.target or "?"), s.target
                    elseif QUEST_TYPES[s.type] and s.target then
                        step.name = src.QuestName(s.target)
                        step.questId = s.target
                        local qLevel, req = src.QuestLevels(s.target)
                        step.level = qLevel
                        if src.InLog(s.target) then
                            step.state = s.type == "Pick Up" and "log" or "handin"
                        elseif src.IsCompleted(s.target) then
                            step.state = "log"
                        elseif req > level then
                            step.gate = req
                        else
                            step.state = "pickup"
                            step.giver, step.giverArea = src.StarterName(s.target), src.StarterArea(s.target)
                        end
                    elseif s.type == "Kill" and s.target then
                        step.name, step.state = src.NpcName(s.target), "do"
                    elseif s.type == "Item" and s.target then
                        step.name, step.state = src.ItemName(s.target), "do"
                    else
                        step.name, step.state = (s.text and s.text ~= "" and s.text) or s.type, "do"
                    end
                    if step.gate then
                        entry.waiting[#entry.waiting + 1] = step
                        if not entry.opensAt or step.gate < entry.opensAt then entry.opensAt = step.gate end
                    else
                        entry.next[#entry.next + 1] = step
                    end
                end
            end
        end
        if allDone or (a.percent or 0) >= 100 then
            entry.status = "done"
        elseif #entry.next > 0 then
            entry.status = "ready"
        else
            entry.status = "later"
        end
        out[#out + 1] = entry
    end
    return out
end

---------------------------------------------------------------------------------------------------
-- Zones worth moving to
---------------------------------------------------------------------------------------------------

Rec.zoneSummary = nil

---Coroutine body: counts the quests the player could pick up in every zone. Quests that would give
---reduced XP are not counted; new (Forever) quests weigh extra when ranking zones.
---Doing a zone's quests from `level`, lowest first: the XP they'd really give, levelling as you go
---(a quest pays less once you've outlevelled it, and so do its mobs), mob XP from the kills they ask
---for included, and roughly how long it takes.
---@param quests table[] {questId, qLevel, isNew}
---@return number xp, number seconds, integer endLevel, number weighted (new content counted extra)
-- Walking a zone's quests: from where you are to a quest's giver, out to where its work is, and to
-- whoever takes it. Inside the zone that's a walk; work or a hand-in elsewhere (another zone, another
-- continent) is a trip there, by flight path when you know one, timed like a route's travel.
local ZONE_WORK_RADIUS = 150 -- yards: spawns this close together are one place to do the work

local function nearestOf(points, from)
    local best, bestD
    for _, p in ipairs(points or {}) do
        local d = from and Geo.Distance(from, p) or 0
        if not bestD or d < bestD then best, bestD = p, d end
    end
    return best
end

---Seconds to do one quest's walking and trips for a zone, starting at `from`; returns the seconds and
---where you end up. Only steps that are in the zone are walked at your pace; steps elsewhere are trips.
---A quest already in your log (`held`) has no giver to walk to; a complete one (`held == "complete"`)
---only has its hand-in left.
function Rec.ZoneQuestWalk(questId, areaId, from, walkSpeed, held)
    local src = S()
    walkSpeed = walkSpeed or math.max(1, Geo.groundSpeed or 7) / Rec.TravelFactor()
    local seconds, at = 0, from
    local function go(points)
        local inZone = {}
        for _, p in ipairs(points or {}) do
            if p.areaId == areaId and (not at or p.inst == at.inst) then inZone[#inZone + 1] = p end
        end
        local p = nearestOf(#inZone > 0 and inZone or points, at)
        if not p then return end
        if at then
            if #inZone > 0 then
                seconds = seconds + Geo.Straight(at, p) / walkSpeed
            elseif p.inst ~= at.inst then
                seconds = seconds + Rec.OTHER_CONTINENT_SECONDS
            else
                seconds = seconds + Geo.Distance(at, p) / math.max(1, Geo.groundSpeed or 7)
            end
        end
        at = p
    end
    if not held then go(src.StarterPoints(questId)) end
    for _, o in ipairs(held ~= "complete" and src.ObjectivesFromDB and src.ObjectivesFromDB(questId) or {}) do
        if #(o.points or {}) > 0 then
            local spots = {}
            for _, c in ipairs(Geo.Cluster(o.points, ZONE_WORK_RADIUS)) do
                spots[#spots + 1] = {x = c.x, y = c.y, inst = c.inst, areaId = c.areaId}
            end
            go(spots)
        end
    end
    go(src.FinisherPoints(questId))
    return seconds, at
end

---What doing a zone's quests would give, lowest level first, each at the level you'd be by then.
---Each quest is {questId, qLevel, held = nil | "log" | "complete"}. With `details`, adds a line of
---working for each quest to it (for /qlr debug).
---@return number xp, number seconds, number endLevel, number weighted
function Rec.ZoneRun(quests, level, perKill, areaId, killShare, details)
    killShare = killShare or 1
    local src = S()
    local at -- where you are: nowhere yet (getting to the zone isn't counted)
    local walkSpeed = math.max(1, Geo.groundSpeed or 7) / Rec.TravelFactor()
    table.sort(quests, function(x, y)
        if x.qLevel ~= y.qLevel then return x.qLevel < y.qLevel end
        return x.questId < y.questId
    end)
    local me = {level = level, xpMax = Rec.XP_TO_LEVEL[level]}
    local L, xp, xpMax = level, 0, me.xpMax
    local total, weighted, seconds = 0, 0, 0
    for _, q in ipairs(quests) do
        -- A quest gone grey by the time you'd get to it isn't worth doing: left out.
        if src.IsTrivialAt and src.IsTrivialAt(q.qLevel, L) then
            if details then details[#details + 1] = {questId = q.questId, qLevel = q.qLevel, held = q.held, level = L, grey = true} end
        else
            local handIn = Rec.QuestXPAt(q.questId, L)
            local gained = handIn
            local startSeconds, walked = seconds, 0
            local killXP, kills = 0, 0
            -- A complete quest only needs handing in: no work left to do there.
            if q.held ~= "complete" then seconds = seconds + Rec.QUEST_MINUTES * 60 end
            if areaId then
                walked, at = Rec.ZoneQuestWalk(q.questId, areaId, at, walkSpeed, q.held)
                seconds = seconds + walked
            end
            local needs = q.held ~= "complete" and src.NeedsFromDB(q.questId) or {}
            local per = math.max(1, math.floor(src.ObjectiveUnits(q.questId) / math.max(1, #needs) + 0.5))
            for _, need in ipairs(needs) do
                if need.kind == "kill" and #need.mobs > 0 then
                    local mob = lowestLevelMob(need.mobs, L)
                    local got = per * Rec.MobXP(mob.maxLevel, L, mob.elite) * killShare
                    gained, killXP, kills = gained + got, killXP + got, kills + per
                    seconds = seconds + per * perKill
                elseif need.kind == "item" and #(need.drops or {}) > 0 then
                    local mob, perItem = Rec.DropSource(need, L)
                    local k = math.ceil(per * perItem)
                    if mob then
                        local got = k * Rec.MobXP(mob.maxLevel, L, mob.elite) * killShare
                        gained, killXP = gained + got, killXP + got
                    end
                    kills = kills + k
                    seconds = seconds + k * perKill
                end
            end
            if details then
                details[#details + 1] = {questId = q.questId, qLevel = q.qLevel, held = q.held, level = L,
                    handIn = handIn, killXP = killXP, kills = kills, walk = walked, seconds = seconds - startSeconds}
            end
            total = total + gained
            weighted = weighted + gained * newBonus(q.isNew)
            xp = xp + gained
            while xpMax and xpMax > 0 and xp >= xpMax and L < 60 do
                xp, L = xp - xpMax, L + 1
                xpMax = Rec.NextLevelMax(L, me)
            end
        end
    end
    return total, seconds, L, weighted
end

-- "Where next" counts every quest up to orange (this many levels above you): red ones are too hard to
-- start. Grey quests (no XP) and ones you can't pick up yet are left out by Rec.IsCandidate, so every
-- zone listed still has XP in it.
Rec.ZONE_LEVELS_ABOVE = 4

local dungeonSources -- the dungeons and their quests (below, with "Dungeons at your level")
-- Dungeon Journal and Attune names that are nothing like Questie's.
Rec.DUNGEON_ALIASES = {["Sunken Temple"] = "The Temple of Atal'Hakkar", ["The Shapers Terrace"] = "The Shaper's Terrace"}

---The Questie area of the dungeon called `name` (a Dungeon Journal or Attune name), or nil. Names differ:
---"Lower Blackrock Spire" is in the instance Questie calls "Blackrock Spire", "Scarlet Monastery: Library"
---in "Scarlet Monastery", "Hall of Thanes" in "The Hall of Thanes", and "Sunken Temple" is "The Temple of
---Atal'Hakkar". An exact name wins; otherwise the longest Questie name found in it.
function Rec.DungeonAreaByName(name)
    if not name then return nil end
    local function plain(n) return (n:gsub("^The ", "")) end
    local wanted = plain(Rec.DUNGEON_ALIASES[name] or name)
    local best, bestLen
    for areaId, d in pairs(Rec.dungeons or {}) do
        if d.name then
            local theirs = plain(d.name)
            if theirs == wanted then return areaId end
            if wanted:find(theirs, 1, true) and (not bestLen or #theirs > bestLen
                or (#theirs == bestLen and areaId < best)) then
                best, bestLen = areaId, #theirs
            end
        end
    end
    return best
end

-- A dungeon's mob XP is shared with your group: a full group of five gets a 40% bonus, split five ways.
Rec.GROUP_XP_SHARE = 1.4 / 5
-- One run of a dungeon: finding a group, getting everyone there, and clearing it. Its quests' own kills
-- happen during the run, so they aren't timed again. Most take about 45 minutes; the big late ones
-- take one to two hours.
Rec.DUNGEON_RUN_MINUTES = 45
-- Checked in order, by words in the dungeon's name (Dungeon Journal and Attune name each wing).
Rec.LONG_DUNGEON_MINUTES = {
    {{"Blackrock Depths"}, 180},      -- a full clear
    {{"Upper Blackrock Spire"}, 55},
    {{"Blackrock Spire"}, 90},        -- Lower
    {{"Scholomance"}, 90},
    {{"Stratholme", "Undead"}, 45},
    {{"Stratholme"}, 60},             -- Living side
    {{"Dire Maul"}, 60},              -- each wing
}

-- Without the Dungeon Journal or Attune a dungeon isn't split into wings: all of them, one after another.
Rec.WHOLE_DUNGEON_MINUTES = {["Dire Maul"] = 180, ["Stratholme"] = 105, ["Blackrock Spire"] = 145}

---Minutes for one run of the dungeon called `name`.
function Rec.DungeonRunMinutes(name)
    if name and Rec.WHOLE_DUNGEON_MINUTES[name] then return Rec.WHOLE_DUNGEON_MINUTES[name] end
    for _, rule in ipairs(Rec.LONG_DUNGEON_MINUTES) do
        local all = name ~= nil
        for _, word in ipairs(rule[1]) do
            if not (name and name:find(word, 1, true)) then all = false break end
        end
        if all then return rule[2] end
    end
    return Rec.DUNGEON_RUN_MINUTES
end

---A key for what's in your quest log and which of it is complete: "Where next" is worked out again
---when it changes.
function Rec.LogKey(log)
    local parts = {}
    for _, q in ipairs(log or {}) do parts[#parts + 1] = q.questId .. (q.complete == 1 and "c" or "") end
    table.sort(parts)
    return table.concat(parts, ",")
end

-- The zone most of these points are in.
local function mostCommonArea(points)
    local n, best, bestN = {}, nil, 0
    for _, p in ipairs(points or {}) do
        if p.areaId then
            n[p.areaId] = (n[p.areaId] or 0) + 1
            if n[p.areaId] > bestN or (n[p.areaId] == bestN and p.areaId < best) then best, bestN = p.areaId, n[p.areaId] end
        end
    end
    return best
end

---Where a quest in your log has its work left: the hand-in's zone once it's complete, else the zone
---of its first objective with known places, else its hand-in's, else where it's picked up.
function Rec.LogQuestArea(questId, complete)
    local src = S()
    if not complete then
        for _, o in ipairs(src.ObjectivesFromDB and src.ObjectivesFromDB(questId) or {}) do
            local area = mostCommonArea(o.points)
            if area then return area end
        end
    end
    return mostCommonArea(src.FinisherPoints(questId)) or src.StarterArea(questId)
end

---Does a quest in your log count in "Where next"? Returns false and why when it doesn't.
local function logQuestCounts(questId, complete, level, settings)
    local src = S()
    if Rec.SkipState(questId) then return false, "you skipped it" end
    local qLevel = src.QuestLevels(questId)
    if qLevel > level + settings.maxLevelAbove then return false, "the quest is level " .. qLevel .. " (red)" end
    if src.IsTrivialAt and src.IsTrivialAt(qLevel, level) then return false, "grey: no XP" end
    if not settings.includePvP and src.IsPvP(questId) then return false, "PvP quests are off" end
    if not settings.includeDungeons and src.IsDungeonOrRaid(questId) then return false, "dungeon quests are off" end
    if complete then return true end
    local ok, verdict = Rec.CanComplete(questId, level, settings)
    if not ok then return false, table.concat(verdict and verdict.reasons or {}, "; ") end
    return true
end

---Coroutine body: "Where next" at `level`: every zone and dungeon with quests you could pick up, and
---the ones already in your log, with the XP and time doing them would take.
function Rec.BuildZoneSummaryAsync(level, settings)
    local src = S()
    local summary = {}
    -- Your quest log: each quest counts where its work is left (the dungeon, for a dungeon quest), with
    -- no giver to walk to; a complete one only has its hand-in left.
    local log, held, logLeftOut = src.QuestLog and src.QuestLog() or {}, {}, {}
    for _, q in ipairs(log) do held[q.questId] = q.complete == 1 and "complete" or "log" end
    -- Every quest that still gives XP, green to orange, whatever the suggestions' own limit is.
    local zoneSettings = setmetatable({maxLevelAbove = Rec.ZONE_LEVELS_ABOVE}, {__index = settings})
    -- A dungeon's quests: elites are the point of it, so group objectives are fine.
    local dungeonSettings = setmetatable({maxLevelAbove = Rec.ZONE_LEVELS_ABOVE, includeDungeons = true,
        allowGroup = true}, {__index = settings})
    local pace = ns.Pace and ns.Pace.Calibration and ns.Pace.Calibration()
    local perKill = pace and pace.secondsPerKill or Rec.SECONDS_PER_KILL
    -- Dungeon quests are listed under their dungeon, not the zone you pick them up in. The Dungeon
    -- Journal and Attune split dungeons the way they're run (Lower and Upper Blackrock Spire, Scarlet
    -- Monastery's wings); Questie's own list has one entry per instance.
    local dungeons = Rec.dungeonIndex and dungeonSources() or {}
    local inDungeon = {}
    for _, ids in pairs(Rec.dungeonIndex or {}) do
        for _, questId in ipairs(ids) do inDungeon[questId] = true end
    end

    local function counts(questId, candidateSettings, where)
        if held[questId] then
            local ok, why = logQuestCounts(questId, held[questId] == "complete", level, candidateSettings)
            if not ok then logLeftOut[#logLeftOut + 1] = {questId = questId, where = where, reason = why} end
            return ok
        end
        local qLevel = src.QuestLevels(questId)
        return Rec.IsCandidate(questId, level, candidateSettings)
            and not (src.IsTrivialAt and src.IsTrivialAt(qLevel, level))
    end

    local function add(area, ids, candidateSettings, dungeon, name)
        local count, newCount, logCount, minL, maxL = 0, 0, 0, nil, nil
        local quests = {}
        for _, questId in ipairs(ids) do
            ns.Yield()
            if (dungeon or not inDungeon[questId]) and counts(questId, candidateSettings, name or area) then
                local qLevel = src.QuestLevels(questId)
                count = count + 1
                if held[questId] then logCount = logCount + 1 end
                local isNew = src.IsNewContent(questId)
                if isNew then newCount = newCount + 1 end
                minL = math.min(minL or qLevel, qLevel)
                maxL = math.max(maxL or qLevel, qLevel)
                quests[#quests + 1] = {questId = questId, qLevel = qLevel, isNew = isNew, held = held[questId]}
            end
        end
        if count == 0 then return end
        -- What doing them would really give: hand-ins and kills, each at the level you'll be by then
        -- (earlier quests level you up, so later ones pay less). In a dungeon the kills are shared and
        -- happen during one run; the trips to its givers and hand-ins (mostly outside) still count.
        local details = {}
        local xp, seconds, endLevel, weighted = Rec.ZoneRun(quests, level, dungeon and 0 or perKill, area,
            dungeon and Rec.GROUP_XP_SHARE or nil, details)
        local runSeconds = dungeon and Rec.DungeonRunMinutes(name) * 60 or nil
        if runSeconds then seconds = seconds + runSeconds end
        summary[#summary + 1] = {
            areaId = area, name = name, count = count, newCount = newCount, logCount = logCount,
            minLevel = minL, maxLevel = maxL, xp = xp, seconds = seconds, endLevel = endLevel, dungeon = dungeon,
            runSeconds = runSeconds, details = details,
            -- Ranked by that XP (new content counts extra). With no XP data, by how many quests.
            weight = weighted > 0 and weighted or (count + (newBonus(true) - 1) * newCount),
        }
    end

    local function areaFor(dg) return dg.areaId or Rec.DungeonAreaByName(dg.name) end
    -- A dungeon that can't be placed leaves its quests to the zones they're picked up in.
    for _, dg in ipairs(dungeons) do
        if areaFor(dg) then
            for _, questId in ipairs(dg.ids) do inDungeon[questId] = true end
        end
    end
    -- The zones, once every dungeon's quests are known. A quest in your log is moved to where its work is.
    local zoneIds = {}
    for area, ids in pairs(Rec.zoneIndex or {}) do
        local list = {}
        for _, questId in ipairs(ids) do
            if not held[questId] then list[#list + 1] = questId end
        end
        zoneIds[area] = list
    end
    for _, q in ipairs(log) do
        if not inDungeon[q.questId] then
            local area = Rec.LogQuestArea(q.questId, q.complete == 1)
            if area then
                zoneIds[area] = zoneIds[area] or {}
                table.insert(zoneIds[area], q.questId)
            else
                logLeftOut[#logLeftOut + 1] = {questId = q.questId, reason = "no known place for its work or hand-in"}
            end
        end
        ns.Yield()
    end
    for area, ids in pairs(zoneIds) do add(area, ids, zoneSettings) end
    -- A quest shared by several wings counts once, for the first. A dungeon skipped under Questie's
    -- name ("Blackrock Spire") covers every wing in it.
    local claimed, entries = {}, {}
    for _, dg in ipairs(dungeons) do
        local area = areaFor(dg)
        local whole = area and Rec.dungeons and Rec.dungeons[area]
        if area and not Rec.DungeonSkipped(dg.name) and not (whole and Rec.DungeonSkipped(whole.name)) then
            local ids = {}
            for _, questId in ipairs(dg.ids) do
                if not claimed[questId] then claimed[questId] = true; ids[#ids + 1] = questId end
            end
            if whole then entries[whole.name] = true end
            add(area, ids, dungeonSettings, true, dg.name)
        elseif area then
            for _, questId in ipairs(dg.ids) do claimed[questId] = true end
            if whole then entries[whole.name] = true end
        end
    end
    -- Quests Questie files under a dungeon that the Journal doesn't list: their own entry, under
    -- Questie's name for the instance, so they're neither lost nor counted in a zone.
    for area, ids in pairs(Rec.dungeonIndex or {}) do
        local d = Rec.dungeons and Rec.dungeons[area]
        local rest = {}
        for _, questId in ipairs(ids) do
            if not claimed[questId] then rest[#rest + 1] = questId end
        end
        if #rest > 0 and d and not Rec.DungeonSkipped(d.name) then
            -- Questie has several areas called Dire Maul: wings found under any of them make these leftovers.
            add(area, rest, dungeonSettings, true, entries[d.name] and (d.name .. ", other quests") or d.name)
        end
    end
    table.sort(summary, function(a, b)
        if a.weight ~= b.weight then return a.weight > b.weight end
        if a.areaId ~= b.areaId then return a.areaId < b.areaId end
        return (a.name or "") < (b.name or "")
    end)
    Rec.zoneSummary = {level = level, zones = summary, logKey = Rec.LogKey(log), logLeftOut = logLeftOut,
        perKill = perKill}
end

-- Without Shortest Path Forever: a boat or zeppelin leaves about every 5 minutes (half that waiting on
-- average), a couple of minutes' ride, and getting to and from the docks.
Rec.OTHER_CONTINENT_SECONDS = 6 * 60

-- How "Where next" can be sorted: by XP an hour (the default), total XP, level, or how many quests.
Rec.ZONE_SORTS = {"xph", "xp", "level", "quests"}

local zoneOrder = {
    -- XP an hour, as shown; zones with no XP figure go last.
    xph = function(a, b) return (a.xpPerHour or -1) > (b.xpPerHour or -1) end,
    level = function(a, b)
        if a.minLevel ~= b.minLevel then return (a.minLevel or 0) < (b.minLevel or 0) end
        return (a.maxLevel or 0) < (b.maxLevel or 0)
    end,
    quests = function(a, b) return a.count > b.count end,
    xp = function(a, b) return (a.xp or 0) > (b.xp or 0) end,
}

---Sorts "Where next" zones in place by `by` ("xph", "xp", "level" or "quests"; anything else is "xph").
---Ties go by XP an hour, then by zone.
function Rec.SortZones(zones, by)
    local first = zoneOrder[by] or zoneOrder.xph
    table.sort(zones, function(a, b)
        if first(a, b) then return true end
        if first(b, a) then return false end
        if a.rank ~= b.rank then return a.rank > b.rank end
        if a.areaId ~= b.areaId then return a.areaId < b.areaId end
        return (a.name or "") < (b.name or "")
    end)
    return zones
end

local zoneTravel = {} -- areaId -> {seconds, at}: asked at most once a minute per zone
---Seconds from where you are to the middle of a zone, from Shortest Path Forever, or nil.
function Rec.ZoneTravelSeconds(areaId)
    local P = ns.Providers
    if not (P and P.HasTravel and P.HasTravel()) then return nil end
    local now = GetTime and GetTime() or 0
    local cached = zoneTravel[areaId]
    if cached and now - cached.at < 60 then return cached.seconds end
    local src = S()
    local uiMap = src.UiMapFor and src.UiMapFor(areaId)
    local seconds = uiMap and P.TravelSeconds(uiMap, 0.5, 0.5) or nil
    zoneTravel[areaId] = {seconds = seconds, at = now}
    return seconds
end

---Every zone with quests you could pick up at your level, or have in your log, with XP an hour from
---doing them, getting there from where you are included, and the XP the zone holds in all.
---@return table {level, current = {areaId, name, count}, zones = {entries}, moveOn = boolean}
function Rec.ZoneAdvice(plan, settings)
    local sum = Rec.zoneSummary
    if not sum or not plan.player then return nil end
    local src = S()
    local current = src.CurrentAreaId()
    local currentEntry
    local onRoute = {}
    for _, stop in ipairs(plan.stops) do
        if stop.loc.areaId then onRoute[stop.loc.areaId] = true end
    end
    local levelXP = Rec.XP_TO_LEVEL[sum.level] or 0
    local from = plan.player
    local zones = {}
    for _, z in ipairs(sum.zones) do
        if z.areaId == current and not z.dungeon then currentEntry = z end
        -- A dungeon is reached at its entrance, in the zone outside.
        local d = z.dungeon and Rec.dungeons and Rec.dungeons[z.areaId] or nil
        local mapArea = d and d.entranceAreaId or z.areaId
        local entrance = d and src.DungeonEntrances and src.DungeonEntrances(z.areaId)[1]
        local centre = entrance or src.ToWorld(mapArea, 50, 50)
        local otherContinent = centre and centre.inst ~= plan.player.inst or false
        -- Getting there: Shortest Path Forever knows the real way (flights, boats and zeppelins on their
        -- timetables); without it, a flat time for a sea crossing or a run to the zone's middle.
        local travel = 0
        if z.areaId ~= current or z.dungeon then
            travel = Rec.ZoneTravelSeconds(mapArea)
                or (otherContinent and Rec.OTHER_CONTINENT_SECONDS)
                or (centre and Geo.Distance(from, centre) / Geo.groundSpeed) or 0
        end
        local seconds = (z.seconds or 0) + travel
        local rate = (z.xp and z.xp > 0 and seconds > 0) and z.xp / seconds * 3600 or nil
        local fill = (levelXP > 0 and z.xp) and math.min(1, z.xp / levelXP) or 1
        zones[#zones + 1] = {
            areaId = z.areaId, mapAreaId = mapArea, dungeon = z.dungeon or false,
            name = z.name or (d and d.name) or src.ZoneName(z.areaId), count = z.count, newCount = z.newCount,
            logCount = z.logCount, details = z.details, runSeconds = z.runSeconds,
            minLevel = z.minLevel, maxLevel = z.maxLevel, xp = z.xp, seconds = z.seconds, endLevel = z.endLevel,
            travel = travel, xpPerHour = rate,
            -- Time to gain a level there: getting there, then a level's share of the zone's own time.
            levelIn = (rate and levelXP > 0 and z.xp >= levelXP and (z.seconds or 0) > 0)
                and (travel + levelXP / z.xp * z.seconds) or nil,
            otherContinent = otherContinent,
            here = z.areaId == current and not z.dungeon,
            onRoute = onRoute[z.areaId] or false,
            rank = rate and (rate * fill * (z.weight / math.max(1, z.xp))) or z.weight,
        }
    end
    Rec.SortZones(zones, settings.zoneSort)
    local localWork = 0
    for _, stop in ipairs(plan.stops) do
        if stop.loc.areaId == current then localWork = localWork + 1 end
    end
    local available = currentEntry and currentEntry.count or 0
    return {
        level = sum.level, -- the level these were picked for: yours
        current = {areaId = current, name = src.ZoneName(current), count = available},
        zones = zones,
        moveOn = available < settings.moveOnBelow and localWork <= 1,
    }
end

---------------------------------------------------------------------------------------------------
-- Dungeons at your level
---------------------------------------------------------------------------------------------------

Rec.DUNGEON_LEVELS_BELOW = 3   -- list a dungeon from this many levels below its lowest quest
Rec.DUNGEON_LEVELS_ABOVE = 2   -- ... until this many levels above its highest quest

---Dungeons whose quests fit your level, with what you have, can pick up, and have done there.
---A dungeon's level range is the range of its quests' levels.
---@return table[] {areaId, name, entranceAreaId, minLevel, maxLevel, inLog, available, done, total, lastChance}
---The dungeons to consider, each with its level range and quests: Attune's list when it is loaded
---(hand-kept ranges and quest lists, and the dungeons new in Forever), else Quest Log Router's own index,
---with a range taken from its quests' levels.
dungeonSources = function()
    local src = S()
    local out = {}
    -- Attune entries by dungeon name; a Dungeon Journal wing ("Scarlet Monastery: Library") uses its
    -- dungeon's. Areas come from Rec.DungeonAreaByName, which knows the names Questie spells differently.
    local attuneByName = {}
    local attunes = ns.Providers and ns.Providers.Attunes and ns.Providers.Attunes()
    for _, a in ipairs(attunes or {}) do
        if a.kind == "dungeon" then attuneByName[a.name] = a end
    end
    local function base(name) return (name:gsub(":.*$", "")) end

    -- The Dungeon Journal first: hand-kept levels, pickup spots and required chains for every dungeon.
    local journal = ns.Providers and ns.Providers.JournalDungeons and ns.Providers.JournalDungeons()
    if journal then
        for _, j in ipairs(journal) do
            local ids, details = {}, {}
            for _, q in ipairs(j.quests) do
                if src.QuestExists(q.id) and src.IsForPlayer(q.id) then
                    ids[#ids + 1] = q.id
                    details[q.id] = q
                end
            end
            local areaId = Rec.DungeonAreaByName(j.name)
            local d = areaId and Rec.dungeons[areaId] or {}
            local attune = attuneByName[j.name] or attuneByName[base(j.name)]
            out[#out + 1] = {name = j.name, areaId = areaId, entranceAreaId = d.entranceAreaId, location = j.location,
                minLevel = j.minLevel, maxLevel = j.maxLevel, ids = ids, details = details, journal = true,
                icon = j.icon or (attune and attune.icon), attuneId = attune and attune.attuneId}
        end
        return out
    end

    local provided = attunes
    if provided then
        for _, a in ipairs(provided) do
            if a.kind == "dungeon" and a.minLevel and a.maxLevel then
                local ids = {}
                for _, id in ipairs(a.quests) do
                    if src.QuestExists(id) and src.IsForPlayer(id) then ids[#ids + 1] = id end
                end
                local areaId = Rec.DungeonAreaByName(a.name)
                local d = areaId and Rec.dungeons[areaId] or {}
                out[#out + 1] = {name = a.name, areaId = areaId, entranceAreaId = d.entranceAreaId,
                    minLevel = a.minLevel, maxLevel = a.maxLevel, ids = ids, icon = a.icon, attuneId = a.attuneId}
            end
        end
        return out
    end
    for areaId, ids in pairs(Rec.dungeonIndex or {}) do
        local minL, maxL
        for _, questId in ipairs(ids) do
            local qLevel = src.QuestLevels(questId)
            if qLevel > 0 then
                minL = math.min(minL or qLevel, qLevel)
                maxL = math.max(maxL or qLevel, qLevel)
            end
        end
        if minL then
            local d = Rec.dungeons and Rec.dungeons[areaId] or {}
            out[#out + 1] = {name = d.name or src.ZoneName(areaId), areaId = areaId, entranceAreaId = d.entranceAreaId,
                minLevel = minL - Rec.DUNGEON_LEVELS_BELOW, maxLevel = maxL, ids = ids, slack = Rec.DUNGEON_LEVELS_ABOVE}
        end
    end
    return out
end

---The dungeon to steer the plan toward, from the dungeons at your level (Rec.DungeonAdvice): the one
---you're about to outlevel first, then the one with the most quests for you, then the lowest.
---The dungeon to head for: the one you chose to run (`focus`, an areaId) while it's at your level;
---otherwise the one with the most quests for you, last chances first. A dungeon you've cleared (the
---Dungeon Journal saw its last boss die) with no quests left isn't chosen.
function Rec.ChooseDungeon(dungeons, focus, focusName)
    local best, bestKey
    -- Scarlet Monastery's wings share one area: the name says which.
    for _, d in ipairs(dungeons or {}) do
        if focus and d.areaId == focus and (not focusName or d.name == focusName) then d.focused = true; return d end
    end
    for _, d in ipairs(dungeons or {}) do
        local quests = #d.available + #d.inLog + #(d.chain or {})
        local key = (d.lastChance and 1000 or 0) + quests * 10 - (d.minLevel or 0) / 100 - (d.cleared and 500 or 0)
        if d.areaId and not (d.cleared and quests == 0) and (not best or key > bestKey) then best, bestKey = d, key end
    end
    return best
end

Rec.DUNGEON_LOOKAHEAD = 8   -- dungeons opening within this many levels are listed as coming up

---Why a dungeon quest can't be picked up yet, or nil if it can. Checks level, then earlier quests.
local function lockReason(questId, level)
    local src = S()
    local _, req = src.QuestLevels(questId)
    if req > level then return "level " .. req, req end
    local group, single = src.Prerequisites(questId)
    for _, pre in ipairs(group) do
        if src.QuestExists(pre) and src.IsForPlayer(pre) and not src.IsCompleted(pre) then
            return "after " .. src.QuestName(pre), nil, pre
        end
    end
    if #single > 0 then
        local done, first = false, nil
        for _, pre in ipairs(single) do
            if src.IsCompleted(pre) then done = true end
            if not first and src.QuestExists(pre) and src.IsForPlayer(pre) then first = pre end
        end
        if not done and first then return "after " .. src.QuestName(first), nil, first end
    end
    return nil
end

Rec.PREREQ_DEPTH = 8 -- how far back a dungeon quest's prerequisites are followed

---What opens a quest you can't take yet, from its prerequisites in the quest database: the ones in
---your log (finish and hand them in), the ones you can pick up now, and every quest between those and
---it. All of a group's quests are needed; of single prerequisites, one (one in your log first).
---@return table {inLog = {questId}, available = {questId}, all = {[questId] = true},
---  unlocks = {[questId] = {questIds it opens}}}
function Rec.PrereqSteps(questId, level, settings)
    local src = S()
    local out = {inLog = {}, available = {}, all = {}, unlocks = {}}
    local seen = {}
    local function usable(id) return src.QuestExists(id) and src.IsForPlayer(id) end
    local walk
    local function visit(pre, opens, depth)
        out.all[pre] = true
        local list = out.unlocks[pre] or {}
        out.unlocks[pre] = list
        list[#list + 1] = opens
        if seen[pre] then return end
        seen[pre] = true
        if src.InLog(pre) then
            out.inLog[#out.inLog + 1] = pre
        elseif Rec.IsCandidate(pre, level, settings) then
            out.available[#out.available + 1] = pre
        else
            walk(pre, depth + 1)
        end
    end
    walk = function(id, depth)
        if depth > Rec.PREREQ_DEPTH then return end
        local group, single = src.Prerequisites(id)
        for _, pre in ipairs(group or {}) do
            if usable(pre) and not src.IsCompleted(pre) then visit(pre, id, depth) end
        end
        if single and #single > 0 then
            local pick
            for _, pre in ipairs(single) do
                if src.IsCompleted(pre) then return end
            end
            for _, pre in ipairs(single) do
                if usable(pre) and src.InLog(pre) then pick = pre break end
            end
            if not pick then
                for _, pre in ipairs(single) do
                    if usable(pre) and Rec.IsCandidate(pre, level, settings) then pick = pre break end
                end
            end
            if not pick then
                for _, pre in ipairs(single) do
                    if usable(pre) then pick = pre break end
                end
            end
            if pick then visit(pick, id, depth) end
        end
    end
    walk(questId, 1)
    return out
end

---Every dungeon you can run now or soon, with each of its quests and what to do about it.
---@param rate table? {xpPerHour}, for "in about ..." times; player {level, xp, xpMax}
---@return table[] {name, areaId, entranceAreaId, minLevel, maxLevel, status = "now"|"soon", lastChance,
---  opensIn?, outlevelIn?, quests = {{questId, name, level, state, giver?, giverArea?, why?, progress?}}}
---  state: "log", "available", "locked", "done"
function Rec.DungeonOverview(level, settings, rate, player)
    local src = S()
    local pickSettings = setmetatable({includeDungeons = true, allowGroup = true,
        maxLevelAbove = math.max(settings.maxLevelAbove, 5)}, {__index = settings})
    local out = {}
    for _, dg in ipairs(dungeonSources()) do
        ns.Yield()
        local top = dg.maxLevel + (dg.slack or 0)
        if level <= top and dg.minLevel <= level + Rec.DUNGEON_LOOKAHEAD then
            local entry = {
                name = dg.name, areaId = dg.areaId, entranceAreaId = dg.entranceAreaId, icon = dg.icon,
                location = dg.location, journal = dg.journal, attuneId = dg.attuneId,
                minLevel = dg.minLevel + (dg.slack and Rec.DUNGEON_LEVELS_BELOW or 0), maxLevel = dg.maxLevel,
                status = level >= dg.minLevel and "now" or "soon", lastChance = level >= dg.maxLevel, quests = {},
                skipped = Rec.DungeonSkipped(dg.name) or nil,
            }
            if player and rate then
                if entry.status == "soon" then entry.opensIn = Rec.TimeToLevel(dg.minLevel, rate, player) end
                entry.outlevelIn = Rec.TimeToLevel(top + 1, rate, player)
            end
            for _, questId in ipairs(dg.ids) do
                local qLevel = src.QuestLevels(questId)
                local q = {questId = questId, name = src.QuestName(questId), level = qLevel}
                if src.IsCompleted(questId) then
                    q.state = "done"
                elseif src.InLog(questId) then
                    q.state = "log"
                elseif Rec.IsCandidate(questId, level, pickSettings) then
                    q.state = "available"
                else
                    local why, needLevel, needQuest = lockReason(questId, level)
                    q.state = "locked"
                    q.why, q.needLevel, q.needQuest = why or "not offered to you yet", needLevel, needQuest
                end
                if q.state ~= "done" then
                    q.giver = src.StarterName(questId)
                    q.giverArea = src.StarterArea(questId)
                end
                local info = dg.details and dg.details[questId]
                if info then
                    q.pickup, q.turnin, q.note = info.pickup, info.turnin, info.note
                    -- A quest locked behind a chain: the chain's first step you haven't done is what to do now.
                    if q.state == "locked" and #info.chain > 0 then
                        local total, doneSteps = 0, 0
                        for _, step in ipairs(info.chain) do
                            if src.QuestExists(step.id) and src.IsForPlayer(step.id) then
                                total = total + 1
                                if src.IsCompleted(step.id) then
                                    doneSteps = doneSteps + 1
                                elseif not q.nextStep then
                                    local s = {questId = step.id, name = src.QuestName(step.id), level = (src.QuestLevels(step.id))}
                                    if src.InLog(step.id) then
                                        s.state = "log"
                                    elseif Rec.IsCandidate(step.id, level, pickSettings) then
                                        s.state = "available"
                                        s.giver, s.giverArea = src.StarterName(step.id), src.StarterArea(step.id)
                                    else
                                        s.state = "locked"
                                        s.why = lockReason(step.id, level) or "not offered to you yet"
                                    end
                                    q.nextStep = s
                                end
                            end
                        end
                        q.chainTotal, q.chainDone = total, doneSteps
                        if q.nextStep and q.nextStep.state ~= "locked" then q.state = "chain" end
                    end
                end
                -- No chain in the Journal: the quest database's prerequisites say what opens it.
                if q.state == "locked" and not q.nextStep and not q.needLevel then
                    local steps = Rec.PrereqSteps(questId, level, pickSettings)
                    local id, state = steps.inLog[1], "log"
                    if not id then id, state = steps.available[1], "available" end
                    if id then
                        q.nextStep = {questId = id, name = src.QuestName(id), level = (src.QuestLevels(id)), state = state}
                        if state == "available" then
                            q.nextStep.giver, q.nextStep.giverArea = src.StarterName(id), src.StarterArea(id)
                        end
                        q.state = "chain"
                    end
                end
                entry.quests[#entry.quests + 1] = q
            end
            local order = {log = 1, available = 2, chain = 3, locked = 4, done = 5}
            table.sort(entry.quests, function(a, b)
                if order[a.state] ~= order[b.state] then return order[a.state] < order[b.state] end
                return (a.level or 0) < (b.level or 0)
            end)
            out[#out + 1] = entry
        end
    end
    table.sort(out, function(a, b)
        if a.status ~= b.status then return a.status == "now" end
        if a.minLevel ~= b.minLevel then return a.minLevel < b.minLevel end
        return a.name < b.name
    end)
    return out
end

Rec.DungeonSources = dungeonSources

---The next dungeon you are not yet high enough for: {name, minLevel}, lowest first.
function Rec.NextDungeon(level)
    local best
    for _, dg in ipairs(dungeonSources()) do
        -- dg.minLevel is the level it joins your dungeon list (see Rec.DungeonAdvice).
        if dg.minLevel > level and (not best or dg.minLevel < best.minLevel) then
            best = {name = dg.name, minLevel = dg.minLevel}
        end
    end
    return best
end

function Rec.DungeonAdvice(level, settings)
    if not Rec.dungeonIndex then return nil end
    local src = S()
    -- Dungeon quests are often a few levels above you when you pick them up.
    -- Elites are the point of a dungeon, so group-only objectives are fine here.
    local pickSettings = setmetatable({includeDungeons = true, allowGroup = true,
        maxLevelAbove = math.max(settings.maxLevelAbove, 5)},
        {__index = settings})
    local out = {}
    for _, dg in ipairs(dungeonSources()) do
        ns.Yield()
        local ids = dg.ids
        if level >= dg.minLevel and level <= dg.maxLevel + (dg.slack or 0) and not Rec.DungeonSkipped(dg.name) then
            local entry = {
                areaId = dg.areaId, name = dg.name, entranceAreaId = dg.entranceAreaId, icon = dg.icon,
                minLevel = dg.minLevel + (dg.slack and Rec.DUNGEON_LEVELS_BELOW or 0), maxLevel = dg.maxLevel,
                inLog = {}, available = {}, chain = {}, done = 0, total = 0, lowXP = 0,
                lastChance = level >= dg.maxLevel,
                cleared = ns.Providers and ns.Providers.DungeonCleared and ns.Providers.DungeonCleared(dg.name) or false,
            }
            -- What the run is made of: its quests you haven't done, and every quest on the way to them
            -- (`runQuests`); which of its quests each of those opens (`unlocks`); its own quests (`questIds`).
            entry.chainInLog, entry.runQuests, entry.unlocks, entry.questIds = {}, {}, {}, {}
            local chained = {}
            for _, questId in ipairs(ids) do
                local qLevel, req = src.QuestLevels(questId)
                local quest = {questId = questId, name = src.QuestName(questId), level = qLevel}
                entry.questIds[questId] = true
                if src.IsCompleted(questId) then
                    entry.done = entry.done + 1
                    entry.total = entry.total + 1
                elseif src.InLog(questId) then
                    entry.inLog[#entry.inLog + 1] = quest
                    entry.total = entry.total + 1
                    entry.runQuests[questId] = true
                elseif Rec.IsCandidate(questId, level, pickSettings) then
                    if src.IsReducedXP(qLevel, level) then
                        -- Too low to be worth a slot in your log for the run.
                        entry.lowXP = entry.lowXP + 1
                    else
                        quest.giver = src.StarterName(questId)
                        quest.giverArea = src.StarterArea(questId)
                        entry.available[#entry.available + 1] = quest
                        entry.total = entry.total + 1
                        entry.runQuests[questId] = true
                    end
                elseif not src.IsReducedXP(qLevel, level) then
                    -- Behind a chain: the chain's next step, when you can do it now, is part of the run.
                    local info = dg.details and dg.details[questId]
                    local found = false
                    for _, step in ipairs(info and info.chain or {}) do
                        if src.QuestExists(step.id) and src.IsForPlayer(step.id) and not src.IsCompleted(step.id) then
                            found = true
                            entry.runQuests[questId] = true
                            entry.runQuests[step.id] = true
                            if not src.InLog(step.id) and not chained[step.id] and Rec.IsCandidate(step.id, level, settings) then
                                chained[step.id] = true
                                entry.chain[#entry.chain + 1] = {questId = step.id, name = src.QuestName(step.id),
                                    level = (src.QuestLevels(step.id)), forQuest = quest.name}
                            end
                            break
                        end
                    end
                    -- No chain in the Journal (most quests new in Forever): the quest database's
                    -- prerequisites say what opens it, from the quests in your log or ones you can pick up.
                    if not found and req <= level then
                        local steps = Rec.PrereqSteps(questId, level, settings)
                        if #steps.inLog + #steps.available > 0 then
                            entry.runQuests[questId] = true
                            entry.total = entry.total + 1
                            for pre in pairs(steps.all) do entry.runQuests[pre] = true end
                            for pre, opens in pairs(steps.unlocks) do
                                local list = entry.unlocks[pre] or {}
                                entry.unlocks[pre] = list
                                for _, id in ipairs(opens) do list[#list + 1] = id end
                            end
                            for _, id in ipairs(steps.inLog) do
                                if not chained[id] then
                                    chained[id] = true
                                    entry.chainInLog[#entry.chainInLog + 1] = {questId = id, name = src.QuestName(id),
                                        level = (src.QuestLevels(id)), forQuest = quest.name}
                                end
                            end
                            for _, id in ipairs(steps.available) do
                                if not chained[id] then
                                    chained[id] = true
                                    entry.chain[#entry.chain + 1] = {questId = id, name = src.QuestName(id),
                                        level = (src.QuestLevels(id)), forQuest = quest.name}
                                end
                            end
                        end
                    end
                end
            end
            -- Listed even when you have no quests for it: it is still worth a run for tanking practice.
            local byLevel = function(a, b) return a.level < b.level end
            table.sort(entry.inLog, byLevel)
            table.sort(entry.available, byLevel)
            out[#out + 1] = entry
        end
    end
    table.sort(out, function(a, b)
        if a.minLevel ~= b.minLevel then return a.minLevel < b.minLevel end
        return a.name < b.name
    end)
    return out
end
