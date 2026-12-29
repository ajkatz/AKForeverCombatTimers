-- Dots: how much longer your damage-over-time spells have to run on what you are fighting - Flame Shock,
-- Serpent Sting, Shadow Word: Pain and the like.
--
-- WHY THIS IS EASIER THAN THE BUFF BAR. A buff of yours cannot be found in a fight at all on this client
-- (see the note at the top of Buffs.lua: the aura lookup returns nothing and the instance ids raise), so
-- Slice and Dice has to be estimated from combo points through a curve the client evaluates for us, and
-- the result is a bar with no numbers on it. A DoT needs none of that machinery, because its duration is
-- a CONSTANT WE ALREADY KNOW. Your own casts are never secret - UNIT_SPELLCAST_SUCCEEDED names the spell
-- - so a cast plus a known duration is a real countdown with real numbers, whatever the client will or
-- will not say about the aura itself.
--
-- The aura is still read when it can be, because it is the truth and this is only arithmetic: a readable
-- aura corrects the clock, and it also TEACHES the duration for that spell, which is how ranks, talents
-- and anything else that stretches a DoT get accounted for without a table of every case.
--
-- WHOSE DOTS, ON WHAT. Only yours, and only ones you asked for. State is kept per enemy GUID, so a mob
-- you DoTted a minute ago still has its timers when you target it again, while the bars themselves only
-- ever show your current target.
local _, ns = ...

local Dots = {}
ns.Dots = Dots

Dots.MAX_SLOTS = 4 -- how many DoTs can have a bar of their own

local CLASS_DEFAULTS = {
    SHAMAN = { "Flame Shock" },
    HUNTER = { "Serpent Sting" },
    -- Devouring Plague is every race's on Forever, but not every priest's: its row is for those who learned it (LEARNED_RANKS)
    PRIEST = { "Shadow Word: Pain", "Devouring Plague" },
    -- Bane of Agony is Forever's name for Curse of Agony; Siphon Life is a talent: its row is for those who have it (LEARNED_RANKS)
    WARLOCK = { "Corruption", "Immolate", "Bane of Agony", "Siphon Life" },
    DRUID = { "Moonfire", "Rip" },
    ROGUE = { "Rupture" },
    WARRIOR = { "Rend" },
}

-- Spells whose length the combo points spent on them decide. These never take a duration from the table
-- above and never keep a learned one, because the next cast may have been bought with fewer points.
--
-- NOTE ON THE NUMBERS: seconds per combo point, one to five. A readable aura overrides them the moment
-- there is one, so these only decide the length of a bar drawn in a fight - worth checking in game.
local COMBO_SECONDS = {
    ["rupture"] = { 8, 10, 12, 14, 16 },
    ["rip"] = { 12, 12, 12, 12, 12 },
}

-- Seconds a DoT runs, by spell name in lower case: the length of its top ranks (two spells run for less
-- at low ranks, see RANK_SECONDS). Only spells whose duration is FIXED belong here: anything that varies
-- with combo points or talents is left out on purpose and waits to be taught by a readable aura, because
-- a confident wrong number on a timer is worse than no bar.
local DURATIONS = {
    ["flame shock"] = 12,
    ["serpent sting"] = 15,
    ["shadow word: pain"] = 18,
    ["devouring plague"] = 24, -- all six ranks (the client's spell tables, build 71619); cast in Shadowform, so never out of a fight
    ["corruption"] = 18,      -- ranks 3 and up; ranks 1 and 2 run for less, see RANK_SECONDS
    ["immolate"] = 15,
    ["bane of agony"] = 24,   -- Forever renamed Curse of Agony (and Curse of Doom: Bane of Doom)
    ["curse of agony"] = 24,
    ["siphon life"] = 30,     -- all four ranks (the client's spell tables, build 71037)
    ["moonfire"] = 12,
    ["rend"] = 21,            -- ranks 5 and up; ranks 1 to 4 run for less, see RANK_SECONDS
}

-- The low ranks that run for less than the name says, by spell id, since the name is the same: Classic's
-- lengths, which Forever keeps (Corruption measured in game at 12 and 15 seconds, 2026-10-06).
local RANK_SECONDS = {
    [172] = 12, [6222] = 15,                          -- Corruption ranks 1 and 2 (18 from rank 3)
    [772] = 9, [6546] = 12, [6547] = 15, [6548] = 18, -- Rend ranks 1 to 4 (21 from rank 5)
}

-- The school of each DoT's damage as UNIT_COMBAT reports it (1 physical, 2 holy, 4 fire, 8 nature, 16 frost,
-- 32 shadow, 64 arcane), to tell the target's word on OUR cast from a swing landing at the same moment.
-- The bleeds are physical, like a white swing, so a miss of theirs cannot be told apart: no landing check.
local SCHOOL = {
    ["flame shock"] = 4, ["immolate"] = 4,
    ["serpent sting"] = 8,
    ["shadow word: pain"] = 32, ["devouring plague"] = 32, ["corruption"] = 32, ["bane of agony"] = 32, ["curse of agony"] = 32,
    ["siphon life"] = 32,
    ["moonfire"] = 64,
    ["rend"] = 1, ["rupture"] = 1, ["rip"] = 1, ["garrote"] = 1,
}
local LANDING_SECONDS = 1 -- how long after a cast the target's word on it is waited for (it comes with the cast's own packet)
local MISSED = { MISS = true, DODGE = true, PARRY = true, RESIST = true, IMMUNE = true, EVADE = true, DEFLECT = true, REFLECT = true }
-- a WOUND of nothing is a miss unless marked ABSORB or BLOCK (Blizzard's CombatFeedback.lua reads it the same
-- way: no amount and no such flag draws "Miss"); an absorbed or blocked cast still lands its DoT
local LANDED_FLAGS = { ABSORB = true, BLOCK = true }

local KEEP_ENEMIES = 12   -- mobs worth remembering at once; a pull, not a raid night
local GONE_AFTER = 60     -- an enemy nothing has happened to for this long is forgotten

local applied = {}        -- [key] = { [spell] = entry }, the key a target's GUID or a stand-in for it (see retarget)
local appliedCount = 0
local targetKey           -- what the current target's DoTs are filed under; nil without a target
local standIns = 0        -- stand-in keys handed out so far
local learned = {}        -- [spell id] = seconds, taught by a readable aura - per id, since the ranks of Corruption and
                          -- Rend run for different times; [name] = seconds only when the aura carried no id
local learnedNames = {}   -- [spell id] = the name in lower case, for the report
-- [spell] = { [seconds] = times seen }. Only for the combo-point spells, whose per-point table is the
-- one thing in here that was believed rather than measured. The durations a real aura hands over ARE
-- that table, gathered a cast at a time.
local observed = {}
local serial = 0

Dots.samples = {}         -- for /fct diag
Dots.stats = { droppedDead = 0, droppedGone = 0, standIns = 0, skipped = 0, landed = 0, notLanded = 0, landingUnknown = 0 }
local MAX_SAMPLES = 12

local function now()
    return GetTime and GetTime() or 0
end

------------------------------------------------------------------------
-- What is tracked: spell NAMES, because ranks have different ids
------------------------------------------------------------------------
-- Forever's names for spells a list may still hold under the Classic ones
local RENAMED = { ["curse of agony"] = "Bane of Agony", ["curse of doom"] = "Bane of Doom" }

function Dots:GetTracked()
    local saved = ns.cdb and ns.cdb.dots
    if type(saved) == "table" then
        for index, name in ipairs(saved) do
            local renamed = type(name) == "string" and RENAMED[string.lower(name)]
            if renamed then
                saved[index] = renamed
            end
        end
        return saved
    end
    return CLASS_DEFAULTS[ns.playerClass or ""] or {}
end

function Dots:HasTracked()
    return #self:GetTracked() > 0
end

-- which tracked spell a bar slot belongs to. Fixed by POSITION in the tracked list rather than by what
-- happens to be running, so a bar never swaps out from under you mid-fight.
function Dots:SpellForSlot(slot)
    return self:GetTracked()[slot]
end

-- A DoT not everyone of the class has, in the class's own list - a talent (Siphon Life), or a spell learned
-- late and used by one kind of priest (Devouring Plague): its row is for the character who has it.
-- A tracked DoT keeps a row whether it is running or not, so without this every warlock would carry an
-- empty one for Siphon Life. The client is asked by rank id; one that will not say (no such function, or a
-- secret) leaves the row in place, and a cast of the spell settles it for good. A list you made yourself is
-- never second-guessed: what you added has its row.
local LEARNED_RANKS = {
    ["siphon life"] = { 18265, 18879, 18880, 18881 },
    ["devouring plague"] = { 2944, 19276, 19277, 19278, 19279, 19280 },
}
local talentKnown = {} -- [spell] = true / false, kept until the spellbook changes; nil = not asked yet
local talentCast = {}  -- [spell] = true once it was cast: proof that outlasts anything the client says, until a reload

local function hasTalent(spell)
    local ranks = LEARNED_RANKS[spell]
    if not ranks or talentCast[spell] then
        return true
    end
    if talentKnown[spell] ~= nil then
        return talentKnown[spell]
    end
    local ask = type(IsPlayerSpell) == "function" and IsPlayerSpell or (type(IsSpellKnown) == "function" and IsSpellKnown) or nil
    if not ask then
        return true
    end
    local known = false
    for _, id in ipairs(ranks) do
        local ok, answer = pcall(ask, id)
        if not ok or ns.IsSecret(answer) then
            return true -- it will not say just now: ask again next time
        end
        if answer == true then
            known = true
            break
        end
    end
    talentKnown[spell] = known
    return known
end

function Dots:SlotLabel(key)
    local slot = tonumber(string.match(key or "", "^DOT(%d+)$"))
    local name = slot and self:SpellForSlot(slot) or nil
    if name and not (ns.cdb and type(ns.cdb.dots) == "table") and not hasTalent(string.lower(name)) then
        return nil
    end
    return name
end

------------------------------------------------------------------------
-- The enemy under consideration
------------------------------------------------------------------------
local function guidOf(unit)
    local ok, guid = pcall(UnitGUID, unit)
    if not ok or ns.IsSecret(guid) or type(guid) ~= "string" or guid == "" then
        return nil -- nothing to file it under, so nothing is filed: better than guessing whose it was
    end
    return guid
end

local function forget(guid)
    if applied[guid] then
        applied[guid] = nil
        appliedCount = appliedCount - 1
    end
end

local function prune(at)
    local cutoff = at - GONE_AFTER
    for guid, spells in pairs(applied) do
        local latest = 0
        for _, entry in pairs(spells) do
            if entry.endTime > latest then
                latest = entry.endTime
            end
        end
        if latest < cutoff then
            forget(guid)
        end
    end
end

local function bucket(guid)
    local spells = applied[guid]
    if spells then
        return spells
    end
    if appliedCount >= KEEP_ENEMIES then
        prune(now())
    end
    if appliedCount >= KEEP_ENEMIES then
        return nil -- a pull this size is not what these bars are for
    end
    spells = {}
    applied[guid], appliedCount = spells, appliedCount + 1
    return spells
end

------------------------------------------------------------------------
-- How long it runs: what an aura taught us, else what we know, else nothing
------------------------------------------------------------------------
-- the length you gave a spell yourself ('/fct dot add <spell> <seconds>'): for a spell the table does not
-- list and no aura can teach - one that is only ever cast in a fight, where auras are shut - and the last
-- word on any other, since it was said on purpose
local function givenSeconds(spell)
    local given = ns.cdb and ns.cdb.dotSeconds
    local seconds = type(given) == "table" and given[spell] or nil
    return type(seconds) == "number" and seconds > 0 and seconds or nil
end

local function durationFor(spell, spellID)
    if COMBO_SECONDS[spell] then
        return nil -- bought with points nobody can read: no fixed answer exists to give
    end
    local given = givenSeconds(spell)
    if given then
        return given
    end
    if spellID then
        return learned[spellID] or RANK_SECONDS[spellID] or learned[spell] or DURATIONS[spell]
    end
    return learned[spell] or DURATIONS[spell]
end

local function note(sample)
    Dots.samples[#Dots.samples + 1] = sample
    while #Dots.samples > MAX_SAMPLES do
        table.remove(Dots.samples, 1)
    end
end

-- a tracked spell was cast and no bar came of it: why, in the log, for the first dozen times
local skippedLogged = 0
local function skip(why, spellID)
    Dots.stats.skipped = (Dots.stats.skipped or 0) + 1
    if skippedLogged < 12 then
        skippedLogged = skippedLogged + 1
        ns:Log("dot_skipped", { why = why, spell = spellID })
    end
end

-- DID IT LAND? A cast that succeeded may still have been resisted (seen in game 2026-10-16: a resisted
-- Flame Shock drew a twelve-second bar). The combat log is shut to addons, but UNIT_COMBAT is not: it names
-- what just happened to the target - WOUND with an amount and a school, or a RESIST / IMMUNE / MISS - and
-- it comes in the same breath as the cast's success. So for a second after a cast the target's word is
-- waited for: a miss in the spell's school takes the bar down again; damage of that school marks it landed;
-- anything of another school is a swing or somebody else's spell and says nothing. No word within the
-- second leaves the bar as it was. One cast is in question at a time - the next cast settles the last.
local landing -- { key, spell, serial, school, deadline }
local lookBack -- (defined with the UNIT_COMBAT handler below) the words of the last half second, weighed at once
Dots.landingSamples = {} -- the first UNIT_COMBAT events seen while a cast's landing was in question, each with its verdict
local LANDING_SAMPLES_MAX = 16
-- ... and the last few casts whose landing was in question, each with the words it was given and how it
-- ended: after a miss that kept its bar, '/fct diag' shows what the client said (or that it said nothing)
Dots.landingCasts = {}
local LANDING_CASTS_MAX, LANDING_WORDS_MAX = 12, 8

local function plainOr(value, fallback)
    if ns.IsSecret(value) then
        return "<secret>"
    end
    if value == nil then
        return fallback
    end
    return value
end

-- the kind of a key, spelt out (keyKind proper is defined further down: a plain pattern does here)
local function kindOf(key)
    if type(key) ~= "string" then
        return "?"
    end
    return string.match(key, "^(target)#") or string.match(key, "^(plate):") or string.match(key, "^(name):") or "guid"
end

local function noteLanding(unit, action, flagText, amount, school, verdict, spell, kind)
    if #Dots.landingSamples >= LANDING_SAMPLES_MAX then
        return
    end
    Dots.landingSamples[#Dots.landingSamples + 1] = {
        t = math.floor(now() * 1000) / 1000, spell = spell or "?", verdict = verdict, key = kind or "?",
        unit = plainOr(unit, "?"), action = plainOr(action, "?"), flag = plainOr(flagText, ""), amount = plainOr(amount, "?"), school = plainOr(school, "?"),
    }
end

local function settleLanding(at)
    if landing and at > landing.deadline then
        Dots.stats.landingUnknown = Dots.stats.landingUnknown + 1
        landing.record.outcome = #landing.record.words == 0 and "no word within the second" or "no verdict in the words"
        landing = nil
    end
end

local function armLanding(key, spell, entry, at)
    settleLanding(at)
    if SCHOOL[spell] == 1 then
        return -- a bleed: its miss looks exactly like a white swing's
    end
    local record = { t = math.floor(at * 1000) / 1000, spell = spell, key = kindOf(key), words = {}, outcome = "open",
        combat = type(InCombatLockdown) == "function" and InCombatLockdown() and true or false }
    Dots.landingCasts[#Dots.landingCasts + 1] = record
    if #Dots.landingCasts > LANDING_CASTS_MAX then
        table.remove(Dots.landingCasts, 1)
    end
    landing = { key = key, spell = spell, serial = entry.serial, school = SCHOOL[spell], deadline = at + LANDING_SECONDS, record = record }
    if lookBack then
        lookBack(at)
    end
end

-- A DoT of ours landed, and we know when it must end
local function start(guid, spell, name, texture, at, seconds, source)
    local spells = bucket(guid)
    if not spells then
        return nil
    end
    serial = serial + 1
    spells[spell] = {
        name = name, texture = texture, spell = spell,
        startTime = at, endTime = at + seconds, total = seconds,
        serial = serial, source = source, owner = Dots,
        timesReadable = true, -- the whole point: these are our numbers, not the client's secrets
    }
    note({ spell = name, seconds = seconds, source = source, guid = guid ~= nil })
    if source == "cast" then
        armLanding(guid, spell, spells[spell], at)
    end
    return spells[spell]
end

-- A finisher DoT in a fight: the length is secret, so the bar is given secret bounds and fed a plain
-- clock. Right length, no numbers - the same bargain the buff bar strikes for Slice and Dice.
local function startSecret(guid, spell, name, texture, at, bound, longest)
    local spells = bucket(guid)
    if not spells then
        return nil
    end
    serial = serial + 1
    spells[spell] = {
        name = name, texture = texture, spell = spell,
        startTime = at, giveUpAt = at + longest + 1,
        serial = serial, source = "combo points", owner = Dots,
        timesReadable = false, -- nobody may read this length, only show it
        estimated = true,
        drains = true,
        secretStart = bound, secretEnd = 0,
        clock = function(when) return -(when - at) end,
    }
    note({ spell = name, seconds = "secret", source = "combo points", guid = guid ~= nil })
    return spells[spell]
end

------------------------------------------------------------------------
-- Reading the real aura. Every answer may be secret; none is looked at before ns.IsSecret cleared it.
------------------------------------------------------------------------
local function readAura(aura)
    if ns.IsSecret(aura) or type(aura) ~= "table" then
        return nil
    end
    local duration, expires = aura.duration, aura.expirationTime
    local icon, name, spellID = aura.icon, aura.name, aura.spellId
    if ns.AnySecret(duration, expires, icon, name)
        or type(duration) ~= "number" or type(expires) ~= "number" or duration <= 0
        or type(name) ~= "string" then
        return nil
    end
    if ns.IsSecret(spellID) or type(spellID) ~= "number" then
        spellID = nil
    end
    return { name = name, total = duration, endTime = expires, texture = icon, spellID = spellID }
end

-- One answer from the client, or nil when the call failed, the function is missing, or the answer is a
-- secret. (This addon has no shared Readable helper; the tooltip addon does, and this was first written
-- as if they shared one.)
local function readable(fn, ...)
    if type(fn) ~= "function" then
        return nil
    end
    local ok, value = pcall(fn, ...)
    if not ok or ns.IsSecret(value) then
        return nil
    end
    return value
end

-- WHAT THE TARGET'S DOTS ARE FILED UNDER. Its GUID when the client gives it - and in a fight the client
-- does not: measured 2026-10-06 on build 70235, UnitGUID("target") is a secret there, and every DoT cast
-- in a fight went nowhere (a "do not guess" that left the bars empty exactly where they are wanted). So
-- the key is taken when the target is TAKEN and kept until the target changes: the GUID if it is readable
-- then, else a stand-in that means "this target, whoever it is". A pull's Corruption (GUID in hand) and the
-- fight's Immolate (GUID secret) land in one bucket because the key did not move. What a stand-in cannot
-- do is recognise a mob you tab back to in a fight: that gets a fresh stand-in, and its bars return with
-- the next cast on it.
-- WHO THE TARGET IS WHEN THE GUID IS A SECRET. The API docs of this client mark UnitGUID "secret when the
-- unit's identity is restricted" - a fight - but not UnitLevel, UnitClassification, UnitExists, nor the
-- nameplate frame of a unit (C_NamePlate.GetNamePlateForUnit). A mob keeps its nameplate frame while the
-- plate is up, so the frame's name ("NamePlate3", with the level and, when readable, the name beside it)
-- is a key that survives tabbing away and back in a fight. Without a plate the name and level must do
-- (two mobs of one name share their bars), and without a readable name a stand-in: "this target".
local function weakKeyOf(unit)
    local getPlate = type(C_NamePlate) == "table" and C_NamePlate.GetNamePlateForUnit or nil
    if type(getPlate) == "function" then
        local ok, frame = pcall(getPlate, unit)
        if ok and type(frame) == "table" and not ns.IsSecret(frame) then
            local frameName = readable(frame.GetName, frame)
            if type(frameName) == "string" then
                return "plate:" .. frameName .. "|" .. tostring(readable(UnitLevel, unit)) .. "|" .. tostring(readable(UnitName, unit))
            end
        end
    end
    local name = readable(UnitName, unit)
    if type(name) == "string" and name ~= "" then
        return "name:" .. name .. "|" .. tostring(readable(UnitLevel, unit))
    end
    return nil
end

-- what a weak key stood for once the GUID could be read: [weak key] = GUID, so a mob whose DoT was filed
-- under its GUID at the pull is found again under its plate in the fight
local aliases = {}
local retargetsLogged = 0

local function keyKind(key)
    if not key then
        return "none"
    elseif string.find(key, "^target#") then
        return "stand-in"
    elseif string.find(key, "^plate[:#]") then
        return "plate"
    elseif string.find(key, "^name:") then
        return "name"
    end
    return "guid"
end

-- WHICH NAMEPLATE IS THE TARGET'S. Measured by its effect, 2026-11-21: with enemy nameplates on, two mobs
-- of one name shared one set of bars in a fight. The docs say why: C_NamePlate.GetNamePlateForUnit takes a
-- nameplate token ("UnitTokenNamePlate"), so asking it for "target" gives nothing on this client and the
-- name was all that was left. So the plates are followed by their own events instead: every plate that
-- comes up gets a number (and, out of a fight, its GUID is written down beside it), and the target is
-- matched to one of them:
--   1. the client says so: UnitIsUnit("target", token) - documented "secret when unit comparison is
--      restricted", so it may refuse in a fight;
--   2. it is the only plate up with the target's name and level;
--   3. a hit lands on "target" and on exactly one plate in the same instant (UNIT_COMBAT comes once under
--      every token that points at the mob, readable in a fight) - until then the target is "this target":
--      what is cast on it shows, and nothing is borrowed from another mob of its name.
-- A target none of this can place gets no other mob's bars. /fct diag says which way each swap went.
local plates = {}           -- [token] = { serial = n, guid = the GUID read as the plate came up, if any }
local plateSerial, platesKnown = 0, 0
local targetGuessed = false -- the key came from "the only plate of that name": a hit may still correct it
local comparison = "never asked"
local TRACE_MAX = 16
Dots.targetTrace = {}
local heard = { at = -1, target = nil, plates = {} } -- the UNIT_COMBAT words of one instant

local function traceTarget(route, same)
    local trace = Dots.targetTrace
    trace[#trace + 1] = { route = route, kind = keyKind(targetKey), plates = platesKnown, same = same,
        fight = (type(InCombatLockdown) == "function" and InCombatLockdown()) and true or nil }
    while #trace > TRACE_MAX do
        table.remove(trace, 1)
    end
end

local function plateKey(token)
    local plate = plates[token]
    return plate and (plate.guid or ("plate#" .. plate.serial)) or nil
end

local function plateRemoved(token)
    local plate = (not ns.IsSecret(token)) and plates[token] or nil
    if not plate then
        return
    end
    forget("plate#" .. plate.serial) -- the mob died or left: the number is never given again
    plates[token] = nil
    platesKnown = platesKnown - 1
end

local function plateAdded(token)
    if ns.IsSecret(token) or type(token) ~= "string" then
        return
    end
    plateRemoved(token) -- a token handed on without a word of the mob that had it
    plateSerial = plateSerial + 1
    plates[token] = { serial = plateSerial, guid = guidOf(token) }
    platesKnown = platesKnown + 1
end

-- the plate of the target, how it was found - or nil, why not, and how many plates carry its name
local function plateOfTarget()
    local name, level = readable(UnitName, "target"), readable(UnitLevel, "target")
    local same, sameToken, compared = 0, nil, false
    for token in pairs(plates) do
        local ok, is = pcall(UnitIsUnit, "target", token)
        if ok and ns.IsSecret(is) then
            comparison = "secret"
        elseif ok and type(is) == "boolean" then
            comparison, compared = "plain", true
            if is then
                return token, "the client says which plate"
            end
        end
        if type(name) == "string" and readable(UnitName, token) == name and readable(UnitLevel, token) == level then
            same, sameToken = same + 1, token
        end
    end
    if compared then
        return nil, "no plate is the target's", same -- the client compared, and it is none of them
    end
    if same == 1 then
        return sameToken, "the only plate of that name", same
    end
    return nil, same > 1 and "several plates of that name" or "no plate of that name", same
end

-- what was filed under one key now belongs under another (a stand-in that was placed): newer casts win
local function moveBucket(from, to)
    local spells = applied[from]
    if not spells then
        return
    end
    if not applied[to] then
        applied[to], applied[from] = spells, nil
    else
        for spell, entry in pairs(spells) do
            applied[to][spell] = entry
        end
        forget(from)
    end
end

-- The instant is over: did a hit land on the target and on exactly one plate together? Then that plate is
-- the target's - if the target was still unplaced, or placed by its name alone.
local function settleHeard()
    local action = heard.target
    if not action then
        return
    end
    heard.target = nil
    local found, count = nil, 0
    for token, said in pairs(heard.plates) do
        if said == action and plates[token] then
            found, count = token, count + 1
        end
    end
    if count ~= 1 then
        return
    end
    local key = plateKey(found)
    if key == targetKey then
        targetGuessed = false -- confirmed
        return
    end
    local unplaced = keyKind(targetKey) == "stand-in"
    if not unplaced and not targetGuessed then
        return
    end
    if unplaced then
        moveBucket(targetKey, key)
    end
    if landing and landing.key == targetKey then
        landing.key = key
    end
    targetKey, targetGuessed = key, false
    traceTarget("a hit on the target and on one plate together")
end

local function hear(unit, action, at)
    if not targetKey or ns.AnySecret(unit, action) or type(unit) ~= "string" then
        return
    end
    if at ~= heard.at then
        settleHeard()
        heard.at, heard.target, heard.plates = at, nil, {}
    end
    if unit == "target" then
        if targetGuessed or keyKind(targetKey) == "stand-in" then
            heard.target = action
        end
    elseif plates[unit] then
        heard.plates[unit] = action
    end
end

local function retarget()
    local guid, weak = guidOf("target"), weakKeyOf("target")
    local route, same
    heard.target, targetGuessed = nil, false -- a hit heard before the swap was the last target's
    if guid then
        targetKey, route = guid, "its GUID"
        if weak then
            aliases[weak] = guid
        end
    elseif readable(UnitExists, "target") == false then
        targetKey = nil -- no target at all
    elseif weak and keyKind(weak) == "plate" then
        targetKey, route = aliases[weak] or weak, "its nameplate frame"
    else
        local token
        if platesKnown > 0 then
            token, route, same = plateOfTarget()
        end
        if token then
            targetKey = plateKey(token)
            targetGuessed = route == "the only plate of that name"
        elseif platesKnown == 0 and weak then
            targetKey, route = aliases[weak] or weak, "its name (no nameplates up)"
        else
            standIns = standIns + 1
            targetKey = "target#" .. standIns
            Dots.stats.standIns = (Dots.stats.standIns or 0) + 1
            route = route or "nothing to tell it by"
        end
    end
    if targetKey then
        traceTarget(route, same)
    end
    if retargetsLogged < 12 and targetKey then
        retargetsLogged = retargetsLogged + 1
        ns:Log("dot_target", { key = keyKind(targetKey), aliased = (weak ~= nil and aliases[weak] ~= nil) or nil })
    end
end

-- Before the key is used: should the client now give a GUID that is not the key, the key follows it. A
-- weak key or a stand-in whose target can be read again (the fight is over) grows into the GUID, bars and
-- all; a GUID that simply differs is a target change the event has not told us of yet.
local function syncTarget()
    local guid = guidOf("target")
    if not guid or guid == targetKey then
        return
    end
    if targetKey and keyKind(targetKey) ~= "guid" then
        if applied[targetKey] and not applied[guid] then
            applied[guid], applied[targetKey] = applied[targetKey], nil
        end
        if keyKind(targetKey) ~= "stand-in" then
            aliases[targetKey] = guid
        end
        if landing and landing.key == targetKey then
            landing.key = guid
        end
    end
    targetKey = guid
end

-- a plate that goes (the mob died or left) takes the bars filed under it, and what the plate stood for
local function plateGone(token)
    local getPlate = type(C_NamePlate) == "table" and C_NamePlate.GetNamePlateForUnit or nil
    if type(getPlate) ~= "function" or ns.IsSecret(token) or type(token) ~= "string" then
        return
    end
    local ok, frame = pcall(getPlate, token)
    local frameName = ok and type(frame) == "table" and not ns.IsSecret(frame) and readable(frame.GetName, frame) or nil
    if type(frameName) ~= "string" then
        return
    end
    local prefix = "plate:" .. frameName .. "|"
    for key in pairs(applied) do
        if string.sub(key, 1, #prefix) == prefix then
            forget(key)
        end
    end
    for key in pairs(aliases) do
        if string.sub(key, 1, #prefix) == prefix then
            aliases[key] = nil
        end
    end
end

-- A corpse stays targeted; its DoTs are over. UnitIsDeadOrGhost carries no secret flag in the API docs,
-- and the read is guarded anyway: an unreadable answer is "not known to be dead".
local function isDead(unit)
    return readable(UnitIsDeadOrGhost, unit) == true
end

local function dropIfDead(unit)
    if not isDead(unit) then
        return false
    end
    syncTarget()
    if targetKey and applied[targetKey] then
        forget(targetKey)
        Dots.stats.droppedDead = (Dots.stats.droppedDead or 0) + 1
    end
    return true
end

-- Can an EMPTY aura walk be believed? Out of a fight, yes. In one, only if the client itself says auras
-- are not secret right now; otherwise a hidden aura would look exactly like a vanished one.
local function aurasReadableNow()
    if not InCombatLockdown() then
        return true
    end
    local secrets = C_Secrets
    if type(secrets) ~= "table" or type(secrets.ShouldAurasBeSecret) ~= "function" then
        return false
    end
    return readable(secrets.ShouldAurasBeSecret) == false
end

-- Walk the target's harmful auras, keeping only ours. Any of this may be refused in a fight - that is
-- expected, not an error, and the cast-driven clock carries on regardless.
local function readFromTarget(unit)
    local auras = C_UnitAuras
    if type(auras) ~= "table" or type(auras.GetAuraDataByIndex) ~= "function" then
        return
    end
    syncTarget()
    local guid = targetKey
    if not guid then
        return
    end
    local seen, refused = {}, false
    for index = 1, 40 do
        local ok, aura = pcall(auras.GetAuraDataByIndex, unit, index, "HARMFUL|PLAYER")
        if not ok then
            refused = true
            break
        end
        if aura == nil then
            break
        end
        local read = readAura(aura)
        if read then
            local spell = string.lower(read.name)
            if Dots:IsTracked(spell) then
                seen[spell] = true
                -- the truth, and usually a lesson too - but not for a finisher, whose next cast may be
                -- bought with fewer points and run for less
                if not COMBO_SECONDS[spell] then
                    learned[read.spellID or spell] = read.total
                    if read.spellID then
                        learnedNames[read.spellID] = spell
                    end
                else
                    -- ... though it is still worth writing down, because the set of durations this spell
                    -- is ever seen to have is exactly the table we guessed at
                    local seen = observed[spell] or {}
                    local key = string.format("%.4g", read.total)
                    seen[key] = (seen[key] or 0) + 1
                    observed[spell] = seen
                end
                local spells = bucket(guid)
                local existing = spells and spells[spell]
                if spells and (not existing or math.abs(existing.endTime - read.endTime) > 0.5) then
                    start(guid, spell, read.name, read.texture,
                        read.endTime - read.total, read.total, "aura")
                end
            end
        end
    end

    -- A tracked DoT of ours that the walk did not find is over: dispelled, ended early, or on a corpse.
    -- Only when the walk was allowed AND the client says auras are readable right now - an empty walk
    -- under secrecy proves nothing, and a live DoT must never leave the bar because the client hid it.
    if not refused and aurasReadableNow() then
        local spells = applied[guid]
        if spells then
            for spell in pairs(spells) do
                if not seen[spell] then
                    spells[spell] = nil
                    Dots.stats.droppedGone = (Dots.stats.droppedGone or 0) + 1
                end
            end
        end
    end
end

function Dots:IsTracked(spell)
    for _, tracked in ipairs(self:GetTracked()) do
        if string.lower(tracked) == spell then
            return true
        end
    end
    return false
end

------------------------------------------------------------------------
-- What the bars ask for
------------------------------------------------------------------------
function Dots:Get(slot, at)
    local spellName = self:SpellForSlot(slot)
    if not spellName then
        return nil
    end
    at = at or now()
    if heard.target and at > heard.at then
        settleHeard()
    end
    syncTarget()
    local guid = targetKey
    if not guid then
        return nil
    end
    local spells = applied[guid]
    local entry = spells and spells[string.lower(spellName)]
    if not entry then
        return nil
    end
    local done = entry.estimated and at > entry.giveUpAt or (entry.endTime and at > entry.endTime)
    if done then
        spells[string.lower(spellName)] = nil
        return nil
    end
    return entry
end

-- fraction (a DoT drains) and seconds left
function Dots:GetProgress(entry, at)
    local total = entry.endTime - entry.startTime
    local remaining = math.min(total, math.max(0, entry.endTime - at))
    if total <= 0 then
        return 0, 0
    end
    return remaining / total, remaining
end

function Dots:ReportPath(entry, path, seconds)
    entry.path, entry.reported = path, seconds
end

------------------------------------------------------------------------
-- Events
------------------------------------------------------------------------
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

-- You cast one of them. Your own casts are never secret, so this is the one thing that always works -
-- in a fight as much as out of one, which is exactly where a DoT timer earns its place.
-- A cast with a cast time lands on the target it was BEGUN on, whatever is targeted when it lands - so
-- the key is taken at UNIT_SPELLCAST_START and used at the SUCCEEDED of the same cast (the cast GUID ties
-- the two). An instant has no START and goes to the current target. Switching targets before a Corruption
-- finished casting used to file it under the new target (seen 2026-10-06).
local castsBegun = {} -- [castGUID] = the key of the target the cast was begun on

local function onCastStart(_, _, castGUID, spellID)
    if ns.IsSecret(castGUID) or type(castGUID) ~= "string" or ns.IsSecret(spellID) or type(spellID) ~= "number" then
        return
    end
    if not Dots:HasTracked() then
        return
    end
    local name = nameOf(spellID)
    if not name or not Dots:IsTracked(string.lower(name)) then
        return
    end
    syncTarget()
    if not targetKey then
        retarget()
    end
    castsBegun[castGUID] = targetKey or false
end

local function onCastEnd(_, _, castGUID)
    if not ns.IsSecret(castGUID) and castGUID ~= nil then
        castsBegun[castGUID] = nil
    end
end

local function onCast(_, _, castGUID, spellID)
    if ns.IsSecret(spellID) or type(spellID) ~= "number" then
        return
    end
    if not Dots:HasTracked() then
        return
    end
    local name = nameOf(spellID)
    if not name then
        skip("the client gave no name for the spell", spellID)
        return
    end
    local spell = string.lower(name)
    if not Dots:IsTracked(spell) then
        return
    end
    if LEARNED_RANKS[spell] then
        talentCast[spell] = true -- cast, so known - whatever the client said or would not say
    end
    local begun = (not ns.IsSecret(castGUID) and type(castGUID) == "string") and castsBegun[castGUID] or nil
    if castGUID ~= nil and not ns.IsSecret(castGUID) then
        castsBegun[castGUID] = nil
    end
    local guid
    if begun then
        guid = begun -- the target the cast was begun on, whatever is targeted now
    else
        syncTarget()
        if not targetKey then
            retarget() -- a target taken before the addon was listening
        end
        guid = targetKey
    end
    if not guid then
        skip("no target", spellID)
        return
    end

    local points = COMBO_SECONDS[spell]
    if points then
        -- the length was bought with points we may not read; the client will still put them through a
        -- curve for us and hand back the answer, secret and all
        local bound = ns.Buffs and ns.Buffs:ComboBound(name, points)
        if bound ~= nil then
            startSecret(guid, spell, name, textureOf(spellID), now(), bound, points[#points])
        end
        return
    end

    local seconds = durationFor(spell, spellID)
    if not seconds then
        skip("no duration known", spellID)
        return -- nothing has taught us how long this one runs; a guessed bar would be worse than none
    end
    start(guid, spell, name, textureOf(spellID), now(), seconds, "cast")
end

-- THE TARGET'S WORD ON THE CAST IN QUESTION (see armLanding). The client reports what happens to a mob under
-- whatever unit tokens point at it - nameplateN, softenemy, targettarget, and "target" only now and then
-- (measured 2026-10-16: 120 events, "target" twice) - so the word is matched by the KEY the unit resolves
-- to, exactly as the cast's target was keyed (its GUID when readable, else its plate or name key, or what
-- that key stood for), not by the token. And it may come a hair BEFORE the cast's own success: the last
-- few words are kept, and a cast looks back half a second when it is armed. Every field may be secret,
-- so each is cleared before it is looked at.
local LOOK_BACK_SECONDS = 0.5
local recentWords = {} -- the last few UNIT_COMBAT events, newest last: { t, unit, action, flag, amount, school }
local RECENT_WORDS_MAX = 8

local function keyOfUnit(unit)
    local guid = guidOf(unit)
    if guid then
        return guid
    end
    if plates[unit] then
        return plateKey(unit)
    end
    local weak = weakKeyOf(unit)
    if weak then
        return aliases[weak] or weak
    end
    return nil
end

local function unitIsLandingTarget(unit)
    if unit == "target" then
        syncTarget()
        if targetKey == landing.key then
            return true
        end
    end
    local key = keyOfUnit(unit)
    return key ~= nil and key == landing.key
end

-- one word weighed against the landing in question; returns the verdict it got
local function judge(unit, action, flagText, amount, school, at, before)
    if ns.AnySecret(unit, action) or type(action) ~= "string" or type(unit) ~= "string" then
        return "unreadable"
    end
    if at > landing.deadline then
        return "too late"
    end
    if not unitIsLandingTarget(unit) then
        return "another unit"
    end
    local schoolPlain = not ns.IsSecret(school) and type(school) == "number"
    local sameSchool
    if landing.school then
        -- the spell's school; a miss the client reports with no school at all (0) is taken as ours too
        sameSchool = schoolPlain and (school == landing.school or (school == 0 and MISSED[action] ~= nil))
    else
        sameSchool = not schoolPlain or school ~= 1 -- a spell nobody listed: anything but a swing's school
    end
    if not sameSchool then
        return "another school"
    end
    local amountPlain = not ns.IsSecret(amount) and type(amount) == "number"
    local flagPlain = not ns.IsSecret(flagText) and type(flagText) == "string"
    local missed = MISSED[action] or (action == "WOUND" and amountPlain and amount == 0 and flagPlain and not LANDED_FLAGS[flagText]) or false
    local hit = action == "WOUND" and amountPlain and amount > 0
    if not missed and not hit then
        return "no verdict in it"
    end
    local spells = applied[landing.key]
    local entry = spells and spells[landing.spell]
    if entry and entry.serial == landing.serial then
        if missed then
            spells[landing.spell] = nil
            Dots.stats.notLanded = Dots.stats.notLanded + 1
            ns:Log("dot_not_landed", { spell = entry.name, action = action, flag = flagPlain and flagText or nil, unit = unit, before = before or nil })
            local how = action == "WOUND" and (flagText ~= "" and flagText or "MISS") or action
            note({ spell = entry.name, seconds = entry.total, source = "cast - " .. string.lower(how) .. ", not landed", guid = true })
        else
            entry.source = "cast, landed"
            Dots.stats.landed = Dots.stats.landed + 1
        end
    end
    landing.record.outcome = missed and "not landed" or "landed"
    landing = nil
    return (missed and "not landed" or "landed") .. (before and " (the word came before the cast)" or "")
end

-- a word and its verdict onto the record of the cast it was weighed for; what the unit's token resolved to
-- goes beside it, since "another unit" is the verdict a mismatch of keys would give
local function recordWord(record, unit, action, flagText, amount, school, verdict)
    if not record or #record.words >= LANDING_WORDS_MAX then
        return
    end
    local plainUnit = not ns.IsSecret(unit) and type(unit) == "string"
    record.words[#record.words + 1] = {
        unit = plainOr(unit, "?"), action = plainOr(action, "?"), flag = plainOr(flagText, ""), amount = plainOr(amount, "?"),
        school = plainOr(school, "?"), verdict = verdict, unitKey = plainUnit and kindOf(keyOfUnit(unit)) or "?",
        targetKey = kindOf(targetKey),
    }
end

-- a cast just armed: the words of the last half second may already have told
lookBack = function(at)
    for index = #recentWords, 1, -1 do
        local word = recentWords[index]
        if at - word.t > LOOK_BACK_SECONDS then
            break
        end
        if landing and not word.weighed then -- a word weighed for an earlier cast is spent
            word.weighed = true
            local spell, kind, record = landing.spell, kindOf(landing.key), landing.record
            local verdict = judge(word.unit, word.action, word.flag, word.amount, word.school, word.t, true)
            noteLanding(word.unit, word.action, word.flag, word.amount, word.school, verdict, spell, kind)
            recordWord(record, word.unit, word.action, word.flag, word.amount, word.school, verdict .. " (before the cast)")
            if not landing then
                return
            end
        end
    end
end

local function onUnitCombat(_, unit, action, flagText, amount, school)
    local at = now()
    if platesKnown > 0 then
        hear(unit, action, at)
    end
    local word = { t = at, unit = unit, action = action, flag = flagText, amount = amount, school = school }
    recentWords[#recentWords + 1] = word
    if #recentWords > RECENT_WORDS_MAX then
        table.remove(recentWords, 1)
    end
    if not landing then
        return
    end
    word.weighed = true -- weighed now, for this cast: never again for the next
    local spell, kind, record = landing.spell, kindOf(landing.key), landing.record
    local verdict = judge(unit, action, flagText, amount, school, at, false)
    noteLanding(unit, action, flagText, amount, school, verdict, spell, kind)
    if verdict ~= "too late" then
        recordWord(record, unit, action, flagText, amount, school, verdict)
    end
    if verdict == "too late" then
        word.weighed = nil -- that cast is over: the word may yet be the next cast's
        settleLanding(at)
    end
end

ns:On("UNIT_COMBAT", onUnitCombat)
ns:OnPlayerUnit("UNIT_SPELLCAST_SUCCEEDED", onCast) -- the client filters it to you
ns:OnPlayerUnit("UNIT_SPELLCAST_START", onCastStart)
ns:OnPlayerUnit("UNIT_SPELLCAST_STOP", onCastEnd) -- (after a SUCCEEDED too: by then the key was taken and the entry is gone)
ns:OnPlayerUnit("UNIT_SPELLCAST_FAILED", onCastEnd)
ns:OnPlayerUnit("UNIT_SPELLCAST_INTERRUPTED", onCastEnd)
ns:On("PLAYER_TARGET_CHANGED", function()
    retarget()
    if not dropIfDead("target") then
        readFromTarget("target")
    end
end)
ns:On("PLAYER_ENTERING_WORLD", function()
    -- plates that were up before this addon was listening (a /reload): the frame carries its token
    local getPlates = type(C_NamePlate) == "table" and C_NamePlate.GetNamePlates or nil
    local ok, frames = pcall(getPlates or error)
    if ok and type(frames) == "table" and not ns.IsSecret(frames) then
        for _, frame in pairs(frames) do
            local token = type(frame) == "table" and frame.namePlateUnitToken or nil
            if not ns.IsSecret(token) and type(token) == "string" and not plates[token] then
                plateAdded(token)
            end
        end
    end
    retarget()
end)
ns:On("NAME_PLATE_UNIT_REMOVED", function(_, token)
    plateGone(token)
    plateRemoved(token)
end)
ns:On("NAME_PLATE_UNIT_ADDED", function(_, token)
    plateAdded(token)
end)
-- a talent learned or unlearned changes which rows there are: the next layout asks again
ns:On("SPELLS_CHANGED", function() talentKnown = {} end)
-- UNIT_HEALTH fires when the target dies (the value is secret; the event is not), UNIT_FLAGS too
ns:On("UNIT_HEALTH", function(_, unit) if unit == "target" then dropIfDead("target") end end)
ns:On("UNIT_FLAGS", function(_, unit) if unit == "target" then dropIfDead("target") end end)
ns:On("UNIT_AURA", function(_, unit)
    if unit == "target" then
        readFromTarget("target")
    end
end)
ns:On("PLAYER_REGEN_ENABLED", function()
    -- out of a fight the client is far more forthcoming, so this is the best chance to be taught
    readFromTarget("target")
end)

------------------------------------------------------------------------
-- Diagnostics
------------------------------------------------------------------------
function Dots:Report()
    local enemies, timers = 0, 0
    for _, spells in pairs(applied) do
        enemies = enemies + 1
        for _ in pairs(spells) do
            timers = timers + 1
        end
    end
    return { enemies = enemies, timers = timers, learned = learned, learnedNames = learnedNames, observed = observed,
        targetKey = keyKind(targetKey),
        targets = { plates = platesKnown, comparison = comparison, guessed = targetGuessed or nil, recent = self.targetTrace },
        standIns = self.stats.standIns or 0, skipped = self.stats.skipped or 0,
        dropped = { dead = self.stats.droppedDead, gone = self.stats.droppedGone },
        landing = { landed = self.stats.landed, notLanded = self.stats.notLanded, unknown = self.stats.landingUnknown, pending = landing ~= nil,
            samples = self.landingSamples, casts = self.landingCasts },
        expected = COMBO_SECONDS, tracked = self:GetTracked() }
end

------------------------------------------------------------------------
-- Commands
------------------------------------------------------------------------
local MAX_GIVEN_SECONDS = 3600
local USAGE = "usage: /fct dot | add <spell name> [seconds] | remove <spell name> | reset"

ns:RegisterCommand("dot", "which of your damage-over-time spells get a bar: '/fct dot' lists, 'add <spell name> [seconds]', 'remove <spell name>', 'reset'", function(rest)
    local what, name = string.match(rest or "", "^%s*(%S*)%s*(.-)%s*$")
    what = string.lower(what or "")
    local seconds
    if what == "add" then
        -- a number at the end is the length, not part of the name: 'add Devouring Plague 24'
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
        local list = {}
        for _, tracked in ipairs(Dots:GetTracked()) do
            if string.lower(tracked) ~= string.lower(name) then
                list[#list + 1] = tracked
            end
        end
        if what == "add" then
            if #list >= Dots.MAX_SLOTS then
                ns:Print("that is already " .. Dots.MAX_SLOTS .. " DoTs, which is as many bars as there are - "
                    .. "remove one first.")
                return
            end
            list[#list + 1] = name
        end
        local key = string.lower(name)
        if seconds then
            ns.cdb.dotSeconds = type(ns.cdb.dotSeconds) == "table" and ns.cdb.dotSeconds or {}
            ns.cdb.dotSeconds[key] = seconds
        elseif what == "remove" and type(ns.cdb.dotSeconds) == "table" then
            ns.cdb.dotSeconds[key] = nil -- its length goes with it
        end
        ns.cdb.dots = list
        ns:Fire("BARS_CHANGED") -- a row appears with the first tracked DoT, and goes with the last
    elseif what == "reset" then
        ns.cdb.dots = nil
        ns.cdb.dotSeconds = nil
        ns:Fire("BARS_CHANGED")
    elseif what ~= "" then
        ns:Print(USAGE)
        return
    end

    local tracked = Dots:GetTracked()
    ns:Print("DoT bars track:", #tracked > 0 and table.concat(tracked, ", ")
        or "nothing (so they take no rows) - /fct dot add <spell name>")
    for index, spellName in ipairs(tracked) do
        local spell = string.lower(spellName)
        local given = givenSeconds(spell)
        local seconds = given or learned[spell] or DURATIONS[spell]
        local ranks = {}
        for id, length in pairs(learned) do
            if learnedNames[id] == spell then
                ranks[#ranks + 1] = string.format("%.4g s (spell %d)", length, id)
            end
        end
        table.sort(ranks)
        local how
        if COMBO_SECONDS[spell] then
            local list = COMBO_SECONDS[spell]
            local lengths = {}
            for length in pairs(observed[spell] or {}) do
                lengths[#lengths + 1] = length
            end
            table.sort(lengths, function(a, b) return tonumber(a) < tonumber(b) end)
            how = string.format("%g-%g seconds, bought with combo points; seen so far: %s",
                list[1], list[#list],
                #lengths > 0 and table.concat(lengths, ", ") or "nothing yet - cast it out of combat")
        elseif seconds then
            how = string.format("%.4g seconds", seconds)
                .. (given and " (the length you gave)" or learned[spell] and " (seen on a real aura)" or " (from the table, the top ranks)")
            if #ranks > 0 then
                how = how .. "; seen on real auras: " .. table.concat(ranks, ", ")
            end
        else
            how = "|cffffd100no duration known yet|r - cast it once out of combat and the aura will teach us, or say how long it runs: "
                .. "/fct dot add " .. spellName .. " <seconds>"
        end
        ns:Print(string.format("  bar %d: %s - %s", index, spellName, how))
    end
end)
