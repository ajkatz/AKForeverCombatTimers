-- Reactive: how long you still have to press Overpower, Revenge, Mongoose Bite, Counterattack or Riposte
-- - the abilities that only open for a few seconds after a dodge, a parry or a block.
--
-- WHAT THE CLIENT TELLS US. The combat log is forbidden to addons on this client, but UNIT_COMBAT is not:
-- "this unit was just hit / dodged / parried / blocked / missed", for you, your target, focus, pet and
-- group members. MEASURED in the Forever beta (rogue, 306 events, 2026-09-19): the payload stays readable
-- in combat, and DODGE / PARRY / MISS arrive by name. It names the VICTIM, never the attacker - which is
-- exactly right for four of the five (you dodged, you parried, you blocked: the event says "player") and
-- the one wrinkle for the fifth.
--
-- THE WRINKLE. Overpower opens when the target dodges YOUR attack, and "target DODGE" cannot say whose.
-- Alone in the world that is you. In a group it could be anyone's - so there the dodge has to line up
-- with a swing of yours: this addon owns the swing timers, and PLAYER_SWING fires the instant a swing
-- lands and the next begins. A target dodge within a quarter of a second of one of your swings, or of a
-- melee ability of yours going off, is yours. Nothing else in the game is placed to make that call.
--
-- The window itself is a constant we know (five seconds, all five of them, in this era), so the bar
-- counts real numbers down with nothing secret anywhere - and it ends early the moment you USE the
-- ability, because your own casts are never secret.
--
-- NIGHTFALL is the same bar for a different kind of window: not a dodge but a proc - the buff Shadow Trance,
-- which makes the next Shadow Bolt instant. Buffs cannot be read in a fight, but what this one DOES can:
-- the cast time of Shadow Bolt (C_Spell.GetSpellInfo, documented without a secrecy flag) reads 0 while it
-- is up. So every time the player's auras change the question is "is Shadow Bolt instant?": yes opens the
-- window for the buff's length, no closes it, casting the Shadow Bolt closes it. Out of a fight the buff
-- itself is readable and gives its real end - and its real length, kept for the next fight.
local _, ns = ...

local Reactive = {}
ns.Reactive = Reactive

Reactive.MAX_SLOTS = 3 -- a warrior or a hunter has two; nobody has four

local CLASS_DEFAULTS = {
    WARRIOR = { "Overpower", "Revenge" },
    HUNTER = { "Mongoose Bite", "Counterattack" },
    ROGUE = { "Riposte" },
    WARLOCK = { "Nightfall" },
}

-- What opens each window: whose UNIT_COMBAT, and which outcomes. `mine = true` means the outcome has to
-- have been a swing of yours (the attribution question above). `stance` = the stance the ability asks
-- for: a block in Battle Stance opens no Revenge (field report 2026-12-10: "i don't have revenge trained
-- and not in def stance and getting the proc for it").
local TRIGGERS = {
    ["overpower"]     = { victim = "target", actions = { DODGE = true }, mine = true, seconds = 5,
        stance = { id = 2457, name = "battle stance" } }, -- "Battle only" (the user, 2026-12-10)
    ["revenge"]       = { victim = "player", actions = { BLOCK = true, DODGE = true, PARRY = true }, seconds = 5,
        stance = { id = 71, name = "defensive stance" } },
    ["mongoose bite"] = { victim = "player", actions = { DODGE = true }, seconds = 5 },
    ["counterattack"] = { victim = "player", actions = { PARRY = true }, seconds = 5 },
    ["riposte"]       = { victim = "player", actions = { PARRY = true }, seconds = 5 },
}

-- Windows a proc opens: the buff that is the proc, the spell it makes instant, and how long the buff lasts
-- until a readable one has said otherwise (cdb.procSeconds).
local PROCS = {
    ["nightfall"] = { buff = "Shadow Trance", buffID = 17941, frees = "Shadow Bolt", seconds = 10 },
}
-- after the freed spell goes off the bar steps aside; if the spell still reads instant this long after,
-- that cast did not take the proc (it was already under way) and the bar comes back
local USED_SETTLE = 0.5

-- how close a target dodge has to be to a swing or melee ability of yours to count as yours, in a group
local YOURS_WITHIN = 0.4
local MAX_SAMPLES = 12

local open = {}          -- [spell] = window state
local serial = 0
local lastMeleeCastAt = -1
Reactive.samples = {}
Reactive.stats = { opened = 0, closedByUse = 0, expired = 0, notYours = 0, secretEvents = 0, procGone = 0 }
Reactive.procs = {}      -- [spell] = { castTime = what the client last said, by = which way the last window opened }
local ranOut = {}        -- [spell] = true: our clock ended the window and the client has not yet said the proc went

local function now()
    return GetTime and GetTime() or 0
end

------------------------------------------------------------------------
-- What is tracked: spell NAMES, positionally bound to bar slots (see Dots.lua for why)
------------------------------------------------------------------------
function Reactive:GetTracked()
    local saved = ns.cdb and ns.cdb.reactive
    if type(saved) == "table" then
        return saved
    end
    return CLASS_DEFAULTS[ns.playerClass or ""] or {}
end

function Reactive:HasTracked()
    return #self:GetTracked() > 0
end

function Reactive:SpellForSlot(slot)
    return self:GetTracked()[slot]
end

-- A class's own list names abilities a young character has yet to learn (Revenge, from the trainer): no
-- row until it is learned. A list you made yourself is left as you made it (as with the DoT bars).
local knows -- (spell, name): have you learned it? Defined with the stance question, further down.

function Reactive:SlotLabel(key)
    local slot = tonumber(string.match(key or "", "^REACT(%d+)$"))
    local name = slot and self:SpellForSlot(slot) or nil
    if name and not (ns.cdb and type(ns.cdb.reactive) == "table") then
        local spell = string.lower(name)
        if TRIGGERS[spell] and not knows(spell, name) then
            return nil
        end
    end
    return name
end

local function isTracked(spell)
    for _, tracked in ipairs(Reactive:GetTracked()) do
        if string.lower(tracked) == spell then
            return true
        end
    end
    return false
end

------------------------------------------------------------------------
-- Can you press it at all? A dodge opens nothing for an ability you have not learned, or one that asks
-- for a stance you are not in.
--
-- LEARNED: the client finds a spell by NAME only in your own spellbook (C_Spell.GetSpellInfo: "returns nil
-- if spell is not found"), and C_SpellBook.IsSpellKnown says the rest. A client that will not say (no such
-- call, a secret) holds nothing back, and using the ability settles it whatever the client said.
--
-- STANCE: the stance bar's own question (GetShapeshiftFormInfo: which form is active, and its spell). Not
-- measured in a fight on this client - so where it will not say, the last stance it did name stands until
-- the stance changes, and after that nothing is held back. Using the ability in another stance than the
-- rule names proves the rule wrong here, and it is dropped until the next reload.
------------------------------------------------------------------------
local knownAnswer = {} -- [spell] = true / false, kept until the spellbook changes; nil = not asked, or it would not say
local castProof = {}   -- [spell] = true: you used it, so you have it
local stanceOff = {}   -- [spell] = true: used outside the stance its rule names
local stance = { read = false, stale = true, id = 0, name = "" }
Reactive.gates = { notLearned = 0, wrongStance = 0, stanceUnread = 0, stanceDisproved = 0, shutByStance = 0 }
Reactive.known = {}    -- [spell] = what the client last said, for the report

knows = function(spell, name)
    if castProof[spell] then
        return true
    end
    if knownAnswer[spell] ~= nil then
        return knownAnswer[spell]
    end
    local getInfo = C_Spell and C_Spell.GetSpellInfo
    if type(getInfo) ~= "function" then
        Reactive.known[spell] = "no such call"
        return true
    end
    local ok, info = pcall(getInfo, name)
    if not ok or ns.IsSecret(info) then
        Reactive.known[spell] = ok and "secret" or "error"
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
                Reactive.known[spell] = how .. ", known: " .. (okKnown and "secret" or "error")
                return true
            end
            if answer == false then
                known = false
            end
            how = how .. ", known: " .. tostring(answer)
        end
    end
    knownAnswer[spell], Reactive.known[spell] = known, how
    return known
end

-- The stance as the client names it right now: true when it said, with `stance` brought up to date.
local function readStance()
    if type(GetNumShapeshiftForms) ~= "function" or type(GetShapeshiftFormInfo) ~= "function" then
        stance.said = "no such call"
        return false
    end
    local ok, count = pcall(GetNumShapeshiftForms)
    if not ok or ns.IsSecret(count) or type(count) ~= "number" then
        stance.said = ok and "secret" or "error"
        return false
    end
    local id, name = 0, ""
    for index = 1, count do
        local okForm, _, active, _, spellID = pcall(GetShapeshiftFormInfo, index)
        if not okForm or ns.AnySecret(active, spellID) then
            stance.said = okForm and "secret" or "error"
            return false
        end
        if active and active ~= 0 then
            id = type(spellID) == "number" and spellID or 0
            local getName = C_Spell and C_Spell.GetSpellName
            if id ~= 0 and type(getName) == "function" then
                local okName, found = pcall(getName, id)
                if okName and not ns.IsSecret(found) and type(found) == "string" then
                    name = string.lower(found)
                end
            end
            break
        end
    end
    stance.read, stance.stale, stance.id, stance.name, stance.said = true, false, id, name, "plain"
    return true
end

-- true = in the stance the rule names; false = in another; nil = the client will not say and what it last
-- said is out of date.
local function inStance(want)
    if not readStance() and (not stance.read or stance.stale) then
        return nil
    end
    return stance.id == want.id or stance.name == want.name
end

local function stanceAllows(spell, trigger)
    if not trigger.stance or stanceOff[spell] then
        return true
    end
    local answer = inStance(trigger.stance)
    if answer == nil then
        Reactive.gates.stanceUnread = Reactive.gates.stanceUnread + 1
        return true
    end
    return answer
end

------------------------------------------------------------------------
-- Was that dodge yours? (Overpower only.)
------------------------------------------------------------------------
local function inAGroup()
    if type(IsInGroup) == "function" then
        local ok, grouped = pcall(IsInGroup)
        if ok and not ns.IsSecret(grouped) then
            return grouped == true
        end
    end
    if type(GetNumGroupMembers) == "function" then
        local ok, count = pcall(GetNumGroupMembers)
        if ok and not ns.IsSecret(count) and type(count) == "number" then
            return count > 1
        end
    end
    return false -- no way to ask: treat it as solo, which is the forgiving reading
end

local function swungJustNow(at)
    local swings = ns.Swings
    if not swings or not swings.state then
        return false
    end
    -- a swing that LANDED at `at` is the one whose successor started at `at`; ranged cannot be dodged
    for _, key in ipairs({ "MH", "OH" }) do
        local state = swings.state[key]
        if state and type(state.startedAt) == "number" and math.abs(at - state.startedAt) <= YOURS_WITHIN then
            return true
        end
    end
    return false
end

local function wasMine(at)
    if not inAGroup() then
        return true, "solo"
    end
    if swungJustNow(at) then
        return true, "your swing"
    end
    if lastMeleeCastAt >= 0 and at - lastMeleeCastAt <= YOURS_WITHIN then
        return true, "your ability"
    end
    return false, "somebody else's"
end

------------------------------------------------------------------------
-- Windows
------------------------------------------------------------------------
local function note(sample)
    Reactive.samples[#Reactive.samples + 1] = sample
    while #Reactive.samples > MAX_SAMPLES do
        table.remove(Reactive.samples, 1)
    end
end

local function textureFor(name)
    local getID = C_Spell and (C_Spell.GetSpellIDForSpellIdentifier or nil)
    local getTexture = C_Spell and C_Spell.GetSpellTexture
    if type(getTexture) ~= "function" then
        return nil
    end
    local ok, texture = pcall(getTexture, name)
    if ok and not ns.IsSecret(texture) and texture ~= nil then
        return texture
    end
    if type(getID) == "function" then
        local okID, id = pcall(getID, name)
        if okID and not ns.IsSecret(id) and id then
            local okT, byID = pcall(getTexture, id)
            if okT and not ns.IsSecret(byID) then
                return byID
            end
        end
    end
    return nil
end

local function openWindow(spell, name, at, seconds, why, texture)
    serial = serial + 1
    open[spell] = {
        name = name, spell = spell, texture = texture or textureFor(name),
        startTime = at, endTime = at + seconds, total = seconds,
        serial = serial, owner = Reactive, why = why,
        timesReadable = true, -- a constant of ours, counted with our own clock
        drains = true,
        flashy = true, -- a press-it-now moment: the bar lands with a burst and breathes (UI/Bars.lua)
    }
    Reactive.stats.opened = Reactive.stats.opened + 1
    note({ spell = name, seconds = seconds, why = why, at = math.floor(at * 100) / 100 })
end

local function trackedName(spell)
    for _, tracked in ipairs(Reactive:GetTracked()) do
        if string.lower(tracked) == spell then
            return tracked
        end
    end
    return spell
end

------------------------------------------------------------------------
-- Procs (Nightfall)
------------------------------------------------------------------------
local function plainNumber(value)
    return not ns.IsSecret(value) and type(value) == "number"
end

local function inAFight()
    return type(InCombatLockdown) == "function" and InCombatLockdown() == true
end

-- The buff itself, where the client lets it be read: when it ends and how long it lasts. Nothing in a fight.
local function procAura(proc)
    local auras = C_UnitAuras
    if type(auras) ~= "table" then
        return nil
    end
    local data
    if type(auras.GetPlayerAuraBySpellID) == "function" then
        local ok, found = pcall(auras.GetPlayerAuraBySpellID, proc.buffID)
        data = ok and found or nil
    end
    if data == nil and type(auras.GetAuraDataBySpellName) == "function" then
        local ok, found = pcall(auras.GetAuraDataBySpellName, "player", proc.buff, "HELPFUL")
        data = ok and found or nil
    end
    if ns.IsSecret(data) or type(data) ~= "table" then
        return nil
    end
    local ends, length = data.expirationTime, data.duration
    if not plainNumber(ends) or not plainNumber(length) or length <= 0 then
        return nil
    end
    return ends, length
end

-- Is the spell the proc frees instant right now? true / false - or nil when the client does not say - and
-- what it said, for the report.
local function freedNow(proc)
    local getInfo = C_Spell and C_Spell.GetSpellInfo
    if type(getInfo) ~= "function" then
        return nil, "no such call"
    end
    local ok, info = pcall(getInfo, proc.frees)
    if not ok then
        return nil, "error"
    end
    if ns.IsSecret(info) then
        return nil, "secret"
    end
    if type(info) ~= "table" then
        return nil, "spell not known"
    end
    local castTime = info.castTime
    if not plainNumber(castTime) then
        return nil, "secret"
    end
    return castTime <= 0, castTime
end

local function procTexture(proc)
    local getTexture = C_Spell and C_Spell.GetSpellTexture
    if type(getTexture) == "function" then
        local ok, texture = pcall(getTexture, proc.buffID)
        if ok and not ns.IsSecret(texture) and texture ~= nil then
            return texture
        end
    end
    return textureFor(proc.frees)
end

local function procSeconds(spell, proc)
    local learned = ns.cdb and ns.cdb.procSeconds and ns.cdb.procSeconds[spell]
    return type(learned) == "number" and learned > 0 and learned or proc.seconds
end

local function said(spell)
    Reactive.procs[spell] = Reactive.procs[spell] or {}
    return Reactive.procs[spell]
end

local function checkProc(spell, proc, at)
    local window = open[spell]
    local ends, length = procAura(proc)
    if ends then
        -- readable (out of a fight): the real end, and the real length for the fights to come
        if ns.cdb then
            ns.cdb.procSeconds = ns.cdb.procSeconds or {}
            ns.cdb.procSeconds[spell] = length
        end
        ranOut[spell] = nil
        if ends <= at then
            return
        end
        if window then
            -- the same proc, now with its real times: the bar it has carries on
            window.startTime, window.endTime, window.total = ends - length, ends, length
            window.why, window.usedAt = "the buff, read", nil
        else
            openWindow(spell, trackedName(spell), ends - length, length, "the buff, read", procTexture(proc))
            open[spell].endTime = ends
        end
        said(spell).by = "the buff, read"
        return
    end
    local instant, castTime = freedNow(proc)
    said(spell).castTime = castTime
    if instant == true then
        -- a window taken for used stays aside until the cast has settled (Reactive:Get asks again then);
        -- one our own clock ended does not start over from the same proc
        if not window and not ranOut[spell] then
            openWindow(spell, trackedName(spell), at, procSeconds(spell, proc), proc.frees .. " went instant", procTexture(proc))
            said(spell).by = "cast time"
        end
    elseif instant == false or not inAFight() then
        -- the spell has its cast time again - or, out of a fight, the aura list had no such buff
        ranOut[spell] = nil
        if window then
            open[spell] = nil
            if not window.usedAt then
                Reactive.stats.procGone = Reactive.stats.procGone + 1
            end
        end
    end
end

local function checkProcs()
    local at
    for spell, proc in pairs(PROCS) do
        if isTracked(spell) then
            at = at or now()
            checkProc(spell, proc, at)
        end
    end
end

-- UNIT_COMBAT: the whole of the trigger. Every field may be secret; the guard comes first.
local function onUnitCombat(_, unit, action)
    if ns.AnySecret(unit, action) then
        Reactive.stats.secretEvents = Reactive.stats.secretEvents + 1
        return
    end
    if type(unit) ~= "string" or type(action) ~= "string" or not Reactive:HasTracked() then
        return
    end
    local at = now()
    for spell, trigger in pairs(TRIGGERS) do
        if trigger.victim == unit and trigger.actions[action] and isTracked(spell) then
            local name = trackedName(spell)
            if not knows(spell, name) then
                Reactive.gates.notLearned = Reactive.gates.notLearned + 1
            elseif not stanceAllows(spell, trigger) then
                Reactive.gates.wrongStance = Reactive.gates.wrongStance + 1
            else
                local mine, why = true, unit == "player" and "you " .. string.lower(action) .. "d" or "target dodged"
                if trigger.mine then
                    mine, why = wasMine(at)
                end
                if mine then
                    openWindow(spell, name, at, trigger.seconds, why)
                else
                    Reactive.stats.notYours = Reactive.stats.notYours + 1
                end
            end
        end
    end
end

-- Your own casts: a melee ability marks the moment (for attribution), and using the reactive ability
-- itself closes its window.
local function onCast(_, _, _, spellID)
    if ns.IsSecret(spellID) or type(spellID) ~= "number" then
        return
    end
    lastMeleeCastAt = now()
    local getName = C_Spell and C_Spell.GetSpellName
    if type(getName) ~= "function" then
        return
    end
    local ok, name = pcall(getName, spellID)
    if not ok or ns.IsSecret(name) or type(name) ~= "string" then
        return
    end
    local spell = string.lower(name)
    if open[spell] then
        open[spell] = nil
        Reactive.stats.closedByUse = Reactive.stats.closedByUse + 1
    end
    local trigger = TRIGGERS[spell]
    if trigger then
        -- you used it: you have it, whatever the client said - and if the stance named right now is not
        -- the one the rule asks for, the rule is wrong on this client
        if not castProof[spell] then
            castProof[spell] = true
            if knownAnswer[spell] == false then
                knownAnswer[spell] = nil
                Reactive.known[spell] = (Reactive.known[spell] or "") .. "; used all the same"
                ns:Fire("BARS_CHANGED")
            end
        end
        if trigger.stance and not stanceOff[spell] and readStance()
            and not (stance.id == trigger.stance.id or stance.name == trigger.stance.name) then
            stanceOff[spell] = true
            Reactive.gates.stanceDisproved = Reactive.gates.stanceDisproved + 1
        end
    end
    -- the spell a proc frees went off: its bar steps aside (see USED_SETTLE)
    for key, proc in pairs(PROCS) do
        local window = open[key]
        if window and not window.usedAt and string.lower(proc.frees) == spell then
            window.usedAt = now()
            Reactive.stats.closedByUse = Reactive.stats.closedByUse + 1
        end
    end
end

ns:On("UNIT_COMBAT", onUnitCombat)
ns:OnPlayerUnit("UNIT_SPELLCAST_SUCCEEDED", onCast)
-- A proc is looked for whenever the player's auras move (the event still comes in a fight, with a payload
-- nobody may read), when what is usable changes, when a fight ends and the buff can be read, and when the
-- client lights or dims a button - where it has such a thing for this proc.
ns:OnPlayerUnit("UNIT_AURA", checkProcs)
for _, event in ipairs({ "SPELL_UPDATE_USABLE", "PLAYER_REGEN_ENABLED", "PLAYER_ENTERING_WORLD",
    "SPELL_ACTIVATION_OVERLAY_GLOW_SHOW", "SPELL_ACTIVATION_OVERLAY_GLOW_HIDE" }) do
    ns:On(event, checkProcs)
end
-- What you have learned is asked again when the spellbook changes.
ns:On("SPELLS_CHANGED", function()
    local was = knownAnswer
    knownAnswer = {}
    for spell, answer in pairs(was) do
        if answer == false and isTracked(spell) and knows(spell, trackedName(spell)) then
            ns:Fire("BARS_CHANGED") -- learned since: its row comes in
            break
        end
    end
end)
-- The stance changed: a window whose ability asks for the stance you just left shuts with it. Where the
-- client will not name the new stance, what it said before is out of date from here on.
local function onStance()
    if not readStance() then
        stance.stale = true
        return
    end
    for spell, window in pairs(open) do
        local trigger = TRIGGERS[spell]
        if trigger and trigger.stance and not stanceOff[spell]
            and not (stance.id == trigger.stance.id or stance.name == trigger.stance.name) then
            open[spell] = nil
            Reactive.gates.shutByStance = Reactive.gates.shutByStance + 1
        end
    end
end
for _, event in ipairs({ "UPDATE_SHAPESHIFT_FORM", "UPDATE_SHAPESHIFT_FORMS", "PLAYER_ENTERING_WORLD" }) do
    ns:On(event, onStance)
end
ns:On("PLAYER_TARGET_CHANGED", function()
    -- an Overpower window belongs to the mob that dodged; a new target has not
    if open["overpower"] then
        open["overpower"] = nil
    end
end)

------------------------------------------------------------------------
-- What the bars ask for
------------------------------------------------------------------------
function Reactive:Get(slot, at)
    local spellName = self:SpellForSlot(slot)
    if not spellName then
        return nil
    end
    at = at or now()
    local spell = string.lower(spellName)
    local window = open[spell]
    if not window then
        return nil
    end
    if at > window.endTime then
        open[spell] = nil
        Reactive.stats.expired = Reactive.stats.expired + 1
        if PROCS[spell] then
            ranOut[spell] = true
        end
        return nil
    end
    if window.usedAt then
        -- taken for used when the freed spell went off: aside while that settles, then the client is asked
        -- once - still instant means the cast did not take the proc, and the bar is back as it was
        if at - window.usedAt < USED_SETTLE then
            return nil
        end
        if freedNow(PROCS[spell]) ~= true then
            open[spell] = nil
            return nil
        end
        window.usedAt = nil
        Reactive.stats.closedByUse = Reactive.stats.closedByUse - 1
    end
    return window
end

function Reactive:GetProgress(window, at)
    local total = window.endTime - window.startTime
    local remaining = math.min(total, math.max(0, window.endTime - at))
    if total <= 0 then
        return 0, 0
    end
    return remaining / total, remaining
end

function Reactive:ReportPath(window, path, seconds)
    window.path, window.reported = path, seconds
end

function Reactive:Report()
    local running = {}
    for spell, window in pairs(open) do
        running[#running + 1] = window.name or spell
    end
    local ruleDropped = {}
    for spell in pairs(stanceOff) do
        ruleDropped[#ruleDropped + 1] = spell
    end
    return { tracked = self:GetTracked(), running = running, stats = self.stats,
        yoursWithin = YOURS_WITHIN, procs = self.procs, procSeconds = ns.cdb and ns.cdb.procSeconds or nil,
        -- what held a window back: not learned, the wrong stance - and what the client said to each question
        gates = self.gates, known = self.known,
        stance = { said = stance.said or "never asked", id = stance.id, name = stance.name,
            read = stance.read, stale = stance.stale, ruleDropped = ruleDropped } }
end

------------------------------------------------------------------------
-- Commands
------------------------------------------------------------------------
ns:RegisterCommand("react", "which reactive abilities get a bar (Overpower, Revenge, Mongoose Bite, Counterattack, Riposte, Nightfall): '/fct react' lists, 'add <name>', 'remove <name>', 'reset'", function(rest)
    local what, name = string.match(rest or "", "^%s*(%S*)%s*(.-)%s*$")
    what = string.lower(what or "")
    if (what == "add" or what == "remove") and name ~= "" then
        if what == "add" and not TRIGGERS[string.lower(name)] and not PROCS[string.lower(name)] then
            ns:Print("'" .. name .. "' is not one this addon knows how to open a window for. It knows: "
                .. "Overpower, Revenge, Mongoose Bite, Counterattack, Riposte, Nightfall.")
            return
        end
        local list = {}
        for _, tracked in ipairs(Reactive:GetTracked()) do
            if string.lower(tracked) ~= string.lower(name) then
                list[#list + 1] = tracked
            end
        end
        if what == "add" then
            if #list >= Reactive.MAX_SLOTS then
                ns:Print("that is already " .. Reactive.MAX_SLOTS .. ", which is as many bars as there are - remove one first.")
                return
            end
            list[#list + 1] = name
        end
        ns.cdb.reactive = list
        ns:Fire("BARS_CHANGED")
    elseif what == "reset" then
        ns.cdb.reactive = nil
        ns:Fire("BARS_CHANGED")
    elseif what ~= "" then
        ns:Print("usage: /fct react | add <name> | remove <name> | reset")
        return
    end

    local tracked = Reactive:GetTracked()
    ns:Print("reactive bars track:", #tracked > 0 and table.concat(tracked, ", ")
        or "nothing (so they take no rows) - /fct react add <name>")
    local s = Reactive.stats
    ns:Print(string.format("windows opened %d, closed by using the ability %d, ran out %d, "
        .. "target dodges judged somebody else's %d, secret events %d, procs that fell off %d.",
        s.opened, s.closedByUse, s.expired, s.notYours, s.secretEvents, s.procGone))
    local g = Reactive.gates
    if g.notLearned + g.wrongStance + g.shutByStance > 0 then
        ns:Print(string.format("held back: %d for an ability you have not learned, %d for the wrong stance; "
            .. "%d shut when you left the stance.", g.notLearned, g.wrongStance, g.shutByStance))
    end
end)
