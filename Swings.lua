-- Swings: the player's own swing timers.
--
-- WoW: Forever has a first-class API for this - no combat log guessing:
--   PLAYER_SWING(swingDuration, swingType)               a swing of that type started
--   PLAYER_SWING_RANGE_UPDATE(swingType, inRange, checksRange)
--   C_SwingTimer.EnableRangeCheck(swingType, enable)
-- Blizzard's own bar is nothing more than GetTime() arithmetic on PLAYER_SWING,
-- and so is this. On top of that, a change in attack speed (haste procs, slows)
-- rescales whatever is left of the running swing.
local _, ns = ...

local Swings = {}
ns.Swings = Swings

local SwingType = (Enum and Enum.PlayerSwingType) or {}

Swings.TYPES = {
    { key = "MH", id = SwingType.MainHand or 0, label = "Main Hand" },
    { key = "OH", id = SwingType.OffHand or 1, label = "Off Hand" },
    { key = "RG", id = SwingType.Ranged or 2, label = "Ranged" },
}
Swings.BY_KEY, Swings.BY_ID = {}, {}
for order, swingType in ipairs(Swings.TYPES) do
    swingType.order = order
    Swings.BY_KEY[swingType.key] = swingType
    Swings.BY_ID[swingType.id] = swingType
end

-- [key] = { startedAt, duration, endsAt, speed, outOfRange, count, available }
Swings.state = { MH = { count = 0 }, OH = { count = 0 }, RG = { count = 0 } }
Swings.locked = nil -- reason, while the client hands us values we may not read

-- THE AIM. A bow, gun, crossbow or thrown weapon does not fire the moment its cycle is up: the last half
-- second of every cycle is the shot being aimed, and the hunter must stand still for it - move, and the
-- shot waits (measured on a gun of 2.09 s: a cycle after a step in the aim came about half a second late).
-- PLAYER_SWING names only the whole cycle, so the cycle is shown in TWO PHASES from this constant: the
-- WAIT (the cycle less the aim) fills the bar as a swing does, then the AIM fills it again, quickly, as a
-- cast of half a second - the room before it is the hunter's for a cast or a step. A wand has no aim.
Swings.AIM_SECONDS = 0.5
-- THE FIRST SHOT. The client's first PLAYER_SWING of an engagement comes WITH the first shot (measured over 31
-- engagements of a 2.09 s gun: the first-to-second gap is a whole cycle, like every later one), so the half
-- second of aiming before that shot has no swing event of its own. It has START_AUTOREPEAT_SPELL, fired as
-- Auto Shot is switched on: from it an aim-only bar of AIM_SECONDS runs until the first swing takes over,
-- or STOP_AUTOREPEAT_SPELL ends it. THE COOLDOWN IS THE GAME'S: a stop does not end it, and a switch-on
-- while it runs picks the cycle up where it stands - its wait, then the aim - never an aim before the
-- cooldown is up, and never one that began before the switch-on (measured 2026-10-19: a rule that aimed at
-- once on a switch-on saw the shot come 1.5 s and 4.1 s after its "aimed"). While the shooting is off the
-- bar is down; a switch-on with no cycle running aims from that moment. How long the first swing takes to
-- come after each switch-on is measured and kept (0.63 s with no cycle running: the aim plus the server's
-- answer).
Swings.autoRepeat = { active = false, startedAt = nil, starts = 0, firstSwingAfter = {}, pendingFirst = false, aimLags = {}, aimsInterrupted = 0 }
-- THE AIM FOLLOWS THE FEET. The cooldown's end is not the shot: the half second of aiming only runs while the
-- hunter stands still, a step restarts it, and the shot comes when it is done - so the aim phase begins at
-- the cooldown's end or the last step, whichever is later, and once done the bar holds full ("aimed") until
-- the shot's own event, for AIM_PATIENCE at most (out of range, say). THE FEET ARE HEARD, NOT READ:
-- GetUnitSpeed is SecretWhenUnitStatsRestricted - a secret in a fight on this client (measured 2026-10-19: no
-- step seen after the first shot of a fight, every aim lag equal to the cycle's drift) - so the client's own
-- PLAYER_STARTED_MOVING / PLAYER_STOPPED_MOVING events say when the feet move, GetUnitSpeed adds its word
-- where it is readable, and IsFalling (no secret marker) makes a jump a step. How long the shot came after
-- the aim was done is measured and kept (the server's answer, if this is right).
local AIM_PATIENCE = 10
Swings.movement = { moving = false, changedAt = nil, starts = 0, stops = 0 }

local function isMoving()
    if Swings.movement.moving then
        return true
    end
    local ok, speed = pcall(GetUnitSpeed, "player")
    if ok and not ns.IsSecret(speed) and type(speed) == "number" and speed > 0 then
        return true
    end
    if type(IsFalling) == "function" then
        local okFall, falling = pcall(IsFalling)
        if okFall and falling == true then
            return true
        end
    end
    return false
end
-- THE PACE IN A FIGHT. UnitAttackSpeed("player") is a secret in a fight on this client (measured 2026-12-06,
-- a shaman with Flurry: 128 speed changes, not one readable), so a haste effect that comes or goes cannot be
-- read - and the running swing went on at the old speed: 45 of 194 swings landed 0.87 s before or after the
-- bar said. What IS plain is every PLAYER_SWING's own duration. So the changes are LEARNED: a speed change
-- heard between two swings, and the second swing announced with another duration, is one sample of "from
-- this pace, a change leads to that one" (kept per character). The next unreadable change at a known pace
-- takes the one seen most often and rescales what is left of the swing, the way a readable change does; the
-- swing that follows says whether the guess was right. A pace with no sample yet changes nothing.
Swings.paces = { guesses = 0, right = 0, wrong = 0, unknown = 0, unreadable = 0 }
local PACE_HANDS = { "MH", "OH" }
local MAX_PACES = 12        -- paces remembered per hand (weapons come and go)
local SAME_INSTANT = 0.05   -- the client says one change twice in the same instant

-- READY. A swing that is due and has not come: the bar holds full and says "ready" until the client times
-- the next one - in a fight, with a living enemy targeted and within reach, for READY_PATIENCE at most.
-- Measured 2026-12-06: 20 of 194 swings came late with no speed change between, in steps of half a second
-- (0.5, 1.0, 1.5, 2.5 s), and the enemy's swings are late by the same steps - a swing that cannot happen
-- when it is due (a cast under way, out of reach, facing away) is tried again every half second.
local READY_PATIENCE = 8

-- CASTS AGAINST SWINGS. What a cast with a cast time does to the swing is NOT known on this client: it may
-- start the cooldown over when it ends (Classic), hold the swing until it ends, or push it back by its own
-- length. The saved reports held no cast times beside the swings, so each cast is now put on record with
-- the swing before it and the swing after it, and judged against each rule; /fct diag carries the records
-- and the count per rule (player.castSwings), /fct swing prints the count. The bar follows no rule yet.
Swings.castWatch = { current = nil, waiting = {}, records = {}, verdicts = {}, mixed = 0, unreadable = 0 }
local MAX_CAST_RECORDS = 30
Swings.lateness = { onTime = 0, late = 0, recent = {} } -- how the swings came against the bar

Swings.ranged = { kind = nil, itemID = nil } -- what hangs in the ranged slot, by its weapon class
local RANGED_KINDS = { [2] = "bow", [3] = "gun", [16] = "thrown", [18] = "crossbow", [19] = "wand" } -- Weapon subclasses
local AIMED_KINDS = { bow = true, gun = true, crossbow = true, thrown = true, wand = true } -- a wand winds up the same half second

------------------------------------------------------------------------
-- Attack speeds and which swing types apply
------------------------------------------------------------------------
-- mainHand, offHand, ranged - or nil when the client will not say
local function readSpeeds()
    local ok, mainHand, offHand, ranged = pcall(UnitAttackSpeed, "player")
    if not ok or ns.AnySecret(mainHand, offHand, ranged) then
        return nil
    end
    return { MH = mainHand, OH = offHand, RG = ranged }
end

local function isPositive(value)
    return type(value) == "number" and value > 0
end

-- the ranged weapon's kind from the item in slot 18 (readable: item information carries no secret marker)
function Swings:UpdateRangedKind(reason)
    local getID = type(GetInventoryItemID) == "function" and GetInventoryItemID or nil
    local instant = (type(C_Item) == "table" and type(C_Item.GetItemInfoInstant) == "function" and C_Item.GetItemInfoInstant)
        or (type(GetItemInfoInstant) == "function" and GetItemInfoInstant) or nil
    local kind, itemID
    if getID and instant then
        local ok, id = pcall(getID, "player", 18)
        if ok and not ns.IsSecret(id) and type(id) == "number" and id > 0 then
            itemID = id
            local okInfo, _, _, _, _, _, classID, subclassID = pcall(instant, id)
            if okInfo and not ns.AnySecret(classID, subclassID) and classID == 2 then
                kind = RANGED_KINDS[subclassID]
            end
        end
    end
    if self.ranged.kind ~= kind or self.ranged.itemID ~= itemID then
        self.ranged.kind, self.ranged.itemID = kind, itemID
        ns:Log("ranged_weapon", { kind = kind or "none", item = itemID, why = reason })
    end
    return kind
end

-- A WAND winds up the same half second (measured 2026-10-19: a wand's first shot came 0.63 / 0.67 s after the
-- switch-on, a gun's 0.63 / 0.64 s), and shoots every wand speed after - the gun's model under the word
-- "Wind-up". Whether a step delays a wand's shot the way it delays a gun's is still to be seen: shots that
-- come while the feet move are counted (autoRepeat.shotsWhileMoving).
function Swings:IsWand()
    return self.ranged.kind == "wand"
end

-- the seconds of aim at the end of a swing of this type, nil when there is none (melee, nothing)
function Swings:AimSeconds(key)
    if key ~= "RG" or not AIMED_KINDS[self.ranged.kind or ""] then
        return nil
    end
    return self.AIM_SECONDS
end

-- The running swing in phases: active, the phase's fraction, the phase's seconds left, the phase - "wait"
-- then "aim" for a weapon that aims, nil (one plain phase) for everything else - and a note on the aim:
-- "moving" (a step: the aim waits for the feet) or "held" (aimed: the shot is the server's now).
function Swings:GetPhasedProgress(key, now)
    local aim = self:AimSeconds(key)
    local state = self.state[key]
    if not aim or not state.startedAt or not isPositive(state.duration) or (state.duration <= aim and not state.aimOnly) then
        local active, fraction, remaining = self:GetProgress(key, now)
        if not active and self:IsHeldReady(key, now) then
            return true, 1, 0, "ready", "held" -- due, and not swung yet
        end
        return active, fraction, remaining, nil
    end
    if state.cancelled then
        return false, 0, 0, nil
    end
    local waitEnd = state.aimOnly and state.startedAt or (state.startedAt + state.duration - aim)
    local moving = isMoving()
    if moving then
        if state.aimSince and now >= waitEnd then
            self.autoRepeat.aimsInterrupted = self.autoRepeat.aimsInterrupted + 1 -- a step into a running aim
        end
        state.lastMoveAt, state.aimSince = now, nil
    end
    if now < waitEnd then
        local wait = waitEnd - state.startedAt
        return true, (now - state.startedAt) / wait, waitEnd - now, "wait"
    end
    if now - waitEnd > AIM_PATIENCE then
        return false, 1, 0, nil -- no shot for this long: out of range, or the shooting stopped unsaid
    end
    local phase = self:IsWand() and "windup" or "aim"
    if moving then
        return true, 0, aim, phase, "moving"
    end
    local since = math.max(waitEnd, state.lastMoveAt or 0, self.autoRepeat.startedAt or 0) -- never before the switch-on either
    state.aimSince = since
    local progress = now - since
    if progress >= aim then
        return true, 1, 0, phase, "held"
    end
    return true, progress / aim, aim - progress, phase
end

------------------------------------------------------------------------
-- The pace, learned (see Swings.paces)
------------------------------------------------------------------------
local function paceKey(seconds)
    return tostring(math.floor(seconds * 1000 + 0.5))
end

-- [hand][from pace, ms] = { [to pace, ms] = times seen, last = the one seen last } - the character's
local function learnedPaces(key)
    local cdb = ns.cdb
    if type(cdb) ~= "table" then
        return nil
    end
    cdb.swingPaces = cdb.swingPaces or {}
    cdb.swingPaces[key] = cdb.swingPaces[key] or {}
    return cdb.swingPaces[key]
end

-- one sample: at this pace a speed change led to that one (the same pace again: a change that changed nothing)
function Swings:NotePaceChange(key, from, to)
    local learned = learnedPaces(key)
    if not learned or not isPositive(from) or not isPositive(to) then
        return
    end
    local fromKey, toKey = paceKey(from), paceKey(to)
    if not learned[fromKey] then
        local count, fewestKey, fewest = 0, nil, nil
        for otherKey, seen in pairs(learned) do
            local total = 0
            for name, times in pairs(seen) do
                if name ~= "last" then
                    total = total + times
                end
            end
            count = count + 1
            if not fewest or total < fewest then
                fewestKey, fewest = otherKey, total
            end
        end
        if count >= MAX_PACES and fewestKey then
            learned[fewestKey] = nil -- the pace seen least makes room
        end
        learned[fromKey] = {}
    end
    local seen = learned[fromKey]
    seen[toKey] = (seen[toKey] or 0) + 1
    seen.last = toKey
end

-- the pace a change at this one led to most often (the latest on a tie); nil when none is known, or when
-- most changes at this pace changed nothing
function Swings:LearnedPace(key, from)
    local learned = learnedPaces(key)
    local seen = learned and isPositive(from) and learned[paceKey(from)] or nil
    if not seen then
        return nil
    end
    local bestKey, best
    for toKey, times in pairs(seen) do
        if toKey ~= "last" and (not best or times > best or (times == best and toKey == seen.last)) then
            bestKey, best = toKey, times
        end
    end
    local to = bestKey and tonumber(bestKey) / 1000 or nil
    if not to or math.abs(to - from) < 0.005 then
        return nil
    end
    return to
end

-- a speed change the client will not put a number on: take the learned one
function Swings:GuessSpeeds(reason)
    local now = GetTime()
    local paces = self.paces
    paces.unreadable = paces.unreadable + 1
    if paces.lastEventAt and now - paces.lastEventAt < SAME_INSTANT then
        return -- the same change, said twice
    end
    paces.lastEventAt = now
    for _, key in ipairs(PACE_HANDS) do
        local state = self.state[key]
        local from = state.pace
        if isPositive(from) then
            state.speedEvents = (state.speedEvents or 0) + 1
            local to = self:LearnedPace(key, from)
            local left = state.endsAt and state.endsAt > now and (state.endsAt - now) or nil
            if to then
                if left and isPositive(state.duration) then
                    local factor = to / from
                    state.duration = state.duration * factor
                    state.endsAt = now + left * factor
                    state.startedAt = state.endsAt - state.duration
                end
                state.pace, state.guessed = to, { from = from, to = to }
                paces.guesses = paces.guesses + 1
            else
                paces.unknown = paces.unknown + 1
            end
            ns:Log("swing_pace", { type = key, from = from, to = to or "not known", left = left and math.floor(left * 1000) / 1000, why = reason })
        end
    end
    ns:Fire("SWINGS_CHANGED")
end

-- Is this swing due and waiting? (see READY)
function Swings:IsHeldReady(key, now)
    if key == "RG" then
        return false
    end
    local state = self.state[key]
    if not state.endsAt or now < state.endsAt or now - state.endsAt > READY_PATIENCE then
        return false
    end
    if not ns.inCombat or state.outOfRange or not UnitExists("target") then
        return false
    end
    local okDead, dead = pcall(UnitIsDeadOrGhost, "target")
    if okDead and not ns.IsSecret(dead) and dead then
        return false
    end
    local okAttack, canAttack = pcall(UnitCanAttack, "player", "target")
    if okAttack and not ns.IsSecret(canAttack) and not canAttack then
        return false
    end
    return true
end

function Swings:UpdateSpeeds(reason)
    local speeds = readSpeeds()
    if not speeds then
        self:GuessSpeeds(reason)
        return
    end
    local now = GetTime()
    for key, state in pairs(self.state) do
        local newSpeed, oldSpeed = speeds[key], state.speed
        state.available = isPositive(newSpeed)
        if key ~= "RG" and isPositive(newSpeed) then
            state.pace = newSpeed -- (not a sample for the learned changes: another weapon reads the same way)
        end

        -- Rescale what is left of a running swing, the way the game does.
        if isPositive(newSpeed) and isPositive(oldSpeed) and newSpeed ~= oldSpeed and state.endsAt and state.endsAt > now then
            local factor = newSpeed / oldSpeed
            local remaining = (state.endsAt - now) * factor
            state.duration = state.duration * factor
            state.endsAt = now + remaining
            state.startedAt = state.endsAt - state.duration
            ns:Log("swing_rescaled", { type = key, from = oldSpeed, to = newSpeed })
        end
        state.speed = newSpeed
    end
    ns:Fire("SWINGS_CHANGED")
end

-- A swing type "applies" when the character can make that kind of attack at all.
function Swings:IsAvailable(key)
    local state = self.state[key]
    if state.available ~= nil then
        return state.available
    end
    return key == "MH" or state.count > 0 -- speeds unreadable: trust what we have seen
end

------------------------------------------------------------------------
-- Queries for the UI
------------------------------------------------------------------------
-- active, fraction (0 -> 1 across the swing), remaining seconds
function Swings:GetProgress(key, now)
    local state = self.state[key]
    if not state.endsAt or not state.duration or state.duration <= 0 then
        return false, 0, 0
    end
    local remaining = state.endsAt - now
    if remaining <= 0 then
        return false, 1, 0
    end
    return true, 1 - remaining / state.duration, remaining
end

-- Seconds since this swing type last finished or started; nil if never seen.
function Swings:SecondsSinceActivity(key, now)
    local state = self.state[key]
    if not state.endsAt then
        return nil
    end
    return math.max(0, now - state.endsAt)
end

------------------------------------------------------------------------
-- A melee swing has come: what it says about the bar that was up (see Swings.paces, Swings.castWatch)
------------------------------------------------------------------------
local SAME_FIGHT = 12 -- seconds: a longer gap is not one swing after another

local function round(value)
    return math.floor(value * 1000 + 0.5) / 1000
end

local function keep(list, entry, max)
    table.insert(list, 1, entry)
    list[max + 1] = nil
end

-- which rule a cast and the swing after it fit (the numbers are kept beside the word, to be judged again)
local function castVerdict(record)
    if record.swingsDuring then
        return "swung during the cast"
    elseif math.abs(record.afterDue) <= 0.1 then
        return "on time" -- the cast changed nothing
    elseif math.abs(record.afterEnd - record.nextPace) <= 0.15 then
        return "restart" -- a whole cooldown from the cast's end
    elseif record.dueIn <= record.length and record.afterEnd >= -0.05 and record.afterEnd <= 0.6 then
        return "waited" -- came due in the cast, landed just after it
    elseif math.abs(record.afterDue - record.length) <= 0.15 then
        return "paused" -- pushed back by the cast's own length
    elseif record.afterDue > 0.3 then
        local steps = record.afterDue / 0.5
        if math.abs(steps - math.floor(steps + 0.5)) <= 0.12 then
            return "late by half seconds"
        end
    end
    return "other"
end

function Swings:SwingLanded(key, now, duration)
    local state = self.state[key]
    local sameFight = state.swungAt ~= nil and now - state.swungAt < SAME_FIGHT
    local events = state.speedEvents or 0
    -- the learned changes: one change heard since the last swing, and this is the pace it led to
    if sameFight and events == 1 and isPositive(state.reported) then
        self:NotePaceChange(key, state.reported, duration)
    end
    if state.guessed then
        local right = math.abs(state.guessed.to - duration) < 0.01
        self.paces[right and "right" or "wrong"] = self.paces[right and "right" or "wrong"] + 1
    end
    if key == "MH" then
        local watch = self.castWatch
        local casts = #watch.waiting
        -- against the bar: how late (or early) did it come?
        if sameFight and state.endsAt then
            local late = now - state.endsAt
            local lateness = self.lateness
            if math.abs(late) <= 0.1 then
                lateness.onTime = lateness.onTime + 1
            else
                lateness.late = lateness.late + 1
                keep(lateness.recent, { late = round(late), pace = state.reported, nextPace = duration, casts = casts > 0 and casts or nil,
                    speedChanges = events > 0 and events or nil, guessed = state.guessed and state.guessed.to or nil }, MAX_CAST_RECORDS)
            end
        end
        -- the casts since the last swing: each against this one
        if watch.current then
            watch.current.swingsDuring = (watch.current.swingsDuring or 0) + 1
        end
        for _, record in ipairs(watch.waiting) do
            if sameFight then
                record.sinceSwing = round(record.began - record.swung)
                record.length = round(record.ended - record.began)
                record.dueIn = round(record.due - record.began) -- under 0: already due as the cast began
                record.afterEnd = round(now - record.ended)
                record.afterDue = round(now - record.due)
                record.nextPace = duration
                record.casts = casts
                record.speedChanges = events > 0 and events or nil
                record.verdict = castVerdict(record)
                record.began, record.ended, record.swung, record.due, record.guid = nil, nil, nil, nil, nil
                if casts == 1 and events == 0 and record.outcome == "done" then
                    watch.verdicts[record.verdict] = (watch.verdicts[record.verdict] or 0) + 1
                else
                    watch.mixed = watch.mixed + 1 -- two casts in one swing, a speed change, a stopped cast: on record, not counted
                end
                keep(watch.records, record, MAX_CAST_RECORDS)
            end
        end
        watch.waiting = {}
    end
    state.reported, state.pace, state.speedEvents, state.guessed, state.swungAt = duration, duration, 0, nil, now
end

-- the player's casts, for the record
local function castMatches(current, castGUID, spellID)
    if current.guid ~= nil and castGUID ~= nil then
        return current.guid == castGUID
    end
    return current.spell == spellID
end

local function castBegan(event, _, castGUID, spellID)
    local watch = Swings.castWatch
    if ns.AnySecret(castGUID, spellID) then
        watch.unreadable = watch.unreadable + 1
        return
    end
    local now = GetTime()
    local state = Swings.state.MH
    if not state.swungAt or not state.endsAt or now - state.swungAt > SAME_FIGHT then
        watch.current = nil -- no swing to measure against
        return
    end
    watch.current = { guid = castGUID, spell = spellID, began = now, swung = state.swungAt, due = state.endsAt,
        pace = state.pace, channel = event == "UNIT_SPELLCAST_CHANNEL_START" or nil }
end

local function castOver(outcome)
    return function(event, _, castGUID, spellID)
        local watch = Swings.castWatch
        local current = watch.current
        if not current or ns.AnySecret(castGUID, spellID) or not castMatches(current, castGUID, spellID) then
            return
        end
        if current.channel and event == "UNIT_SPELLCAST_SUCCEEDED" then
            return -- a channel "succeeds" as it starts; its end is its stop
        end
        current.ended, current.outcome = GetTime(), (current.channel and event == "UNIT_SPELLCAST_CHANNEL_STOP") and "done" or outcome
        watch.current = nil
        watch.waiting[#watch.waiting + 1] = current
        if #watch.waiting > 6 then
            table.remove(watch.waiting, 1)
        end
    end
end

ns:OnPlayerUnit("UNIT_SPELLCAST_START", castBegan)
ns:OnPlayerUnit("UNIT_SPELLCAST_CHANNEL_START", castBegan)
ns:OnPlayerUnit("UNIT_SPELLCAST_SUCCEEDED", castOver("done"))
ns:OnPlayerUnit("UNIT_SPELLCAST_STOP", castOver("stopped"))
ns:OnPlayerUnit("UNIT_SPELLCAST_INTERRUPTED", castOver("stopped"))
ns:OnPlayerUnit("UNIT_SPELLCAST_CHANNEL_STOP", castOver("stopped"))

------------------------------------------------------------------------
-- Events
------------------------------------------------------------------------
ns:On("PLAYER_SWING", function(_, swingDuration, swingTypeID)
    if ns.AnySecret(swingDuration, swingTypeID) then
        if Swings.locked ~= "secret" then
            Swings.locked = "secret"
            ns:Log("swing_secret", "PLAYER_SWING payload is secret")
        end
        return
    end
    Swings.locked = nil
    local swingType = Swings.BY_ID[swingTypeID]
    if not swingType or not isPositive(swingDuration) then
        ns:Log("swing_ignored", { duration = swingDuration, type = swingTypeID })
        return
    end

    local now = GetTime()
    local state = Swings.state[swingType.key]
    -- How far off was the previous timer? (nil on the first swing, or after a pause - or after an aim-only bar)
    local drift = not state.aimOnly and state.endsAt and math.abs(now - state.endsAt) < 1 and (now - state.endsAt) or nil
    local sinceStart
    if swingType.key == "RG" and Swings.autoRepeat.pendingFirst and Swings.autoRepeat.startedAt then
        -- the first shot of the engagement: how long after Auto Shot was switched on did it come?
        sinceStart = math.floor((now - Swings.autoRepeat.startedAt) * 1000) / 1000
        Swings.autoRepeat.pendingFirst = false
        table.insert(Swings.autoRepeat.firstSwingAfter, 1, sinceStart)
        Swings.autoRepeat.firstSwingAfter[9] = nil
    end
    local aimLag
    if swingType.key == "RG" and state.aimSince then
        -- the shot against the aim as the bar had it: how long after the aim was done did it come?
        aimLag = math.floor((now - (state.aimSince + Swings.AIM_SECONDS)) * 1000) / 1000
        table.insert(Swings.autoRepeat.aimLags, 1, aimLag)
        Swings.autoRepeat.aimLags[9] = nil
    end
    if swingType.key == "RG" and Swings.movement.moving and state.startedAt and now >= (state.aimOnly and state.startedAt or (state.startedAt + state.duration - Swings.AIM_SECONDS)) then
        Swings.autoRepeat.shotsWhileMoving = (Swings.autoRepeat.shotsWhileMoving or 0) + 1 -- a shot the feet should have held
    end
    if swingType.key ~= "RG" then
        Swings:SwingLanded(swingType.key, now, swingDuration)
    end
    state.aimOnly, state.aimSince, state.cancelled = nil, nil, nil
    state.startedAt, state.duration, state.endsAt = now, swingDuration, now + swingDuration
    state.count = state.count + 1
    ns:Log("swing", { type = swingType.key, duration = swingDuration, drift = drift and math.floor(drift * 1000) / 1000, sinceAutoShot = sinceStart, aimLag = aimLag })
    ns:Fire("SWING_STARTED", swingType.key)
end)

ns:On("PLAYER_STARTED_MOVING", function()
    local now = GetTime()
    Swings.movement.moving, Swings.movement.changedAt = true, now
    Swings.movement.starts = Swings.movement.starts + 1
    local state = Swings.state.RG
    if state.aimSince then
        Swings.autoRepeat.aimsInterrupted = Swings.autoRepeat.aimsInterrupted + 1 -- a step into a running aim
    end
    state.lastMoveAt, state.aimSince = now, nil
end)

ns:On("PLAYER_STOPPED_MOVING", function()
    local now = GetTime()
    Swings.movement.moving, Swings.movement.changedAt = false, now
    Swings.movement.stops = Swings.movement.stops + 1
    Swings.state.RG.lastMoveAt = now -- the feet stopped here: the half second runs from this moment at the earliest
end)

ns:On("START_AUTOREPEAT_SPELL", function()
    local now = GetTime()
    local auto = Swings.autoRepeat
    auto.active, auto.startedAt, auto.pendingFirst = true, now, true
    auto.starts = auto.starts + 1
    local aim = Swings:AimSeconds("RG")
    local state = Swings.state.RG
    local running = state.endsAt ~= nil and state.endsAt > now and not state.aimOnly -- the last shot's cooldown still runs
    if aim and running then
        state.aimSince, state.cancelled = nil, nil -- the cycle picked up where it stands: its wait, then the aim
        auto.resumed = (auto.resumed or 0) + 1
        ns:Fire("SWING_STARTED", "RG")
    elseif aim then
        state.startedAt, state.duration, state.endsAt, state.aimOnly = now, aim, now + aim, true
        state.aimSince, state.cancelled = nil, nil
        ns:Fire("SWING_STARTED", "RG")
    end
    ns:Log("autoshot_start", { aim = aim ~= nil, wand = Swings:IsWand() or nil, cycleRunning = running })
end)

ns:On("STOP_AUTOREPEAT_SPELL", function()
    local now = GetTime()
    local auto = Swings.autoRepeat
    auto.active, auto.pendingFirst = false, false
    auto.stops = (auto.stops or 0) + 1
    local state = Swings.state.RG
    local cut = state.startedAt ~= nil and not state.cancelled and (state.endsAt == nil or state.endsAt > now or state.aimSince ~= nil or (state.aimOnly ~= nil))
    if cut then
        state.cancelled, state.aimSince = true, nil -- nothing fires while it is off: the bar goes; the cooldown runs on
        if state.aimOnly then
            state.endsAt, state.aimOnly = now, nil -- an aim-only bar has no cooldown to keep
        end
    end
    ns:Log("autoshot_stop", { cycleCut = cut })
end)

ns:On("PLAYER_SWING_RANGE_UPDATE", function(_, swingTypeID, isInRange, checksRange)
    if ns.AnySecret(swingTypeID, isInRange, checksRange) then
        return
    end
    local swingType = Swings.BY_ID[swingTypeID]
    if swingType then
        Swings.state[swingType.key].outOfRange = (checksRange and not isInRange) and true or false
        ns:Fire("SWINGS_CHANGED")
    end
end)

ns:OnPlayerUnit("UNIT_ATTACK_SPEED", function()
    Swings:UpdateSpeeds("UNIT_ATTACK_SPEED")
end)

ns:On("PLAYER_EQUIPMENT_CHANGED", function(_, invSlot)
    if invSlot == 16 or invSlot == 17 or invSlot == 18 then
        Swings:UpdateSpeeds("equipment")
    end
    if invSlot == 18 then
        Swings:UpdateRangedKind("equipment")
    end
end)

ns:On("WEAPON_SLOT_CHANGED", function()
    Swings:UpdateSpeeds("weapon slot")
end)

ns:RegisterCommand("swing", "what the swing bars have measured: speed changes guessed in a fight, and what a cast does to the swing after it", function()
    local paces, watch, lateness = Swings.paces, Swings.castWatch, Swings.lateness
    ns:Print(string.format("swings against the bar: %d on time, %d early or late.", lateness.onTime, lateness.late))
    ns:Print(string.format("speed changes the client would not put a number on: %d guessed (%d right, %d wrong), %d at a pace not seen changing yet.",
        paces.guesses, paces.right, paces.wrong, paces.unknown))
    local parts = {}
    for verdict, times in pairs(watch.verdicts) do
        parts[#parts + 1] = verdict .. " x" .. times
    end
    table.sort(parts)
    ns:Print("casts against the swing after them: " .. (#parts > 0 and table.concat(parts, ", ") or "none measured yet")
        .. (watch.mixed > 0 and ("  (+" .. watch.mixed .. " with a second cast, a speed change or a stopped cast)") or ""))
end)

ns:Listen("LOGIN", function()
    Swings:UpdateSpeeds("login")
    Swings:UpdateRangedKind("login")
    -- Ask the client to tell us about range, like Blizzard's bar does.
    if C_SwingTimer and C_SwingTimer.EnableRangeCheck then
        for _, swingType in ipairs(Swings.TYPES) do
            local ok, err = pcall(C_SwingTimer.EnableRangeCheck, swingType.id, true)
            if not ok then
                ns:Log("range_check_failed", { type = swingType.key, err = tostring(err) })
            end
        end
    end
end)
