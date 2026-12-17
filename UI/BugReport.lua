-- Quest Log Router: /qlr bug and the "Report a bug" button. Addons can't send anything over the internet, so a
-- report is text the player copies and pastes into the GitHub issue form (the link is shown beside it).
-- Nothing beyond the version and what the player wrote goes in unless they tick a box for it, and
-- everything that goes in is on screen before they copy it. Their character's name and realm only go in
-- when they tick that box too.
local _, ns = ...

local BugReport = {}
ns.BugReport = BugReport

BugReport.URL = "https://github.com/bswatson/quest-log-router/issues/new?template=bug_report.yml"
BugReport.MAX_DESCRIPTION = 2000
BugReport.MAX_ERRORS = 5       -- most recent errors in a report
BugReport.MAX_ROUTE = 30000    -- characters of the route before it's cut (GitHub takes 65536 in all)

-- What goes in, as last ticked (remembered per character). Diagnostics are off until the player ticks them.
local DEFAULTS = {diagnostics = false, errors = true, route = true, character = false}

function BugReport.Prefs()
    local s = ns.settings or {}
    s.bugReport = type(s.bugReport) == "table" and s.bugReport or {}
    for k, v in pairs(DEFAULTS) do
        if s.bugReport[k] == nil then s.bugReport[k] = v end
    end
    return s.bugReport
end

---------------------------------------------------------------------------------------------------
-- The report text
---------------------------------------------------------------------------------------------------

-- C_AddOns on current clients, the old globals on older ones.
local function addonCall(name, ...)
    local fn = (type(C_AddOns) == "table" and C_AddOns[name]) or _G[name]
    if type(fn) ~= "function" then return nil end
    local ok, a, b, c = pcall(fn, ...)
    if ok then return a, b, c end
end

local function meta(addon, field) return addonCall("GetAddOnMetadata", addon, field) end
local function loaded(addon) return addonCall("IsAddOnLoaded", addon) and true or false end

local function call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a, b, c, d = pcall(fn, ...)
    if ok then return a, b, c, d end
end

---Every addon loaded right now, with its version where it says one: "Questie 7.1.2, TomTom, ...".
function BugReport.LoadedAddons()
    local n = addonCall("GetNumAddOns") or 0
    local names = {}
    for i = 1, n do
        local name = addonCall("GetAddOnInfo", i)
        if name and loaded(name) and name ~= "QuestLogRouter" then
            local v = meta(name, "Version")
            names[#names + 1] = name .. (v and v ~= "" and (" " .. v) or "")
        end
    end
    table.sort(names, function(a, b) return a:lower() < b:lower() end)
    return names
end

local function settingsList()
    local s, parts = ns.settings or {}, {}
    for _, k in ipairs(ns.Debug and ns.Debug.SETTINGS or {}) do parts[#parts + 1] = k .. "=" .. tostring(s[k]) end
    return parts
end

-- "a, b, c, ..." broken into lines of about `width` characters, for a list that would otherwise be one
-- very long line.
local function wrap(items, width)
    local lines, line = {}, ""
    for _, item in ipairs(items) do
        local piece = line == "" and item or (line .. ", " .. item)
        if line ~= "" and #piece > width then
            lines[#lines + 1] = line .. ","
            line = item
        else
            line = piece
        end
    end
    if line ~= "" then lines[#lines + 1] = line end
    return table.concat(lines, "\n")
end

---The short facts about the game, the character and Quest Log Router, one a line.
function BugReport.Environment(opts)
    opts = opts or {}
    local out = {}
    local function add(line) out[#out + 1] = line end
    add("Quest Log Router " .. tostring(ns.VERSION))
    local version, build, buildDate, toc = call(GetBuildInfo)
    add(string.format("Game: %s (build %s, %s, interface %s), locale %s", tostring(version), tostring(build),
        tostring(buildDate), tostring(toc), tostring(call(GetLocale))))
    local _, class = call(UnitClass, "player")
    local _, race = call(UnitRace, "player")
    add(string.format("Character: level %s %s %s, %s", tostring(call(UnitLevel, "player")), tostring(race),
        tostring(class), tostring(call(UnitFactionGroup, "player"))))
    if opts.character then
        local name, realm = call(UnitName, "player")
        realm = (realm and realm ~= "") and realm or call(GetRealmName)
        add(string.format("Name: %s-%s", tostring(name), tostring(realm)))
    end
    local Source = ns.Source
    local area = Source and Source.CurrentAreaId and call(Source.CurrentAreaId)
    local zone = area and Source.ZoneName and call(Source.ZoneName, area) or call(GetRealZoneText)
    local sub = call(GetSubZoneText)
    local here = Source and Source.PlayerPosition and call(Source.PlayerPosition)
    local x, y
    if here and Source.ToZone then here.areaId = area; x, y = call(Source.ToZone, here) end
    add(string.format("Zone: %s%s [area %s]%s", tostring(zone), (sub and sub ~= "") and (" - " .. sub) or "",
        tostring(area), x and string.format(" at %.1f, %.1f", x, y) or ""))
    add(string.format("Questie: %s", loaded("Questie") and tostring(meta("Questie", "Version") or "loaded") or "NOT LOADED"))
    if ns.Providers and ns.Providers.Status then
        local parts = {}
        for _, p in ipairs(call(ns.Providers.Status) or {}) do parts[#parts + 1] = p[1] .. (p[2] and " yes" or " no") end
        local realTomTom = ns.Providers.TomTom and call(ns.Providers.TomTom)
        parts[#parts + 1] = "TomTom " .. (realTomTom and "yes" or (type(TomTom) == "table" and "no (stand-in)" or "no"))
        add("Used by Quest Log Router: " .. table.concat(parts, ", "))
    end
    add("Settings: " .. wrap(settingsList(), 100):gsub("\n", "\n  "))
    local st = ns.stats and ns.stats.lastRefresh
    if st then add(string.format("Last re-plan: %.0f ms of work over %d frame(s)", st.cpu or 0, st.slices or 0)) end
    return table.concat(out, "\n")
end

---The most recent errors, newest first, or nil when none are logged.
function BugReport.Errors()
    -- Newest by when each last happened: a repeat keeps its place in the log, so the log's order
    -- alone could leave out the error happening right now.
    local list = {}
    for _, e in ipairs(type(QuestLogRouterDB) == "table" and QuestLogRouterDB.errors or {}) do list[#list + 1] = e end
    if #list == 0 then return nil end
    table.sort(list, function(a, b) return tostring(a.last or "") > tostring(b.last or "") end)
    local out = {}
    out[#out + 1] = string.format("The %d most recent of %d:", math.min(#list, BugReport.MAX_ERRORS), #list)
    for i = 1, math.min(#list, BugReport.MAX_ERRORS) do
        local e = list[i]
        -- An error from another version may already be fixed: say so, so it isn't chased.
        local v = e.version and tostring(e.version) or "unknown"
        local older = e.version ~= ns.VERSION and " - AN OLDER VERSION" or ""
        out[#out + 1] = ""
        out[#out + 1] = string.format("[%s] x%d in %s (first %s, version %s%s)", tostring(e.last), e.count or 1,
            tostring(e.where), tostring(e.first), v, older)
        out[#out + 1] = tostring(e.message)
        if e.stack and e.stack ~= "" then out[#out + 1] = (tostring(e.stack):gsub("%s+$", "")) end
    end
    return table.concat(out, "\n")
end

---The plan as /qlr debug shows it (compact), without the lines the environment already has.
function BugReport.Route()
    local plan = ns.state and ns.state.plan
    if not plan then return "No plan yet." end
    if not (ns.Debug and ns.Debug.Text) then return "Route: not available." end
    local ok, text = pcall(ns.Debug.Text, plan, true)
    if not ok then return "Route: building it failed: " .. tostring(text) end
    text = tostring(text):gsub("\nSettings: [^\n]*", "")
    if #text > BugReport.MAX_ROUTE then
        -- Cut at a line end, so no quest or zone name is split mid-character.
        local cut = text:sub(1, BugReport.MAX_ROUTE)
        text = (cut:match("^(.*)\n") or cut) .. "\n...(cut; /qlr debug has the rest)"
    end
    return text
end

-- A block of text that GitHub shows as is. Three backticks inside would end it early.
local function code(text)
    return "```\n" .. tostring(text):gsub("```", "'''") .. "\n```"
end

-- The same, folded away under `summary` until clicked.
local function folded(summary, text)
    return "<details><summary>" .. summary .. "</summary>\n\n" .. code(text) .. "\n</details>"
end

---The whole report, ready to paste into the issue form. `description` is what the player wrote; `opts`
---says what else goes in (see BugReport.Prefs): nothing but the version unless `opts.diagnostics`.
---The short facts show up front; the long parts (other addons, the route) fold away.
function BugReport.Text(description, opts)
    opts = opts or {}
    description = tostring(description or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local out = {}
    local function add(s) out[#out + 1] = s end
    add("### What happened")
    add(description ~= "" and description or "(no description)")
    add("")
    if not opts.diagnostics then
        add("Quest Log Router " .. tostring(ns.VERSION) .. " (no diagnostics included)")
        return table.concat(out, "\n")
    end
    add("### Environment")
    add(code(BugReport.Environment(opts)))
    local addons = BugReport.LoadedAddons()
    if #addons > 0 then
        add("")
        add(folded(string.format("Other addons loaded (%d)", #addons), wrap(addons, 100)))
    end
    if opts.errors then
        add("")
        add("### Errors")
        local errors = BugReport.Errors()
        add(errors and code(errors) or "None logged.")
    end
    if opts.route then
        add("")
        add("### Route")
        add(folded("The plan when this was reported (/qlr debug)", BugReport.Route()))
    end
    return table.concat(out, "\n")
end

---------------------------------------------------------------------------------------------------
-- The window
---------------------------------------------------------------------------------------------------

local Theme
local win

local function text(parent, kind, label)
    local fs = parent:CreateFontString(nil, "OVERLAY")
    fs:SetFontObject(Theme.Font(kind))
    if fs.SetJustifyH then fs:SetJustifyH("LEFT") end
    fs:SetText(label)
    return fs
end

-- A box of text with a scroll bar; clicking anywhere in it puts the cursor in it.
local function textBox(parent, height)
    local holder = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    Theme.Panel(holder, Theme.C.panel, Theme.C.border)
    holder:SetHeight(height)
    local scroll = CreateFrame("ScrollFrame", nil, holder, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", 6, -6)
    scroll:SetPoint("BOTTOMRIGHT", -26, 6)
    local edit = CreateFrame("EditBox", nil, scroll)
    edit:SetMultiLine(true)
    edit:SetAutoFocus(false)
    edit:SetFontObject("ChatFontNormal")
    edit:SetWidth(480)
    edit:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    scroll:SetScrollChild(edit)
    -- Clicking anywhere in the box puts the cursor in it, not only on the lines that have text.
    holder:EnableMouse(true)
    holder:SetScript("OnMouseDown", function() edit:SetFocus() end)
    holder.edit = edit
    return holder
end

local function check(parent, label, key, indent)
    local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    cb:SetSize(24, 24)
    local fs = (type(cb.Text) == "table" and cb.Text) or (type(cb.text) == "table" and cb.text)
        or parent:CreateFontString(nil, "ARTWORK")
    fs:ClearAllPoints()
    fs:SetPoint("LEFT", cb, "RIGHT", 2, 1)
    fs:SetFontObject(Theme.Font("body"))
    fs:SetText(label)
    cb.label, cb.key, cb.indent = fs, key, indent or 0
    cb:SetScript("OnClick", ns.Safe("bug report", function(self)
        BugReport.Prefs()[self.key] = self:GetChecked() and true or false
        BugReport.Refresh()
    end))
    return cb
end

local function build()
    Theme = ns.Theme
    local f = CreateFrame("Frame", "QuestLogRouterBugReport", UIParent, "BackdropTemplate")
    Theme.Panel(f, Theme.C.bg, Theme.C.border)
    f:SetSize(560, 500)
    f:SetPoint("CENTER")
    f:SetFrameStrata("DIALOG")
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    if UISpecialFrames then table.insert(UISpecialFrames, "QuestLogRouterBugReport") end

    f.title = text(f, "title", "Report a Quest Log Router bug")
    f.title:SetPoint("TOPLEFT", 16, -12)
    local close = Theme.Button(f, "Close", "plain", function() f:Hide() end)
    close:SetPoint("TOPRIGHT", -8, -8)

    -- Page 1: what happened, and what to include.
    local form = CreateFrame("Frame", nil, f)
    form:SetPoint("TOPLEFT", 16, -40)
    form:SetPoint("BOTTOMRIGHT", -16, 14)
    f.form = form
    local ask = text(form, "body", "What went wrong, and what did you expect instead?")
    ask:SetPoint("TOPLEFT", 0, 0)
    f.description = textBox(form, 140)
    f.description:SetPoint("TOPLEFT", ask, "BOTTOMLEFT", 0, -6)
    f.description:SetPoint("RIGHT", form, "RIGHT", 0, 0)
    f.description.edit:SetMaxLetters(BugReport.MAX_DESCRIPTION)

    f.checks = {}
    local y = -200
    local function add(cb, height)
        cb:SetPoint("TOPLEFT", form, "TOPLEFT", cb.indent, y)
        y = y - (height or 26)
        f.checks[#f.checks + 1] = cb
        return cb
    end
    add(check(form, "Include diagnostic data", "diagnostics"), 22)
    local note = text(form, "small", "Quest Log Router and game version, your level, class, race and zone, the addons you have"
        .. " loaded and Quest Log Router's settings. Nothing is sent anywhere: you see all of it before you copy it.")
    note:SetPoint("TOPLEFT", form, "TOPLEFT", 28, y)
    note:SetPoint("RIGHT", form, "RIGHT", 0, 0)
    if note.SetWordWrap then note:SetWordWrap(true) end
    y = y - 34
    add(check(form, "Recent Quest Log Router errors", "errors", 24))
    add(check(form, "Your current route (quest names and map positions)", "route", 24))
    add(check(form, "Your character's name and realm", "character", 24))

    local create = Theme.Button(form, "Create report", "primary", function() BugReport.ShowReport() end)
    create:SetPoint("BOTTOMRIGHT", form, "BOTTOMRIGHT", 0, 0)
    local errors = Theme.Button(form, "Error log", "plain", function() ns.ShowErrors() end)
    errors:SetPoint("RIGHT", create, "LEFT", -6, 0)

    -- Page 2: the report to copy, and where to paste it.
    local result = CreateFrame("Frame", nil, f)
    result:SetPoint("TOPLEFT", 16, -40)
    result:SetPoint("BOTTOMRIGHT", -16, 14)
    f.result = result
    local step1 = text(result, "body", "1. Copy the report: it's selected, press Ctrl+C.")
    step1:SetPoint("TOPLEFT", 0, 0)
    f.report = textBox(result, 270)
    f.report:SetPoint("TOPLEFT", step1, "BOTTOMLEFT", 0, -6)
    f.report:SetPoint("RIGHT", result, "RIGHT", 0, 0)
    f.report.edit:SetScript("OnTextChanged", function(self, byUser)
        if byUser and f.reportText then self:SetText(f.reportText); self:HighlightText() end
    end)
    f.report.edit:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
    local step2 = text(result, "body", "2. Open this page in your browser (click it, Ctrl+C, paste in the address bar):")
    step2:SetPoint("TOPLEFT", f.report, "BOTTOMLEFT", 0, -12)
    local url = CreateFrame("EditBox", nil, result, "InputBoxTemplate")
    url:SetHeight(22)
    url:SetPoint("TOPLEFT", step2, "BOTTOMLEFT", 6, -4)
    url:SetPoint("RIGHT", result, "RIGHT", -4, 0)
    url:SetAutoFocus(false)
    url:SetText(BugReport.URL)
    url:SetScript("OnTextChanged", function(self, byUser) if byUser then self:SetText(BugReport.URL); self:HighlightText() end end)
    url:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
    url:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    f.url = url
    local step3 = text(result, "body", "3. Give it a title and paste the report into the form. No GitHub account?"
        .. " Paste it in a comment on Quest Log Router's CurseForge page instead.")
    step3:SetPoint("TOPLEFT", url, "BOTTOMLEFT", -6, -8)
    step3:SetPoint("RIGHT", result, "RIGHT", 0, 0)
    if step3.SetWordWrap then step3:SetWordWrap(true) end
    local back = Theme.Button(result, "Back", "plain", function() BugReport.ShowForm() end)
    back:SetPoint("BOTTOMRIGHT", result, "BOTTOMRIGHT", 0, 0)

    result:Hide()
    win = f
    return f
end

---Ticks the boxes as remembered; the three under "diagnostic data" only count (and only respond)
---while it's ticked.
function BugReport.Refresh()
    if not win then return end
    local prefs = BugReport.Prefs()
    for _, cb in ipairs(win.checks) do
        cb:SetChecked(prefs[cb.key] and true or false)
        if cb.key ~= "diagnostics" then
            if prefs.diagnostics then cb:Enable() else cb:Disable() end
            local c = prefs.diagnostics and Theme.C.text or Theme.C.textMute
            if cb.label.SetTextColor then cb.label:SetTextColor(c[1], c[2], c[3], 1) end
        end
    end
end

function BugReport.ShowForm()
    if not win then build() end
    win.result:Hide()
    win.form:Show()
    BugReport.Refresh()
    win:Show()
    win.description.edit:SetFocus()
end

---Builds the report from the form and shows it, selected, with the link to the issue form.
function BugReport.ShowReport()
    if not win then build() end
    local description = win.description.edit:GetText() or ""
    local report = BugReport.Text(description, BugReport.Prefs())
    win.reportText = report
    if type(QuestLogRouterDB) == "table" then QuestLogRouterDB.lastBugReport = report end -- also in the saved variables file
    win.form:Hide()
    win.result:Show()
    win:Show()
    win.report.edit:SetText(report)
    win.report.edit:SetFocus()
    win.report.edit:HighlightText()
end

---/qlr bug [what happened]: opens the window, with what was typed already in the description.
function BugReport.Open(description)
    if not win then build() end
    if description and description ~= "" then win.description.edit:SetText(description) end
    BugReport.ShowForm()
end
