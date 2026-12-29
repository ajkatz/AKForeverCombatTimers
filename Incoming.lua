-- Incoming: when will the next enemy melee swing land?
--
-- There is no C_SwingTimer for other units, and the combat log is closed to
-- addons. What the client does still announce is UNIT_COMBAT: "this unit was just
-- hit / dodged / parried / blocked / missed", for you, your target, focus, pet and
-- group members. It names the VICTIM, never the attacker - so this is a timer of
-- hits landing on a unit. EVERY unit that can be heard is timed, each in its own
-- BOOK (you, your pet, the group, a friend you target, your enemy's victim under
-- the token "targettarget"), and the bar shows one of them:
--
--   hostile target    -> whoever it is attacking (the group member, else "targettarget")
--   friendly target   -> that friendly (a healer watching the tank)
--   nothing targeted  -> you
--   ...and when nobody is hitting that one: whoever in the group IS being hit.
--
-- Nothing is thrown away on a change of target (until 2026-12-06 every change wiped
-- the timer: 56 wipes in one session, each a bar gone until the next hit), and a
-- healer who keeps the enemy targeted no longer needs the client to say WHO the
-- enemy's victim is (UnitIsUnit may be a secret in a fight) - the hits are heard
-- under "targettarget" itself.
--
-- Measured in the Forever beta (rogue, open world, 306 events): UNIT_COMBAT stays
-- readable in combat; the target's attack speed is readable OUT of combat and
-- secret IN combat. So the speed is noted while we can see it and kept for the
-- fight.
--
-- The model keeps one TRACK per attacker. A hit that lands where a track expects
-- its next swing belongs to that attacker; a hit that comes early is somebody
-- else; a hit that comes late means the attacker was held up (stunned, chasing,
-- out of reach) and only re-phases the track - the long gap is never learned as
-- a swing interval. Every prediction is scored against what actually happened;
-- see /fct diag and tests/replay.lua.
local _, ns = ...

local Incoming = {}
ns.Incoming = Incoming

local MAX_TRACKS = 4
local MAX_DELTAS = 5
local MIN_INTERVAL, MAX_INTERVAL = 0.7, 6.0
local DUPLICATE_WINDOW = 0.05  -- the same hit reported twice
local DEFAULT_INTERVAL = 2.0   -- typical mob, used until we know better
local IDLE_FACTOR = 2.5        -- this many intervals without a hit -> the attacker stopped
local PRIOR_TRUST = 0.12       -- observed rhythm must differ this much before it overrules the known speed
local OUTCOME_WINDOW = 6
local RAW_SAMPLE_MAX = 120

local PHYSICAL = 1
local AVOIDED = { MISS = true, DODGE = true, PARRY = true, DEFLECT = true }
local LANDED = { WOUND = true, BLOCK = true, ABSORB = true }

Incoming.watched = "player"  -- whose book the bar shows
Incoming.primary = "player"  -- whose it would show if they were being hit
Incoming.books = {}      -- [unit token] = { tracks, hits, outcomes, interval, confidence, lastHit, count }
Incoming.targetKind = nil -- "hostile" | "friendly" | nil, kept while the client will not say
Incoming.watchChanges = 0
-- the shown book's, under the names the bar, the report and the tests read (see Incoming:Sync)
Incoming.tracks = {}
Incoming.hits = {}       -- recent hit times, newest last (diagnostics + tests)
Incoming.outcomes = {}   -- last few hits: true = predicted, false = not
Incoming.interval = nil  -- of the track that was hit last
Incoming.confidence = 0
Incoming.prior = nil     -- the target's attack speed, noted while the client lets us read it
Incoming.rawSamples = {}
Incoming.stats = {
    hits = 0, scored = 0, matched = 0, rephased = 0, newAttackers = 0,
    absErrorSum = 0, errors = {}, secretEvents = 0, events = 0,
}

------------------------------------------------------------------------
-- Which unit are we watching?
------------------------------------------------------------------------
-- true / false, or nil when the client will not answer
local function ask(fn, ...)
    local ok, value = pcall(fn, ...)
    if not ok or ns.IsSecret(value) then
        return nil
    end
    return value and true or false
end

-- UNIT_COMBAT only names plain tokens, so "targettarget" has to be mapped to one.
local function groupTokenFor(unit)
    if ask(UnitIsUnit, unit, "player") then
        return "player"
    end
    if UnitExists("pet") and ask(UnitIsUnit, unit, "pet") then
        return "pet"
    end
    local prefix, count = "party", 4
    if IsInRaid and IsInRaid() then
        prefix, count = "raid", 40
    end
    for i = 1, count do
        local token = prefix .. i
        if UnitExists(token) and ask(UnitIsUnit, unit, token) then
            return token
        end
    end
    return nil
end

local function newBook()
    return { tracks = {}, hits = {}, outcomes = {}, interval = nil, confidence = 0, lastHit = nil, count = 0 }
end

function Incoming:Book(key, create)
    local book = self.books[key]
    if not book and create then
        book = newBook()
        self.books[key] = book
    end
    return book
end

local function isLive(book, now)
    for _, track in ipairs(book.tracks) do
        if now - track.last <= track.interval * IDLE_FACTOR then
            return true
        end
    end
    return false
end

function Incoming:IsLive(key, now)
    local book = self.books[key]
    return book ~= nil and isLive(book, now)
end

function Incoming:Sync()
    local book = self:Book(self.watched, true)
    self.tracks, self.hits, self.outcomes = book.tracks, book.hits, book.outcomes
    self.interval, self.confidence = book.interval, book.confidence
end

local function isGroupToken(unit)
    return unit == "player" or unit == "pet" or string.find(unit, "^party%d+$") ~= nil or string.find(unit, "^raid%d+$") ~= nil
end

-- Is the target an enemy or a friend? An answer the client withholds keeps the last one for this target.
function Incoming:ReadTarget()
    if not UnitExists("target") then
        self.targetKind = nil
        return nil
    end
    local canAttack = ask(UnitCanAttack, "player", "target")
    if canAttack then
        self.targetKind = "hostile"
    elseif canAttack == false then
        local friend = ask(UnitIsFriend, "player", "target")
        if friend ~= nil then
            self.targetKind = friend and "friendly" or nil
        end
    end
    return self.targetKind
end

-- The book a hit under this token is filed in; nil = not a hit this timer keeps.
function Incoming:BookKeyFor(unit)
    if type(unit) ~= "string" then
        return nil
    end
    if isGroupToken(unit) then
        return (unit == "player" or UnitExists(unit)) and unit or nil
    elseif unit == "targettarget" then
        return self.targetKind == "hostile" and unit or nil -- whoever my enemy is hitting
    elseif unit == "target" then
        return self.targetKind == "friendly" and unit or nil -- a friend I target (hits on an enemy are ours)
    elseif unit == ns:GetOption("watchUnit") then
        return unit
    end
    return nil
end

-- Whose hits the bar is for, before asking whether anybody is hitting them; true as second value when
-- the user named the unit (then nobody else is shown).
function Incoming:ResolveWatched()
    local override = ns:GetOption("watchUnit")
    if override and UnitExists(override) then
        return override, true
    end
    local kind = self:ReadTarget()
    if kind == "hostile" then
        if UnitExists("targettarget") then
            return groupTokenFor("targettarget") or "targettarget"
        end
    elseif kind == "friendly" and not ask(UnitIsUnit, "target", "player") then
        return groupTokenFor("target") or "target"
    end
    return "player"
end

function Incoming:Reset(reason)
    self.books = {}
    self:Sync()
    ns:Log("incoming_reset", reason)
    ns:Fire("INCOMING_CHANGED")
end

-- The bar's book: the primary one while somebody is hitting them; else whoever IS being hit - the one
-- already shown for as long as that lasts, then the one hit last.
function Incoming:Choose(reason)
    local now = GetTime()
    local primary = self.primary
    local shown = primary
    if not self.primaryChosen and not self:IsLive(primary, now) then
        if self.watched ~= primary and self:IsLive(self.watched, now) then
            shown = self.watched
        else
            local latest
            for key, book in pairs(self.books) do
                if key ~= primary and book.lastHit and isLive(book, now)
                    and (not latest or book.lastHit > latest or (book.lastHit == latest and key < shown)) then
                    shown, latest = key, book.lastHit
                end
            end
        end
    end
    local changed = shown ~= self.watched
    self.watched = shown
    self:Sync()
    if changed then
        self.watchChanges = self.watchChanges + 1
        ns:Log("incoming_watch", { unit = shown, instead = shown ~= primary and primary or nil, why = reason })
        ns:Fire("INCOMING_CHANGED")
    end
end

function Incoming:UpdateWatched(reason)
    self.primary, self.primaryChosen = self:ResolveWatched()
    self:Choose(reason)
    self:ReadPrior(reason)
end

-- The hostile target's attack speed. Readable out of combat, secret in combat
-- (measured) - so a secret answer must NOT wipe what we noted before the pull.
function Incoming:ReadPrior(reason, targetChanged)
    if targetChanged then
        self.prior = nil
    end
    if not UnitExists("target") or ask(UnitCanAttack, "player", "target") == false then
        self.prior = nil
        return
    end
    local ok, speed = pcall(UnitAttackSpeed, "target")
    local readable = ok and not ns.IsSecret(speed) and type(speed) == "number" and speed > 0
    if readable then
        self.prior = speed
    end
    local verdict = readable and speed or (ok and "secret" or "error")
    if self.lastPriorVerdict ~= verdict then
        self.lastPriorVerdict = verdict
        ns:Log("target_attack_speed", { value = verdict, kept = self.prior, why = reason })
    end
end

------------------------------------------------------------------------
-- The model
------------------------------------------------------------------------
local function median(values)
    local sorted = {}
    for i, value in ipairs(values) do
        sorted[i] = value
    end
    table.sort(sorted)
    local n = #sorted
    if n == 0 then
        return nil
    end
    if n % 2 == 1 then
        return sorted[(n + 1) / 2]
    end
    return (sorted[n / 2] + sorted[n / 2 + 1]) / 2
end

local function tolerance(interval)
    return math.max(0.3, interval * 0.2)
end

function Incoming:ExpireTracks(now, book)
    local tracks = (book or self).tracks
    for index = #tracks, 1, -1 do
        local track = tracks[index]
        if now - track.last > track.interval * IDLE_FACTOR then
            table.remove(tracks, index)
        end
    end
end

function Incoming:NewTrack(now, book)
    local tracks = (book or self).tracks
    local interval = self.prior
    if not interval then
        for _, other in ipairs(tracks) do
            if other.hits >= 2 then
                interval = other.interval -- probably the same kind of mob
                break
            end
        end
    end
    local track = { last = now, interval = interval or DEFAULT_INTERVAL, deltas = {}, hits = 1 }
    if #tracks >= MAX_TRACKS then
        local stalest = 1
        for index, other in ipairs(tracks) do
            if other.last < tracks[stalest].last then
                stalest = index
            end
        end
        table.remove(tracks, stalest)
    end
    tracks[#tracks + 1] = track
    return track
end

local function learnInterval(self, track, delta)
    if delta < MIN_INTERVAL or delta > MAX_INTERVAL then
        return
    end
    track.deltas[#track.deltas + 1] = delta
    if #track.deltas > MAX_DELTAS then
        table.remove(track.deltas, 1)
    end
    local observed = median(track.deltas)
    if self.prior and not (#track.deltas >= 3 and math.abs(observed - self.prior) / self.prior > PRIOR_TRUST) then
        track.interval = self.prior -- the game told us; trust it until the rhythm clearly disagrees (slow, haste)
    else
        track.interval = observed
    end
end

local function recordOutcome(book, predicted)
    local outcomes = book.outcomes
    outcomes[#outcomes + 1] = predicted
    if #outcomes > OUTCOME_WINDOW then
        table.remove(outcomes, 1)
    end
end

local function score(self, err)
    local stats = self.stats
    stats.scored = stats.scored + 1
    stats.absErrorSum = stats.absErrorSum + math.abs(err)
    stats.errors[#stats.errors + 1] = math.floor(err * 1000) / 1000
    if #stats.errors > 80 then
        table.remove(stats.errors, 1)
    end
end

local function trackConfidence(self, track)
    if track.hits >= 3 then
        return 0.95
    elseif track.hits == 2 or self.prior then
        return 0.8
    end
    return 0.3
end

-- A melee swing landed on the unit of this book (the shown one when none is named). Every book learns;
-- the session's score (stats) counts the book the bar shows, or is about to.
function Incoming:OnHit(now, action, key)
    key = key or self.watched
    local book = self:Book(key, true)
    self:ExpireTracks(now, book)
    local best, bestDiff
    for _, track in ipairs(book.tracks) do
        if now - track.last < DUPLICATE_WINDOW then
            return
        end
        local diff = now - (track.last + track.interval)
        if not bestDiff or math.abs(diff) < math.abs(bestDiff) then
            best, bestDiff = track, diff
        end
    end

    local counted = key == self.watched or key == self.primary
    local stats = counted and self.stats or { errors = {} } -- (a book nobody is shown: learned, not scored)
    stats.hits = (stats.hits or 0) + 1
    book.count, book.lastHit = book.count + 1, now
    book.hits[#book.hits + 1] = now
    if #book.hits > 10 then
        table.remove(book.hits, 1)
    end

    local track, verdict
    if best and math.abs(bestDiff) <= tolerance(best.interval) then
        -- the swing that track was waiting for
        track, verdict = best, "predicted"
        stats.matched = (stats.matched or 0) + 1
        if counted then
            score(self, bestDiff)
        end
        recordOutcome(book, true)
        learnInterval(self, track, now - track.last)
        track.last, track.hits = now, track.hits + 1
    elseif best and bestDiff > 0 then
        -- late: that attacker was held up. Re-phase; do not learn the gap.
        track, verdict = best, "late"
        stats.rephased = (stats.rephased or 0) + 1
        if counted then
            score(self, bestDiff)
        end
        recordOutcome(book, false)
        track.last = now
    else
        -- earlier than anyone was due (or the first hit of all): another attacker
        track, verdict = self:NewTrack(now, book), "new attacker"
        stats.newAttackers = (stats.newAttackers or 0) + 1
        if best then
            recordOutcome(book, false) -- a hit the bar did not announce
        end
    end

    book.interval = track.interval
    local predicted, total = 0, #book.outcomes
    for _, outcome in ipairs(book.outcomes) do
        if outcome then
            predicted = predicted + 1
        end
    end
    local reliability = total > 0 and (0.3 + 0.7 * predicted / total) or 1
    book.confidence = trackConfidence(self, track) * reliability
    self:Sync()

    if counted then
        ns:Log("incoming_hit", {
            on = key,
            action = action,
            verdict = verdict,
            off = best and math.floor(bestDiff * 100) / 100 or nil,
            interval = math.floor(track.interval * 100) / 100,
            attackers = #book.tracks,
        })
    end
    ns:Fire("INCOMING_CHANGED")
end

-- for /fct diag: every book, in short
function Incoming:Describe()
    local now = GetTime()
    local books = {}
    for key, book in pairs(self.books) do
        books[key] = { hits = book.count, attackers = #book.tracks, live = isLive(book, now) or nil,
            sinceHit = book.lastHit and math.floor((now - book.lastHit) * 10) / 10 or nil, interval = book.interval }
    end
    return { watched = self.watched, primary = self.primary, targetKind = self.targetKind or "none", watchChanges = self.watchChanges, books = books }
end

-- active, fraction (0 -> 1 towards the next hit), remaining, confidence, attackers
function Incoming:GetProgress(now)
    local soonest, soonestRemaining
    local attackers = 0
    for _, track in ipairs(self.tracks) do
        if now - track.last <= track.interval * IDLE_FACTOR then
            attackers = attackers + 1
            local remaining = track.last + track.interval - now
            if not soonestRemaining or remaining < soonestRemaining then
                soonest, soonestRemaining = track, remaining
            end
        end
    end
    if not soonest then
        return false, 0, 0, 0, 0
    end
    if soonestRemaining <= 0 then
        return true, 1, 0, self.confidence, attackers -- due any moment
    end
    return true, 1 - soonestRemaining / soonest.interval, soonestRemaining, self.confidence, attackers
end

------------------------------------------------------------------------
-- Events
------------------------------------------------------------------------
local function isMeleeSwing(action, school)
    if AVOIDED[action] then
        return true
    end
    return LANDED[action] and school == PHYSICAL or false
end

ns:On("UNIT_COMBAT", function(_, unit, action, flagText, amount, school)
    local stats = Incoming.stats
    stats.events = stats.events + 1
    if ns.AnySecret(unit, action, school) then
        stats.secretEvents = stats.secretEvents + 1
        if not Incoming.loggedSecret then
            Incoming.loggedSecret = true
            ns:Log("unit_combat_secret", { unit = ns.Describe(unit), action = ns.Describe(action), school = ns.Describe(school) })
        end
        return
    end

    -- Raw samples for the experiment: what does this client actually send?
    local samples = Incoming.rawSamples
    if #samples < RAW_SAMPLE_MAX then
        samples[#samples + 1] = {
            t = math.floor(GetTime() * 1000) / 1000,
            unit = unit,
            action = action,
            flag = ns.IsSecret(flagText) and "<secret>" or flagText,
            amount = ns.IsSecret(amount) and "<secret>" or amount,
            school = school,
            combat = InCombatLockdown() and 1 or nil,
        }
    end

    if isMeleeSwing(action, school) then
        local key = Incoming:BookKeyFor(unit)
        if key then
            Incoming:OnHit(GetTime(), action, key)
            Incoming:Choose("hit") -- somebody the bar was not on may be the one being hit now
        end
    end
end)

ns:On("PLAYER_TARGET_CHANGED", function()
    Incoming.targetKind = nil      -- another unit: ask afresh
    Incoming.books.target = nil    -- "target" is somebody else now (the group's own books stay)
    Incoming:ReadPrior("target changed", true)
    Incoming:UpdateWatched("target changed")
end)

ns:On("UNIT_TARGET", function(_, unit)
    if unit == "target" then
        Incoming:UpdateWatched("target's target changed")
    end
end)

ns:On("GROUP_ROSTER_UPDATE", function()
    Incoming:UpdateWatched("roster")
end)

ns:On("UNIT_ATTACK_SPEED", function(_, unit)
    if unit == "target" then
        ns:Log("target_attack_speed_event", "UNIT_ATTACK_SPEED fired for target")
        Incoming:ReadPrior("UNIT_ATTACK_SPEED")
    end
end)

ns:Listen("COMBAT_START", function()
    Incoming:UpdateWatched("combat start")
end)

ns:Listen("COMBAT_END", function()
    C_Timer.After(3, function()
        if not ns.inCombat then
            ns.SafeCall(Incoming.Reset, Incoming, "out of combat")
        end
    end)
end)

ns:Listen("OPTION_CHANGED", function(_, key)
    if key == "watchUnit" then
        Incoming:UpdateWatched("option")
    end
end)

ns:Listen("LOGIN", function()
    Incoming:UpdateWatched("login")
    C_Timer.NewTicker(1, function()
        ns.SafeCall(Incoming.UpdateWatched, Incoming, "tick")
    end)
end)

ns:RegisterCommand("watch", "whose incoming hits to time: 'auto' (default), or a unit such as focus / party2", function(rest)
    local unit = string.lower(rest or "")
    if unit == "" or unit == "auto" then
        ns:SetOption("watchUnit", nil)
        ns:Print("enemy timer: auto - currently watching", Incoming.watched)
    else
        ns:SetOption("watchUnit", unit)
        ns:Print("enemy timer: watching", unit, UnitExists(unit) and "" or "(no such unit right now - using auto until it exists)")
    end
end)
