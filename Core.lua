-- AKForeverCombatTimers core: namespace, safe calls, event dispatch, message bus,
-- saved variables, session log and slash commands.
local ADDON_NAME, ns = ...

ns.name = ADDON_NAME

local getMetadata = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
ns.version = (getMetadata and getMetadata(ADDON_NAME, "Version")) or "dev"

local PRINT_PREFIX = "|cffd9b640AKForeverCombatTimers|r: "

function ns:Print(...)
    local parts = {}
    for i = 1, select("#", ...) do
        parts[i] = tostring((select(i, ...)))
    end
    print(PRINT_PREFIX .. table.concat(parts, " "))
end

------------------------------------------------------------------------
-- Secret values. WoW: Forever runs the Midnight-era API, where some
-- values handed to addons may be held but not inspected.
------------------------------------------------------------------------
local issecret = type(issecretvalue) == "function" and issecretvalue or nil

function ns.IsSecret(value)
    if issecret then
        return issecret(value) and true or false
    end
    return false
end

function ns.AnySecret(...)
    for i = 1, select("#", ...) do
        if ns.IsSecret((select(i, ...))) then
            return true
        end
    end
    return false
end

-- Human readable dump that never touches a secret value.
function ns.Describe(value, depth)
    depth = depth or 0
    if ns.IsSecret(value) then
        return "<secret>"
    end
    if type(value) ~= "table" then
        return tostring(value)
    end
    if depth >= 3 then
        return "{...}"
    end
    local parts = {}
    for k, v in pairs(value) do
        parts[#parts + 1] = tostring(k) .. "=" .. ns.Describe(v, depth + 1)
    end
    table.sort(parts)
    return "{" .. table.concat(parts, ", ") .. "}"
end

------------------------------------------------------------------------
-- Safe calls: one module failing must not take the others down, and
-- every distinct error is kept for /fct diag.
------------------------------------------------------------------------
ns.errors = {}

local function onError(err)
    err = tostring(err)
    local seen = ns.errors[err]
    ns.errors[err] = (seen or 0) + 1
    if not seen then
        local handler = geterrorhandler and geterrorhandler()
        if handler then
            handler(err)
        end
    end
    return err
end

function ns.SafeCall(fn, ...)
    return xpcall(fn, onError, ...)
end

------------------------------------------------------------------------
-- Session log (ring buffer), saved with /fct diag and on logout
------------------------------------------------------------------------
local LOG_MAX = 600
ns.sessionLog = {}
ns.debug = false

function ns:Log(kind, data)
    local log = ns.sessionLog
    log[#log + 1] = {
        t = math.floor(GetTime() * 1000) / 1000,
        k = kind,
        c = InCombatLockdown() and 1 or nil,
        d = data,
    }
    if #log > LOG_MAX then
        table.remove(log, 1)
    end
    if ns.debug then
        ns:Print("|cff888888[" .. kind .. "]|r", ns.Describe(data))
    end
end

------------------------------------------------------------------------
-- Internal message bus
------------------------------------------------------------------------
local listeners = {}

function ns:Listen(message, fn)
    listeners[message] = listeners[message] or {}
    table.insert(listeners[message], fn)
end

function ns:Fire(message, ...)
    local list = listeners[message]
    if not list then
        return
    end
    for i = 1, #list do
        ns.SafeCall(list[i], message, ...)
    end
end

------------------------------------------------------------------------
-- Game events. Registration is pcall'd so an event that a future client
-- drops shows up in /fct diag instead of breaking the addon at load.
------------------------------------------------------------------------
local eventFrame = CreateFrame("Frame")
local unitFrame = CreateFrame("Frame")
local eventHandlers = {}
local unitHandlers = {}
ns.unknownEvents = {}

local function dispatch(handlers, event, ...)
    local list = handlers[event]
    if not list then
        return
    end
    for i = 1, #list do
        ns.SafeCall(list[i], event, ...)
    end
end

eventFrame:SetScript("OnEvent", function(_, event, ...)
    dispatch(eventHandlers, event, ...)
end)

unitFrame:SetScript("OnEvent", function(_, event, ...)
    dispatch(unitHandlers, event, ...)
end)

function ns:On(event, fn)
    if not eventHandlers[event] then
        eventHandlers[event] = {}
        if not pcall(eventFrame.RegisterEvent, eventFrame, event) then
            ns.unknownEvents[event] = true
        end
    end
    table.insert(eventHandlers[event], fn)
end

-- Unit events, delivered for the player only.
function ns:OnPlayerUnit(event, fn)
    if not unitHandlers[event] then
        unitHandlers[event] = {}
        if not pcall(unitFrame.RegisterUnitEvent, unitFrame, event, "player") then
            ns.unknownEvents[event] = true
        end
    end
    table.insert(unitHandlers[event], fn)
end

------------------------------------------------------------------------
-- Blocked actions. When addon code touches something reserved for Blizzard's
-- UI the client stops the call (no Lua error, so pcall sees nothing) and shows
-- the "has been blocked from an action" dialog. These events name the function;
-- keep them so /fct diag can say exactly what it was.
------------------------------------------------------------------------
ns.blockedActions = {}

local function onActionBlocked(event, addonName, functionName)
    if addonName ~= ADDON_NAME then
        return
    end
    local entry = { event = event, fn = tostring(functionName), combat = InCombatLockdown() and true or false }
    ns.blockedActions[#ns.blockedActions + 1] = entry
    ns:Log("action_blocked", entry)
end

ns:On("ADDON_ACTION_FORBIDDEN", onActionBlocked)
ns:On("ADDON_ACTION_BLOCKED", onActionBlocked)

------------------------------------------------------------------------
-- Saved variables: ONE account-wide table, per-character data under db.chars["First Last - Realm"].
-- The account-wide part is bound at ADDON_LOADED, the character's profile at PLAYER_LOGIN, when the
-- client knows the character's name for sure (bindProfile).
------------------------------------------------------------------------
local OPTION_DEFAULTS = {
    locked = false,
    hideBlizzard = true,
    hideBlizzardCastBars = true, -- Blizzard's own two cast bars go once ours has proven itself
    interruptDrama = true,       -- an interrupt by somebody else holds the cast bar, red, with who did it
    -- what each bar does (always / when used / never, size, order ...) lives in BarSettings.lua
    -- watchUnit = nil      -- nil: auto; otherwise a unit token such as "focus"
}

-- Realm names are squeezed ("Classic Beta PvE" -> "ClassicBetaPvE"): GetRealmName() gives the spaced
-- display name, GetNormalizedRealmName() the squeezed one.
local function squeezeRealm(realm)
    return (string.gsub(realm, "[%s%-]", ""))
end

-- A string the addon may look at: not nil, not empty, not a secret value.
local function readable(value)
    if type(value) ~= "string" or value == "" or ns.IsSecret(value) then
        return nil
    end
    return value
end

local function realmName()
    local realm = GetNormalizedRealmName and readable(GetNormalizedRealmName())
    if not realm and GetRealmName then
        realm = readable(GetRealmName())
        realm = realm and squeezeRealm(realm)
    end
    return realm
end

-- The character's full name ("First Last") and the realm - each nil while the client does not give it (a
-- cold login's ADDON_LOADED knows no name). WoW: Forever puts the SURNAME where other clients put the
-- realm: UnitFullName("player") answers "Purrdee", "Bubson", so whatever sits in the second slot and is
-- not the realm is the surname. The realm is not part of who a character is here: since 2026-11-23 the
-- client names none at login for characters it named one for the day before - and the surname, taken for
-- the realm then, began a second profile ("Chain - Rain" beside "Chain Rain - Realm").
local function characterName()
    local name, slot
    if UnitFullName then
        name, slot = UnitFullName("player")
    end
    name = readable(name) or (UnitName and readable((UnitName("player"))))
    if not name then
        return nil
    end
    local realm = realmName()
    slot = readable(slot)
    if slot and not (realm and squeezeRealm(slot) == realm) then
        name = name .. " " .. slot
    end
    return name, realm
end

-- The key of the character's profile: "First Last - Realm" while the client names a realm; without one,
-- the profile the name already has - under no realm, or under whatever realm it was saved with - and
-- "First Last" for a name never seen. One name, one profile: olderSpellings folds the rest into it.
local function profileKey(chars, name, realm)
    if realm then
        return name .. " - " .. realm
    end
    if type(chars[name]) == "table" then
        return name
    end
    local found
    for key, profile in pairs(chars) do
        if type(profile) == "table" and string.match(key, "^(.-) %- ") == name and (not found or key < found) then
            found = key
        end
    end
    return found or name
end

-- Missing values in `target` are filled from `source`, down into nested tables. Nothing that is already
-- in `target` is overwritten.
local function fillGaps(target, source)
    for field, value in pairs(source) do
        local existing = target[field]
        if existing == nil then
            target[field] = value
        elseif type(existing) == "table" and type(value) == "table" then
            fillGaps(existing, value)
        end
    end
end

-- The spellings the same character was saved under, best first:
--   "First - Last"               the surname taken for the realm: build 70170 before the full key, and again
--                                from 2026-11-23, when the client stopped naming a realm at login;
--   "First Last", "First Last - Any Realm"
--                                the same name under no realm, an unsqueezed realm or another realm: the
--                                game knows a character by its first and last name alone;
--   "Unknown - Realm"            a cold login, the name not known yet when the addon loaded. Every character
--                                that logged in cold shares it, so it goes to the first one to log in after
--                                the update, to fill gaps only.
local function olderSpellings(chars, key, name, realm)
    local found, taken = {}, { [key] = true }
    local function take(other)
        if not taken[other] and type(chars[other]) == "table" then
            taken[other] = true
            found[#found + 1] = other
        end
    end
    local first, last = string.match(name, "^(%S+) (.+)$")
    if first then
        take(first .. " - " .. last)
        take(first .. " - " .. squeezeRealm(last))
    end
    local same = {}
    for other in pairs(chars) do
        if other == name or string.match(other, "^(.-) %- ") == name then
            same[#same + 1] = other
        end
    end
    table.sort(same)
    for _, other in ipairs(same) do
        take(other)
    end
    if realm then
        take("Unknown - " .. realm)
    end
    return found
end

-- The profile of the character logging in, bound at PLAYER_LOGIN: at ADDON_LOADED a cold login does not
-- know the name yet (that is where the "Unknown - Realm" profiles came from). Until then the stand-in from
-- initDB takes any early write; it is folded in here. A profile saved under an older spelling is adopted
-- once: this profile keeps what it has, the older ones fill its gaps and are removed.
local function bindProfile()
    local name, realm = characterName()
    local key = name and profileKey(ns.db.chars, name, realm)
    if not key then
        ns:Log("profile", { key = false, note = "the client did not give the character's name at login" })
        return
    end
    local chars = ns.db.chars
    local adopted = olderSpellings(chars, key, name, realm)
    local cdb = chars[key]
    if type(cdb) ~= "table" then
        cdb = {}
        chars[key] = cdb
    end
    for _, old in ipairs(adopted) do
        fillGaps(cdb, chars[old])
        chars[old] = nil
    end
    if ns.cdb and ns.cdb ~= cdb then
        fillGaps(cdb, ns.cdb)
    end
    cdb.options = cdb.options or {}
    ns.characterKey, ns.cdb = key, cdb
    if #adopted > 0 or not realm then
        ns:Log("profile", { key = key, adopted = adopted, realm = realm or false })
    end
end

local function initDB()
    local bridge = AKForeverCombatTimers_SavedStateBridge
    if type(AKForeverCombatTimersDB) ~= "table" then
        AKForeverCombatTimersDB = {}
        ns.savedStateSource = "none (first run, or the client did not load it)"
    elseif type(bridge) == "table" and bridge.table == AKForeverCombatTimersDB then
        ns.savedStateSource = "bridge addon"
    else
        ns.savedStateSource = "client"
    end
    local db = AKForeverCombatTimersDB

    db.schema = db.schema or 1
    db.loads = (db.loads or 0) + 1
    db.chars = db.chars or {}

    ns.db = db
    ns.cdb = { options = {} } -- a stand-in until bindProfile, at PLAYER_LOGIN
end

function ns:GetOption(key)
    local options = ns.cdb and ns.cdb.options
    local value = options and options[key]
    if value == nil then
        return OPTION_DEFAULTS[key]
    end
    return value
end

function ns:SetOption(key, value)
    ns.cdb.options[key] = value
    ns:Fire("OPTION_CHANGED", key, value)
end

------------------------------------------------------------------------
-- Slash commands: modules register their own sub-commands
------------------------------------------------------------------------
local commands, commandOrder = {}, {}

function ns:RegisterCommand(name, help, fn)
    -- Registering a name twice replaced the first one without a word, and cost an afternoon: a new
    -- "/fct casts" quietly took over the one that turns the cast bars off. Now it says so.
    if commands[name] then
        ns:Log("command_taken_twice", name)
        if ns.Print then
            ns:Print("|cffff6060two commands are called  .. tostring(name) .. |r - the later one wins. This is a bug.")
        end
    end
    commands[name] = { help = help, fn = fn }
    commandOrder[#commandOrder + 1] = name
end

SLASH_AKFOREVERCOMBATTIMERS1 = "/akforevercombattimers"
SLASH_AKFOREVERCOMBATTIMERS2 = "/fct"
SLASH_AKFOREVERCOMBATTIMERS3 = "/fst" -- the addon was called ForeverSwingTimers until v0.3.7: old habits keep working
SlashCmdList["AKFOREVERCOMBATTIMERS"] = function(message)
    local name, rest = string.match(message or "", "^%s*(%S*)%s*(.-)%s*$")
    local command = commands[string.lower(name or "")]
    if command then
        ns.SafeCall(command.fn, rest or "")
        return
    end
    ns:Print("v" .. ns.version .. " commands:")
    for _, commandName in ipairs(commandOrder) do
        print("   |cffffd100/fct " .. commandName .. "|r - " .. commands[commandName].help)
    end
end

ns:RegisterCommand("debug", "toggle verbose logging to chat", function()
    ns.debug = not ns.debug
    ns:Print("debug logging", ns.debug and "on" or "off")
end)

------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------
ns.inCombat = false

ns:On("ADDON_LOADED", function(_, addonName)
    if addonName ~= ADDON_NAME then
        return
    end
    initDB()
end)

ns:On("PLAYER_LOGIN", function()
    bindProfile()
    ns:Fire("DB_READY") -- the saved tables, the character's profile included, are in place
    local _, classFile = UnitClass("player")
    ns.playerClass = classFile
    ns.inCombat = InCombatLockdown() and true or false
    ns:Log("login", {
        version = ns.version,
        class = classFile,
        character = ns.characterKey,
        loads = ns.db and ns.db.loads,
        savedState = ns.savedStateSource,
    })
    ns:Fire("LOGIN")
end)

ns:On("PLAYER_REGEN_DISABLED", function()
    ns.inCombat = true
    ns:Fire("COMBAT_START")
end)

ns:On("PLAYER_REGEN_ENABLED", function()
    ns.inCombat = false
    ns:Fire("COMBAT_END")
end)
