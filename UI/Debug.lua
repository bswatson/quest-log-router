-- Quest Log Router: /qlr debug. Everything behind the current plan, as plain text to copy and paste: where you
-- are, the settings, every stop in order with why each step is there, every quest that was weighed as
-- a suggestion (kept or cut, with its numbers), and every other quest nearby with the reason it wasn't
-- weighed at all.
local _, ns = ...

local Debug = {}
ns.Debug = Debug

local MAX_NEARBY = 80 -- quests listed in "not considered"

local function yd(v) return v and string.format("%.0f", v) or "-" end

local function place(loc)
    if not loc then return "?" end
    local Source = ns.Source
    -- A point without its zone (where the plan starts, for one): look the zone up.
    if not loc.areaId and Source.AreaAt then
        local areaId = Source.AreaAt(loc)
        if areaId then loc = {x = loc.x, y = loc.y, inst = loc.inst, areaId = areaId} end
    end
    local x, y = Source.ToZone(loc)
    local zone = loc.areaId and Source.ZoneName(loc.areaId) or ("inst " .. tostring(loc.inst))
    if x then return string.format("%s (%.1f, %.1f)", tostring(zone), x, y) end
    return string.format("%s [world %.0f, %.0f, %s]", tostring(zone), loc.x or 0, loc.y or 0, tostring(loc.inst))
end

Debug.SETTINGS = {"maxStops", "maxSuggestions", "maxDetour", "maxLevelAbove", "followUpDepth", "followUpRange",
    "stopRadius", "onTheWay", "lowLevelMaxDetour", "lowLevelMaxSeconds", "questLogSize", "questLogSpare", "maxLater",
    "laterPickupRange", "includeDungeons", "includePvP", "allowGroup", "replanDistance", "xpTravelSlack",
    "learnFlightPaths", "flightPathDetour", "targetButton", "guideShown", "trainerStops", "tomtom", "preferNewContent", "preferGear"}
local SETTINGS = Debug.SETTINGS

local function stepText(step)
    local t = step.task
    local bits = {t.kind, tostring(t.name), "[" .. tostring(t.questId) .. "]"}
    if t.text then bits[#bits + 1] = '"' .. t.text .. '"' end
    if t.need and t.need.kind == "item" and t.need.drops and #t.need.drops > 0 and not t.bought then
        -- Each mob with its drop rate, and the ones left out and why: to check Rec.MAIN_DROP_SHARE against.
        local rates = t.need.dropRates or {}
        local function named(m)
            return tostring(m.name) .. (rates[m.id] and string.format(" %.0f%%", rates[m.id]) or "")
        end
        local names = {}
        for i, m in ipairs(t.mainDrops or t.need.drops) do if i <= 4 then names[#names + 1] = named(m) end end
        local _, how, left = ns.Recommender.MainDrops(t.need, t.questId)
        local out = {}
        for i, m in ipairs(left or {}) do if i <= 4 then out[#out + 1] = named(m) end end
        bits[#bits + 1] = "(from " .. table.concat(names, ", ")
            .. (#out > 0 and ("; left out by " .. tostring(how) .. ": " .. table.concat(out, ", ")) or "") .. ")"
    end
    if t.projected then bits[#bits + 1] = "(not in log yet)" end
    if t.pickupOnly then bits[#bits + 1] = "(pickup only)" end
    if t.ready then bits[#bits + 1] = "(complete)" end
    if t.from then bits[#bits + 1] = "(follow-up of " .. tostring(t.from) .. ")" end
    if t.unlockedAt then bits[#bits + 1] = "(once you're level " .. t.unlockedAt .. ")" end
    if t.source then bits[#bits + 1] = "(" .. t.source .. (t.times and (", x" .. t.times) or "") .. ")" end
    if t.shuttle then
        bits[#bits + 1] = string.format("(%s round trips of %.0f yd to %s)", tostring(t.remaining or 1), t.shuttle.yards,
            tostring(t.shuttle.to))
    end
    if t.farmPart then
        bits[#bits + 1] = string.format("(farm along: share %d of %d, about %d of %d%s)", t.farmPart.index,
            t.farmPart.of, t.remaining or 0, t.farmPart.total, t.farmPart.finish and ", finish here" or "")
    end
    if t.candidates then bits[#bits + 1] = "{" .. #t.candidates .. " places}" end
    if t.offRoute then bits[#bits + 1] = "{off route: " .. table.concat(t.offRoute, "; ") .. "}" end
    if t.leadsAway then bits[#bits + 1] = "{leads away}" end
    if t.inside then bits[#bits + 1] = "{picked up inside: " .. table.concat(t.inside, ", ") .. "}" end
    return table.concat(bits, " ")
end

---The whole picture, as text.
-- Where next: what it was worked out from, and for each zone and dungeon how its XP and time add up,
-- quest by quest, so the numbers can be checked by hand.
local function mins(seconds) return string.format("%.1f min", (seconds or 0) / 60) end

function Debug.WhereNext(plan, compact, add)
    local Rec, Source = ns.Recommender, ns.Source
    local z, sum = plan.zones, Rec.zoneSummary
    add("")
    if not (z and sum) then
        add("== Where next: not worked out yet")
        return
    end
    add(string.format("== Where next (%d entries) at level %d, sorted by %s, from %s", #z.zones, sum.level,
        tostring(ns.settings and ns.settings.zoneSort or "xph"), place(plan.player)))
    add(string.format("  Each quest: %d min to do once there%s, kills at %.0f s each%s, walking at %.1f yd/s in the zone; "
        .. "a sea crossing without Shortest Path Forever is %s; dungeon kill XP is a group's share (x%.2f).",
        Rec.QUEST_MINUTES, " (none for a complete one)", sum.perKill or Rec.SECONDS_PER_KILL,
        ns.Pace and ns.Pace.Calibration and ns.Pace.Calibration() and " (your pace)" or "",
        math.max(1, ns.Geo.groundSpeed or 7) / Rec.TravelFactor(), mins(Rec.OTHER_CONTINENT_SECONDS), Rec.GROUP_XP_SHARE))
    add("  Quest log key: " .. tostring(sum.logKey))
    for i, zone in ipairs(z.zones) do
        add(string.format("%d. %s [area %s]%s: %d quests (%d in log), levels %s-%s, %s XP, work %s%s, travel %s, %s XP/h%s",
            i, tostring(zone.name), tostring(zone.areaId), zone.dungeon and " dungeon" or "", zone.count, zone.logCount or 0,
            tostring(zone.minLevel), tostring(zone.maxLevel), yd(zone.xp), mins(zone.seconds),
            zone.runSeconds and (" (run " .. mins(zone.runSeconds) .. ")") or "", mins(zone.travel),
            yd(zone.xpPerHour), zone.endLevel and zone.endLevel > sum.level and (", ends at level " .. zone.endLevel) or ""))
        if not compact then
            for _, d in ipairs(zone.details or {}) do
                local held = d.held == "complete" and " (in log, complete)" or d.held and " (in log)" or ""
                if d.grey then
                    add(string.format("     %s [%s] lvl %s%s: grey at level %d, not counted", tostring(Source.QuestName(d.questId)),
                        d.questId, tostring(d.qLevel), held, d.level))
                else
                    add(string.format("     %s [%s] lvl %s%s at level %d: hand-in %s + kills %s (%d) XP, %s (walk %s)",
                        tostring(Source.QuestName(d.questId)), d.questId, tostring(d.qLevel), held, d.level, yd(d.handIn),
                        yd(d.killXP), d.kills or 0, mins(d.seconds), mins(d.walk)))
                end
            end
        end
    end
    if #(sum.logLeftOut or {}) > 0 then
        add("  In your log, not counted:")
        for _, l in ipairs(sum.logLeftOut) do
            add(string.format("     %s [%s]%s: %s", tostring(Source.QuestName(l.questId)), l.questId,
                l.where and (" in " .. tostring(type(l.where) == "number" and Source.ZoneName(l.where) or l.where)) or "",
                tostring(l.reason)))
        end
    end
end

---`compact`: leave out the long lists (other quests nearby, flight masters), for the debug log.
function Debug.Text(plan, compact)
    local Rec, Source, s = ns.Recommender, ns.Source, ns.settings
    local out = {}
    local function add(line) out[#out + 1] = line end
    add("Quest Log Router debug " .. (date and date("%Y-%m-%d %H:%M:%S") or "") .. ", version " .. tostring(ns.VERSION))
    if not plan then add("No plan yet."); return table.concat(out, "\n") end
    if plan.error then add("Plan error: " .. plan.error) end
    local here = Source.PlayerPosition()
    if here then here.areaId = Source.CurrentAreaId() end
    local apart = ""
    if here and plan.player then
        apart = here.inst == plan.player.inst
            and string.format(" (%.0f yd from you)", ns.Geo.Straight(here, plan.player)) or " (another continent)"
    end
    add(string.format("Level %s. You: %s. Planned from: %s%s.", tostring(plan.level), place(here), place(plan.player), apart))
    local trip = ns.Transit and ns.Transit.Trip()
    if trip then add("On a " .. trip.kind .. " to " .. tostring(trip.name)) end
    local death = plan.death
    if death then
        add(string.format("You're %s. Corpse: %s.", death.state == "ghost" and "a ghost" or "dead (not released)",
            death.corpse and place(death.corpse) or "not known"))
    end
    add(string.format("Ground speed %.1f yd/s. Flight paths known: %d.", ns.Geo.groundSpeed or 0,
        ns.Flights and ns.Flights.Count() or 0))
    local sets = {}
    for _, k in ipairs(SETTINGS) do sets[#sets + 1] = k .. "=" .. tostring(s[k]) end
    add("Settings: " .. table.concat(sets, ", "))
    if plan.dungeonTarget then
        local t = plan.dungeonTarget
        local inRoute = false
        for _, step in ipairs(plan.route or {}) do if step.task.kind == "dungeon" then inRoute = true end end
        add(string.format("Dungeon target: %s [area %s]%s, %d to pick up, %d chain steps (+%d in your log), %d in log, entrance %s%s",
            tostring(t.name), tostring(t.areaId), ns.IsRun(t) and " (your run)" or "",
            #(t.available or {}), #(t.chain or {}), #(t.chainInLog or {}), #(t.inLog or {}),
            #(ns.Source.DungeonEntrances and ns.Source.DungeonEntrances(t.areaId) or {}) > 0 and "known" or "NOT KNOWN",
            inRoute and ", in the route" or ", NOT in the route"))
        local steps = {}
        for _, list in ipairs({t.chainInLog or {}, t.chain or {}}) do
            for _, c in ipairs(list) do
                steps[#steps + 1] = string.format("%s [%s] for %s", tostring(c.name), tostring(c.questId), tostring(c.forQuest))
            end
        end
        if #steps > 0 then add("  On the way to it: " .. table.concat(steps, "; ")) end
    end
    if plan.phases then
        local ph = {}
        for _, p in ipairs(plan.phases) do ph[#ph + 1] = string.format("%s %.0fms", p.name, p.ms or 0) end
        local w = plan.work
        add("Timing: " .. table.concat(ph, ", ") .. (w and string.format(" (total %.0f ms of work over %.1f s, %d slices)",
            w.cpu or 0, w.wall or 0, w.slices or 0) or ""))
    end

    local x = plan.xp
    if x then
        add(string.format("XP: %d from hand-ins + %d from kills (+%d rested) = %d in about %s, %d an hour; ends at level %s.",
            x.questXP or 0, x.mobXP or 0, x.restedBonus or 0, x.totalXP or 0,
            string.format("%.0f min", (x.seconds or 0) / 60), x.xpPerHour or 0, tostring(x.endLevel)))
    end
    add("")
    add("== Route (" .. #(plan.stops or {}) .. " stops; Shortest Path Forever times the first " .. tostring(s.maxStops) .. ")")
    for i, stop in ipairs(plan.stops or {}) do
        local flight = stop.crossing and string.format(" across the sea by boat or zeppelin (about %d min)",
                (stop.travelSeconds or ns.Recommender.OTHER_CONTINENT_SECONDS) / 60)
            or stop.flight and string.format(" by flight %s -> %s", tostring(stop.flight.from.name),
            tostring(stop.flight.to.name))
            or stop.danger and string.format(" (straight way through %s, mobs around level %d)",
                tostring(ns.Source.ZoneName(stop.danger.areaId)), stop.danger.level) or ""
        add(string.format("%d. %s, %s%s%s", i, place(stop.loc),
            stop.crossing and "on another continent" or (yd(stop.travel) .. " yd from the last stop"), flight,
            stop.eta and string.format(", %.0f s by Shortest Path Forever", stop.eta) or ""))
        for _, step in ipairs(stop.steps) do add("     " .. stepText(step)) end
        for _, u in ipairs(plan.xp and plan.xp.levelUps or {}) do
            if u.stop == i then add("     >> level " .. u.level .. " here") end
        end
    end

    if plan.elsewhere and #plan.elsewhere > 0 then
        add("")
        add("== Then another continent (" .. #plan.elsewhere .. " stops)")
        for _, stop in ipairs(plan.elsewhere) do
            add(string.format("  %s, %s yd from the last stop", place(stop.loc), yd(stop.travel)))
            for _, step in ipairs(stop.steps) do add("     " .. stepText(step)) end
        end
    end

    local info = plan.info or {}
    local function list(title, items, fmt)
        if not items or #items == 0 then return end
        add("")
        add("== " .. title)
        for _, item in ipairs(items) do add("  " .. fmt(item)) end
    end
    list("Not now (in your log, not routed)", info.notNow, function(n)
        return string.format("%s [%s] %s: %s", tostring(n.quest.name), tostring(n.quest.questId), tostring(n.status),
            table.concat(n.reasons or {}, "; "))
    end)
    list("Skipped by you", ns.Recommender.SkippedList(), function(sk)
        return string.format("%s [%s] %s", tostring(sk.name), tostring(sk.questId),
            sk.state == "dungeon" and "dungeon, never run" or sk.state == "excluded" and "never shown" or "for now")
    end)
    list("Abandon suggestions", info.abandon, function(q)
        return string.format("%s [%s] level %s", tostring(q.name), tostring(q.questId), tostring(q.level))
    end)
    list("No hand-in known", info.noFinisher, function(q)
        return string.format("%s [%s]", tostring(q.name), tostring(q.questId))
    end)

    -- Every quest weighed as a suggestion, kept or not, with the numbers it was ranked by.
    local weighed = Rec.lastSuggestions or {}
    local seen = {}
    add("")
    add(string.format("Quest log: %d of %s quests (room for %s more).", #(plan.log or {}), tostring(plan.questLogMax or "unknown"),
        plan.questLogMax and tostring(plan.questLogRoom) or "any number"))
    add(string.format("At its fullest along this route your log holds %d (the most Quest Log Router plans for is %s).",
        Rec.LogPeak(plan), plan.questLogMax and tostring(plan.questLogMax - (s.questLogSpare or 2)) or "unknown"))
    add("== Suggestions weighed (" .. #weighed .. "), best first. detour = extra yd: giver + objectives + hand-in")
    for _, x in ipairs(weighed) do
        seen[x.questId] = true
        local why = x.unknownGiver and "CUT (giver's place unknown)"
            or x.logFull and "CUT (log too full along the route)"
            or x.cut and ((plan.questLogRoom or 1) <= 0 and "CUT (log full)" or "CUT (slots)") or "KEPT"
        local tags = {}
        if x.onTheWay then tags[#tags + 1] = "on the way" end
        if x.secondRound then tags[#tags + 1] = "second pass" end
        if x.later then tags[#tags + 1] = "for later, at " .. tostring(x.readyAt) end
        if x.attunement then tags[#tags + 1] = "attunement: " .. tostring(x.attunement) end
        if x.dungeon then tags[#tags + 1] = "dungeon: " .. tostring(x.dungeon) end
        if x.isNew then tags[#tags + 1] = "new content" end
        if x.gear then tags[#tags + 1] = string.format("gear +%.0f%%", (x.gear.value or 0) * 100) end
        add(string.format("  %s %s [%d] lvl %s, %s XP, score %.0f, detour %s (giver %s from %s, objectives %s from %s, hand-in %s)%s",
            why, tostring(x.name), x.questId, tostring(x.level), tostring(x.xp), x.score or 0, yd(x.detour),
            yd(x.startDistance), x.startAnchor and x.startAnchor.label or "?", yd(x.objectiveDistance),
            x.objAnchor and x.objAnchor.label or "giver", yd(x.finishDistance),
            #tags > 0 and (" [" .. table.concat(tags, ", ") .. "]") or ""))
    end

    -- Every other quest given out in the zones the route visits, with why it wasn't weighed.
    if not compact then
    local zones = {}
    local current = Source.CurrentAreaId()
    if current then zones[current] = true end
    for _, stop in ipairs(plan.stops or {}) do
        if stop.loc.areaId then zones[stop.loc.areaId] = true end
    end
    local inLog = {}
    for _, q in ipairs(plan.log or {}) do inLog[q.questId] = true end
    local level = plan.level or 1
    local rows = {}
    for area in pairs(zones) do
        for _, questId in ipairs(Rec.zoneIndex and Rec.zoneIndex[area] or {}) do
            if not seen[questId] and not inLog[questId] and not Source.IsCompleted(questId) then
                local qLevel, req = Source.QuestLevels(questId)
                -- Quests far outside your range aren't worth listing.
                if req <= level + 2 and qLevel >= level - 8 then
                    seen[questId] = true
                    local lines = Rec.Explain(questId, plan, s)
                    rows[#rows + 1] = {qLevel = qLevel, text = string.format("  %s [%d] lvl %d (from %d) in %s: %s",
                        tostring(Source.QuestName(questId)), questId, qLevel, req, tostring(Source.ZoneName(area)),
                        (lines[#lines] or ""):gsub("^Not suggested: ", ""))}
                end
            end
        end
    end
    table.sort(rows, function(a, b) return a.qLevel > b.qLevel end)
    add("")
    add(string.format("== Other quests near your route, not weighed (%d)", #rows))
    for i = 1, math.min(#rows, MAX_NEARBY) do add(rows[i].text) end
    if #rows > MAX_NEARBY then add(string.format("  ...and %d more", #rows - MAX_NEARBY)) end
    end

    -- Flight masters on this continent: known or not, and what learning each would cost.
    if not compact and Source.FlightMasters and plan.route then
        add("")
        add(string.format("== Flight masters on this continent (learn on the way: %s, up to %s yd extra)",
            s.learnFlightPaths and "on" or "off", tostring(s.flightPathDetour)))
        for _, fm in ipairs(Source.FlightMasters()) do
            if plan.player and fm.loc.inst == plan.player.inst then
                local known = ns.Flights.Knows(fm.loc)
                local _, cost = Rec.InsertionCost(plan.player, plan.route, fm.loc)
                local loc = {x = fm.loc.x, y = fm.loc.y, inst = fm.loc.inst, areaId = fm.loc.areaId}
                local node, d, how = ns.Flights.NodeFor(fm.loc)
                add(string.format("  %s at %s: %s, %s yd extra (node: %s, %s yd%s)", fm.name, place(loc),
                    known == true and "known" or known == false and "not known" or "can't tell",
                    yd(cost), node and tostring(node.name) or "none", d and yd(d) or "?", how and (", by " .. how) or ""))
            end
        end
    end

    Debug.WhereNext(plan, compact, add)

    add("")
    add("== Quest log (" .. #(plan.log or {}) .. ")")
    for _, q in ipairs(plan.log or {}) do
        add(string.format("  %s [%s] lvl %s%s", tostring(q.name), tostring(q.questId), tostring(q.level),
            q.complete == 1 and " (complete)" or (q.complete == -1 and " (failed)" or "")))
    end
    return table.concat(out, "\n")
end

---------------------------------------------------------------------------------------------------
-- The debug log (/qlr log on): what Quest Log Router planned and what then happened, over real play
---------------------------------------------------------------------------------------------------
-- Kept in its own saved file, apart from your settings: the small QuestLogRouter_Log addon that comes with
-- Quest Log Router holds it (QuestLogRouterLog), and is only loaded while the log is on or a snapshot is
-- taken. Your settings file stays small, so the game reads and writes it quickly at login, /reload and
-- logout, and a long log costs nothing while it's off. It's read afterwards to compare plans with what
-- actually happened: snapshots of the whole plan every few minutes and at each level, plus a line for
-- every event that matters (quests taken and handed in with their XP, levels, zones, kills, and each new
-- first stop of the plan).

Debug.MAX_SNAPSHOTS = 60
Debug.MAX_EVENTS = 1500
Debug.SNAPSHOT_EVERY = 10 * 60 -- seconds
Debug.LOG_ADDON = "QuestLogRouter_Log"

local triedLoad, memoryLog
-- The log's own addon, loaded once on first use. false when it isn't installed or won't load.
local function loadLogAddon()
    if type(QuestLogRouterLog) == "table" then return true end
    if triedLoad then return false end
    triedLoad = true
    local load = (type(C_AddOns) == "table" and C_AddOns.LoadAddOn) or _G.LoadAddOn
    if not load then return false end
    local ok, loaded = pcall(load, Debug.LOG_ADDON)
    if not ok or not loaded then return false end
    if type(QuestLogRouterLog) ~= "table" then QuestLogRouterLog = {} end
    return true
end

---Where the log lives: QuestLogRouterLog when its addon loads (saved on its own), otherwise a table
---kept for this session only. An older log in your settings (QuestLogRouterDB.debugRecord) moves over.
---@return table store, boolean saved
function Debug.Store()
    local saved = loadLogAddon()
    local store
    if saved then
        store = QuestLogRouterLog
    else
        memoryLog = memoryLog or {}
        store = memoryLog
    end
    local old = type(QuestLogRouterDB) == "table" and QuestLogRouterDB.debugRecord
    if saved and type(old) == "table" then
        if not store.record then store.record = old end
        QuestLogRouterDB.debugRecord = nil
    end
    return store, saved
end

---At login: a log left in your settings by an older version moves to its own file now, log on or off.
function Debug.MoveOldLog()
    if type(QuestLogRouterDB) == "table" and QuestLogRouterDB.debugRecord then Debug.Store() end
end

---The log itself ({snapshots, events, ...}), or nil when there's none yet and `create` isn't set.
function Debug.Record(create)
    local store = (type(QuestLogRouterLog) == "table" and QuestLogRouterLog) or memoryLog
    if not store and not create then
        local old = type(QuestLogRouterDB) == "table" and QuestLogRouterDB.debugRecord
        return type(old) == "table" and old or nil
    end
    if not store or create then store = Debug.Store() end
    if create and not store.record then store.record = {snapshots = {}, events = {}} end
    return store.record
end

local function log(always)
    if not always and not (ns.settings and ns.settings.debugLog) then return nil end
    local l = Debug.Record(true)
    -- A new version starts a line in the log, so what follows can be matched to the code behind it.
    if l.version ~= ns.VERSION then
        l.version = ns.VERSION
        l.events[#l.events + 1] = (date and date("%Y-%m-%d %H:%M:%S") or "") .. " | version " .. tostring(ns.VERSION)
    end
    return l
end

local function stamp()
    return date and date("%Y-%m-%d %H:%M:%S") or tostring(GetTime and GetTime() or 0)
end

local function trim(list, max)
    while #list > max do table.remove(list, 1) end
end

---One line in the log: what happened, with your level and XP at that moment.
function Debug.LogEvent(kind, detail)
    local l = log()
    if not l then return end
    local xp, xpMax = UnitXP and UnitXP("player") or 0, UnitXPMax and UnitXPMax("player") or 0
    local here = ns.Source.PlayerPosition and ns.Source.PlayerPosition()
    local zone = ns.Source.CurrentAreaId and ns.Source.ZoneName(ns.Source.CurrentAreaId()) or "?"
    -- Kills are counted, not listed one by one: each line says how many came since the last line.
    local kills = l.kills or 0
    l.kills = 0
    l.events[#l.events + 1] = string.format("%s L%d %d/%d %s%s | %s %s%s", stamp(), UnitLevel and UnitLevel("player") or 0,
        xp, xpMax, tostring(zone), here and string.format(" [%.0f,%.0f]", here.x, here.y) or "", kind, detail or "",
        kills > 0 and string.format(" (%d kill%s since the last line)", kills, kills == 1 and "" or "s") or "")
    trim(l.events, Debug.MAX_EVENTS)
end

---A copy of the whole plan as /qlr debug shows it (the short version).
---`full`: the whole /qlr debug text, with the long lists (a snapshot you asked for).
---`always`: saved even with the log off.
function Debug.Snapshot(reason, full, always)
    local l = log(always)
    local plan = ns.state.plan
    if not l or not plan then return false end
    l.snapshots[#l.snapshots + 1] = {at = stamp(), version = ns.VERSION, reason = reason, text = Debug.Text(plan, not full)}
    trim(l.snapshots, Debug.MAX_SNAPSHOTS)
    l.lastSnapshot = GetTime and GetTime() or 0
    return true
end

---After each plan: note when the plan's first stop changes (what it told you to do next), and take a
---snapshot when one is due.
local lastFirst
function Debug.OnPlan(plan)
    local l = log()
    if not l or not plan or plan.error then return end
    local stop = plan.stops and plan.stops[1]
    local step = stop and stop.steps[1]
    local first = step and (tostring(step.task.kind) .. " " .. tostring(step.task.name)) or "nothing"
    if first ~= lastFirst then
        lastFirst = first
        local x = plan.xp
        Debug.LogEvent("next", string.format("%s (%d stops, %s XP/h planned, next level in %s min)", first,
            #(plan.stops or {}), x and math.floor(x.xpPerHour or 0) or "?",
            plan.nextLevelIn and math.floor(plan.nextLevelIn / 60) or "?"))
    end
    local now = GetTime and GetTime() or 0
    if not l.lastSnapshot or now - l.lastSnapshot >= Debug.SNAPSHOT_EVERY then Debug.Snapshot("every 10 min") end
end

---A kill that gave XP: counted into the next line.
function Debug.CountKill()
    local l = log()
    if l then l.kills = (l.kills or 0) + 1 end
end

function Debug.ClearLog()
    if type(QuestLogRouterDB) == "table" then QuestLogRouterDB.debugRecord = nil end
    if type(QuestLogRouterLog) == "table" then QuestLogRouterLog.record = nil end
    if memoryLog then memoryLog.record = nil end
end

---"12 snapshots, 340 events", and where it's kept.
function Debug.LogSummary()
    local l = Debug.Record()
    if not l then return "empty" end
    local where = type(QuestLogRouterLog) == "table" and "saved in its own file"
        or "this session only: enable the Quest Log Router (debug log) addon to keep it"
    return string.format("%d snapshots, %d events, %s", #l.snapshots, #l.events, where)
end

function Debug.Show()
    ns.ShowCopyWindow("Quest Log Router debug", Debug.Text(ns.state.plan))
end
