-- Quest Log Router: learns how fast you actually kill and how much XP your kills really give, so the plan's time
-- and XP estimates match how you play (see Rec.EstimateXP).
--
-- Each fight is one sample: how many kills gave XP (one XP message per kill), how much XP the fight gave
-- (your XP bar before and after, less rested bonus), and how long it took: the fight itself plus the
-- walk to it from the last one (capped, so a break or a trip across the zone doesn't count). Nothing is
-- read during the fight itself, because WoW Forever hides values from addons in combat; the XP bar is
-- read just before and just after.
local _, ns = ...

local Pace = {}
ns.Pace = Pace

local MAX_SAMPLES = 40
local MIN_SAMPLES = 5       -- fights needed before the estimates switch to your numbers
local MAX_LEAD_IN = 45      -- seconds of walking to a fight that count toward it

local fight            -- the fight under way: {start, xp, xpMax, level, rested, kills}
local lastFightEnd
local leg              -- the walk since the last quest you took or handed in (see Pace.OnQuestEvent)
local TICK_MAX = 120   -- a gap longer than this between ticks (a long break in updates) counts as not playing

local function samples()
    QuestLogRouterDB.pace = QuestLogRouterDB.pace or {}
    return QuestLogRouterDB.pace
end

local function now() return GetTime and GetTime() or 0 end

local function snapshot()
    return UnitXP("player"), UnitXPMax("player"), UnitLevel("player"), (GetXPExhaustion and GetXPExhaustion()) or 0
end

function Pace.OnFightStart()
    local xp, xpMax, level, rested = snapshot()
    fight = {start = now(), xp = xp, xpMax = xpMax, level = level, rested = rested, kills = 0}
end

function Pace.OnXPGain()
    if fight then fight.kills = fight.kills + 1 end
end

---Called a moment after combat ends, once the last kill's XP has landed.
function Pace.OnFightEnd()
    local f = fight
    fight = nil
    if not f then return end
    local t = now()
    local xp, _, level, rested = snapshot()
    local gained = (level > f.level) and (f.xpMax - f.xp + xp) or (xp - f.xp)
    local restedUsed = math.max(0, (f.rested or 0) - rested)
    local base = gained - math.min(restedUsed, gained / 2) -- rested at most doubles kill XP
    local leadIn = lastFightEnd and math.min(MAX_LEAD_IN, math.max(0, f.start - lastFightEnd)) or MAX_LEAD_IN / 2
    lastFightEnd = t
    -- Fighting is not travelling: taken out of the walk between two quests.
    if leg then leg.combat = leg.combat + math.min(TICK_MAX, math.max(0, t - f.start)) end
    if f.kills == 0 or gained <= 0 then return end -- a fight with no kill (fled, or a grey mob)
    local list = samples()
    list[#list + 1] = {kills = f.kills, base = base, level = f.level, seconds = (t - f.start) + leadIn}
    while #list > MAX_SAMPLES do table.remove(list, 1) end
end

---Your numbers, once there are enough fights: {secondsPerKill, xpPerKill, mobXPPerHour, fights}.
function Pace.Calibration()
    local list = samples()
    if #list < MIN_SAMPLES then return nil, #list end
    local kills, seconds, base = 0, 0, 0
    for _, s in ipairs(list) do
        kills = kills + s.kills
        seconds = seconds + s.seconds
        base = base + s.base
    end
    return {secondsPerKill = seconds / kills, xpPerKill = base / kills, mobXPPerHour = base / seconds * 3600,
        fights = #list}, #list
end

function Pace.Reset()
    QuestLogRouterDB.pace = {}
end

---------------------------------------------------------------------------------------------------
-- How fast you really get around. The plan measures travel in straight lines at running (or riding)
-- speed, but real play is slower: paths around hills and water, looking for the next spawn, looting,
-- eating, the odd mob in the way. Measured on your own play (Dec 2026, levels 38-45) the straight-line
-- time was about 1.7 times too short. So each walk from one quest you take or hand in to the next is
-- one sample: the straight line between the two, and the time it took less fights and talking.
---------------------------------------------------------------------------------------------------

local MAX_LEGS = 40
local MIN_LEGS = 8          -- walks needed before the estimates switch to your numbers
local MIN_LEG_YARDS = 100   -- shorter walks are mostly talking, not travel
local MAX_LEG_SECONDS = 20 * 60 -- longer than this between two quests: something else was going on
local MAX_GROUND_SPEED = 25 -- yards a second between two ticks: faster is a flight, boat, hearth or portal
local TALK_SECONDS = 15     -- the hand-in or pickup that ends the walk (Rec.SECONDS_PER_TALK)
local MIN_FACTOR, MAX_FACTOR = 1, 4

local function legs()
    QuestLogRouterDB.travel = QuestLogRouterDB.travel or {}
    return QuestLogRouterDB.travel
end

local function straight(a, b)
    if not (a and b) or a.inst ~= b.inst then return nil end
    return ns.Geo.Straight(a, b)
end

---You took or handed in a quest at `here` (a point): the walk since the last one is a sample, and a
---new one starts. `groundSpeed`: the speed the plan assumes (yd/s), which the sample is measured against.
function Pace.OnQuestEvent(here, groundSpeed)
    local l = leg
    leg = here and {from = here, active = 0, combat = 0} or nil
    if not (l and here) or l.broken then return end
    local yards = straight(l.from, here)
    if not yards or yards < MIN_LEG_YARDS or l.active > MAX_LEG_SECONDS then return end
    local list = legs()
    list[#list + 1] = {yards = yards, seconds = math.max(0, l.active - l.combat - TALK_SECONDS),
        speed = groundSpeed or ns.Geo.groundSpeed}
    while #list > MAX_LEGS do table.remove(list, 1) end
end

---How much longer travel really takes than a straight run, once there are enough walks:
---{travelFactor, walks}. Second value: walks seen so far.
function Pace.TravelCalibration()
    local list = legs()
    if #list < MIN_LEGS then return nil, #list end
    local actual, straightRun = 0, 0
    for _, s in ipairs(list) do
        actual = actual + s.seconds
        straightRun = straightRun + s.yards / (s.speed or 7)
    end
    if straightRun <= 0 then return nil, #list end
    local factor = math.max(MIN_FACTOR, math.min(MAX_FACTOR, actual / straightRun))
    return {travelFactor = factor, walks = #list}, #list
end

function Pace.ResetTravel()
    QuestLogRouterDB.travel = {}
    leg = nil
end

---------------------------------------------------------------------------------------------------
-- Your actual XP rate: everything you earned (quests, kills, exploring) over the last few hours of
-- play, not counting time you were away or standing still. The plan's own estimate only knows the XP
-- written in its quests and objectives; QuestLogRouter.lua blends the two.
---------------------------------------------------------------------------------------------------

local WINDOW = 3 * 3600  -- seconds of play to average over: an hour swung with every batch of hand-ins
local MIN_PLAYED = 1800  -- need this much play before trusting the rate
local STILL_MAX = 120    -- standing in one place this long with no XP stops counting as play
local STILL_YARDS = 3

local ticks = {}         -- {t, xp, active seconds}
local last
local stillFor = 0

local function isAway()
    if not UnitIsAFK then return false end
    local away = UnitIsAFK("player")
    -- In combat (and sometimes after) WoW Forever hides the value from addons: count it as not away.
    if issecretvalue and issecretvalue(away) then return false end
    return away and true or false
end

---Call every few seconds out of combat. Records XP earned and time played since the last call.
---`here`: where you are (a point, or nil); `riding`: on a flight, boat or zeppelin.
function Pace.Tick(here, riding)
    local t = now()
    local xp, xpMax, level = UnitXP("player"), UnitXPMax("player"), UnitLevel("player")
    if last then
        local gained = (level > last.level) and (last.xpMax - last.xp + xp) or (xp - last.xp)
        local dt = t - last.t
        local moved = straight(last.here, here)
        if gained <= 0 and moved and moved < STILL_YARDS then stillFor = stillFor + dt else stillFor = 0 end
        local active = (dt > 0 and dt <= TICK_MAX and stillFor <= STILL_MAX and not isAway()) and dt or 0
        if gained > 0 or active > 0 then ticks[#ticks + 1] = {t = t, xp = math.max(0, gained), active = active} end
        -- The walk between two quests: only time on your own feet (or mount) counts.
        if leg then
            if riding or (here and last.here and not moved) or (moved and dt > 0 and moved / dt > MAX_GROUND_SPEED) then
                leg.broken = true
            end
            leg.active = leg.active + active
        end
    end
    last = {t = t, xp = xp, xpMax = xpMax, level = level, here = here}
    while ticks[1] and ticks[1].t < t - WINDOW do table.remove(ticks, 1) end
end

---XP per hour over your recent play, or nil until there's enough of it. Second value: minutes played.
function Pace.RecentRate()
    local xp, active = 0, 0
    for _, k in ipairs(ticks) do
        xp = xp + k.xp
        active = active + k.active
    end
    if active < MIN_PLAYED then return nil, active / 60 end
    return xp / active * 3600, active / 60
end

---The XP rate to show: your recent rate blended with the plan's, the recent one counting for more the
---more play it covers but never more than half (a run of hand-ins makes it jump).
---@return number xpPerHour, string source ("recent" or "plan")
function Pace.BlendedRate(planRate)
    local recent, minutes = Pace.RecentRate()
    if not recent then return planRate, "plan" end
    if not planRate or planRate <= 0 then return recent, "recent" end
    local w = 0.5 * math.min(1, minutes / (WINDOW / 60))
    return w * recent + (1 - w) * planRate, "recent"
end
