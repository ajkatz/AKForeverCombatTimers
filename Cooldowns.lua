-- Cooldowns: how long until an ability of yours can be pressed again - first of all a rogue's Shank.
--
-- WHY IT IS BUILT ON YOUR CASTS. The client's own cooldown answer (C_Spell.GetSpellCooldown) is marked
-- secret while cooldowns are restricted, which is to say in a fight - exactly when the bar is wanted. Your
-- own casts are never secret (the DoT bars stand on the same fact), and a cooldown is a constant: a cast
-- plus a known length is a real countdown with real seconds.
--
-- THE LENGTH. From a table for what is listed here; from you for anything else ('/fct cd add <spell>
-- <seconds>'). A talent can shorten it (Flash of Steel takes up to 2.5 s off Shank's ten), and nothing says
-- by how much in a fight - but the casts themselves do: an ability cannot be used before its cooldown is
-- over, so a second cast SOONER than the bar said proves the cooldown is at most that gap. The shortest
-- gap seen is kept, per spell, and the bar runs on it from then on. Where the client does give a plain
-- answer (out of a fight), that answer sets the bar straight and is kept in the same place.
--
-- WHAT ENDS IT EARLY. Preparation finishes Shank's cooldown with the others (measured from combat logs by
-- the WoWSims project, EV-0269); the cast of it is yours, so it is heard. A gap that Preparation cut short
-- teaches nothing.
local _, ns = ...

local Cooldowns = {}
ns.Cooldowns = Cooldowns

Cooldowns.MAX_SLOTS = 2

local CLASS_DEFAULTS = {
    ROGUE = { "Shank" },
}

-- seconds, by spell name in lower case: the length with no talent in it
local SECONDS = {
    ["shank"] = 10, -- both ranks (the client's spell tables, build 71619)
}

-- a cast of the key finishes the cooldowns of the spells listed
local FINISHES = {
    ["preparation"] = { "shank" },
}

local SHORTEST_BELIEVED = 2 -- a gap under this is no cooldown (two events for one press, or a spell on the global cooldown alone)
local LONGEST_GLOBAL = 1.5  -- an answer from the client no longer than this is the global cooldown, not the spell's own
local MAX_GIVEN_SECONDS = 3600
local MAX_SAMPLES = 12

local running = {}   -- [spell] = the state on the bar
local lastCast = {}  -- [spell] = { at, id, cut = a finisher ended it early }
local castProof = {} -- [spell] = true once it was cast: known, whatever the client says, until a reload
local knownAnswer = {} -- [spell] = true / false, kept until the spellbook changes
local serial = 0

Cooldowns.samples = {} -- for /fct diag
Cooldowns.stats = { started = 0, finishedEarly = 0, shorter = 0, clientPlain = 0, clientSecret = 0, clientNothing = 0, noLength = 0 }
Cooldowns.known = {}   -- [spell] = what the client said when asked whether it is learned

local function now()
    return GetTime and GetTime() or 0
end

local function note(sample)
    sample.t = math.floor(now() * 1000) / 1000
    Cooldowns.samples[#Cooldowns.samples + 1] = sample
    while #Cooldowns.samples > MAX_SAMPLES do
        table.remove(Cooldowns.samples, 1)
    end
end

------------------------------------------------------------------------
-- What is tracked: spell NAMES, bound to bar slots by position (see Dots.lua for why)
------------------------------------------------------------------------
function Cooldowns:GetTracked()
    local saved = ns.cdb and ns.cdb.cooldowns
    if type(saved) == "table" then
        return saved
    end
    return CLASS_DEFAULTS[ns.playerClass or ""] or {}
end

function Cooldowns:HasTracked()
    return #self:GetTracked() > 0
end

function Cooldowns:SpellForSlot(slot)
    return self:GetTracked()[slot]
end

function Cooldowns:IsTracked(spell)
    for _, tracked in ipairs(self:GetTracked()) do
        if string.lower(tracked) == spell then
            return true
        end
    end
    return false
end

-- Have you learned it? A class's own list names an ability a young character has yet to train: no row
-- until then. The client is asked by name (its own spellbook), then whether that spell is known; where it
-- will not say, the row stays, and a cast settles it. (The reactive bars ask the same way.)
local function knows(spell, name)
    if castProof[spell] then
        return true
    end
    if knownAnswer[spell] ~= nil then
        return knownAnswer[spell]
    end
    local getInfo = C_Spell and C_Spell.GetSpellInfo
    if type(getInfo) ~= "function" then
        Cooldowns.known[spell] = "no such call"
        return true
    end
    local ok, info = pcall(getInfo, name)
    if not ok or ns.IsSecret(info) then
        Cooldowns.known[spell] = ok and "secret" or "error"
        return true
    end
    local known, how = type(info) == "table", "found by name"
    if not known then
        how = "not found by name"
    else
        local id = info.spellID
        local ask = type(C_SpellBook) == "table" and C_SpellBook.IsSpellKnown
        if type(ask) == "function" and not ns.IsSecret(id) and type(id) == "number" then
            local okKnown, answer = pcall(ask, id)
            if not okKnown or ns.IsSecret(answer) then
                Cooldowns.known[spell] = how .. ", known: " .. (okKnown and "secret" or "error")
                return true
            end
            if answer == false then
                known = false
            end
            how = how .. ", known: " .. tostring(answer)
        end
    end
    knownAnswer[spell], Cooldowns.known[spell] = known, how
    return known
end

function Cooldowns:SlotLabel(key)
    local slot = tonumber(string.match(key or "", "^CD(%d+)$"))
    local name = slot and self:SpellForSlot(slot) or nil
    if name and not (ns.cdb and type(ns.cdb.cooldowns) == "table") and not knows(string.lower(name), name) then
        return nil -- a list you made yourself is left as you made it
    end
    return name
end

------------------------------------------------------------------------
-- How long: what you said, else what was learned, else the table
------------------------------------------------------------------------
local function givenSeconds(spell)
    local given = ns.cdb and ns.cdb.cooldownSeconds
    local seconds = type(given) == "table" and given[spell] or nil
    return type(seconds) == "number" and seconds > 0 and seconds or nil
end

local function learnedSeconds(spell)
    local learned = ns.cdb and ns.cdb.cooldownLearned
    local seconds = type(learned) == "table" and learned[spell] or nil
    return type(seconds) == "number" and seconds > 0 and seconds or nil
end

local function secondsFor(spell)
    return givenSeconds(spell) or learnedSeconds(spell) or SECONDS[spell]
end

local function learn(spell, seconds, how)
    ns.cdb.cooldownLearned = type(ns.cdb.cooldownLearned) == "table" and ns.cdb.cooldownLearned or {}
    ns.cdb.cooldownLearned[spell] = math.floor(seconds * 100 + 0.5) / 100
    ns:Log("cooldown_learned", { spell = spell, seconds = ns.cdb.cooldownLearned[spell], how = how })
end

local function nameOf(spellID)
    local getName = C_Spell and C_Spell.GetSpellName
    if type(getName) ~= "function" then
        return nil
    end
    local ok, name = pcall(getName, spellID)
    if not ok or ns.IsSecret(name) or type(name) ~= "string" or name == "" then
        return nil
    end
    return name
end

local function textureOf(spellID)
    local getTexture = C_Spell and C_Spell.GetSpellTexture
    if type(getTexture) ~= "function" then
        return nil
    end
    local ok, texture = pcall(getTexture, spellID)
    if not ok or ns.IsSecret(texture) then
        return nil
    end
    return texture
end

------------------------------------------------------------------------
-- The client's own answer, where it gives a plain one
------------------------------------------------------------------------
-- start and length of the spell's own cooldown, or nil with the reason: "secret" | "nothing" | "global"
local function askClient(spellID)
    local ask = C_Spell and C_Spell.GetSpellCooldown
    if type(ask) ~= "function" then
        return nil, "nothing"
    end
    local ok, info = pcall(ask, spellID)
    if not ok or info == nil then
        return nil, "nothing"
    end
    if ns.IsSecret(info) or type(info) ~= "table" then
        return nil, "secret"
    end
    local startTime, duration = info.startTime, info.duration
    if ns.AnySecret(startTime, duration) then
        return nil, "secret"
    end
    if type(startTime) ~= "number" or type(duration) ~= "number" then
        return nil, "nothing"
    end
    if startTime <= 0 or duration <= LONGEST_GLOBAL then
        return nil, "global" -- not on a cooldown of its own (or the answer came before the cooldown did)
    end
    return startTime, duration
end

-- a plain answer sets the running bar straight and is kept; anything else changes nothing
local function correct(spell, state)
    if givenSeconds(spell) then
        return -- you said how long: nothing overrules that
    end
    local startTime, duration = askClient(state.spellID)
    if not startTime then
        local why = duration
        if why == "secret" then
            Cooldowns.stats.clientSecret = Cooldowns.stats.clientSecret + 1
        elseif why == "nothing" then
            Cooldowns.stats.clientNothing = Cooldowns.stats.clientNothing + 1
        end
        return
    end
    Cooldowns.stats.clientPlain = Cooldowns.stats.clientPlain + 1
    if math.abs(startTime - state.startTime) > 1 then
        return -- an answer about some other use of it than the one on the bar
    end
    if math.abs(duration - state.total) > 0.05 then
        state.endTime, state.total, state.source = state.startTime + duration, duration, "the client's answer"
        learn(spell, duration, "the client's answer")
        note({ spell = state.name, seconds = duration, source = "the client's answer" })
    end
end

------------------------------------------------------------------------
-- Your casts
------------------------------------------------------------------------
local function finish(spell, why)
    local state = running[spell]
    if state then
        running[spell] = nil
        Cooldowns.stats.finishedEarly = Cooldowns.stats.finishedEarly + 1
        note({ spell = state.name, source = "finished early by " .. why })
    end
    if lastCast[spell] then
        lastCast[spell].cut = true -- the next cast may come at once: that gap is no cooldown
    end
end

local function onCast(_, _, _, spellID)
    if ns.IsSecret(spellID) or type(spellID) ~= "number" then
        return
    end
    local name = nameOf(spellID)
    if not name then
        return
    end
    local spell = string.lower(name)
    local finishes = FINISHES[spell]
    if finishes then
        for _, other in ipairs(finishes) do
            finish(other, name)
        end
    end
    if not Cooldowns:IsTracked(spell) then
        return
    end
    castProof[spell] = true
    local at = now()
    local seconds = secondsFor(spell)
    -- used again sooner than believed: the cooldown is no longer than the time between the two
    local last = lastCast[spell]
    if last and not last.cut and seconds and not givenSeconds(spell) then
        local gap = at - last.at
        if gap >= SHORTEST_BELIEVED and gap < seconds - 0.05 then
            Cooldowns.stats.shorter = Cooldowns.stats.shorter + 1
            learn(spell, gap, "used again sooner than the bar said")
            seconds = learnedSeconds(spell)
        end
    end
    lastCast[spell] = { at = at, id = spellID }
    if not seconds then
        Cooldowns.stats.noLength = Cooldowns.stats.noLength + 1
        return -- nobody has said how long this one takes: no bar is better than a guessed one
    end
    serial = serial + 1
    local state = {
        name = name, texture = textureOf(spellID), spell = spell, spellID = spellID,
        startTime = at, endTime = at + seconds, total = seconds,
        serial = serial, source = "cast", owner = Cooldowns,
        timesReadable = true, -- our own numbers, not the client's secrets
    }
    running[spell] = state
    Cooldowns.stats.started = Cooldowns.stats.started + 1
    note({ spell = name, seconds = seconds, source = "cast" })
    correct(spell, state)
end

local function recheck()
    for spell, state in pairs(running) do
        correct(spell, state)
    end
end

ns:OnPlayerUnit("UNIT_SPELLCAST_SUCCEEDED", onCast) -- the client filters it to you
ns:On("SPELL_UPDATE_COOLDOWN", recheck)
ns:On("PLAYER_REGEN_ENABLED", recheck) -- out of a fight the client is far more forthcoming
ns:On("SPELLS_CHANGED", function() knownAnswer = {} end)

------------------------------------------------------------------------
-- What the bars ask for
------------------------------------------------------------------------
function Cooldowns:Get(slot, at)
    local spellName = self:SpellForSlot(slot)
    if not spellName then
        return nil
    end
    local spell = string.lower(spellName)
    local state = running[spell]
    if not state then
        return nil
    end
    if (at or now()) >= state.endTime then
        running[spell] = nil
        return nil
    end
    return state
end

-- a cooldown FILLS: a full bar is an ability ready to press, as a full swing bar is a swing about to land
function Cooldowns:GetProgress(state, at)
    local total = state.endTime - state.startTime
    local remaining = math.min(total, math.max(0, state.endTime - at))
    if total <= 0 then
        return 1, 0
    end
    return 1 - remaining / total, remaining
end

function Cooldowns:ReportPath(state, path, seconds)
    state.path, state.reported = path, seconds
end

function Cooldowns:Report()
    local now_, open = now(), {}
    for spell, state in pairs(running) do
        open[spell] = { total = state.total, left = math.floor((state.endTime - now_) * 100) / 100, source = state.source }
    end
    return { tracked = self:GetTracked(), running = open, stats = self.stats, known = self.known,
        given = ns.cdb and ns.cdb.cooldownSeconds or nil, learned = ns.cdb and ns.cdb.cooldownLearned or nil,
        table = SECONDS, recent = self.samples }
end

------------------------------------------------------------------------
-- Commands
------------------------------------------------------------------------
local USAGE = "usage: /fct cd | add <spell name> [seconds] | remove <spell name> | reset"

ns:RegisterCommand("cd", "which of your abilities get a cooldown bar: '/fct cd' lists, 'add <spell name> [seconds]', 'remove <spell name>', 'reset'", function(rest)
    local what, name = string.match(rest or "", "^%s*(%S*)%s*(.-)%s*$")
    what = string.lower(what or "")
    local seconds
    if what == "add" then
        -- a number at the end is the length, not part of the name: 'add Shank 7.5'
        local before, number = string.match(name, "^(.-)%s+(%d+%.?%d*)$")
        if before and before ~= "" then
            name, seconds = before, tonumber(number)
            if not seconds or seconds <= 0 or seconds > MAX_GIVEN_SECONDS then
                ns:Print(USAGE)
                return
            end
        end
    end
    if (what == "add" or what == "remove") and name ~= "" then
        local key, list = string.lower(name), {}
        for _, tracked in ipairs(Cooldowns:GetTracked()) do
            if string.lower(tracked) ~= key then
                list[#list + 1] = tracked
            end
        end
        if what == "add" then
            if #list >= Cooldowns.MAX_SLOTS then
                ns:Print("that is already " .. Cooldowns.MAX_SLOTS .. " cooldowns, which is as many bars as there are - "
                    .. "remove one first.")
                return
            end
            list[#list + 1] = name
        end
        if seconds then
            ns.cdb.cooldownSeconds = type(ns.cdb.cooldownSeconds) == "table" and ns.cdb.cooldownSeconds or {}
            ns.cdb.cooldownSeconds[key] = seconds
        elseif what == "remove" then
            if type(ns.cdb.cooldownSeconds) == "table" then
                ns.cdb.cooldownSeconds[key] = nil -- its length goes with it
            end
            running[key] = nil
        end
        ns.cdb.cooldowns = list
        ns:Fire("BARS_CHANGED")
    elseif what == "reset" then
        -- the class's own list, and nothing remembered: neither what you said nor what the casts taught
        ns.cdb.cooldowns, ns.cdb.cooldownSeconds, ns.cdb.cooldownLearned = nil, nil, nil
        running, lastCast = {}, {}
        ns:Fire("BARS_CHANGED")
    elseif what ~= "" then
        ns:Print(USAGE)
        return
    end

    local tracked = Cooldowns:GetTracked()
    ns:Print("cooldown bars track:", #tracked > 0 and table.concat(tracked, ", ")
        or "nothing (so they take no rows) - /fct cd add <spell name> <seconds>")
    for index, spellName in ipairs(tracked) do
        local spell = string.lower(spellName)
        local given, learned = givenSeconds(spell), learnedSeconds(spell)
        local how
        if given then
            how = string.format("%.4g seconds (the length you gave)", given)
        elseif learned then
            how = string.format("%.4g seconds (learned from your casts or the game's own answer", learned)
                .. (SECONDS[spell] and string.format("; %.4g with no talent)", SECONDS[spell]) or ")")
        elseif SECONDS[spell] then
            how = string.format("%.4g seconds (with no talent; a shorter one is learned from your casts)", SECONDS[spell])
        else
            how = "|cffffd100no length known|r - say how long it takes: /fct cd add " .. spellName .. " <seconds>"
        end
        ns:Print(string.format("  bar %d: %s - %s", index, spellName, how))
    end
end)
