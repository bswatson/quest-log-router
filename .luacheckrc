-- Luacheck config: https://luacheck.readthedocs.io/en/stable/config.html
-- Run from the addon folder:  luacheck .   (or: make lint)
std = "lua51"
max_line_length = 140
codes = true

exclude_files = {
    ".github/",
    ".release/", -- BigWigs packager output
    ".packager/",
    ".vscode/",
    ".impeccable/",
    "docs/",
    "tests/", -- the tests define WoW stand-ins as globals on purpose
    ".luacheckrc",
    "**/.luarocks/**/", -- created by the GitHub Action
    "**/.install/**/", -- created by the GitHub Action
}

-- Same baseline as Questie and QuestieTrace: style-only warnings stay quiet.
ignore = {
    "211", -- unused local variable
    "212", -- unused argument (e.g. "self")
    "213", -- unused loop variable
    "421", -- shadowing a local variable
    "422", -- shadowing an argument
    "431", -- shadowing an upvalue
    "432", -- shadowing an upvalue argument
    "542", -- empty if branch
    "611", -- a line consists of nothing but whitespace
    "612", -- a line contains trailing whitespace
    "614", -- trailing whitespace in a comment
    "631", -- line is too long
}

-- Globals Quest Log Router writes: its saved variables and the slash/binding/popup tables WoW reads.
globals = {
    "BINDING_HEADER_QUESTLOGROUTER",
    "QuestLogRouterDB",
    "QuestLogRouterLog",
    "QuestLogRouterPlaces",
    "SLASH_QUESTLOGROUTER1",
    "SLASH_QUESTLOGROUTER2",
    "SlashCmdList",
    "StaticPopupDialogs",
}

read_globals = {
    -- WoW API, frames and constants Quest Log Router reads. Add new ones here when luacheck reports W113.
    "C_AddOns",
    "C_Container",
    "C_Item",
    "C_Map",
    "C_QuestLog",
    "GetQuestGreenRange",
    "C_TaxiMap",
    "C_Timer",
    "C_TradeSkillUI",
    "CANCEL",
    "CreateFont",
    "CreateFrame",
    "date",
    "debugprofilestop",
    "debugstack",
    "DEFAULT_CHAT_FRAME",
    "GameTooltip",
    "GetBuildInfo",
    "GetContainerItemInfo",
    "GetContainerNumSlots",
    "GetFramerate",
    "GetItemCount",
    "GetItemCooldown",
    "GetBindLocation",
    "GetItemInfo",
    "GetLocale",
    "GetMaxPlayerLevel",
    "GetNumSkillLines",
    "GetNumTradeSkills",
    "GetNumTrainerServices",
    "GetProfessionInfo",
    "GetProfessions",
    "GetQuestDifficultyColor",
    "GetQuestLogIndexByID",
    "GetRealmName",
    "GetRealZoneText",
    "GetSkillLineInfo",
    "GetSubZoneText",
    "GetTaxiMapID",
    "GetTime",
    "GetTradeSkillInfo",
    "GetTradeSkillItemLink",
    "GetTradeSkillLine",
    "GetTrainerServiceInfo",
    "GetUnitSpeed",
    "GetXPExhaustion",
    "HideUIPanel",
    "hooksecurefunc",
    "InCombatLockdown",
    "InterfaceOptions_AddCategory",
    "InterfaceOptionsFrame_OpenToCategory",
    "issecretvalue",
    "IsShiftKeyDown",
    "IsSwimming",
    "IsTradeskillTrainer",
    "LFGParentFrame",
    "LFGVanilla_ToggleFrame",
    "MAX_QUESTLOG_QUESTS",
    "NUM_BAG_SLOTS",
    "NUM_BANKBAGSLOTS",
    "NumTaxiNodes",
    "OpenWorldMap",
    "QuestLog_SetSelection",
    "QuestLog_Update",
    "QuestLogFrame",
    "Settings",
    "SettingsPanel",
    "ShowUIPanel",
    "STANDARD_TEXT_FONT",
    "StaticPopup_Show",
    "TakeTaxiNode",
    "TaxiNodeGetType",
    "TaxiNodeName",
    "TaxiNodePosition",
    "time",
    "ToggleGroupFinderFrame",
    "ToggleWorldMap",
    "UIParent",
    "UISpecialFrames",
    "UnitAffectingCombat",
    "UnitClass",
    "UnitFactionGroup",
    "UnitIsAFK",
    "UnitLevel",
    "UnitName",
    "UnitOnTaxi",
    "UnitIsGhost",
    "UnitIsDeadOrGhost",
    "UnitIsFeignDeath",
    "C_DeathInfo",
    "UnitRace",
    "UnitXP",
    "UnitXPMax",
    "WorldMapFrame",

    -- Other addons, all optional except Questie.
    "Attune_DB",
    "Attune_Data",
    "Attune_Select",
    "Attune_SlashCommandHandler",
    "AttuneFrame",
    "AttuneLang",
    "Auctionator",
    "GearQuest",
    "LibQuestieDB",
    "GetLibQuestieDB",
    "PawnGetItemData",
    "PawnIsInitialized",
    "PawnIsItemAnUpgrade",
    "Questie",
    "QuestieLoader",
    "ShortestPathForever",
    "Syndicator",
    "TomTom",
    "showPatchStep",
}

-- Warnings that were already in the code when linting was added. Fix them and delete the entry;
-- don't add new ones here.
files["Core/Planner.lua"] = {ignore = {"311"}} -- 'best' reassigned before use
files["UI/Panel.lua"] = {ignore = {"231", "311"}} -- pendingPlan, height, text
files["QuestLogRouter.lua"] = {ignore = {"581"}} -- not (x ~= false)
