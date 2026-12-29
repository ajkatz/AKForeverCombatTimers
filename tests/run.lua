-- AKForeverCombatTimers scenario tests. Run from the repo root:
--     lua tests/run.lua
-- Every scenario loads a fresh copy of the addon into the mock client, and fails
-- if the addon raised ANY Lua error along the way (caught or not).
package.path = "./tests/?.lua;" .. package.path
local Mock = require("wowmock")

local failures, passed = {}, 0

local function check(condition, message)
    if not condition then
        error(message or "check failed", 2)
    end
end

local function equal(actual, expected, what)
    if actual ~= expected then
        error((what or "value") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
    end
end

local function near(actual, expected, tolerance, what)
    if type(actual) ~= "number" or math.abs(actual - expected) > tolerance then
        error((what or "value") .. ": expected about " .. tostring(expected) .. ", got " .. tostring(actual), 2)
    end
end

local expectForbidden = false

local function scenario(name, fn)
    expectForbidden = false
    local ok, err = xpcall(fn, debug.traceback)
    if ok and #Mock.errors > 0 then
        ok, err = false, "addon raised errors:\n      " .. table.concat(Mock.errors, "\n      ")
    end
    if ok and not expectForbidden and #Mock.forbiddenCalls > 0 then
        ok, err = false, "addon triggered a forbidden action (the client would show the 'blocked' dialog): "
            .. table.concat(Mock.forbiddenCalls, ", ")
    end
    if ok then
        passed = passed + 1
        Mock.realPrint("  ok    " .. name)
    else
        failures[#failures + 1] = name
        Mock.realPrint("  FAIL  " .. name .. "\n      " .. tostring(err):gsub("\n", "\n      "))
    end
end

local MH, OH, RG = 0, 1, 2
local WIDTH = 220

local function start(options, setup)
    options = options or {}
    options.login = false
    local ns, state = Mock.install(options)
    if setup then
        setup(state)
    end
    Mock.login()
    if not options.fade then
        ns.BarSettings:SetBlock("fade", false) -- most scenarios look at WHAT is shown; fading has its own
    end
    Mock.advance(0.1)
    return ns, state
end

-- Let time pass the way the game does: a frame at a time, each with an update of the bars.
local function run(ns, seconds, step)
    step = step or 0.05
    local elapsed = 0
    while elapsed < seconds - 1e-9 do
        local slice = math.min(step, seconds - elapsed)
        Mock.advance(slice)
        ns.Bars:Update()
        elapsed = elapsed + slice
    end
end

local function boar(state, victim)
    state.units.target = { id = "boar", name = "Boar", hostile = true }
    state.units.targettarget = victim or { id = "player", name = "Purrdee" }
    Mock.fire("PLAYER_TARGET_CHANGED")
end

Mock.realPrint("AKForeverCombatTimers tests")

-- Your own swings ---------------------------------------------------------------
scenario("PLAYER_SWING drives the bar: fills across the swing, then goes idle", function()
    local ns = start()
    Mock.swing(2.6, MH)
    local active, fraction, remaining = ns.Swings:GetProgress("MH", Mock.now)
    check(active); near(fraction, 0, 0.001); near(remaining, 2.6, 0.001)

    Mock.advance(1.3)
    ns.Bars:Update()
    near(ns.Bars.bars.MH.fill:GetWidth(), WIDTH / 2, 0.5, "half way")
    equal(ns.Bars.bars.MH.time:GetText(), "1.3")

    Mock.advance(1.4)
    active = ns.Swings:GetProgress("MH", Mock.now)
    equal(active, false, "idle after the swing lands")
    ns.Bars:Update()
    equal(ns.Bars.bars.MH.fill:IsShown(), false)
end)

scenario("main hand, off hand and ranged are timed separately; bars follow what the character can do", function()
    local ns, state = start(nil, function(s) s.attackSpeed.player = { 2.6, 1.8, nil } end)
    Mock.setCombat(true)
    Mock.swing(2.6, MH)
    Mock.advance(0.5)
    Mock.swing(1.8, OH)
    Mock.advance(0.5)
    local _, mainFraction = ns.Swings:GetProgress("MH", Mock.now)
    local _, offFraction = ns.Swings:GetProgress("OH", Mock.now)
    near(mainFraction, 1.0 / 2.6, 0.001); near(offFraction, 0.5 / 1.8, 0.001)
    ns.Bars:Update()
    equal(ns.Bars.bars.OH:IsShown(), true, "off-hand bar while dual wielding")
    equal(ns.Bars.bars.RG:IsShown(), false, "no ranged bar for a melee class that has not shot")

    state.attackSpeed.player = { 2.6, nil, nil }
    Mock.fire("UNIT_ATTACK_SPEED", "player")
    ns.Bars:Update()
    equal(ns.Bars.bars.OH:IsShown(), false, "off-hand bar gone with the off-hand weapon")

    Mock.swing(2.0, RG) -- threw something
    ns.Bars:Update()
    equal(ns.Bars.bars.RG:IsShown(), true, "ranged bar appears around a ranged attack")
    Mock.advance(13)
    ns.Bars:Update()
    equal(ns.Bars.bars.RG:IsShown(), false, "and leaves again")
end)

scenario("hunters: the ranged bar has its row from the start and shows while shooting", function()
    local ns = start({ class = "HUNTER" }, function(s) s.attackSpeed.player = { 2.0, nil, 2.8 } end)
    Mock.setCombat(true)
    ns.Bars:Update()
    equal(ns.Bars.bars.RG.slotted, true, "a row of its own")
    equal(ns.Bars.bars.RG:IsShown(), false, "'when used': nothing to show yet")
    Mock.swing(2.8, RG)
    ns.Bars:Update()
    equal(ns.Bars.bars.RG:IsShown(), true)
end)

scenario("the aim: a bow, gun, crossbow or thrown weapon runs its cycle in two phases on the ranged bar - the wait fills it like a swing, then the half-second aim fills it again as a quick red cast labelled Aim; a wand or nothing in the slot runs one plain phase", function()
    local GUN, WAND, THROWN = 2100, 2119, 2116
    local ns, state = start({ class = "HUNTER", worn = { [18] = GUN }, itemKinds = { [GUN] = { 2, 3 }, [WAND] = { 2, 19 }, [THROWN] = { 2, 16 } } },
        function(s) s.attackSpeed.player = { 2.0, nil, 2.091 } end)
    equal(ns.Swings.ranged.kind, "gun", "the ranged slot read at login")
    equal(ns.Swings:AimSeconds("RG"), 0.5); equal(ns.Swings:AimSeconds("MH"), nil, "melee has no aim")
    Mock.setCombat(true)
    Mock.swing(2.091, RG)
    local bar = ns.Bars.bars.RG
    -- the wait: 1.591 s, filling as a swing does
    Mock.advance(1.0)
    local active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    check(active); equal(phase, "wait"); near(fraction, 1.0 / 1.591, 0.001); near(remaining, 0.591, 0.001)
    ns.Bars:Update()
    near(bar.fill:GetWidth(), WIDTH * 1.0 / 1.591, 0.5, "the bar fills over the wait, not the whole cycle")
    equal(bar.time:GetText(), "0.6", "seconds until the aim")
    equal(bar.label:GetText(), "Ranged"); equal(bar.phase, "wait")
    -- the aim: half a second, filling again from empty, in red, labelled
    Mock.advance(0.7)
    active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    equal(phase, "aim"); near(fraction, (1.7 - 1.591) / 0.5, 0.001); near(remaining, 2.091 - 1.7, 0.001)
    ns.Bars:Update()
    near(bar.fill:GetWidth(), WIDTH * (1.7 - 1.591) / 0.5, 0.5, "a quick cast of its own")
    equal(bar.label:GetText(), "Aim"); equal(bar.phase, "aim")
    equal(bar.time:GetText(), "0.4", "seconds until the shot")
    -- aimed, standing still: the bar holds full for the shot, which is the server's now
    Mock.advance(0.5)
    local note
    active, fraction, remaining, phase, note = ns.Swings:GetPhasedProgress("RG", Mock.now)
    check(active, "held for the shot"); equal(phase, "aim"); near(fraction, 1, 0.001); equal(note, "held")
    ns.Bars:Update()
    equal(bar.time:GetText(), "aimed"); equal(bar.fill:IsShown(), true)
    -- the next shot: the label is Ranged again for the wait, and the shot's lateness against the aim is kept
    Mock.swing(2.091, RG)
    ns.Bars:Update()
    equal(bar.label:GetText(), "Ranged"); equal(bar.phase, "wait")
    near(ns.Swings.autoRepeat.aimLags[1], 2.2 - 2.091, 0.001, "the shot came this long after the aim was done")
    -- a wand: the same half second, under its own word
    state.worn[18] = WAND
    Mock.fire("PLAYER_EQUIPMENT_CHANGED", 18)
    equal(ns.Swings.ranged.kind, "wand")
    equal(ns.Swings:AimSeconds("RG"), 0.5, "a wand winds up the same half second")
    Mock.swing(1.5, RG)
    Mock.advance(1.2)
    active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    equal(phase, "windup"); near(fraction, (1.2 - 1.0) / 0.5, 0.001)
    ns.Bars:Update()
    equal(bar.label:GetText(), "Wind-up"); equal(bar.phase, "windup")
    -- something thrown: the two phases again
    state.worn[18] = THROWN
    Mock.fire("PLAYER_EQUIPMENT_CHANGED", 18)
    equal(ns.Swings.ranged.kind, "thrown")
    Mock.swing(2.0, RG)
    Mock.advance(1.6)
    local _, _, _, thrownPhase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    equal(thrownPhase, "aim", "thrown weapons aim too")
    -- the slot empty: nothing to aim with, one plain phase
    state.worn[18] = nil
    Mock.fire("PLAYER_EQUIPMENT_CHANGED", 18)
    equal(ns.Swings.ranged.kind, nil); equal(ns.Swings:AimSeconds("RG"), nil)
    Mock.swing(1.5, RG)
    Mock.advance(1.2)
    active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    equal(phase, nil); near(fraction, 1.2 / 1.5, 0.001)
    -- the melee bars never have phases
    Mock.swing(2.0, MH)
    Mock.advance(1.9)
    local _, _, _, meleePhase = ns.Swings:GetPhasedProgress("MH", Mock.now)
    equal(meleePhase, nil)
    check(#Mock.errors == 0)
end)

scenario("the aim follows the feet - by the client's own movement events, since GetUnitSpeed is a secret in a fight: moving when the cooldown ends, the aim waits ('moving') past the cycle's end; standing still starts it, a step restarts it, aimed it holds ('aimed') until the shot's own event; out of range for too long, the bar gives up", function()
    local GUN = 2100
    local ns = start({ class = "HUNTER", worn = { [18] = GUN }, itemKinds = { [GUN] = { 2, 3 } }, movementSecretInCombat = true }, function(s) s.attackSpeed.player = { 2.0, nil, 2.091 } end)
    Mock.setCombat(true)
    check(ns.IsSecret(GetUnitSpeed("player")), "the speed is a secret in this fight: the events must do")
    local bar = ns.Bars.bars.RG
    Mock.swing(2.091, RG)
    Mock.setSpeed(7) -- running
    Mock.advance(1.8) -- the cooldown ended at 1.591, on the move
    local active, fraction, remaining, phase, note = ns.Swings:GetPhasedProgress("RG", Mock.now)
    check(active); equal(phase, "aim"); near(fraction, 0, 0.001); equal(note, "moving")
    ns.Bars:Update()
    equal(bar.label:GetText(), "Aim"); equal(bar.time:GetText(), "moving")
    Mock.advance(1.0) -- still running: past the cycle's end, and still on the bar
    active, fraction, remaining, phase, note = ns.Swings:GetPhasedProgress("RG", Mock.now)
    check(active, "no shot while moving: the aim waits, the bar stays"); equal(note, "moving")
    ns.Bars:Update()
    equal(bar:IsShown(), true); equal(bar.fill:IsShown(), true)
    -- the hunter stops: the aim starts from here
    Mock.setSpeed(0)
    Mock.advance(0.3)
    active, fraction, remaining, phase, note = ns.Swings:GetPhasedProgress("RG", Mock.now)
    equal(phase, "aim"); near(fraction, 0.6, 0.001); near(remaining, 0.2, 0.001); equal(note, nil)
    ns.Bars:Update()
    equal(bar.time:GetText(), "0.2")
    -- a step restarts it
    Mock.setSpeed(7)
    Mock.advance(0.1)
    active, fraction, remaining, phase, note = ns.Swings:GetPhasedProgress("RG", Mock.now)
    near(fraction, 0, 0.001); equal(note, "moving")
    equal(ns.Swings.autoRepeat.aimsInterrupted, 1, "a step into a running aim is counted")
    Mock.setSpeed(0)
    Mock.advance(0.25)
    active, fraction = ns.Swings:GetPhasedProgress("RG", Mock.now)
    near(fraction, 0.5, 0.001, "from the stop, not from where it was")
    Mock.advance(0.3)
    active, fraction, remaining, phase, note = ns.Swings:GetPhasedProgress("RG", Mock.now)
    check(active); near(fraction, 1, 0.001); equal(note, "held", "aimed: the shot is the server's")
    -- the shot
    Mock.advance(0.06)
    Mock.swing(2.091, RG)
    near(ns.Swings.autoRepeat.aimLags[1], 0.11, 0.002, "the shot came this long after the aim was done") -- (kept to the millisecond, floored)
    equal(select(4, ns.Swings:GetPhasedProgress("RG", Mock.now)), "wait")
    equal(ns.Swings.movement.starts, 2); equal(ns.Swings.movement.stops, 2, "the feet were heard, twice each way")
    equal(ns.Diagnostics:Collect().player.movement.stops, 2, "and the report says so")
    -- a jump is a step too
    Mock.advance(1.7)
    Mock.setFalling(true)
    equal(select(5, ns.Swings:GetPhasedProgress("RG", Mock.now)), "moving", "airborne: no aim")
    Mock.setFalling(false)
    -- aimed but no shot for ten seconds (out of range, say): the bar gives up
    Mock.advance(0.6)
    check((ns.Swings:GetPhasedProgress("RG", Mock.now)), "aiming again on the ground")
    Mock.advance(10.5)
    equal((ns.Swings:GetPhasedProgress("RG", Mock.now)), false, "patience is ten seconds")
    check(#Mock.errors == 0)
end)

scenario("the first shot: Auto Shot switched on starts the aim at once - a half-second Aim with no wait before it - and the first swing takes over; switched off before it fires, the aim goes; a wand or a running cycle gets nothing from it; how long the first shot took to come is kept for /fct diag", function()
    local GUN, WAND = 2100, 2119
    local ns, state = start({ class = "HUNTER", worn = { [18] = GUN }, itemKinds = { [GUN] = { 2, 3 }, [WAND] = { 2, 19 } } },
        function(s) s.attackSpeed.player = { 2.0, nil, 2.091 } end)
    Mock.setCombat(true)
    local bar = ns.Bars.bars.RG
    Mock.fire("START_AUTOREPEAT_SPELL")
    local active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    check(active, "the aim runs from the moment Auto Shot is on"); equal(phase, "aim"); near(fraction, 0, 0.001); near(remaining, 0.5, 0.001)
    Mock.advance(0.3)
    ns.Bars:Update()
    equal(bar.label:GetText(), "Aim"); equal(bar.phase, "aim")
    near(bar.fill:GetWidth(), WIDTH * 0.6, 0.5, "a quick cast of half a second")
    equal(bar.time:GetText(), "0.2")
    -- the first shot fires: the swing event takes over with a whole cycle, wait first
    Mock.advance(0.2)
    Mock.swing(2.091, RG)
    active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    equal(phase, "wait"); near(fraction, 0, 0.001)
    ns.Bars:Update()
    equal(bar.label:GetText(), "Ranged")
    near(ns.Swings.autoRepeat.firstSwingAfter[1], 0.5, 0.001, "the first shot came half a second after Auto Shot went on: measured and kept")
    equal(ns.Swings.autoRepeat.starts, 1)
    local report = ns.Diagnostics:Collect()
    near(report.player.autoShot.firstSwingAfter[1], 0.5, 0.001, "and in the report"); equal(report.player.rangedWeapon.kind, "gun")
    -- Auto Shot switched on again while the cycle's cooldown runs (a cancel does not stop the game's cooldown):
    -- the cycle carries on - its wait, then the aim - never an aim before the cooldown is up
    Mock.advance(1.0)
    Mock.fire("START_AUTOREPEAT_SPELL")
    active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    equal(phase, "wait"); near(fraction, 1.0 / 1.591, 0.001, "the running cooldown stands: no aim before it is up")
    equal(ns.Swings.autoRepeat.resumed, 1, "counted as a resume of a running cycle")
    ns.Bars:Update()
    equal(bar.label:GetText(), "Ranged")
    Mock.advance(0.7)
    equal(select(4, ns.Swings:GetPhasedProgress("RG", Mock.now)), "aim")
    Mock.advance(0.5)
    Mock.swing(2.091, RG)
    Mock.advance(2.2)
    -- switched on, then off before the first shot: the aim goes
    Mock.fire("START_AUTOREPEAT_SPELL")
    Mock.advance(0.2)
    check((ns.Swings:GetPhasedProgress("RG", Mock.now)), "aiming")
    Mock.fire("STOP_AUTOREPEAT_SPELL")
    equal((ns.Swings:GetPhasedProgress("RG", Mock.now)), false, "nothing will fire: the aim is gone")
    ns.Bars:Update()
    equal(bar.fill:IsShown(), false)
    -- stopped mid-cycle, then started again: the stop takes the bar down (nothing fires while it is off), but
    -- the game's cooldown runs on - the restart picks the cycle up where it stands, its wait first, then the aim
    Mock.fire("START_AUTOREPEAT_SPELL")
    Mock.advance(0.5)
    Mock.swing(2.091, RG)
    Mock.advance(0.8)
    check(select(4, ns.Swings:GetPhasedProgress("RG", Mock.now)) == "wait", "in the wait of a cycle")
    Mock.fire("STOP_AUTOREPEAT_SPELL")
    equal((ns.Swings:GetPhasedProgress("RG", Mock.now)), false, "stopped: nothing fires while it is off, the bar goes")
    ns.Bars:Update()
    equal(bar.fill:IsShown(), false)
    Mock.advance(0.4)
    Mock.fire("START_AUTOREPEAT_SPELL")
    active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    check(active, "started again: the cycle, where it stands"); equal(phase, "wait"); near(fraction, 1.2 / 1.591, 0.001)
    ns.Bars:Update()
    equal(bar.label:GetText(), "Ranged")
    Mock.advance(0.4) -- the cooldown is up at 1.591: the aim, half a second uninterrupted
    active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    equal(phase, "aim"); near(fraction, (1.6 - 1.591) / 0.5, 0.001)
    Mock.advance(0.5)
    Mock.swing(2.091, RG)
    equal(select(4, ns.Swings:GetPhasedProgress("RG", Mock.now)), "wait")
    equal(ns.Swings.autoRepeat.stops, 2)
    -- stopped in the aim and started again after the cycle's end: the half second runs from the switch-on, never earlier
    Mock.advance(1.8) -- in the aim (the cooldown was up at 1.591)
    Mock.fire("STOP_AUTOREPEAT_SPELL")
    Mock.advance(0.6) -- past the cycle's end (2.091)
    Mock.fire("START_AUTOREPEAT_SPELL")
    active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    check(active); equal(phase, "aim"); near(fraction, 0, 0.001, "no pre-aim: the half second runs from the switch-on")
    Mock.advance(0.25)
    active, fraction = ns.Swings:GetPhasedProgress("RG", Mock.now)
    near(fraction, 0.5, 0.001)
    Mock.advance(0.25)
    Mock.swing(2.091, RG)
    near(ns.Swings.autoRepeat.aimLags[1], 0, 0.002)
    Mock.advance(2.2)
    -- a wand's Shoot switched on: the same half second as a gun's aim (measured), under the word "Wind-up",
    -- the feet's rules the same; its cycles end in a wind-up too
    state.worn[18] = WAND
    Mock.fire("PLAYER_EQUIPMENT_CHANGED", 18)
    equal(ns.Swings:AimSeconds("RG"), 0.5, "a wand winds up the same half second")
    Mock.fire("START_AUTOREPEAT_SPELL")
    active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    check(active); equal(phase, "windup"); near(fraction, 0, 0.001); near(remaining, 0.5, 0.001)
    Mock.advance(0.3)
    ns.Bars:Update()
    equal(bar.label:GetText(), "Wind-up"); equal(bar.phase, "windup")
    near(bar.fill:GetWidth(), WIDTH * 0.6, 0.5)
    Mock.setSpeed(7) -- a step restarts a wind-up too
    Mock.advance(0.2)
    active, fraction, remaining, phase, note = ns.Swings:GetPhasedProgress("RG", Mock.now)
    equal(phase, "windup"); equal(note, "moving")
    Mock.setSpeed(0)
    Mock.advance(0.6)
    active, fraction, remaining, phase, note = ns.Swings:GetPhasedProgress("RG", Mock.now)
    check(active); equal(note, "held", "wound up: the shot is the server's")
    ns.Bars:Update()
    equal(bar.time:GetText(), "ready")
    Mock.swing(1.8, RG) -- the first wand shot: a cycle of the wand's speed, its wait first
    Mock.advance(1.0)
    active, fraction, remaining, phase = ns.Swings:GetPhasedProgress("RG", Mock.now)
    check(active); equal(phase, "wait"); near(fraction, 1.0 / 1.3, 0.001)
    ns.Bars:Update()
    equal(bar.label:GetText(), "Ranged")
    Mock.advance(0.5)
    equal(select(4, ns.Swings:GetPhasedProgress("RG", Mock.now)), "windup", "and the wind-up at its end")
    -- a shot that comes while the feet move is counted: the measure of whether a wand minds the feet at all
    Mock.setSpeed(7)
    Mock.swing(1.8, RG)
    equal(ns.Swings.autoRepeat.shotsWhileMoving, 1)
    Mock.setSpeed(0)
    equal(ns.Swings.autoRepeat.starts, 7)
    check(#Mock.errors == 0)
end)

scenario("an attack speed change rescales what is left of the running swing", function()
    local ns, state = start(nil, function(s) s.attackSpeed.player = { 2.0, nil, nil } end)
    Mock.swing(2.0, MH)
    Mock.advance(1.0) -- 1.0s left at speed 2.0
    state.attackSpeed.player = { 1.0, nil, nil } -- haste doubles attack speed
    Mock.fire("UNIT_ATTACK_SPEED", "player")
    local active, fraction, remaining = ns.Swings:GetProgress("MH", Mock.now)
    check(active); near(remaining, 0.5, 0.001, "half the time left"); near(fraction, 0.5, 0.001, "same place on the bar")
end)

scenario("out of range dims the bar, like Blizzard's", function()
    local ns = start()
    equal(Mock.rangeChecks[MH], true, "range checks requested from the client")
    Mock.setCombat(true)
    Mock.swing(2.6, MH)
    Mock.fire("PLAYER_SWING_RANGE_UPDATE", MH, false, true)
    ns.Bars:Update()
    near(ns.Bars.bars.MH:GetAlpha(), 0.4, 0.001)
    Mock.fire("PLAYER_SWING_RANGE_UPDATE", MH, true, true)
    ns.Bars:Update()
    equal(ns.Bars.bars.MH:GetAlpha(), 1)
    Mock.fire("PLAYER_SWING_RANGE_UPDATE", MH, false, false) -- no range check made: not "out of range"
    ns.Bars:Update()
    equal(ns.Bars.bars.MH:GetAlpha(), 1)
end)

scenario("secret or nonsense swing payloads are ignored, not fatal", function()
    local ns, state = start()
    Mock.swing(Mock.SECRET, MH)
    equal(ns.Swings.locked, "secret")
    equal((ns.Swings:GetProgress("MH", Mock.now)), false)
    Mock.swing(0, MH); Mock.swing(2.6, 7); Mock.swing(nil, MH)
    equal(ns.Swings.state.MH.count, 0)
    state.attackSpeed.player = Mock.SECRET
    Mock.fire("UNIT_ATTACK_SPEED", "player")
    Mock.swing(2.6, MH)
    equal(ns.Swings.locked, nil)
    check((ns.Swings:GetProgress("MH", Mock.now)))
    equal(ns.Swings:IsAvailable("MH"), true)
end)

scenario("a speed change the client hides in a fight (Flurry) is taken from what earlier swings showed, and the swing after says if that was right", function()
    local ns, state = start(nil, function(s) s.attackSpeed.player = { 3.762, nil, nil } end)
    boar(state)
    Mock.setCombat(true)
    state.attackSpeed.player = Mock.SECRET -- measured: the player's own attack speed is a secret in a fight
    local function change() -- the client says each change twice in the same instant
        Mock.fire("UNIT_ATTACK_SPEED", "player"); Mock.fire("UNIT_ATTACK_SPEED", "player")
    end
    -- the first time nothing is known: the bar keeps the old speed, and the swing comes early
    Mock.swing(3.762, MH)
    Mock.advance(0.04); change()
    local _, _, remaining = ns.Swings:GetProgress("MH", Mock.now)
    near(remaining, 3.722, 0.001, "no guess without a sample")
    equal(ns.Swings.paces.unknown, 1); equal(ns.Swings.paces.guesses, 0)
    Mock.advance(2.854)
    Mock.swing(2.894, MH) -- the crit gave Flurry: that swing took 2.894 s
    Mock.advance(2.894); Mock.swing(2.894, MH)
    Mock.advance(2.894); Mock.swing(2.894, MH) -- the last charge
    Mock.advance(0.04); change()
    Mock.advance(3.722)
    Mock.swing(3.762, MH) -- Flurry gone: that one took 3.762 s
    equal(ns.cdb.swingPaces.MH["3762"]["2894"], 1, "learned: a change at 3.762 led to 2.894")
    equal(ns.cdb.swingPaces.MH["2894"]["3762"], 1, "and one at 2.894 back to 3.762")
    equal(ns.Swings.paces.guesses, 0, "nothing was guessed while learning")
    -- now it is known: Flurry again
    Mock.advance(0.04); change()
    equal(ns.Swings.paces.guesses, 1, "one guess for the change said twice")
    _, _, remaining = ns.Swings:GetProgress("MH", Mock.now)
    near(remaining, 3.722 * 2.894 / 3.762, 0.001, "what was left, at the new pace")
    Mock.advance(2.854)
    near(select(3, ns.Swings:GetProgress("MH", Mock.now)), 0.009, 0.002, "the bar ends within a hundredth of the swing")
    Mock.swing(2.894, MH)
    equal(ns.Swings.paces.right, 1); equal(ns.Swings.paces.wrong, 0)
    -- and Flurry running out, mid-swing this time: only what is left stretches
    Mock.advance(1.0); change()
    _, _, remaining = ns.Swings:GetProgress("MH", Mock.now)
    near(remaining, 1.894 * 3.762 / 2.894, 0.001)
    Mock.advance(remaining); Mock.swing(3.762, MH)
    equal(ns.Swings.paces.right, 2)
    -- a guess that was wrong is counted so, and the swing sets the pace straight
    Mock.advance(0.04); change()
    Mock.advance(3.722); Mock.swing(3.762, MH) -- (that change changed nothing)
    equal(ns.Swings.paces.wrong, 1)
    near(select(3, ns.Swings:GetProgress("MH", Mock.now)), 3.762, 0.001)
    -- a pace whose changes mostly change nothing is left alone
    ns.Swings:NotePaceChange("MH", 2.0, 2.0); ns.Swings:NotePaceChange("MH", 2.0, 2.0); ns.Swings:NotePaceChange("MH", 2.0, 1.5)
    equal(ns.Swings:LearnedPace("MH", 2.0), nil)
    ns.Swings:NotePaceChange("MH", 2.0, 1.5); ns.Swings:NotePaceChange("MH", 2.0, 1.5)
    equal(ns.Swings:LearnedPace("MH", 2.0), 1.5)
    equal(ns.Swings:LearnedPace("MH", 9.9), nil, "a pace never seen changing")
    local report = ns.Diagnostics:Collect().player
    equal(report.paces.guesses, 3); check(report.learnedPaces.MH["3762"], "the report carries what was learned")
    check(report.lateness.late >= 3, "and how the swings came against the bar")

    -- the knowledge is the character's: after a reload the first Flurry is already known
    local db = AKForeverCombatTimersDB
    ns, state = start({ db = db }, function(s) s.attackSpeed.player = { 3.762, nil, nil } end)
    boar(state)
    Mock.setCombat(true)
    state.attackSpeed.player = Mock.SECRET
    Mock.swing(3.762, MH)
    Mock.advance(0.04); change()
    equal(ns.Swings.paces.guesses, 1)
    near(select(3, ns.Swings:GetProgress("MH", Mock.now)), 3.722 * 2.894 / 3.762, 0.001)
end)

scenario("a melee swing that is due and has not come holds the bar full - 'ready' - while there is a living enemy in reach to swing at", function()
    local ns, state = start()
    boar(state)
    Mock.setCombat(true)
    Mock.swing(2.6, MH)
    run(ns, 2.8)
    local bar = ns.Bars.bars.MH
    equal(bar:IsShown(), true); equal(bar.time:GetText(), "ready")
    near(bar.fill:GetWidth(), WIDTH, 0.5, "full")
    local active, fraction, _, phase, note = ns.Swings:GetPhasedProgress("MH", Mock.now)
    check(active); equal(fraction, 1); equal(phase, "ready"); equal(note, "held")
    equal((ns.Swings:GetProgress("MH", Mock.now)), false, "the cooldown itself is over")
    Mock.swing(2.6, MH) -- it lands: an ordinary bar again
    run(ns, 1.3)
    equal(bar.time:GetText(), "1.3")
    -- not held for ever
    run(ns, 1.3 + 7.9)
    equal(bar.time:GetText(), "ready")
    run(ns, 0.3)
    equal((ns.Swings:GetPhasedProgress("MH", Mock.now)), false, "eight seconds and no swing: the bar lets go")

    local function held(prepare)
        local ns2, state2 = start()
        boar(state2)
        Mock.setCombat(true)
        Mock.swing(2.6, MH)
        prepare(state2)
        Mock.advance(2.8)
        return (ns2.Swings:GetPhasedProgress("MH", Mock.now))
    end
    equal(held(function() end), true)
    equal(held(function() Mock.setCombat(false) end), false, "not out of a fight")
    equal(held(function(s) s.dead = s.dead or {}; s.dead.target = true end), false, "not at a corpse")
    equal(held(function() Mock.fire("PLAYER_SWING_RANGE_UPDATE", MH, false, true) end), false, "not out of reach")
    equal(held(function(s) s.units.target = nil; Mock.fire("PLAYER_TARGET_CHANGED") end), false, "not with nothing targeted")
    equal(held(function(s) s.units.target = { id = "tank", name = "Tanky" }; Mock.fire("PLAYER_TARGET_CHANGED") end), false, "not at a friend")
end)

scenario("each cast with a cast time is put on record against the swing before and after it, and judged against every rule (the bar follows none yet)", function()
    local ns, state = start()
    boar(state)
    Mock.setCombat(true)
    local function cast(seconds, outcome)
        Mock.cast("player", { name = "Lightning Bolt", seconds = seconds, spellID = 15208 })
        Mock.advance(seconds)
        if outcome == "stopped" then
            Mock.castEnd("player", "UNIT_SPELLCAST_INTERRUPTED")
        else
            Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", 15208)
            Mock.castEnd("player")
        end
    end
    local watch = ns.Swings.castWatch
    -- the cooldown starts over at the cast's end
    Mock.swing(3.0, MH)
    Mock.advance(1.0); cast(1.5)
    Mock.advance(3.0); Mock.swing(3.0, MH)
    local record = watch.records[1]
    equal(record.verdict, "restart"); near(record.afterEnd, 3.0, 0.001); near(record.sinceSwing, 1.0, 0.001)
    near(record.length, 1.5, 0.001); near(record.dueIn, 2.0, 0.001); near(record.afterDue, 2.5, 0.001)
    equal(record.spell, 15208); equal(record.outcome, "done"); equal(watch.verdicts.restart, 1)
    -- the swing came due during the cast and landed just after it
    Mock.advance(2.5); cast(1.5)
    Mock.advance(0.1); Mock.swing(3.0, MH)
    equal(watch.records[1].verdict, "waited"); near(watch.records[1].afterEnd, 0.1, 0.001)
    -- the cast changed nothing
    Mock.advance(0.5); cast(1.0)
    Mock.advance(1.5); Mock.swing(3.0, MH)
    equal(watch.records[1].verdict, "on time")
    -- pushed back by the cast's own length
    Mock.advance(0.5); cast(1.0)
    Mock.advance(2.5); Mock.swing(3.0, MH)
    equal(watch.records[1].verdict, "paused")
    -- an instant in the middle of a cast is not its end; a stopped cast is on record but not counted
    Mock.advance(0.5)
    Mock.cast("player", { name = "Lightning Bolt", seconds = 1.0, spellID = 15208 })
    Mock.advance(0.5)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-9", 17364) -- a proc
    check(watch.current ~= nil, "still casting")
    Mock.advance(0.2)
    Mock.castEnd("player", "UNIT_SPELLCAST_INTERRUPTED")
    equal(watch.current, nil)
    Mock.advance(1.8); Mock.swing(3.0, MH)
    equal(watch.records[1].outcome, "stopped"); equal(watch.mixed, 1)
    equal(watch.verdicts.restart, 1); equal(watch.verdicts.waited, 1); equal(watch.verdicts["on time"], 1); equal(watch.verdicts.paused, 1)
    -- a swing while the cast still runs is said so
    Mock.advance(2.5)
    Mock.cast("player", { name = "Lightning Bolt", seconds = 1.5, spellID = 15208 })
    Mock.advance(0.5); Mock.swing(3.0, MH)
    Mock.advance(1.0)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", 15208)
    Mock.advance(2.0); Mock.swing(3.0, MH)
    equal(watch.records[1].verdict, "swung during the cast")
    -- a cast whose payload is secret is counted, never read; a cast with no swing before it is not measured
    Mock.fireUnit("UNIT_SPELLCAST_START", "player", "player", Mock.SECRET, Mock.SECRET)
    equal(watch.unreadable, 1)
    Mock.advance(30)
    local count = #watch.records
    cast(1.5)
    Mock.advance(1.0); Mock.swing(3.0, MH)
    equal(#watch.records, count, "no swing for 12 s before it: nothing to measure against")
    -- the report and the command
    local report = ns.Diagnostics:Collect().player.castSwings
    equal(report.verdicts.restart, 1); equal(report.records[1].verdict, "swung during the cast")
    Mock.printed = {}
    SlashCmdList.AKFOREVERCOMBATTIMERS("swing")
    local said = table.concat(Mock.printed, "\n")
    check(said:find("restart x1", 1, true) and said:find("waited x1", 1, true), said)
    check(said:find("swings against the bar", 1, true), said)
end)

scenario("each bar: 'when used' (+ seconds after), 'always' or 'never' - locking no longer decides what shows", function()
    local ns = start()
    local bars = ns.Bars.bars
    ns.Bars:Update()
    equal(AKForeverCombatTimersFrame:IsShown(), true, "unlocked: the block is up for its drag tab ...")
    equal(bars.MH:IsShown(), false, "... but an idle 'when used' bar is not")
    SlashCmdList.AKFOREVERCOMBATTIMERS("lock")
    ns.Bars:Update()
    equal(AKForeverCombatTimersFrame:IsShown(), false, "locked and nothing in use: nothing on screen")
    Mock.setCombat(true)
    ns.Bars:Update()
    equal(bars.MH:IsShown(), false, "being in combat is not 'use' (a caster does not want an idle swing bar)")

    Mock.swing(2.6, MH)
    ns.Bars:Update()
    equal(AKForeverCombatTimersFrame:IsShown(), true); equal(bars.MH:IsShown(), true, "swinging")
    run(ns, 2.6 + 2.8)
    equal(bars.MH:IsShown(), true, "lingers 3 seconds after the swing")
    run(ns, 0.4)
    equal(bars.MH:IsShown(), false, "and goes")

    SlashCmdList.AKFOREVERCOMBATTIMERS("bar mh used 8")
    Mock.swing(2.6, MH)
    run(ns, 2.6 + 7)
    equal(bars.MH:IsShown(), true, "'/fct bar mh used 8'")

    SlashCmdList.AKFOREVERCOMBATTIMERS("bar mh always")
    Mock.advance(60)
    ns.Bars:Update()
    equal(bars.MH:IsShown(), true, "always")
    SlashCmdList.AKFOREVERCOMBATTIMERS("bar mh never")
    ns.Bars:Update()
    equal(bars.MH:IsShown(), false); equal(bars.MH.slotted, false, "never: no row either")

    SlashCmdList.AKFOREVERCOMBATTIMERS("show always") -- the old switch still works: everything that is not 'never'
    ns.Bars:Update()
    equal(bars.ENEMY:IsShown(), true); equal(bars.CAST:IsShown(), true); equal(bars.MH:IsShown(), false)
    equal(bars.CAST.label:GetText(), "Your cast", "an idle 'always' cast bar carries its own name")
    SlashCmdList.AKFOREVERCOMBATTIMERS("test")
    ns.Bars:Update()
    equal(ns.Bars.shownBars, ns.Bars.slots, "test mode moves every bar that has a row")
    for _, command in ipairs({ "bar", "bar reset", "fade", "snap", "anchor", "order", "config", "config" }) do
        SlashCmdList.AKFOREVERCOMBATTIMERS(command)
    end
end)

scenario("fading: bars ease in and out instead of popping; '/fct fade off' makes them pop", function()
    local ns = start({ fade = true })
    SlashCmdList.AKFOREVERCOMBATTIMERS("lock")
    local bar = ns.Bars.bars.MH
    ns.Bars:Update()
    Mock.swing(2.6, MH)
    ns.Bars:Update()
    equal(bar:IsShown(), false, "not yet: no time has passed")
    Mock.advance(0.075)
    ns.Bars:Update()
    equal(bar:IsShown(), true); near(bar:GetAlpha(), 0.5, 0.01, "half way in after half the fade-in time")
    Mock.advance(0.1)
    ns.Bars:Update()
    equal(bar:GetAlpha(), 1)
    run(ns, 2.6 - 0.175 + 3 + 0.2, 0.025) -- swing over, linger over, 0.2 s into the 0.4 s fade-out
    near(bar:GetAlpha(), 0.5, 0.08, "half way out")
    run(ns, 0.5)
    equal(bar:IsShown(), false)
    SlashCmdList.AKFOREVERCOMBATTIMERS("fade off")
    Mock.swing(2.6, MH)
    ns.Bars:Update()
    equal(bar:GetAlpha(), 1, "pops")
end)

scenario("order, sizes and alignment: bars are rearranged within their half, each with its own width and height", function()
    local ns = start(nil, function(s) s.attackSpeed.player = { 2.6, 1.8, nil } end)
    local bars, block = ns.Bars.bars, AKForeverCombatTimersFrame
    ns.Bars:Update()
    local function y(bar) local _, _, _, _, offset = bar:GetPoint(1); return offset end
    equal(bars.MH:GetParent(), block.lower); equal(bars.TCAST:GetParent(), block.upper)
    equal(y(bars.MH), 0, "your first bar hangs directly under the seam")
    check(y(bars.OH) < y(bars.MH) and y(bars.CAST) < y(bars.OH), "yours grow DOWN")
    equal(y(bars.ENEMY), 0, "the enemy's last bar sits on the seam")
    check(y(bars.TCAST) > y(bars.ENEMY), "the enemy's grow UP")

    -- "up" moves it up a row, whatever its neighbours happen to be: pinning a particular neighbour
    -- here only pins how many bars existed the day it was written.
    local before = y(bars.CAST)
    SlashCmdList.AKFOREVERCOMBATTIMERS("bar cast up")
    SlashCmdList.AKFOREVERCOMBATTIMERS("bar cast up")
    ns.Bars:Update()
    check(y(bars.CAST) > before, "your cast moved up two rows")
    check(y(bars.CAST) < y(bars.MH), "but not past the first of yours")
    SlashCmdList.AKFOREVERCOMBATTIMERS("order enemy tcast cast mh oh")
    ns.Bars:Update()
    equal(y(bars.TCAST), 0, "target cast on the seam now, incoming hit above it")
    equal(y(bars.CAST), 0, "your cast first under the seam")
    equal(ns.BarSettings:Move("TCAST", 1), false, "a bar never crosses the seam")

    SlashCmdList.AKFOREVERCOMBATTIMERS("bar cast height 20")
    SlashCmdList.AKFOREVERCOMBATTIMERS("bar cast width 300")
    ns.Bars:Update()
    equal(bars.CAST:GetHeight(), 20); equal(bars.CAST:GetWidth(), 300)
    equal(y(bars.MH), -(20 + 3), "the next row starts under the taller bar")
    equal(block:GetWidth(), 300 + 8, "the block is as wide as its widest bar")
    equal((bars.MH:GetPoint(1)), "TOP", "centred under it by default")
    SlashCmdList.AKFOREVERCOMBATTIMERS("anchor left")
    ns.Bars:Update()
    equal((bars.MH:GetPoint(1)), "TOPLEFT", "left edges lined up")
    equal((block:GetPoint(1)), "LEFT", "and the seam is pinned by its left end")
    Mock.cast("player", { name = "Healing Wave", seconds = 2 })
    Mock.advance(1)
    ns.Bars:Update()
    near(bars.CAST.fraction, 0.5, 0.01, "a resized cast bar still works")
end)

-- The enemy's swings ---------------------------------------------------------------
scenario("auto-watch: hostile target -> its victim; friendly target -> that friendly; else yourself", function()
    local ns, state = start()
    equal(ns.Incoming.watched, "player")

    boar(state)
    equal(ns.Incoming.watched, "player", "the boar is on me")

    state.units.party2 = { id = "tank", name = "Tanky" }
    state.units.targettarget = { id = "tank", name = "Tanky" }
    Mock.fire("UNIT_TARGET", "target")
    equal(ns.Incoming.watched, "party2", "the boar turned to the tank")

    state.units.target = { id = "tank", name = "Tanky" } -- healer targets the tank
    state.units.targettarget = { id = "boar", name = "Boar", hostile = true }
    Mock.fire("PLAYER_TARGET_CHANGED")
    equal(ns.Incoming.watched, "party2", "the friend, under the group's own name for them")

    state.units.target = { id = "guard", name = "Guard" } -- a friend outside the group: only "target" names them
    Mock.fire("PLAYER_TARGET_CHANGED")
    equal(ns.Incoming.watched, "target")

    SlashCmdList.AKFOREVERCOMBATTIMERS("watch party2")
    equal(ns.Incoming.watched, "party2", "explicit choice wins")
    SlashCmdList.AKFOREVERCOMBATTIMERS("watch auto")
    equal(ns.Incoming.watched, "target")

    state.identitySecret = true -- the client refuses to compare units
    state.units.target = { id = "boar", name = "Boar", hostile = true }
    state.units.targettarget = { id = "tank", name = "Tanky" }
    Mock.fire("PLAYER_TARGET_CHANGED")
    equal(ns.Incoming.watched, "targettarget", "who the victim is cannot be said: the enemy's victim, under its own token")
    state.units.targettarget = nil
    Mock.fire("UNIT_TARGET", "target")
    equal(ns.Incoming.watched, "player", "an enemy that attacks nobody: yourself")
end)

scenario("a healer who keeps the enemy targeted sees its swings land on the tank - also when the client will not say who the tank is", function()
    local ns, state = start()
    state.identitySecret = true -- in the fight UnitIsUnit answers with a secret
    state.units.party2 = { id = "tank", name = "Tanky" }
    boar(state, { id = "tank", name = "Tanky" })
    Mock.setCombat(true)
    equal(ns.Incoming.watched, "targettarget")
    for _ = 1, 5 do
        Mock.hit("party2")       -- the client says each hit under every token the tank has
        Mock.hit("targettarget")
        Mock.advance(2.0)
    end
    equal(ns.Incoming.watched, "targettarget")
    equal(ns.Incoming.stats.hits, 5, "each swing scored once")
    equal(ns.Incoming.stats.matched, 4, "and every one after the first was expected")
    Mock.advance(-0.5) -- (half a second before the next)
    local active, _, remaining = ns.Incoming:GetProgress(Mock.now)
    check(active); near(remaining, 0.5, 0.001)
    ns.Bars:Update()
    equal(ns.Bars.bars.ENEMY:IsShown(), true)
    equal(ns.Bars.bars.ENEMY.label:GetText(), "Incoming (Tanky)")
    -- the enemy turns on somebody else: the same attacker, the same rhythm - nothing is wiped
    state.units.targettarget = { id = "mage", name = "Magey" }
    Mock.fire("UNIT_TARGET", "target")
    check((ns.Incoming:GetProgress(Mock.now)), "still timed")
    equal(ns.Diagnostics:Collect().enemy.watching.books.party2.hits, 5, "the tank's own book learned alongside")
    -- my own hits on the enemy are never its swings
    local before = ns.Incoming.stats.hits
    Mock.hit("target")
    equal(ns.Incoming.stats.hits, before)
    equal(ns.Incoming.books.target, nil, "and no book is kept for them")
end)

scenario("a change of target wipes nothing: the rhythm is there when you come back, and meanwhile the bar shows who is being hit", function()
    local ns, state = start()
    state.units.party2 = { id = "tank", name = "Tanky" }
    boar(state)
    Mock.setCombat(true)
    for _ = 1, 4 do
        Mock.hit("player")
        Mock.advance(2.0)
    end
    Mock.hit("player")
    Mock.advance(0.5)
    -- target the tank for a heal: nobody is hitting the tank, the boar is still on you
    state.units.target = { id = "tank", name = "Tanky" }
    state.units.targettarget = { id = "boar", name = "Boar", hostile = true }
    Mock.fire("PLAYER_TARGET_CHANGED")
    equal(ns.Incoming.primary, "party2", "the bar is for the tank...")
    equal(ns.Incoming.watched, "player", "...but nobody hits the tank: it stays on who is being hit")
    local active, _, remaining = ns.Incoming:GetProgress(Mock.now)
    check(active); near(remaining, 1.5, 0.001, "the boar's next swing, as learned")
    ns.Bars:Update()
    equal(ns.Bars.bars.ENEMY.label:GetText(), "Incoming (you)")
    -- back on the boar
    boar(state)
    equal(ns.Incoming.watched, "player")
    Mock.advance(1.5)
    Mock.hit("player")
    equal(ns.Incoming.stats.newAttackers, 1, "one attacker all along: never started over")
    equal(ns.Incoming.stats.matched, 5)
    -- the tank takes over: the first hit on them moves the bar
    state.units.target = { id = "tank", name = "Tanky" }
    Mock.fire("PLAYER_TARGET_CHANGED")
    Mock.advance(1.0)
    Mock.hit("party2")
    equal(ns.Incoming.watched, "party2")
    ns.Bars:Update()
    equal(ns.Bars.bars.ENEMY.label:GetText(), "Incoming (Tanky)")
    -- only "target" itself changes hands: a friend outside the group is somebody else after a change of target
    state.units.target = { id = "guard", name = "Guard" }
    Mock.fire("PLAYER_TARGET_CHANGED")
    Mock.hit("target")
    equal(ns.Incoming.books.target.count, 1)
    state.units.target = { id = "guard2", name = "Another Guard" }
    Mock.fire("PLAYER_TARGET_CHANGED")
    check(ns.Incoming.books.target == nil or ns.Incoming.books.target.count == 0, "the first guard's hits are not the second's")
    equal(ns.Incoming.books.party2.count, 1, "the group's books stay")
end)

scenario("nobody hitting the one the bar is for: it shows whoever in the group is being hit, and stays with them while that lasts", function()
    local ns, state = start()
    state.units.party1 = { id = "tank", name = "Tanky" }
    state.units.party2 = { id = "rogue", name = "Stabby" }
    Mock.setCombat(true)
    equal(ns.Incoming.watched, "player", "no target: yourself")
    Mock.hit("party1")
    equal(ns.Incoming.watched, "party1", "the tank is the one being hit")
    Mock.advance(1.0)
    Mock.hit("party2")
    equal(ns.Incoming.watched, "party1", "a second victim does not pull the bar away")
    Mock.advance(1.0)
    Mock.hit("party1")
    Mock.advance(0.2)
    Mock.hit("player")
    equal(ns.Incoming.watched, "player", "the one the bar is for comes first once they are hit")
    -- a unit named by hand is shown and nobody else
    SlashCmdList.AKFOREVERCOMBATTIMERS("watch party2")
    equal(ns.Incoming.watched, "party2")
    Mock.advance(6) -- Stabby's attacker is long gone; the tank is still being hit
    Mock.hit("party1")
    equal(ns.Incoming.watched, "party2", "explicit choice: no stand-in")
    SlashCmdList.AKFOREVERCOMBATTIMERS("watch auto")
    equal(ns.Incoming.watched, "party1")
    -- a token that names nobody is not a hit
    local hits = ns.Diagnostics:Collect().enemy.watching.books
    Mock.hit("party4")
    equal(ns.Incoming.books.party4, nil)
    check(hits.party1 and hits.party2 and hits.player, "a book per unit heard")
end)

scenario("a steady attacker is learned from the hits and the next one is predicted", function()
    local ns, state = start()
    boar(state)
    Mock.setCombat(true)
    for _ = 1, 6 do
        Mock.hit("player", "WOUND", 1)
        Mock.advance(2.2)
    end
    near(ns.Incoming.interval, 2.2, 0.001)
    check(ns.Incoming.confidence > 0.9, "steady rhythm -> confident")
    Mock.hit("player", "DODGE", 0) -- an avoided swing is still a swing
    local active, fraction, remaining = ns.Incoming:GetProgress(Mock.now + 1.1)
    check(active); near(fraction, 0.5, 0.01); near(remaining, 1.1, 0.01)
    check(ns.Incoming.stats.scored >= 4, "predictions were scored")
    -- the very first prediction used the 2.0s default and was 0.2s off; all later ones were exact
    near(ns.Diagnostics:Collect().enemy.meanAbsErrorSeconds, 0, 0.05, "and they were right")
    equal(ns.Incoming.stats.matched, 6, "every swing after the first was predicted")

    ns.Bars:Update()
    equal(ns.Bars.bars.ENEMY.label:GetText(), "Incoming (you)")
    equal(ns.Bars.bars.ENEMY:GetAlpha(), 1)
end)

scenario("only melee swings on the watched unit count", function()
    local ns, state = start()
    boar(state)
    Mock.setCombat(true)
    Mock.hit("player", "WOUND", 4)   -- fire damage
    Mock.hit("player", "HEAL", 2)
    Mock.hit("target", "WOUND", 1)   -- my hit on the boar
    Mock.hit("party1", "WOUND", 1)   -- someone else getting hit
    equal(ns.Incoming.stats.hits, 0)
    Mock.hit("player", "WOUND", 1)
    Mock.hit("player", "WOUND", 1)   -- dual wield / same instant: one swing
    equal(ns.Incoming.stats.hits, 1)
    equal(#ns.Incoming.rawSamples, 6, "every event is sampled for the experiment")
end)

scenario("'/fct grow up' pins the floor: the same picture, but the bottom of your half sits on the anchor and the block grows up from there", function()
    local ns = start(nil, function(s) s.attackSpeed.player = { 2.6, 1.8, nil } end)
    local bars, block = ns.Bars.bars, AKForeverCombatTimersFrame
    ns.Bars:Update()
    local function y(bar) local _, _, _, _, offset = bar:GetPoint(1); return offset end
    local function anchoring(frame) local point, relativeTo, relativePoint = frame:GetPoint(1); return point, relativeTo, relativePoint end
    local seamX, seamY = select(4, block:GetPoint(1)), select(5, block:GetPoint(1))
    local point, relativeTo, relativePoint = anchoring(block.lower)
    equal(point, "TOPLEFT"); equal(relativeTo, block); equal(relativePoint, "BOTTOMLEFT", "by default your half hangs under the seam")
    point, relativeTo, relativePoint = anchoring(block.upper)
    equal(point, "BOTTOMLEFT"); equal(relativeTo, block); equal(relativePoint, "TOPLEFT", "and the enemy's stands on it")

    SlashCmdList.AKFOREVERCOMBATTIMERS("grow up")
    check(table.concat(Mock.printed, "\n"):find("grow: up", 1, true), "said so")
    ns.Bars:Update()
    -- the same picture: yours under the seam, first bar directly under it, the cast bar lowest; the enemy's above
    equal(bars.MH:GetParent(), block.lower); equal(bars.TCAST:GetParent(), block.upper)
    equal((bars.MH:GetPoint(1)), "TOP"); equal(y(bars.MH), 0, "your first bar hangs directly under the seam")
    check(y(bars.OH) < y(bars.MH) and y(bars.CAST) < y(bars.OH), "yours still grow DOWN, the cast bar lowest")
    equal((bars.ENEMY:GetPoint(1)), "BOTTOM"); equal(y(bars.ENEMY), 0); check(y(bars.TCAST) > y(bars.ENEMY), "the enemy's still stack UP")
    -- what moved is the pinning: the bottom of your half sits on the anchor, the enemy's half rides on yours
    point, relativeTo, relativePoint = anchoring(block.lower)
    equal(point, "BOTTOMLEFT"); equal(relativeTo, block); equal(relativePoint, "BOTTOMLEFT", "your half stands on the floor")
    point, relativeTo, relativePoint = anchoring(block.upper)
    equal(point, "BOTTOMLEFT"); equal(relativeTo, block.lower); equal(relativePoint, "TOPLEFT", "the enemy's half rides on yours")
    equal(select(4, block:GetPoint(1)), seamX); equal(select(5, block:GetPoint(1)), seamY, "the anchor is where it was")
    equal(ns.BarSettings:Move("ENEMY", 1), false, "a bar still never crosses the seam")

    SlashCmdList.AKFOREVERCOMBATTIMERS("grow sideways")
    check(table.concat(Mock.printed, "\n"):find("usage: /fct grow down | up", 1, true), "usage")
    SlashCmdList.AKFOREVERCOMBATTIMERS("grow down")
    ns.Bars:Update()
    point, relativeTo, relativePoint = anchoring(block.lower)
    equal(point, "TOPLEFT"); equal(relativePoint, "BOTTOMLEFT", "back to the seam")
    equal(bars.MH:GetParent(), block.lower); equal(y(bars.MH), 0)

    -- the setting is the character's and comes back
    SlashCmdList.AKFOREVERCOMBATTIMERS("grow up")
    local db = AKForeverCombatTimersDB
    ns = start({ db = db }, function(s) s.attackSpeed.player = { 2.6, 1.8, nil } end)
    ns.Bars:Update()
    equal(ns.BarSettings:GetBlock("grow"), "up")
    point, relativeTo, relativePoint = anchoring(AKForeverCombatTimersFrame.lower)
    equal(point, "BOTTOMLEFT"); equal(relativePoint, "BOTTOMLEFT", "the floor is pinned again after a reload")
end)

scenario("'/fct reverse on' turns the picture the other way up - yours stack up from the seam, cast bar on top, the enemy's hang below - with either pinning", function()
    local ns = start(nil, function(s) s.attackSpeed.player = { 2.6, 1.8, nil } end)
    local bars, block = ns.Bars.bars, AKForeverCombatTimersFrame
    ns.Bars:Update()
    local function y(bar) local _, _, _, _, offset = bar:GetPoint(1); return offset end
    local function anchoring(frame) local point, relativeTo, relativePoint = frame:GetPoint(1); return point, relativeTo, relativePoint end
    SlashCmdList.AKFOREVERCOMBATTIMERS("reverse on")
    check(table.concat(Mock.printed, "\n"):find("reverse: on", 1, true), "said so")
    ns.Bars:Update()
    equal(bars.MH:GetParent(), block.upper, "yours are above the seam"); equal(bars.TCAST:GetParent(), block.lower, "the enemy's below")
    equal((bars.MH:GetPoint(1)), "BOTTOM"); equal(y(bars.MH), 0, "your first bar sits on the seam")
    check(y(bars.OH) > y(bars.MH) and y(bars.CAST) > y(bars.OH), "yours stack UP, the cast bar on top")
    equal((bars.ENEMY:GetPoint(1)), "TOP"); equal(y(bars.ENEMY), 0, "the enemy's last bar hangs directly under the seam")
    check(y(bars.TCAST) < y(bars.ENEMY), "the enemy's hang DOWN")
    local point, relativeTo, relativePoint = anchoring(block.lower)
    equal(point, "TOPLEFT"); equal(relativePoint, "BOTTOMLEFT", "the seam is still what is pinned")
    equal(ns.BarSettings:Move("ENEMY", 1), false, "a bar still never crosses the seam")
    -- reversed AND the floor pinned: the enemy's half stands on the anchor, yours ride on top of it
    SlashCmdList.AKFOREVERCOMBATTIMERS("grow up")
    ns.Bars:Update()
    point, relativeTo, relativePoint = anchoring(block.lower)
    equal(point, "BOTTOMLEFT"); equal(relativeTo, block); equal(relativePoint, "BOTTOMLEFT", "the lower half stands on the floor")
    equal(bars.TCAST:GetParent(), block.lower, "and the lower half is the enemy's"); equal(bars.MH:GetParent(), block.upper)
    point, relativeTo, relativePoint = anchoring(block.upper)
    equal(relativeTo, block.lower); equal(relativePoint, "TOPLEFT", "yours ride on top")
    -- off again: the plain picture, the floor still pinned
    SlashCmdList.AKFOREVERCOMBATTIMERS("reverse off")
    ns.Bars:Update()
    equal(bars.MH:GetParent(), block.lower); equal(bars.TCAST:GetParent(), block.upper)
    equal(select(3, anchoring(block.lower)), "BOTTOMLEFT", "grow up untouched by the reverse switch")
    SlashCmdList.AKFOREVERCOMBATTIMERS("reverse")
    check(table.concat(Mock.printed, "\n"):find("reverse: off", 1, true), "no argument: the state")
    -- the setting is the character's and comes back
    SlashCmdList.AKFOREVERCOMBATTIMERS("reverse on")
    local db = AKForeverCombatTimersDB
    ns = start({ db = db }, function(s) s.attackSpeed.player = { 2.6, 1.8, nil } end)
    ns.Bars:Update()
    equal(ns.BarSettings:GetBlock("reverse"), true); equal(ns.Bars.bars.MH:GetParent(), AKForeverCombatTimersFrame.upper)
end)

scenario("an irregular rhythm (several attackers) lowers confidence and dims the bar", function()
    local ns, state = start()
    boar(state)
    Mock.setCombat(true)
    for _, gap in ipairs({ 0.9, 2.4, 1.1, 3.0, 0.8, 2.7, 1.6 }) do
        Mock.hit("player", "WOUND", 1)
        Mock.advance(gap)
    end
    Mock.hit("player", "WOUND", 1)
    check(ns.Incoming.confidence < 0.4, "confidence " .. tostring(ns.Incoming.confidence))
    ns.Bars:Update()
    near(ns.Bars.bars.ENEMY:GetAlpha(), 0.4, 0.001)
end)

scenario("two attackers on staggered timers are tracked separately (seen in the beta: errors of +-0.6s)", function()
    local ns, state = start()
    boar(state)
    Mock.setCombat(true)
    -- mob A swings at 0, 2, 4...; mob B at 0.7, 2.7, 4.7...
    local base = Mock.now
    for cycle = 0, 5 do
        Mock.now = base + cycle * 2
        Mock.hit("player")
        Mock.now = base + cycle * 2 + 0.7
        Mock.hit("player")
    end
    equal(#ns.Incoming.tracks, 2, "two tracks")
    equal(ns.Incoming.stats.newAttackers, 2)
    equal(ns.Incoming.stats.matched, 10, "every later swing of both mobs was predicted")
    near(ns.Diagnostics:Collect().enemy.meanAbsErrorSeconds, 0, 0.001)
    check(ns.Incoming.confidence > 0.9)

    -- 10.7 was B's last swing: A is due at 12.0, B at 12.7 -> the bar counts down to A
    local active, _, remaining, _, attackers = ns.Incoming:GetProgress(base + 11.5)
    check(active); near(remaining, 0.5, 0.001); equal(attackers, 2)
    Mock.now = base + 11.5
    ns.Bars:Update()
    equal(ns.Bars.bars.ENEMY.label:GetText(), "Incoming (you)  x2")
end)

scenario("the mob's attack speed is noted before the pull and kept when it turns secret in combat", function()
    local ns, state = start(nil, function(s) s.attackSpeed.target = { 1.8 } end)
    boar(state)
    equal(ns.Incoming.prior, 1.8)
    Mock.setCombat(true)
    state.attackSpeed.target = Mock.SECRET -- measured: secret once the fight is on
    Mock.advance(3)                        -- the 1s ticker re-reads it
    equal(ns.Incoming.prior, 1.8, "a secret answer must not wipe what we knew")
    Mock.hit("player")
    near(ns.Incoming.interval, 1.8, 0.001, "first prediction already uses the real speed")
    Mock.advance(1.8)
    Mock.hit("player")
    near(ns.Incoming.stats.errors[1], 0, 0.001)

    state.units.target = { id = "wolf", name = "Wolf", hostile = true } -- new target, speed unreadable
    Mock.fire("PLAYER_TARGET_CHANGED")
    equal(ns.Incoming.prior, nil, "a different mob: the old speed does not carry over")
end)

scenario("an attacker that was held up re-phases its track; the gap is not learned as a swing speed", function()
    local ns, state = start()
    boar(state)
    Mock.setCombat(true)
    for _ = 1, 4 do
        Mock.hit("player")
        Mock.advance(2.0)
    end
    Mock.advance(1.5) -- stunned: the next swing lands 3.5s after the previous one
    Mock.hit("player")
    equal(ns.Incoming.stats.rephased, 1)
    near(ns.Incoming.interval, 2.0, 0.001, "still a 2.0s swinger")
    local _, _, remaining = ns.Incoming:GetProgress(Mock.now)
    near(remaining, 2.0, 0.001, "and the next swing is expected 2.0s after the late one")
end)

scenario("the timer goes idle when the attacker stops; a new victim has a book of their own; all is reset after combat", function()
    local ns, state = start()
    boar(state)
    Mock.setCombat(true)
    for _ = 1, 4 do
        Mock.hit("player")
        Mock.advance(2.0)
    end
    check((ns.Incoming:GetProgress(Mock.now)), "due any moment")
    Mock.advance(4)
    equal((ns.Incoming:GetProgress(Mock.now)), false, "attacker stopped")

    Mock.hit("player")
    Mock.advance(6) -- the boar leaves you be
    state.units.party2 = { id = "tank", name = "Tanky" }
    state.units.targettarget = { id = "tank", name = "Tanky" }
    Mock.fire("UNIT_TARGET", "target")
    equal(ns.Incoming.watched, "party2")
    equal(#ns.Incoming.hits, 0, "new victim, a model of their own")
    equal(#ns.Incoming.books.player.hits, 5, "yours is kept")

    Mock.hit("party2")
    equal(#ns.Incoming.hits, 1)
    Mock.setCombat(false)
    Mock.advance(4)
    equal(#ns.Incoming.hits, 0, "reset a few seconds after combat")
    equal(next(ns.Incoming.books), "party2", "only the shown unit's empty book is left"); equal(ns.Incoming.books.player, nil)
end)

scenario("secret UNIT_COMBAT payloads are counted, not read", function()
    local ns, state = start()
    boar(state)
    Mock.fire("UNIT_COMBAT", "player", Mock.SECRET, "", Mock.SECRET, Mock.SECRET)
    equal(ns.Incoming.stats.secretEvents, 1)
    equal(ns.Incoming.stats.hits, 0)
end)

scenario("the target's attack speed seeds the timer when the client lets us read it", function()
    local ns, state = start(nil, function(s) s.attackSpeed.target = { 1.5 } end)
    boar(state)
    equal(ns.Incoming.prior, 1.5)
    Mock.hit("player")
    near(ns.Incoming.interval, 1.5, 0.001)

    local secretNs, secretState = start(nil, function(s) s.attackSpeed.target = Mock.SECRET end)
    boar(secretState)
    equal(secretNs.Incoming.prior, nil)
    Mock.hit("player")
    near(secretNs.Incoming.interval, 2.0, 0.001, "falls back to a typical mob until two hits are seen")
end)

-- Taking over from Blizzard ------------------------------------------------------------
scenario("Blizzard's timer is switched off once, announced, and can be brought back", function()
    local ns, state = start()
    equal(state.cvars.showSwingTimer, "0")
    check(ns.db.blizzardTimerWasOn)
    local announced = false
    for _, line in ipairs(Mock.printed) do
        if line:find("Blizzard's swing timer", 1, true) then
            announced = true
        end
    end
    check(announced, "should say so in chat")

    SlashCmdList.AKFOREVERCOMBATTIMERS("blizzard show")
    equal(state.cvars.showSwingTimer, "1")
    Mock.setCombat(true)
    SlashCmdList.AKFOREVERCOMBATTIMERS("blizzard hide")
    equal(state.cvars.showSwingTimer, "1", "not touched in combat")
    Mock.setCombat(false)
    equal(state.cvars.showSwingTimer, "0", "settled after combat")
end)

scenario("a player who had Blizzard's timer off keeps it off when turning ours off", function()
    local ns, state = start(nil, function(s) s.cvars.showSwingTimer = "0" end)
    equal(ns.db.blizzardTimerWasOn, nil)
    SlashCmdList.AKFOREVERCOMBATTIMERS("blizzard show")
    equal(state.cvars.showSwingTimer, "0", "we only restore what we changed")
end)

-- Saved state and diagnostics ------------------------------------------------------------
scenario("one profile per character, the same on a fresh login and after a /reload", function()
    local fresh = start(nil, function(s) s.freshLogin = true end)
    local reloaded = start(nil, function(s) s.freshLogin = false end)
    equal(fresh.characterKey, "Purrdee - TestRealm")
    equal(reloaded.characterKey, fresh.characterKey)
end)

-- Cast bars --------------------------------------------------------------------------
local function slotY(bar)
    local _, _, _, _, y = bar:GetPoint(1)
    return y
end

scenario("cast bars: idle rows stay reserved, so nothing jumps when somebody starts casting", function()
    local ns = start()
    SlashCmdList.AKFOREVERCOMBATTIMERS("lock")
    Mock.setCombat(true)
    Mock.swing(2.6, MH)
    ns.Bars:Update()
    local bars = ns.Bars.bars
    equal(bars.TCAST:IsShown(), false, "idle cast bars are invisible")
    equal(bars.CAST:IsShown(), false)
    equal(bars.MH:IsShown(), true)
    local mainHandAt, castAt = slotY(bars.MH), slotY(bars.CAST)

    Mock.cast("target", { name = "Fireball", texture = 135812, seconds = 3 })
    Mock.cast("player", { name = "Healing Wave", texture = 136052, seconds = 2 })
    Mock.advance(1)
    ns.Bars:Update()
    equal(bars.TCAST:IsShown(), true); equal(bars.CAST:IsShown(), true)
    equal(slotY(bars.MH), mainHandAt, "nothing jumped"); equal(slotY(bars.CAST), castAt)
    equal(bars.TCAST.label:GetText(), "Fireball"); equal(bars.TCAST.icon.__texture, 135812)
    equal(bars.CAST.label:GetText(), "Healing Wave")
    near(bars.CAST.fraction, 0.5, 0.01, "1s into a 2s cast")
    equal(bars.CAST.time:GetText(), "1.0", "time remaining")
    near(bars.TCAST.fraction, 1 / 3, 0.01)

    Mock.castEnd("player")
    Mock.castEnd("target", "UNIT_SPELLCAST_INTERRUPTED")
    ns.Bars:Update()
    equal(bars.CAST:IsShown(), false); equal(bars.TCAST:IsShown(), false)
end)

scenario("an interrupt by somebody else: the target's cast bar holds a moment - full and red, its icon grey - while 'INTERRUPTED' flashes white, lands from twice its size and shakes, and who did it stands on the right in their class colour; the STOP after it changes nothing; then it goes, and the next cast is an ordinary bar", function()
    local ns = start({ people = { ["Player-0-0-0-0-77"] = { name = "Stabby", class = "ROGUE" } } })
    SlashCmdList.AKFOREVERCOMBATTIMERS("lock")
    local bar = ns.Bars.bars.TCAST
    Mock.cast("target", { name = "Shadow Bolt", texture = 136197, seconds = 3 })
    run(ns, 1)
    equal(bar:IsShown(), true)
    Mock.castEnd("target", "UNIT_SPELLCAST_INTERRUPTED", "Player-0-0-0-0-77")
    Mock.fireUnit("UNIT_SPELLCAST_STOP", "target", "target", "Cast-1", 133) -- the client's STOP that follows
    ns.Bars:Update()
    equal(bar:IsShown(), true, "the bar holds"); equal(bar.path, "interrupted")
    local drama = bar.drama
    check(drama and drama:IsShown(), "the drama is on")
    equal(drama.word:GetText(), "INTERRUPTED"); equal(drama.who:GetText(), "Stabby")
    equal(drama.who.__textColor[1], 1); near(drama.who.__textColor[2], 0.96, 0.001, "a rogue's yellow")
    equal(bar.status.__value, 1, "full"); equal(bar.status.__statusColor[1], 0.80); equal(bar.status.__statusColor[2], 0.07)
    equal(bar.icon.__desaturated, true, "the spell's icon goes grey"); equal(bar.icon.__texture, 136197)
    equal(bar.label:IsShown(), false, "the word takes the label's place")
    near(drama.flash:GetAlpha(), 0.9, 0.001, "the flash at its brightest")
    near(drama.stamp:GetScale(), 2.2, 0.001, "the word lands from more than twice its size")
    equal(drama.word.__textColor[2], 1, "white in the flash")
    run(ns, 0.15)
    equal(drama.stamp:GetScale(), 1, "landed")
    local _, _, _, x = drama.stamp:GetPoint(1)
    check(math.abs(x - 4) > 0.5, "shaking: " .. tostring(x))
    run(ns, 0.3)
    equal(drama.flash:GetAlpha(), 0, "the flash is over")
    _, _, _, x = drama.stamp:GetPoint(1)
    equal(x, 4, "still")
    near(drama.word.__textColor[2], 0.2, 0.001, "red")
    equal(bar:IsShown(), true, "holding")
    run(ns, 1.2)
    equal(bar:IsShown(), false, "gone after the hold")
    Mock.cast("target", { name = "Fireball", texture = 135812, seconds = 2 })
    ns.Bars:Update()
    equal(bar:IsShown(), true); equal(bar.label:IsShown(), true); equal(bar.label:GetText(), "Fireball")
    equal(drama:IsShown(), false); equal(bar.icon.__desaturated, false); equal(bar.status.__statusColor[1], 0.95, "its own colour again")
    local entry = ns.Casts.interrupts[#ns.Casts.interrupts]
    equal(entry.shown, true); equal(entry.secretBy, false); equal(entry.unit, "target")
end)

scenario("an interrupt in a fight: the interrupter's GUID is a secret - never tested, its name handed to the bar as it comes; a cast nobody stopped, one its own caster stopped and a dead mob's just end; your own bar holds for a mob's interrupt, not for your step or Escape; a channel somebody stopped holds, one that ran out does not; a STOP first still finds its cast; a new cast ends the hold; '/fct interrupts off' and 'test'; the report keeps them", function()
    local ns, state = start({ people = { ["Player-0-0-0-0-77"] = { name = "Stabby", class = "ROGUE" },
        ["Creature-0-0-0-0-9-1"] = { name = "Defias Pillager" } } })
    SlashCmdList.AKFOREVERCOMBATTIMERS("lock")
    state.guids.target = "Creature-0-0-0-0-9-1"
    local bars = ns.Bars.bars
    local function last() return ns.Casts.interrupts[#ns.Casts.interrupts] end
    Mock.setCombat(true)
    -- a secret cast, stopped by somebody the client will not name to an addon
    Mock.cast("target", { name = "Fireball", seconds = 3, secret = true })
    ns.Bars:Update()
    Mock.castEnd("target", "UNIT_SPELLCAST_INTERRUPTED", Mock.secretGUID("Player-0-0-0-0-77"))
    ns.Bars:Update()
    equal(bars.TCAST.path, "interrupted", "held")
    equal(bars.TCAST.drama.who:GetText(), Mock.SECRET, "the name went onto the bar as the client gave it")
    near(bars.TCAST.drama.who.__textColor[2], 0.96, 0.001, "the class colour: the client gives the class plainly")
    equal(last().secretBy, true)
    run(ns, 2)
    equal(bars.TCAST:IsShown(), false)
    -- nobody named, the caster itself: they just end
    for _, case in ipairs({ { false, "nobody named" }, { "Creature-0-0-0-0-9-1", "the caster itself" } }) do
        Mock.cast("target", { name = "Fireball", seconds = 3 })
        ns.Bars:Update()
        Mock.castEnd("target", "UNIT_SPELLCAST_INTERRUPTED", case[1] or nil)
        ns.Bars:Update()
        equal(bars.TCAST:IsShown(), false, case[2]); equal(last().why, case[2])
    end
    -- a mob that died mid-cast
    Mock.cast("target", { name = "Fireball", seconds = 3 })
    ns.Bars:Update()
    state.dead.target = true
    Mock.castEnd("target", "UNIT_SPELLCAST_INTERRUPTED", "Player-0-0-0-0-77")
    ns.Bars:Update()
    equal(bars.TCAST:IsShown(), false, "the mob died"); equal(last().why, "the caster died")
    state.dead.target = nil
    -- your own bar: a step (nobody named), Escape (yourself), then the mob's kick
    for _, by in ipairs({ false, state.guids.player }) do
        Mock.cast("player", { name = "Shadow Bolt", seconds = 3 })
        ns.Bars:Update()
        Mock.castEnd("player", "UNIT_SPELLCAST_INTERRUPTED", by or nil)
        ns.Bars:Update()
        equal(bars.CAST:IsShown(), false, "your own stop just ends the bar")
    end
    Mock.cast("player", { name = "Shadow Bolt", seconds = 3 })
    ns.Bars:Update()
    Mock.castEnd("player", "UNIT_SPELLCAST_INTERRUPTED", "Creature-0-0-0-0-9-1")
    ns.Bars:Update()
    equal(bars.CAST.path, "interrupted", "a mob's interrupt holds your bar")
    equal(bars.CAST.drama.who:GetText(), "Defias Pillager"); equal(bars.CAST.drama.who.__textColor[2], 1, "no class: white")
    -- a channel somebody stopped; a new cast ends the hold at once
    Mock.cast("target", { name = "Drain Life", seconds = 5, kind = "channel" })
    ns.Bars:Update()
    Mock.castEnd("target", "UNIT_SPELLCAST_CHANNEL_STOP", "Player-0-0-0-0-77")
    ns.Bars:Update()
    equal(bars.TCAST.path, "interrupted", "a channel somebody stopped")
    Mock.cast("target", { name = "Frostbolt", seconds = 2 })
    ns.Bars:Update()
    equal(bars.TCAST.label:GetText(), "Frostbolt", "the new cast"); equal(bars.TCAST.drama:IsShown(), false)
    Mock.castEnd("target")
    -- a channel that ran out: not even noted
    local heard = #ns.Casts.interrupts
    Mock.cast("target", { name = "Drain Life", seconds = 5, kind = "channel" })
    ns.Bars:Update()
    Mock.castEnd("target", "UNIT_SPELLCAST_CHANNEL_STOP")
    ns.Bars:Update()
    equal(bars.TCAST:IsShown(), false, "ran out"); equal(#ns.Casts.interrupts, heard)
    -- the STOP first, the INTERRUPTED a moment later: the cast is still found
    Mock.cast("target", { name = "Frostbolt", seconds = 3 })
    ns.Bars:Update()
    Mock.castEnd("target")
    Mock.advance(0.1)
    Mock.fireUnit("UNIT_SPELLCAST_INTERRUPTED", "target", "target", "Cast-1", 133, "Player-0-0-0-0-77")
    ns.Bars:Update()
    equal(bars.TCAST.path, "interrupted", "found after its STOP")
    run(ns, 2)
    -- switched off
    SlashCmdList.AKFOREVERCOMBATTIMERS("interrupts off")
    Mock.cast("target", { name = "Fireball", seconds = 3 })
    ns.Bars:Update()
    Mock.castEnd("target", "UNIT_SPELLCAST_INTERRUPTED", "Player-0-0-0-0-77")
    ns.Bars:Update()
    equal(bars.TCAST:IsShown(), false, "switched off"); equal(last().why, "switched off")
    SlashCmdList.AKFOREVERCOMBATTIMERS("interrupts on")
    -- the test: one on the target's bar, by you
    Mock.setCombat(false)
    SlashCmdList.AKFOREVERCOMBATTIMERS("interrupts test")
    ns.Bars:Update()
    equal(bars.TCAST.path, "interrupted", "the test shows one"); equal(bars.TCAST.drama.who:GetText(), (UnitName("player")))
    local report = ns.Diagnostics:Collect()
    check(#report.casts.interrupts > 0, "the report keeps them"); equal(report.casts.interruptDrama, true)
end)

scenario("unlocked: a lock button, so finishing does not mean remembering a command", function()
    local ns = start()
    ns.Bars:Update()
    local tab, lock = AKForeverCombatTimersTab, AKForeverCombatTimersLock
    check(lock, "the button exists")
    equal(lock.text.__text, "lock")
    equal(lock:IsShown(), true, "it is there while the tab is")

    lock.__scripts.OnClick(lock)
    equal(ns:GetOption("locked"), true, "one click and the block is locked")
    ns.Bars:Update()
    equal(tab:IsShown(), false, "the tab goes ...")
    equal(lock:IsVisible(), false, "... and the button with it, being its child")
    equal(#Mock.errors, 0)
end)

scenario("unlocked: a small tab to drag the block by; idle rows are click-through space with faint marks", function()
    local ns = start() -- the default: never locked (how the bars have been used so far)
    ns.Bars:Update()
    local block, tab, bars = AKForeverCombatTimersFrame, AKForeverCombatTimersTab, ns.Bars.bars
    local hints = 0
    for _, line in ipairs(Mock.printed) do
        hints = hints + (line:find("/fct lock", 1, true) and 1 or 0)
    end
    equal(hints, 1, "a new character is told once what 'unlocked' means and how to end it")
    equal(ns.cdb.lockHintShown, true, "once per character")
    equal(block.__mouse, false, "the block itself never takes the mouse")
    equal(tab:IsShown(), true); equal(block.seam:IsShown(), true, "the seam shows as a hairline")
    equal(bars.MH:IsShown(), false); equal(bars.MH.ghost:IsShown(), true, "corner marks say where a bar will appear")
    equal(bars.TCAST.ghost:IsShown(), true)
    Mock.cast("player", { name = "Healing Wave", seconds = 2 })
    ns.Bars:Update()
    equal(bars.CAST:IsShown(), true); equal(bars.CAST.ghost:IsShown(), false, "the real bar replaces its marks")
    Mock.castEnd("player")

    -- drag: the client leaves the seam anchored wherever; we read where it is and pin it by its anchor point
    tab:GetScript("OnDragStart")(tab)
    block:ClearAllPoints()
    block:SetPoint("TOPLEFT", UIParent, "TOPLEFT", 100, -300)
    tab:GetScript("OnDragStop")(tab)
    local point, _, relativePoint, x, y = block:GetPoint(1)
    equal(point, "CENTER"); equal(relativePoint, "BOTTOMLEFT")
    near(x, 100 + block:GetWidth() / 2, 0.01); near(y, 768 - 300 - block:GetHeight() / 2, 0.01)
    equal(ns.cdb.position.anchor, "CENTER")

    block:ClearAllPoints() -- dropped a little off the screen's centre line: snaps onto it
    block:SetPoint("CENTER", UIParent, "BOTTOMLEFT", 512 + 15, 200)
    tab:GetScript("OnDragStop")(tab)
    equal(select(4, block:GetPoint(1)), 512)
    SlashCmdList.AKFOREVERCOMBATTIMERS("snap off")
    block:ClearAllPoints()
    block:SetPoint("CENTER", UIParent, "BOTTOMLEFT", 512 + 15, 200)
    tab:GetScript("OnDragStop")(tab)
    equal(select(4, block:GetPoint(1)), 527, "snap off: stays where it was dropped")
    SlashCmdList.AKFOREVERCOMBATTIMERS("center")
    equal(select(4, block:GetPoint(1)), 512)
    SlashCmdList.AKFOREVERCOMBATTIMERS("anchor right") -- another anchor point: the block stays where it is
    near(select(4, block:GetPoint(1)), 512 + block:GetWidth() / 2, 0.01)

    tab:GetScript("OnClick")(tab)
    equal(AKForeverCombatTimersConfig:IsShown(), true, "a click on the tab opens the settings")

    SlashCmdList.AKFOREVERCOMBATTIMERS("lock")
    ns.Bars:Update()
    equal(tab:IsShown(), false); equal(bars.MH.ghost:IsShown(), false, "locked: no tab, no marks - idle rows are just empty")
end)

scenario("a cast that comes from an item shows the ITEM's icon (sharpening stone, bandage, hearthstone ...)", function()
    local STONE, STONE_SPELL, TRINKET, TRINKET_SPELL = 2862, 2828, 11819, 15594
    local ns, state = start({ bags = { [0] = { 6948, STONE } }, worn = { [13] = TRINKET },
        itemSpells = { [STONE] = { spellID = STONE_SPELL, icon = 135248 }, [TRINKET] = { spellID = TRINKET_SPELL, icon = 133434 } } })
    local bar = ns.Bars.bars.CAST
    Mock.cast("player", { name = "Sharpen Blade", texture = 136235, spellID = STONE_SPELL, seconds = 3 }) -- 136235: a placeholder
    ns.Bars:Update()
    equal(bar.icon.__texture, 135248, "the stone's own icon")
    equal(ns.Casts.samples[1].itemIcon, true)
    Mock.castEnd("player")
    Mock.cast("player", { name = "Second Wind", texture = 136235, spellID = TRINKET_SPELL, seconds = 1 })
    ns.Bars:Update()
    equal(bar.icon.__texture, 133434, "worn items too")
    Mock.castEnd("player")
    Mock.cast("player", { name = "Healing Wave", texture = 136052, spellID = 331, seconds = 2 })
    ns.Bars:Update()
    equal(bar.icon.__texture, 136052, "a spell of your own keeps its icon")
    Mock.castEnd("player")

    state.bags[0] = { 6948 } -- the last stone is used up ...
    Mock.fire("BAG_UPDATE_DELAYED")
    Mock.cast("player", { name = "Sharpen Blade", texture = 136235, spellID = STONE_SPELL, seconds = 3 })
    ns.Bars:Update()
    equal(bar.icon.__texture, 136235, "... so there is nothing to look it up with any more")
    Mock.castEnd("player")
    Mock.cast("target", { secret = true, seconds = 2, spellID = STONE_SPELL })
    ns.Bars:Update()
    equal(ns.Bars.bars.TCAST.icon.__texture, Mock.SECRET, "an enemy's cast is secret: its icon goes in untouched")
end)

scenario("cast bars: your cast shows out of combat without dragging the idle swing bars along", function()
    local ns = start()
    SlashCmdList.AKFOREVERCOMBATTIMERS("lock")
    ns.Bars:Update()
    equal(AKForeverCombatTimersFrame:IsShown(), false, "locked, out of combat, nothing going on")
    Mock.cast("player", { name = "Hearthstone", seconds = 10 })
    ns.Bars:Update()
    equal(AKForeverCombatTimersFrame:IsShown(), true)
    equal(ns.Bars.bars.CAST:IsShown(), true)
    equal(ns.Bars.bars.MH:IsShown(), false, "no swing bars for a hearthstone")
    Mock.advance(10.5) -- no STOP event ever arrives: a timed cast still ends
    ns.Bars:Update()
    equal(AKForeverCombatTimersFrame:IsShown(), false)
end)

scenario("cast bars: channels drain, pushback moves the end, a failed OTHER spell does not end the cast", function()
    local ns, state = start()
    Mock.cast("player", { name = "Arcane Missiles", kind = "channel", seconds = 4 })
    Mock.advance(1)
    ns.Bars:Update()
    near(ns.Bars.bars.CAST.fraction, 0.75, 0.01, "a channel counts down")

    Mock.castEnd("player", "UNIT_SPELLCAST_CHANNEL_STOP")
    Mock.cast("player", { name = "Frostbolt", seconds = 2 })
    Mock.advance(1)
    state.casts.player.finish = state.casts.player.finish + 0.5 -- hit while casting
    Mock.fireUnit("UNIT_SPELLCAST_DELAYED", "player", "player", "Cast-1", 116)
    ns.Bars:Update()
    near(ns.Bars.bars.CAST.fraction, 1 / 2.5, 0.01, "pushed back")

    Mock.fireUnit("UNIT_SPELLCAST_FAILED", "player", "player", "Cast-2", 2139) -- mashing another key mid-cast
    ns.Bars:Update()
    equal(ns.Bars.bars.CAST:IsShown(), true, "still casting Frostbolt")
    state.casts.player = nil
    Mock.fireUnit("UNIT_SPELLCAST_FAILED", "player", "player", "Cast-1", 116)
    ns.Bars:Update()
    equal(ns.Bars.bars.CAST:IsShown(), false, "a real failure ends it")
end)

scenario("cast bars: a new target that is already casting is picked up mid-cast", function()
    local ns, state = start()
    state.casts.target = { kind = "cast", name = "Shadow Bolt", texture = 136197, start = Mock.now - 1, finish = Mock.now + 2 }
    boar(state)
    ns.Bars:Update()
    equal(ns.Bars.bars.TCAST.label:GetText(), "Shadow Bolt")
    near(ns.Bars.bars.TCAST.fraction, 1 / 3, 0.01)
    state.casts.target, state.units.target = nil, nil
    Mock.fire("PLAYER_TARGET_CHANGED")
    ns.Bars:Update()
    equal(ns.Bars.bars.TCAST:IsShown(), false)
end)

scenario("secret casts: name, icon and times go into the widgets unread; the client's timer drives the bar", function()
    local ns = start()
    Mock.cast("target", { secret = true, seconds = 3 })
    ns.Bars:Update()
    local bar = ns.Bars.bars.TCAST
    equal(bar:IsShown(), true)
    equal(bar.label:GetText(), Mock.SECRET, "handed over untouched")
    equal(bar.icon.__texture, Mock.SECRET)
    check(bar.status.__timer and bar.status.__timer.duration.__durationObject, "UnitCastingDuration -> SetTimerDuration")
    equal(bar.time:GetText(), Mock.SECRET, "seconds left: the client counts them down into our font string itself")
    equal(Mock.textBindings[1].enabled, true); equal(Mock.textBindings[1].fontString, bar.time)
    equal(Mock.textBindings[1].formatter.breakpoints[1].format, "%.1f", "one decimal, like our own bars")
    equal(ns.Casts.samples[1].seconds, "binding")
    equal(ns.Casts.samples[1].path, "SetTimerDuration")
    equal(ns.Casts.samples[1].secretTimes, true); equal(ns.Casts.samples[1].secretPayloadUnit, true)
    Mock.advance(1)
    ns.Bars:Update() -- nothing to compute per frame: must not touch the secrets
    Mock.castEnd("target")
    ns.Bars:Update()
    equal(bar:IsShown(), false, "the STOP event ends it (we got it although its payload was secret)")
    equal(Mock.textBindings[1].enabled, false, "and the client stops writing into a bar that is gone")
    equal(bar.time:GetText(), "")

    Mock.cast("target", { secret = true, kind = "channel", seconds = 3 })
    ns.Bars:Update()
    equal(bar.status.__timer.direction, 1, "a channel runs on remaining time")
    equal(#Mock.textBindings, 1, "one binding per bar, reused")
end)

scenario("seconds on secret casts: without the text binding the duration formats itself every frame; without that, no seconds", function()
    local ns, state = start({ noTextBinding = true })
    Mock.cast("target", { secret = true, seconds = 3 })
    ns.Bars:Update()
    local bar = ns.Bars.bars.TCAST
    equal(bar.time:GetText(), Mock.SECRET, "duration:FormatRemainingDuration() -> straight into SetText")
    equal(ns.Casts.samples[1].seconds, "format")
    bar.time:SetText("stale")
    Mock.advance(0.1)
    ns.Bars:Update()
    equal(bar.time:GetText(), Mock.SECRET, "refreshed every frame")
    Mock.castEnd("target")
    ns.Bars:Update()
    equal(bar.time:GetText(), "")

    state.noDurationFormatting = true
    Mock.cast("target", { secret = true, seconds = 3 })
    ns.Bars:Update()
    equal(bar.time:GetText(), "", "nothing accepted: the bar still fills, just without seconds")
    equal(ns.Casts.samples[2].seconds, "none")
end)

scenario("seconds on secret casts: a binding that refuses addons falls back too; a readable cast takes the text back", function()
    local ns = start({}, function(s) s.bindingRefusesAddons = true end)
    Mock.cast("player", { secret = true, seconds = 3 }) -- (should the client ever hide our own casts)
    ns.Bars:Update()
    local bar = ns.Bars.bars.CAST
    equal(ns.Casts.samples[1].seconds, "format")
    Mock.castEnd("player")
    Mock.cast("player", { name = "Healing Wave", seconds = 2 })
    Mock.advance(0.5)
    ns.Bars:Update()
    equal(bar.time:GetText(), "1.5", "our own arithmetic again")
    equal(ns.Casts.samples[2].seconds, "numbers")
end)

scenario("secret casts, timer refused: the secret start / end become the bar's bounds and we feed it the clock", function()
    local ns, state = start({}, function(s) s.timerRefusesAddons = true end)
    Mock.cast("target", { secret = true, seconds = 3 })
    ns.Bars:Update()
    local status = ns.Bars.bars.TCAST.status
    equal(status.__min, Mock.SECRET); equal(status.__max, Mock.SECRET)
    equal(status.__value, Mock.now * 1000, "a plain number: milliseconds on the same clock")
    equal(ns.Casts.samples[1].path, "SetMinMaxValues")
    local _ = state
end)

scenario("secret casts, everything refused: a full bar with a plain label - and Blizzard's target bar stays", function()
    local ns = start({}, function(s) s.timerRefusesAddons = true; s.widgetsRefuseSecrets = true end)
    Mock.cast("target", { secret = true, seconds = 3 })
    ns.Bars:Update()
    local bar = ns.Bars.bars.TCAST
    equal(bar.label:GetText(), "Casting"); equal(bar.status.__value, 1)
    equal(ns.Casts.samples[1].path, "refused")
    equal(ns.Casts:IsProven("target"), false)
    Mock.advance(6)
    equal(TargetFrameSpellBar:GetParent(), TargetFrame, "not proven: Blizzard's bar keeps working")
    Mock.advance(130)
    ns.Bars:Update()
    equal(bar:IsShown(), false, "a cast we cannot time is dropped eventually even without a STOP")
end)

scenario("Blizzard's cast bars go only after ours has shown a cast: yours parked while hidden, the target's shrunk - its parent untouched", function()
    local ns = start()
    local home = UIParentBottomManagedFrameContainer
    equal(PlayerCastingBarFrame:GetParent(), home, "untouched until proven")
    Mock.cast("player", { name = "Healing Wave", seconds = 2 })
    ns.Bars:Update()
    equal(ns.db.castProven.player, true)
    equal(PlayerCastingBarFrame:GetParent(), home, "mid-cast their bar is up: moving it now would run Blizzard's OnHide code from our call")
    Mock.castEnd("player")
    Mock.advance(6)
    equal(PlayerCastingBarFrame:GetParent(), AKForeverCombatTimersHidden, "between casts: parked on a frame that is never shown")
    equal(AKForeverCombatTimersHidden:IsShown(), false)
    equal(TargetFrameSpellBar:GetScale(), 1, "the target bar has not proven itself yet")

    Mock.setCombat(true) -- the usual moment for a first enemy cast
    Mock.cast("target", { name = "Fireball", seconds = 2 })
    ns.Bars:Update()
    equal(ns.db.castProven.target, true, "remembered for the next session")
    equal(TargetFrameSpellBar:GetScale(), 1, "nothing of Blizzard's is touched during a fight")
    Mock.setCombat(false)
    check(TargetFrameSpellBar:GetScale() < 0.001, "shrunk to nothing when the fight is over")
    equal(TargetFrameSpellBar:GetParent(), TargetFrame, "and still the target frame's child: Blizzard's AdjustPosition() calls its parent")

    Mock.cast("player", { name = "Healing Wave", seconds = 2 }) -- Blizzard 'shows' its parked bar: nobody sees it
    Mock.castEnd("player")
    PlayerCastingBarFrame:SetParent(home) -- should Blizzard ever re-adopt it
    Mock.advance(6)
    equal(PlayerCastingBarFrame:GetParent(), AKForeverCombatTimersHidden, "the watchdog")

    SlashCmdList.AKFOREVERCOMBATTIMERS("casts blizzard show")
    equal(PlayerCastingBarFrame:GetParent(), home, "straight back home, no /reload")
    equal(TargetFrameSpellBar:GetScale(), 1, "and back to its own size")
    Mock.advance(6)
    equal(PlayerCastingBarFrame:GetParent(), home, "and the watchdog respects that")
    -- The harness fails this scenario if UnregisterAllEvents (v0.3.0) or SetParent on the target's bar
    -- (v0.3.1: "TargetFrame.lua:824: attempt to call a nil value") ever comes back.
end)

scenario("cast bar options: off means no row, no tracking, and Blizzard's bars are left alone", function()
    local ns = start({}, function() end)
    SlashCmdList.AKFOREVERCOMBATTIMERS("casts off")
    Mock.cast("player", { name = "Healing Wave", seconds = 2 })
    ns.Bars:Update()
    equal(ns.Bars.bars.CAST:IsShown(), false)
    equal(ns.Bars.bars.CAST.slotted, false); equal(ns.Bars.bars.TCAST.slotted, false, "no rows for them")
    equal(ns.Casts.current.player, nil, "not even tracked")
    equal(PlayerCastingBarFrame:GetParent(), UIParentBottomManagedFrameContainer)
    SlashCmdList.AKFOREVERCOMBATTIMERS("casts player on")
    ns.Bars:Update()
    equal(ns.Bars.bars.CAST:IsShown(), true, "switched on mid-cast: picked up")
    equal(ns.Bars.bars.CAST.slotted, true); equal(ns.Bars.bars.TCAST.slotted, false)
    SlashCmdList.AKFOREVERCOMBATTIMERS("casts blizzard show")
    SlashCmdList.AKFOREVERCOMBATTIMERS("casts")
    SlashCmdList.AKFOREVERCOMBATTIMERS("test")
    ns.Bars:Update()
    equal(ns.Bars.bars.CAST.label:GetText(), "Your cast", "test mode shows a moving sample")
end)

scenario("the buff bar: Slice and Dice out of combat - readable, with a countdown; cancelled: gone", function()
    local ns = start({ class = "ROGUE" })
    local bar = ns.Bars.bars.BUFF
    ns.Bars:Update()
    equal(bar.slotted, true, "a rogue tracks Slice and Dice by default")
    Mock.buff(5171, "Slice and Dice", 12)
    Mock.advance(3)
    ns.Bars:Update()
    equal(bar:IsShown(), true); equal(bar.label:GetText(), "Slice and Dice"); equal(bar.icon.__texture, 130000 + 5171)
    near(bar.fraction, 0.75, 0.01, "a buff drains"); equal(bar.time:GetText(), "9.0")
    equal(ns.Buffs.samples[1].found, "by spell id"); equal(ns.Buffs.samples[1].path, "numbers")
    equal(ns.Buffs.samples[1].comboPoints, 2, "12 s: two combo points went into it"); equal(ns.Buffs.samples[1].total, 12)
    Mock.unbuff(5171)
    ns.Bars:Update()
    equal(bar:IsShown(), false, "cancelled: gone")

    SlashCmdList.AKFOREVERCOMBATTIMERS("buff remove slice and dice")
    ns.Bars:Update()
    equal(bar.slotted, false, "nothing tracked: no row")
    SlashCmdList.AKFOREVERCOMBATTIMERS("buff add Sprint")
    SlashCmdList.AKFOREVERCOMBATTIMERS("buff")
    ns.Bars:Update()
    equal(bar.slotted, true)
    SlashCmdList.AKFOREVERCOMBATTIMERS("buff reset")
end)

scenario("the buff bar in a FIGHT: auras are off limits there - the bar runs on the combo points spent, put through our curve by the client", function()
    local ns = start({ class = "ROGUE" })
    local bar = ns.Bars.bars.BUFF
    Mock.setCombat(true)
    Mock.comboPoints(1); Mock.advance(1); Mock.comboPoints(2); Mock.advance(1); Mock.comboPoints(3); Mock.advance(1)
    Mock.finisher(5171, "Slice and Dice") -- three points: 15 s
    ns.Bars:Update()
    equal(bar:IsShown(), true, "on the bar at once - not only when the fight is over")
    equal(bar.label:GetText(), "Slice and Dice")
    local made = ns.Buffs.samples[1]
    equal(made.found, "combo points (secret), when the cast was sent"); equal(made.path, "SetMinMaxValues")
    check(issecretvalue(bar.status.__min), "the bar's lower bound is the client's secret - we never saw the number")
    near(Mock.barFraction(bar.status), 1, 0.01, "full at the start")
    run(ns, 7.5, 0.5)
    near(Mock.barFraction(bar.status), 0.5, 0.04, "half way through its 15 seconds")
    equal(bar.time:GetText(), "", "no countdown: nothing can count down from a number we may not read")
    run(ns, 7.0, 0.5)
    near(Mock.barFraction(bar.status), 0.03, 0.04, "nearly empty when it is about to end")

    -- recast with five points while the first one is still up: a new 21 s bar
    Mock.comboPoints(5); Mock.advance(0.2)
    Mock.finisher(5171, "Slice and Dice")
    ns.Bars:Update()
    near(Mock.barFraction(bar.status), 1, 0.01)
    run(ns, 10.5, 0.5)
    near(Mock.barFraction(bar.status), 0.5, 0.04, "21 seconds this time")

    -- the fight ends: auras are readable again - the real one takes over, with numbers
    Mock.setCombat(false)
    ns.Bars:Update()
    local real = ns.Buffs.samples[#ns.Buffs.samples]
    equal(real.found, "the real aura, after the fight"); equal(real.path, "numbers"); equal(real.comboPoints, 5)
    near(tonumber(bar.time:GetText()), 10.5, 0.2, "the countdown is back")

    -- an estimate whose buff ran out during the fight is simply dropped afterwards
    Mock.setCombat(true)
    Mock.unbuff(5171)
    Mock.comboPoints(1); Mock.advance(0.5)
    Mock.finisher(5171, "Slice and Dice") -- 9 s
    run(ns, 12, 0.5)
    equal(bar:IsShown(), true, "in the fight we cannot know it is over (the bar is empty by now) ...")
    near(Mock.barFraction(bar.status), 0, 0.01)
    check(ns.Buffs:Get() ~= nil)
    run(ns, 10, 0.5)
    equal(ns.Buffs:Get(), nil, "... but no Slice and Dice lasts longer than 21 s: the row gives up by itself")
    Mock.comboPoints(1); Mock.advance(0.5)
    Mock.finisher(5171, "Slice and Dice")
    run(ns, 10, 0.5)
    Mock.state.auras[5171] = nil
    Mock.setCombat(false)
    ns.Bars:Update()
    equal(ns.Buffs:Get(), nil, "and when the fight ends with the buff gone, the estimate is dropped at once")
end)

scenario("the buff bar in a fight: no SENT event, a talent that stretches the buff, readable combo points, a client without curves", function()
    local ns = start({ class = "ROGUE" })
    local bar = ns.Bars.bars.BUFF
    Mock.setCombat(true)
    Mock.comboPoints(4); Mock.advance(1)
    Mock.finisher(5171, "Slice and Dice", { noSent = true }) -- the points are already gone when SUCCEEDED arrives
    ns.Bars:Update()
    equal(ns.Buffs.samples[1].found, "combo points (secret), a snapshot from before the cast")
    run(ns, 9, 0.5)
    near(Mock.barFraction(bar.status), 0.5, 0.04, "four points: 18 s")

    -- Improved Slice and Dice: a real aura of 20.7 s = 18 x 1.15 teaches the factor, and the next estimate uses it
    Mock.setCombat(false)
    Mock.state.auras[5171].duration, Mock.state.auras[5171].expirationTime = 20.7, Mock.now + 20.7
    Mock.fireUnit("UNIT_AURA", "player", "player", { isFullUpdate = false })
    Mock.unbuff(5171)
    Mock.buff(5171, "Slice and Dice", 20.7)
    equal(ns.cdb.buffFactors["slice and dice"], 1.15)
    Mock.unbuff(5171)
    Mock.setCombat(true)
    Mock.comboPoints(2); Mock.advance(1)
    Mock.finisher(5171, "Slice and Dice", { seconds = 13.8 })
    run(ns, 6.9, 0.3)
    near(Mock.barFraction(bar.status), 0.5, 0.04, "two points with the talent: 13.8 s, not 12")
    Mock.setCombat(false)

    ns = start({ class = "ROGUE" })
    Mock.state.comboPointsReadable = true -- a client that lets us read them: plain numbers, with a countdown
    Mock.setCombat(true)
    Mock.comboPoints(3); Mock.advance(1)
    Mock.finisher(5171, "Slice and Dice")
    run(ns, 5, 0.5)
    equal(ns.Buffs.samples[1].path, "numbers"); near(tonumber(ns.Bars.bars.BUFF.time:GetText()), 10, 0.2)
    Mock.setCombat(false)

    ns = start({ class = "ROGUE", noCurves = true })
    Mock.setCombat(true)
    Mock.comboPoints(3); Mock.advance(1)
    Mock.finisher(5171, "Slice and Dice")
    Mock.advance(1.5)
    Mock.fireUnit("UNIT_AURA", "player", "player", Mock.SECRET)
    ns.Bars:Update()
    equal(ns.Bars.bars.BUFF:IsShown(), false, "no curve API: nothing in the fight, as before")
    equal(ns.Buffs.samples[1].found, "NOT FOUND"); check(ns.Buffs.estimates.curve:find("no C_CurveUtil", 1, true), ns.Buffs.estimates.curve)
    Mock.setCombat(false)
    ns.Bars:Update()
    equal(ns.Buffs.samples[2].found, "already running", "... and picked up when it ends")

    ns = start({ class = "ROGUE" })
    Mock.state.widgetsRefuseSecrets = true -- a client whose status bar will not take the secret bound
    Mock.setCombat(true)
    Mock.comboPoints(3); Mock.advance(1)
    Mock.finisher(5171, "Slice and Dice")
    ns.Bars:Update()
    equal(ns.Buffs.samples[1].path, "refused", "said so in the report; a full bar with the name is all there is")
    Mock.setCombat(false)
end)

scenario("the buff bar: the report says what a fight allows - the aura list is an error there", function()
    local ns = start({ class = "ROGUE" })
    Mock.setCombat(true)
    Mock.advance(3.5) -- the in-combat probe, once per session
    Mock.setCombat(false); Mock.setCombat(true); Mock.advance(3.5)
    equal(#ns.Buffs.probes, 1)
    equal(ns.Buffs.probes[1].moment, "3s into a fight"); check(ns.Buffs.probes[1].listing:find("^error:"), ns.Buffs.probes[1].listing)
    Mock.comboPoints(2); Mock.advance(1)
    Mock.finisher(5171, "Slice and Dice")
    SlashCmdList.AKFOREVERCOMBATTIMERS("diag")
    local saved = AKForeverCombatTimersDB.diag.buffs
    equal(#saved.probes, 1); equal(saved.estimates.lastKind, "secret"); equal(saved.estimates.sent, 1)
    check(saved.estimates.curve:find("built", 1, true)); check(saved.estimates.snapshots >= 2)
    equal(saved.bar[1].found, "combo points (secret), when the cast was sent")
    Mock.setCombat(false)
end)

scenario("the buff bar: other classes have no row until they track something; a running buff is found at login", function()
    local ns = start({ class = "SHAMAN" })
    ns.Bars:Update()
    equal(ns.Bars.bars.BUFF.slotted, false)
    Mock.buff(324, "Lightning Shield", 600)
    ns.Bars:Update()
    equal(ns.Bars.bars.BUFF:IsShown(), false, "not tracked: not our business")
    SlashCmdList.AKFOREVERCOMBATTIMERS("buff add Lightning Shield")
    Mock.fire("PLAYER_ENTERING_WORLD", false, true)
    Mock.advance(60)
    ns.Bars:Update()
    equal(ns.Bars.bars.BUFF:IsShown(), true); equal(ns.Buffs.samples[1].found, "already running")
    equal(ns.Bars.bars.BUFF.time:GetText(), "9:00", "minutes for the long ones")
end)

scenario("settings window: every button does what the slash commands do", function()
    local ns = start()
    SlashCmdList.AKFOREVERCOMBATTIMERS("config")
    local panel = AKForeverCombatTimersConfig
    equal(panel:IsShown(), true)
    local function click(widget) widget:GetScript("OnClick")(widget, "LeftButton") end
    click(panel.fade); equal(ns.BarSettings:GetBlock("fade"), true, "(the tests start with fading off)")
    click(panel.snap); equal(ns.BarSettings:GetBlock("snapCenter"), false)
    click(panel.anchor); equal(ns.BarSettings:GetBlock("anchor"), "RIGHT")
    click(panel.lock); equal(ns:GetOption("locked"), true); equal(panel.lock:GetText(), "Unlock")
    click(panel.test); click(panel.center); click(panel.reset)
    equal(ns.BarSettings:GetBlock("anchor"), "CENTER", "reset")
    click(panel.close); equal(panel:IsShown(), false)
end)

scenario("settings survive a session; the old position and switches are carried over; the beta bridge is recognised", function()
    local db = { loads = 3, chars = { ["Purrdee - TestRealm"] = {
        options = { locked = true, visibility = "always", showEnemy = false, castTarget = false },
        position = { point = "TOP", relativePoint = "TOP", x = 5, y = -50 }, -- how v0.3 stored it
    } } }
    local ns = start({ db = db, bridge = { version = 1, table = db } })
    equal(ns.db.loads, 4)
    equal(ns.savedStateSource, "bridge addon")
    local point, _, relativePoint, x, y = AKForeverCombatTimersFrame:GetPoint(1)
    equal(point, "CENTER"); equal(relativePoint, "BOTTOMLEFT")
    near(x, 512 + 5, 0.01, "same place on the screen")
    near(y, 768 - 50 - 4 - 2 * 17 + 1.5, 0.01, "the seam is where the gap between 'incoming' and 'main hand' was")
    equal(ns.cdb.position.point, nil, "stored the new way from now on")
    equal(ns.BarSettings:GetMode("ENEMY"), "never", "/fct enemy off, carried over")
    equal(ns.BarSettings:GetMode("TCAST"), "never")
    equal(ns.BarSettings:GetMode("MH"), "always", "'/fct show always', carried over")
    equal(ns.cdb.options.visibility, nil); equal(ns.cdb.options.locked, true)

    ns.BarSettings:Set("MH", "width", 260)
    ns.BarSettings:Move("CAST", -1)
    local again = start({ db = db })
    equal(again.BarSettings:Get("MH", "width"), 260)
    local order, at = again.BarSettings:GetOrder(), {}
    for i, key in ipairs(order) do at[key] = i end
    check(at.CAST < at.PLAINS, "your cast moved up, above the Plainsrunning bar") -- (the Well Rested bar has no row: stepped over)
end)

local PLAINSRUNNING = 20550

-- the block fades its bars in and out; two frames of it is all it takes to have one on screen
local function draw(ns)
    for _ = 1, 2 do
        Mock.advance(0.2)
        ns.Bars:Update()
    end
end

-- Really stopping: the speed goes to zero and stays there past the grace. Time passes, as it must.
local function halt(ns)
    Mock.setSpeed(0)
    for _ = 1, 4 do
        Mock.advance(0.15)
        ns.Bars:Update()
    end
end

-- a character running with the buff on, the bar already faded in and the tick clock just started
local function running(stacks)
    local ns = start()
    Mock.setSpeed(7)
    draw(ns)                                    -- (the first frame is where "moving" flips)
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", stacks)
    ns.Bars:Update()
    return ns, ns.Bars.bars.PLAINS
end

scenario("Plainsrunning: the bar is the tick - it fills toward the next +1% while you keep moving", function()
    local ns, bar = running(12)
    check(bar and bar.active, "there it is")
    near(bar.fraction, 0, 0.01, "the tick has just started")
    equal(bar.time:GetText(), "12%  5.0", "how much you have, and how far the next 1% is")
    equal(ns.Plains.state.moving, true)

    Mock.advance(2.5)
    ns.Bars:Update()
    near(bar.fraction, 0.5, 0.01, "half way to the next tick")
    equal(bar.time:GetText(), "12%  2.5")

    Mock.advance(2.5)
    ns.Bars:Update()
    near(bar.fraction, 1, 0.01, "full: the tick is due")

    -- and it lands: the count goes up and the bar starts again
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 13)
    ns.Bars:Update()
    near(bar.fraction, 0, 0.01, "a fresh tick")
    equal(bar.time:GetText(), "13%  5.0")
end)

scenario("Plainsrunning: stand still and the bar counts DOWN toward the next -1%", function()
    local ns, bar = running(12)
    halt(ns) -- 0.45s of standing: past the grace
    equal(ns.Plains.state.moving, false)
    near(bar.fraction, 1 - 0.45 / 5, 0.02, "draining from full - and honest about the time already stood")

    Mock.advance(2.05)
    ns.Bars:Update()
    near(bar.fraction, 0.5, 0.02, "half way to losing one")
    equal(bar.time:GetText(), "12%  2.5")

    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 11)
    ns.Bars:Update()
    near(bar.fraction, 1, 0.01, "it went; the next one starts full again")

    -- nothing left to lose: the bar sits empty and says nothing about a tick
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 0)
    ns.Bars:Update()
    near(bar.fraction, 0, 0.01)
    equal(bar.time:GetText(), "up")
end)

scenario("Plainsrunning: the gaining cycle runs on the clock, and a pause neither resets it nor stops it", function()
    -- Measured on the live client: four gains that spanned a stop landed 4.96 to 5.05 seconds apart on
    -- the CLOCK while holding only 1.0 to 4.2 seconds of moving inside them. The cycle does not care how
    -- much of it you spent moving - so a pause must not send the bar back to nothing, and must not freeze
    -- it either.
    local ns, bar = running(12)
    ns.Plains.ticks.down = { 1, 1, 1 }      -- this client's measured drain
    ns.Plains.ticks.firstDown = { 1, 1, 1 }
    Mock.advance(3)
    ns.Bars:Update()
    near(bar.fraction, 0.6, 0.02, "three seconds into a five second cycle")

    halt(ns) -- 0.6s of standing: the bar is the drain's now
    equal(ns.Plains.state.moving, false)
    near(bar.fraction, 1 - 0.45 / 1, 0.05, "counting down, not up")

    -- set off again: the drain still owed goes on showing until its moment passes
    Mock.setSpeed(7)
    ns.Bars:Update()
    equal(ns.Plains.state.drainInFlight, true, "a percent may still go: keep saying so")
    Mock.advance(0.6)
    ns.Bars:Update()

    -- and once it plainly is not coming, the gaining cycle is back - where the clock left it
    equal(ns.Plains.state.drainInFlight, false)
    near(bar.fraction, 4.2 / 5, 0.05, "three seconds, six tenths stood still, six tenths since")
    check(bar.fraction > 0.5, "nowhere near back to nothing, which is what it used to do")

    Mock.advance(0.8)
    ns.Bars:Update()
    near(bar.fraction, 1, 0.02, "five seconds after the last percent, however they were spent")
end)

scenario("Plainsrunning: a percent that arrives while you are already standing still still restarts the cycle", function()
    -- one of the measured gains landed a second AFTER the player stopped: the cycle was still running
    local ns, bar = running(12)
    ns.Plains.ticks.down = { 1, 1, 1 }
    ns.Plains.ticks.firstDown = { 1, 1, 1 }
    Mock.advance(3)
    ns.Bars:Update()
    halt(ns)
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 13) -- it lands anyway
    near(ns.Plains.state.lastGainAt, GetTime(), 0.01, "the cycle counts from here now")

    Mock.setSpeed(7)
    Mock.advance(1.1) -- past the window in which a drain could still have landed
    ns.Bars:Update()
    near(bar.fraction, 1.1 / 5, 0.05, "so setting off again starts a fresh one, not a full bar")
end)

scenario("Plainsrunning: a percent going while you are already moving again is still shown coming", function()
    -- Measured: a percent went 0.96s after the one before it while the player was moving and the bar was
    -- showing a gain three quarters full. Setting off does not cancel the drain already on its way.
    local ns, bar = running(12)
    ns.Plains.ticks.down = { 1, 1, 1 }
    ns.Plains.ticks.firstDown = { 1, 1, 1 }

    halt(ns)
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 11) -- the first one goes while you stand
    equal(ns.Plains.state.lostSinceStop, true)

    Mock.setSpeed(7) -- and off you go again, with another already counting down
    Mock.advance(0.3)
    ns.Bars:Update()
    equal(ns.Plains.state.drainInFlight, true)
    check(bar.fraction < 0.8, "the bar is still counting DOWN, not filling up: " .. tostring(bar.fraction))
    equal(select(6, ns.Plains:GetProgress(GetTime()))[1], 0.85, "and it is still the draining colour")

    -- it lands, exactly as the report said it does
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 10)
    ns.Bars:Update()
    check(true, "no surprise: the bar was showing it coming")
end)

scenario("Plainsrunning: the draining clock is its own, and starts fresh at every stop", function()
    local ns, bar = running(12)
    ns.Plains.ticks.down = { 4 }
    ns.Plains.ticks.firstDown = { 4 }

    halt(ns)
    Mock.advance(2)
    ns.Bars:Update()
    near(ns.Plains.state.downBanked, 2.45, 0.02, "well into the wait")

    -- setting off does not cancel the percent already on its way: it is still shown coming
    Mock.setSpeed(7)
    ns.Bars:Update()
    equal(ns.Plains.state.drainInFlight, true, "2.45 of a four second drain stood: it may still land")
    near(ns.Plains.state.downBanked, 2.45, 0.02, "so its clock is still running")

    -- ... but not for ever: once its moment has passed the slate is clean
    Mock.advance(1.6)
    ns.Bars:Update()
    equal(ns.Plains.state.drainInFlight, false)
    near(ns.Plains.state.downBanked, 0, 0.01)

    halt(ns)
    near(ns.Plains.state.downBanked, 0.45, 0.02, "and standing again is a fresh wait, not a resumed one")
    near(bar.fraction, 1 - 0.45 / 4, 0.02)
end)

scenario("Plainsrunning: a gain that spanned a stop is written down - does the game keep its place too?", function()
    local ns, bar = running(12)
    Mock.advance(3)
    ns.Bars:Update()
    halt(ns)             -- a pause part way through the tick
    Mock.setSpeed(7)
    ns.Bars:Update()
    Mock.advance(2)
    ns.Bars:Update()
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 13)

    equal(#ns.Plains.ticks.up, 0, "an untested idea must not move the number the bar runs on")
    local seen = ns.Plains.resumes[1]
    check(seen, "but it IS written down")
    near(seen.banked, 5, 0.2, "five seconds of actual moving")
    check(seen.wall > 5.4, "and longer than that on the clock: the stop is the difference")
    equal(seen.tick, 5)
end)

scenario("Plainsrunning: a drain counts down to the SOONEST seen, never the middle", function()
    local ns, bar = running(12)
    -- three drains measured: 1.0, 3.0, 3.0. The middle is 3 - and on the 1.0 seconds you would lose the
    -- percent with two seconds still showing on the bar.
    ns.Plains.ticks.down = { 1, 3, 3 }
    ns.Plains.ticks.firstDown = { 1, 3, 3 }
    near(ns.Plains:TickLength("down"), 1, 0.01, "the bar may be early; it may never overrun")
    near(ns.Plains:TickLength("firstDown"), 1, 0.01)

    halt(ns)
    near(bar.fraction, 1 - 0.45 / 1, 0.03, "already more than a third gone")
    Mock.advance(1)
    ns.Bars:Update()
    near(bar.fraction, 0, 0.01, "empty: any moment now")
    equal(bar.time:GetText(), "12%  0.0")
    Mock.advance(3)
    ns.Bars:Update()
    near(bar.fraction, 0, 0.01, "and it waits there rather than pretending a fresh tick began")
end)

scenario("Plainsrunning: at the cap the bar is simply full - nothing is coming", function()
    local ns, bar = running(30)
    Mock.advance(2)
    ns.Bars:Update()
    near(bar.fraction, 1, 0.01)
    equal(bar.time:GetText(), "30%", "no countdown to a tick that cannot happen")
end)

scenario("Plainsrunning: how long a tick takes is measured on this client, not assumed", function()
    local ns, bar = running(10)
    equal(ns.Plains:TickLength("up"), 5, "the published 5 seconds, to begin with")
    check(select(2, ns.Plains:TickLength("up")):find("published", 1, true))

    -- three gains, four seconds apart: that is what this client does
    for stacks = 11, 13 do
        Mock.advance(4)
        Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", stacks)
        ns.Bars:Update()
    end
    near(ns.Plains:TickLength("up"), 4, 0.01, "measured")
    equal(select(2, ns.Plains:TickLength("up")), "measured")
    near(bar.fraction, 0, 0.01)
    equal(bar.time:GetText(), "13%  4.0", "and the countdown uses it")

    -- the drain has its own pace; until one is seen the gaining tick stands in
    near(ns.Plains:TickLength("down"), 4, 0.01)
    halt(ns)
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 12) -- the first one to go: measured on its own
    ns.Bars:Update()
    near(ns.Plains.ticks.firstDown[1], 0.45, 0.02, "how long the game let us stand before it took one")
    near(ns.Plains:TickLength("down"), 4, 0.01, "and that gap is NOT the drain's own pace")
    Mock.advance(2)
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 11)
    ns.Bars:Update()
    near(ns.Plains:TickLength("down"), 2, 0.01, "one percent to the next: that is the drain's pace")
    check(select(2, ns.Plains:TickLength("down")):find("soonest", 1, true), "a drain never runs on the middle of what we saw")

    -- a jump of several percent is a pause we did not see, not a tick
    Mock.advance(9)
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 3)
    ns.Bars:Update()
    near(ns.Plains:TickLength("down"), 2, 0.01, "still 2: an eight-point jump taught it nothing")
end)

scenario("Plainsrunning: the first percent takes longer to go than the ones after it, and the bar counts it down at ITS pace", function()
    local ns, bar = running(12)
    -- what this client does, measured earlier: 1 second between percents, 3 before the first one goes
    ns.Plains.ticks.down = { 1, 1, 1 }
    ns.Plains.ticks.firstDown = { 3.4, 3, 4.1 }
    near(ns.Plains:TickLength("firstDown"), 3, 0.01, "the earliest one ever seen, not the middle")
    check(select(2, ns.Plains:TickLength("firstDown")):find("soonest", 1, true))

    halt(ns) -- 0.45s of standing
    near(bar.fraction, 1 - 0.45 / 3, 0.02, "counting the FIRST percent down over three seconds, not one")
    equal(bar.time:GetText(), "12%  2.6")

    -- it empties, and the percent has still not gone: it HOLDS there rather than starting over
    Mock.advance(3)
    ns.Bars:Update()
    near(bar.fraction, 0, 0.01, "empty: any moment now")
    equal(bar.time:GetText(), "12%  0.0")
    Mock.advance(2)
    ns.Bars:Update()
    near(bar.fraction, 0, 0.01, "still empty - it never pretends a fresh tick began")

    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 11) -- there it goes
    ns.Bars:Update()
    equal(ns.Plains.state.lostSinceStop, true)
    near(bar.fraction, 1, 0.02, "and now the steady drain: a fresh, full second")
    equal(bar.time:GetText(), "11%  1.0")
    Mock.advance(0.5)
    ns.Bars:Update()
    near(bar.fraction, 0.5, 0.02)

    -- set off again: a percent may still be on its way, so the steady drain is still what is shown
    Mock.setSpeed(7)
    ns.Bars:Update()
    equal(ns.Plains.state.drainInFlight, true)
    equal(ns.Plains.state.lostSinceStop, true, "still the steady drain until that one lands or does not")

    -- and once you have stopped again, the long first wait is back
    halt(ns)
    equal(ns.Plains.state.lostSinceStop, false)
    near(bar.fraction, 1 - 0.45 / 3, 0.02, "the long one again")
end)

scenario("Plainsrunning: a wait many times the drain is a stop we mis-saw, and is thrown out", function()
    local ns = running(12)
    ns.Plains.ticks.down = { 1, 1 }
    ns.Plains.ticks.firstDown = { 17.6, 1.7, 2.1 }
    near(ns.Plains:TickLength("firstDown"), 1.7, 0.01, "17.6 seconds is not the game being slow")
end)

scenario("Plainsrunning: every stack change is written down for the report", function()
    local ns = running(12)
    Mock.advance(5)
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 13)
    halt(ns)
    Mock.advance(1.5)
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 12)
    local changes = ns.Plains.changes
    equal(#changes, 2)
    equal(changes[1].from, 12); equal(changes[1].to, 13); equal(changes[1].moving, true)
    equal(changes[2].to, 12); equal(changes[2].moving, false)
    near(changes[2].sinceStop, 1.95, 0.05, "how long after stopping the first one went")
end)

scenario("Plainsrunning: each tick records where the bar WAS, and how much of its clock was strafe dips", function()
    local ns, bar = running(12)
    -- run five seconds, but strafe twice on the way: the speed dips without you ever stopping
    Mock.advance(2)
    ns.Bars:Update()
    for _ = 1, 2 do
        Mock.setSpeed(0)
        Mock.advance(0.2)  -- under the grace: a strafe, not a stop
        ns.Bars:Update()
        Mock.setSpeed(7)
        Mock.advance(0.2)
        ns.Bars:Update()
    end
    equal(ns.Plains.state.dipsSince, 2, "two dips since the last change")
    check(ns.Plains.state.dipTimeSince > 0.3, "and the time they handed to the gaining clock is counted")

    Mock.advance(2.2)
    ns.Bars:Update()
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 13)
    local landed = ns.Plains.changes[#ns.Plains.changes]
    equal(landed.dips, 2)
    check(landed.dipTime > 0.3, "written down beside the tick it may have thrown off")
    check(landed.bar ~= nil, "and where the bar was when it landed: full means our clock ran fast")
    equal(ns.Plains.state.dipsSince, 0, "the count starts again at every change")
end)

scenario("Plainsrunning: with no first loss timed yet, the steady drain stands in for it", function()
    local ns, bar = running(12)
    ns.Plains.ticks.down = { 2, 2 }
    equal(select(2, ns.Plains:TickLength("firstDown")), "the steady drain, until a first loss has been timed")
    near(ns.Plains:TickLength("firstDown"), 2, 0.01)
    halt(ns)
    near(bar.fraction, 1 - 0.45 / 2, 0.02)
end)

scenario("Plainsrunning: jumping on the spot is not standing still - the buff builds and the bar keeps filling", function()
    local ns, bar = running(12)
    Mock.advance(2)
    ns.Bars:Update()
    near(bar.fraction, 0.4, 0.02)

    -- a jump from a standstill: no ground speed at all for a whole second
    Mock.setSpeed(0)
    Mock.setFalling(true)
    for _ = 1, 5 do
        Mock.advance(0.2)
        ns.Bars:Update()
    end
    equal(ns.Plains.state.moving, true, "off the ground is moving, whatever the speed says")
    equal(ns.Plains.state.jumps, 1)
    near(bar.fraction, 0.6, 0.02, "and the tick kept counting up through the jump")

    -- landing, and now really standing: the grace has to pass before it counts
    Mock.setFalling(false)
    equal(ns.Plains.state.moving, true)
    halt(ns)
    equal(ns.Plains.state.moving, false, "landed and stood still: now it drains")
    equal(ns.Plains.state.jumps, 1, "landing is not another jump")
end)

scenario("Plainsrunning: a client with no IsFalling just goes by the speed", function()
    local ns = start()
    _G.IsFalling = nil -- an older client without it
    Mock.setSpeed(7)
    draw(ns)
    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 12)
    ns.Bars:Update()
    equal(ns.Plains.state.moving, true)
    equal(ns.Plains:Describe().hasIsFalling, false, "and the report says so")
    halt(ns)
    equal(ns.Plains.state.moving, false)
end)

scenario("Plainsrunning: strafing is not stopping - the tick carries on, and the bar never restarts", function()
    local ns, bar = running(12)
    Mock.advance(2)
    ns.Bars:Update()
    near(bar.fraction, 0.4, 0.02, "two of the five seconds")

    -- a change of direction: the client reports zero speed for two frames
    Mock.strafe(ns, 2)
    equal(ns.Plains.state.moving, true, "still moving, as far as the game is concerned")
    equal(ns.Plains.state.dipsIgnored, 1)
    near(bar.fraction, 0.41, 0.02, "the tick carried on - it did not start over")

    Mock.advance(2.9)
    ns.Bars:Update()
    near(bar.fraction, 1, 0.02, "and it still comes due on time")

    -- several strafes in a row are still not a stop
    for _ = 1, 4 do
        Mock.strafe(ns, 3)
    end
    equal(ns.Plains.state.moving, true)
    equal(ns.Plains.state.dipsIgnored, 5)
end)

scenario("Plainsrunning: the first idle moments hold the bar still - the gaining tick must not seem to carry on", function()
    local ns, bar = running(12)
    Mock.advance(2)
    ns.Bars:Update()
    local held = bar.fraction
    near(held, 0.4, 0.02)

    -- you stopped, but it could still be a strafe: nothing moves until we know
    Mock.setSpeed(0)
    Mock.advance(0.15)
    ns.Bars:Update()
    near(bar.fraction, held, 0.001, "held exactly where it was")
    equal(bar.time:GetText(), "12%  3.0", "and so is the text")
    Mock.advance(0.15)
    ns.Bars:Update()
    near(bar.fraction, held, 0.001, "still held")
    equal(ns.Plains.state.moving, true)

    -- past the grace it is a stop, and the drain clock counts from when the speed really went
    Mock.advance(0.25)
    ns.Bars:Update()
    equal(ns.Plains.state.moving, false)
    near(bar.fraction, 1 - 0.40 / 5, 0.02, "counting down, from the moment you actually stopped")
end)

scenario("Plainsrunning in a fight: the client says nothing, so we keep the count ourselves", function()
    local ns, bar = running(25)
    equal(bar.time:GetText(), "25%  5.0")

    Mock.setCombat(true)
    equal(ns.Plains.state.estimate, 25, "the fight starts from what we last knew")
    Mock.advance(1)
    ns.Bars:Update()
    equal(bar.time:GetText(), "25% ~  4.0", "'~': our own count, and a sound one - nothing has hit us")

    -- the gaining tick comes round: nothing told us, so we count it ourselves
    Mock.advance(4)
    ns.Bars:Update()
    equal(ns.Plains.state.estimate, 26)
    equal(bar.time:GetText(), "26% ~  5.0", "and the next tick starts")
    near(bar.fraction, 0, 0.02)

    -- standing still in a fight drains it just the same
    halt(ns)
    Mock.advance(5)
    ns.Bars:Update()
    equal(ns.Plains.state.estimate, 25, "one gone")
    equal(ns.Plains.state.lostSinceStop, true)
    equal(ns.Plains.state.moving, false)
end)

scenario("Plainsrunning in a fight: once something hits you the count is only a guess, and says so", function()
    local ns, bar = running(25)
    Mock.setCombat(true)
    Mock.advance(1)
    ns.Bars:Update()
    equal(bar.time:GetText(), "25% ~  4.0")

    Mock.fireUnit("UNIT_COMBAT", "player", "player", "WOUND", "", 40, 1)
    equal(ns.Plains.state.hits, 1)
    ns.Bars:Update()
    check(bar.time:GetText():find("?", 1, true), "a hit takes some of the buff, and nobody knows how much")
    check(not bar.time:GetText():find("~", 1, true))
end)

scenario("Plainsrunning: when the fight ends the truth is read back and kept beside our guess", function()
    local ns, bar = running(25)
    Mock.setCombat(true)
    Mock.advance(5)
    ns.Bars:Update()
    equal(ns.Plains.state.estimate, 26, "we counted one on")
    Mock.fireUnit("UNIT_COMBAT", "player", "player", "WOUND", "", 40, 1)

    Mock.stackingBuff(PLAINSRUNNING, "Plainsrunning", 18) -- what it really was all along
    Mock.setCombat(false)
    ns.Bars:Update()
    equal(ns.Plains.state.percent, 18, "out of the fight the client talks again")
    equal(ns.Plains.state.estimate, nil)
    local last = ns.Plains.combats[#ns.Plains.combats]
    equal(last.started, 25); equal(last.hits, 1); equal(last.estimated, 26); equal(last.real, 18)
    equal(last.out, 8, "eight percent unaccounted for, across one hit - that is the number to collect")
    check(bar.time:GetText():find("18%%", 1, false))
end)

scenario("Plainsrunning: gone, not a tauren, or the buff is called something else here", function()
    local ns, bar = running(12)
    Mock.stackingBuff(PLAINSRUNNING, nil)
    draw(ns)
    check(not ns.Plains:InUse(), "gone")
    check(not bar:IsShown(), "and the row faded out with it")

    ns = start({ race = "Orc" })
    check(not ns.Plains:Applies(), "no racial, no row")
    check(not ns.Bars.HasRow("PLAINS"))

    ns = start()
    SlashCmdList.AKFOREVERCOMBATTIMERS("plains Plainstriding")
    equal(ns.Plains:GetName(), "Plainstriding", "the name can be changed if a client calls it something else")
    Mock.setSpeed(7)
    draw(ns)
    Mock.stackingBuff(PLAINSRUNNING, "Plainstriding", 30)
    ns.Bars:Update()
    equal(ns.Bars.bars.PLAINS.time:GetText(), "30%")
    SlashCmdList.AKFOREVERCOMBATTIMERS("plains")
    check(#Mock.printed > 0)
end)

------------------------------------------------------------------------
-- DoT bars. The point of these: a DoT's duration is a constant we know, and your own casts are never
-- secret - so unlike the buff bar, a DoT can show real numbers in a fight without reading anything.
------------------------------------------------------------------------
local FLAME_SHOCK = 8050

local function shaman(setup)
    return start({ class = "SHAMAN", spellNames = { [FLAME_SHOCK] = "Flame Shock" } }, setup)
end

local function castFlameShock()
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", FLAME_SHOCK)
end

scenario("a DoT you cast starts a real countdown, from a duration we already know", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    castFlameShock()

    local dot = ns.Dots:Get(1, Mock.now)
    check(dot, "the first bar slot has something to show")
    equal(dot.name, "Flame Shock")
    equal(dot.total, 12, "Flame Shock runs twelve seconds")
    equal(dot.timesReadable, true, "our own arithmetic, not a secret bound")

    local fraction, remaining = ns.Dots:GetProgress(dot, Mock.now + 3)
    equal(string.format("%.2f", fraction), "0.75")
    equal(remaining, 9)
end)

scenario("... and it still works in a fight, where the auras are shut to us", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.setCombat(true) -- GetAuraDataByIndex raises in here, exactly as the player's own auras do
    castFlameShock()

    local dot = ns.Dots:Get(1, Mock.now)
    check(dot, "a fight is where a DoT timer earns its place")
    equal(dot.source, "cast")
    equal(#Mock.errors, 0, "the refused aura lookup is expected, not an error")
end)

scenario("the report keeps the last casts whose landing was in question: the words each was given, what their units resolved to, and how it ended", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    state.guids.nameplate2 = "Creature-0-0-0-0-111-Z"
    Mock.setCombat(true)
    -- a cast the client said nothing about within the second: the bar stays, and the record says why
    castFlameShock()
    Mock.advance(1.5)
    Mock.fire("UNIT_COMBAT", "target", "WOUND", "", 30, 1) -- a swing, long after
    Mock.advance(1) -- (and out of the next cast's look back)
    -- a cast that heard only another mob's word, then its own resist
    castFlameShock()
    Mock.fire("UNIT_COMBAT", "nameplate2", "RESIST", "", 0, 4)
    Mock.fire("UNIT_COMBAT", "target", "RESIST", "", 0, 4)
    local casts = ns.Dots:Report().landing.casts
    equal(#casts, 2)
    equal(casts[1].spell, "flame shock"); equal(casts[1].combat, true)
    equal(casts[1].outcome, "no word within the second")
    equal(#casts[1].words, 0)
    equal(casts[2].outcome, "not landed")
    equal(#casts[2].words, 2)
    equal(casts[2].words[1].unit, "nameplate2"); equal(casts[2].words[1].verdict, "another unit")
    equal(casts[2].words[1].action, "RESIST"); equal(casts[2].words[1].school, 4)
    equal(casts[2].words[2].verdict, "not landed"); equal(casts[2].words[2].unitKey, "guid")
    -- only the last twelve are kept
    for _ = 1, 14 do
        castFlameShock()
        Mock.fire("UNIT_COMBAT", "target", "WOUND", "", 40, 4)
    end
    casts = ns.Dots:Report().landing.casts
    equal(#casts, 12)
    equal(casts[12].outcome, "landed")
end)

scenario("a Flame Shock the mob resisted draws no bar: the target's own word (UNIT_COMBAT) within a second takes it down; damage of that school marks it landed", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.setCombat(true)
    castFlameShock()
    check(ns.Dots:Get(1, Mock.now), "the bar starts with the cast")
    Mock.fire("UNIT_COMBAT", "target", "RESIST", "", 0, 4) -- the target resisted a fire spell
    equal(ns.Dots:Get(1, Mock.now), nil, "resisted: no DoT, no bar")
    equal(ns.Dots.stats.notLanded, 1)
    -- a full resist reported as a wound of nothing
    castFlameShock()
    Mock.advance(0.3)
    Mock.fire("UNIT_COMBAT", "target", "WOUND", "RESIST", 0, 4)
    equal(ns.Dots:Get(1, Mock.now), nil, "a wound of nothing marked RESIST is a full resist")
    equal(ns.Dots.stats.notLanded, 2)
    -- immune: no bar either
    castFlameShock()
    Mock.fire("UNIT_COMBAT", "target", "IMMUNE", "", 0, 4)
    equal(ns.Dots:Get(1, Mock.now), nil, "immune: no bar")
    -- a partial resist still lands the DoT, and so does a fully absorbed one
    castFlameShock()
    Mock.fire("UNIT_COMBAT", "target", "WOUND", "RESIST", 57, 4)
    local dot = ns.Dots:Get(1, Mock.now)
    check(dot and dot.source == "cast, landed", "damage done, however little: landed - " .. tostring(dot and dot.source))
    equal(ns.Dots.stats.landed, 1)
    castFlameShock()
    Mock.fire("UNIT_COMBAT", "target", "WOUND", "ABSORB", 0, 4)
    check(ns.Dots:Get(1, Mock.now), "absorbed in full: the DoT is on all the same")
    -- a wound of nothing with no flag at all is how the client says "miss"
    castFlameShock()
    Mock.fire("UNIT_COMBAT", "target", "WOUND", "", 0, 4)
    equal(ns.Dots:Get(1, Mock.now), nil, "no damage, no flag: a miss, no bar")
    equal(ns.Dots.samples[#ns.Dots.samples].source, "cast - miss, not landed")
    equal(ns.Dots:Report().landing.notLanded, 4); equal(ns.Dots:Report().landing.landed, 1)
    -- a resist the client reports with no school at all is taken as ours
    castFlameShock()
    Mock.fire("UNIT_COMBAT", "target", "RESIST", "", 0, 0)
    equal(ns.Dots:Get(1, Mock.now), nil, "a resist with school 0: not landed")
    -- the client names the mob by whatever token points at it: a nameplate, the soft target - matched by its key
    state.guids.nameplate1 = state.guids.target
    state.guids.softenemy = state.guids.target
    castFlameShock()
    Mock.fire("UNIT_COMBAT", "nameplate1", "RESIST", "", 0, 4)
    equal(ns.Dots:Get(1, Mock.now), nil, "the resist under the mob's nameplate token: not landed")
    castFlameShock()
    Mock.fire("UNIT_COMBAT", "softenemy", "WOUND", "", 61, 4)
    equal(ns.Dots:Get(1, Mock.now).source, "cast, landed", "damage under the soft-target token: landed")
    state.guids.nameplate2 = "Creature-0-0-0-0-111-Z"
    castFlameShock()
    Mock.fire("UNIT_COMBAT", "nameplate2", "RESIST", "", 0, 4)
    check(ns.Dots:Get(1, Mock.now), "another mob's resist under its own plate: not ours")
    -- the word may come a hair before the cast's own success: the last half second is looked back on
    Mock.advance(1.2) -- (the last cast's window lapses first: unknown)
    Mock.fire("UNIT_COMBAT", "nameplate1", "RESIST", "", 0, 4)
    Mock.advance(0.2)
    castFlameShock()
    equal(ns.Dots:Get(1, Mock.now), nil, "resisted, told before the cast's success: no bar")
    local lastSample = ns.Dots.landingSamples[#ns.Dots.landingSamples]
    check(lastSample.verdict:find("before the cast", 1, true), "and said so: " .. tostring(lastSample.verdict))
    Mock.fire("UNIT_COMBAT", "nameplate1", "RESIST", "", 0, 4)
    Mock.advance(0.8)
    castFlameShock()
    check(ns.Dots:Get(1, Mock.now), "a word older than half a second is not about this cast")
    equal(ns.Diagnostics:Collect().dots.landing.notLanded, ns.Dots.stats.notLanded, "the figures reach the report")
    -- what the client sent is kept, each event with its verdict, for the report
    local samples = ns.Dots:Report().landing.samples
    check(#samples >= 6, "the events seen while a landing was in question are kept: " .. #samples)
    equal(samples[1].verdict, "not landed"); equal(samples[1].action, "RESIST"); equal(samples[1].school, 4); equal(samples[1].spell, "flame shock")
    local schoolZero = false
    for _, sample in ipairs(samples) do if sample.school == 0 and sample.verdict == "not landed" then schoolZero = true end end
    check(schoolZero, "the school-0 resist is among them, judged not landed")
    check(#Mock.errors == 0)
end)

scenario("a swing or another school at the same moment says nothing about the DoT; a word a second late is some other spell's; a word about another target is not about the cast; bleeds are left alone", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.setCombat(true)
    castFlameShock()
    Mock.fire("UNIT_COMBAT", "target", "DODGE", "", 0, 1)   -- your swing was dodged: physical, not the shock
    check(ns.Dots:Get(1, Mock.now), "a dodged swing is not a resisted shock")
    equal(ns.Dots.landingSamples[#ns.Dots.landingSamples].verdict, "another school")
    Mock.fire("UNIT_COMBAT", "target", "WOUND", "", 30, 32) -- a warlock's shadow damage: not ours
    equal(ns.Dots:Get(1, Mock.now).source, "cast", "another school confirms nothing")
    Mock.fire("UNIT_COMBAT", "player", "RESIST", "", 0, 4)  -- you resisted something: not the target's word
    check(ns.Dots:Get(1, Mock.now), "the player's own word is about the player")
    Mock.advance(1.5)
    Mock.fire("UNIT_COMBAT", "target", "RESIST", "", 0, 4)  -- too late to be about that cast
    check(ns.Dots:Get(1, Mock.now), "a resist a second and a half later is some other spell's")
    equal(ns.Dots.stats.landingUnknown, 1); equal(ns.Dots.stats.notLanded, 0)
    -- the target changed between the cast and the word: the word is the new target's
    Mock.advance(0.6) -- (a new instant: the late word above is nobody's now)
    castFlameShock()
    state.guids.target = "Creature-0-0-0-0-111-B"
    Mock.fire("PLAYER_TARGET_CHANGED")
    Mock.fire("UNIT_COMBAT", "target", "RESIST", "", 0, 4)
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.fire("PLAYER_TARGET_CHANGED")
    check(ns.Dots:Get(1, Mock.now), "the first mob's shock stays: the resist was the second mob's")
    equal(ns.Dots.stats.notLanded, 0)
    -- a bleed: a miss cannot be told from a swing's, so nothing is waited for
    local wns, wstate = start({ class = "WARRIOR", spellNames = { [772] = "Rend" } })
    wstate.guids.target = "Creature-0-0-0-0-111-C"
    Mock.setCombat(true)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-R", 772)
    check(wns.Dots:Get(1, Mock.now), "Rend's bar")
    equal(wns.Dots:Report().landing.pending, false, "no landing in question for a bleed")
    Mock.fire("UNIT_COMBAT", "target", "DODGE", "", 0, 1)
    check(wns.Dots:Get(1, Mock.now), "a dodge takes nothing down: it may have been the swing's")
end)

scenario("a readable aura corrects the clock AND teaches how long that spell really runs", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    -- a talented Flame Shock: longer than the table says, and the aura is the one that knows
    state.unitAuras.target = { { name = "Flame Shock", duration = 18,
        expirationTime = Mock.now + 18, icon = 135813 } }
    Mock.fire("PLAYER_TARGET_CHANGED")

    local dot = ns.Dots:Get(1, Mock.now)
    check(dot, "the aura put it on the bar")
    equal(dot.total, 18, "the aura's duration, not the table's")
    equal(dot.source, "aura")

    -- and the lesson sticks: a later cast, with no aura to read, uses what was learned
    state.unitAuras.target = nil
    state.guids.target = "Creature-0-0-0-0-111-B" -- a different mob, nothing known about it
    Mock.setCombat(true)
    castFlameShock()
    equal(ns.Dots:Get(1, Mock.now).total, 18, "taught once, used thereafter")
end)

scenario("DoTs are remembered per enemy: switch away and back and the clock is where you left it", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    castFlameShock()
    Mock.advance(4)

    -- a different mob: nothing of ours on it, so no bar
    state.guids.target = "Creature-0-0-0-0-111-B"
    equal(ns.Dots:Get(1, Mock.now), nil, "a fresh mob has no DoT of yours")

    -- back to the first: still burning, and four seconds shorter
    state.guids.target = "Creature-0-0-0-0-111-A"
    local dot = ns.Dots:Get(1, Mock.now)
    check(dot, "the first mob's timer was kept")
    local _, remaining = ns.Dots:GetProgress(dot, Mock.now)
    equal(string.format("%.1f", remaining), "8.0", "four of the twelve seconds are gone")
end)

scenario("the target dies: its DoTs leave the bar at once, even while the corpse stays targeted", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    castFlameShock()
    check(ns.Dots:Get(1, Mock.now), "burning")

    state.dead.target = true
    Mock.fire("UNIT_HEALTH", "target") -- the value is secret; the event still fires on death
    equal(ns.Dots:Get(1, Mock.now), nil, "gone with the mob")
    equal(ns.Dots:Report().dropped.dead, 1)
end)

scenario("an empty aura walk in a fight proves nothing: a live DoT stays when the client is hiding auras", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    castFlameShock()
    Mock.setCombat(true)
    state.aurasOpenInCombat = true   -- the walk is allowed ...
    state.unitAuras.target = {}      -- ... and finds nothing, because the client is hiding them
    Mock.fire("UNIT_AURA", "target")
    check(ns.Dots:Get(1, Mock.now), "still on the bar: ShouldAurasBeSecret says the walk cannot be believed")
    equal(ns.Dots:Report().dropped.gone, 0)
end)

scenario("out of a fight, a DoT the aura walk no longer finds is over - dispelled, or ended early", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    castFlameShock()
    check(ns.Dots:Get(1, Mock.now))

    state.unitAuras.target = {} -- dispelled: the walk is allowed, readable, and finds nothing
    Mock.fire("UNIT_AURA", "target")
    equal(ns.Dots:Get(1, Mock.now), nil, "gone from the bar as it is gone from the mob")
    equal(ns.Dots:Report().dropped.gone, 1)
end)

scenario("one mob dying does not touch another mob's remembered DoT", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    castFlameShock()
    state.guids.target = "Creature-0-0-0-0-111-B"
    castFlameShock()

    state.dead.target = true -- B dies
    Mock.fire("UNIT_HEALTH", "target")
    equal(ns.Dots:Get(1, Mock.now), nil, "B's is gone")
    state.dead.target = nil
    state.guids.target = "Creature-0-0-0-0-111-A"
    check(ns.Dots:Get(1, Mock.now), "A's is still burning")
end)

scenario("a DoT that has run its course leaves the bar", function()
    local ns, state = shaman()
    state.guids.target = "Creature-0-0-0-0-111-A"
    castFlameShock()
    check(ns.Dots:Get(1, Mock.now), "on the bar")
    Mock.advance(13)
    equal(ns.Dots:Get(1, Mock.now), nil, "and off it again")
end)

scenario("an enemy whose GUID the client keeps secret still gets its bars: a stand-in key for this target, let go when the target changes, grown into the GUID when it can be read again", function()
    local ns, state = shaman()
    state.units.target = { id = "boar", name = Mock.SECRET, hostile = true } -- not even the name to go by
    state.secretGUIDs = true -- in a fight the client gives no readable GUID (measured 2026-10-06, build 70235)
    castFlameShock()
    local dot = ns.Dots:Get(1, Mock.now)
    check(dot, "the bar is there all the same"); equal(dot.total, 12)
    equal(ns.Dots:Report().targetKey, "stand-in"); equal(ns.Dots:Report().standIns, 1)
    -- another target: a fresh stand-in, nothing shown for it until something is cast on it
    Mock.fire("PLAYER_TARGET_CHANGED")
    equal(ns.Dots:Get(1, Mock.now), nil, "a new target, nothing cast on it yet")
    castFlameShock()
    check(ns.Dots:Get(1, Mock.now), "cast on the new one: its bar")
    equal(ns.Dots:Report().standIns, 2)
    -- the fight ends and the GUID can be read: the stand-in grows into it, the bar stays
    state.secretGUIDs = false
    state.guids.target = "Creature-0-0-0-0-7-B"
    check(ns.Dots:Get(1, Mock.now), "the bar survives the key growing up")
    equal(ns.Dots:Report().targetKey, "guid")
    -- no target at all: nothing is filed, and the cast says so in the log
    state.units.target = nil
    state.guids.target = nil
    Mock.fire("PLAYER_TARGET_CHANGED")
    castFlameShock()
    equal(ns.Dots:Get(1, Mock.now), nil)
    check(ns.Dots:Report().skipped >= 1, "the skipped cast is counted")
    equal(#Mock.errors, 0)
end)

scenario("in a fight a target is known by its nameplate, or by its name: switch away and back and the bars are there; the pull's DoT follows into the fight; a plate that goes takes its bars", function()
    local ns, state = start({ class = "WARLOCK", spellNames = { [172] = "Corruption", [348] = "Immolate" } })
    local plateA, plateB = { GetName = function() return "NamePlate1" end }, { GetName = function() return "NamePlate2" end }
    local function target(name, plate, guid)
        state.units.target = { id = name, name = name, hostile = true }
        state.plates.target = plate
        state.guids.target = guid
        Mock.fire("PLAYER_TARGET_CHANGED")
    end
    -- the pull, out of combat: the GUID is readable and the plate is written down beside it
    target("Kobold Miner", plateA, "Creature-0-0-0-0-6-A")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-A1", 172)
    equal(ns.Dots:Report().targetKey, "guid")
    -- the fight: GUIDs are secrets; another mob, then back to the first
    Mock.setCombat(true)
    state.secretGUIDs = true
    target("Kobold Geomancer", plateB, "Creature-0-0-0-0-6-B")
    equal(ns.Dots:Report().targetKey, "plate")
    equal(ns.Dots:Get(1, Mock.now), nil, "nothing on the second mob")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-B1", 348)
    check(ns.Dots:Get(2, Mock.now), "its Immolate")
    target("Kobold Miner", plateA, "Creature-0-0-0-0-6-A")
    check(ns.Dots:Get(1, Mock.now), "back on the first: the Corruption of the pull, found through its plate")
    equal(ns.Dots:Get(2, Mock.now), nil, "and not the other one's Immolate")
    -- the second mob's plate goes (it died): its bars go with it
    state.plates.nameplate2 = plateB -- the token still resolves to the frame at the moment of the event, as in the client
    Mock.fire("NAME_PLATE_UNIT_REMOVED", "nameplate2")
    state.plates.nameplate2 = nil
    target("Kobold Geomancer", plateB, "Creature-0-0-0-0-6-B")
    equal(ns.Dots:Get(2, Mock.now), nil, "the plate went, so did its bars")
    -- no plates at all: the name must do, and two mobs of one name share their bars
    state.plates.target = nil
    target("Kobold Tunneler", nil, "Creature-0-0-0-0-6-C")
    equal(ns.Dots:Report().targetKey, "name")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-C1", 172)
    target("Kobold Tunneler", nil, "Creature-0-0-0-0-6-D")
    check(ns.Dots:Get(1, Mock.now), "the same name: the same bars")
    Mock.setCombat(false)
    state.secretGUIDs = false
    equal(#Mock.errors, 0)
end)

-- Target swaps. The user, 2026-11-21: "it doesn't do a great job of reading the dots on the current target
-- and switching the bars on warlock target swaps" - asked what he sees: the wrong mob's bars (two mobs of one
-- name sharing one set), with enemy nameplates always on. The client's nameplate lookup takes nameplate
-- tokens only (docs: UnitTokenNamePlate), so "the target's plate frame" is nothing there - which left the
-- name. Now every plate that comes up is numbered, and the target is matched to one of them.
local function swapWorld(options)
    local ns, state = start({ class = "WARLOCK", spellNames = { [172] = "Corruption", [348] = "Immolate" } })
    local world = { ns = ns, state = state }
    function world.plate(token, id, name, guid)
        state.units[token] = { id = id, name = name, hostile = true }
        state.guids[token] = guid
        Mock.fire("NAME_PLATE_UNIT_ADDED", token)
    end
    function world.plateGone(token)
        Mock.fire("NAME_PLATE_UNIT_REMOVED", token)
        state.units[token], state.guids[token] = nil, nil
    end
    function world.target(id, name, guid)
        state.units.target = { id = id, name = name, hostile = true }
        state.guids.target = guid or ("Creature-0-0-0-0-6-" .. id)
        Mock.fire("PLAYER_TARGET_CHANGED")
    end
    -- a hit lands on the target: the client says so under every token that points at the mob
    function world.hit(...)
        Mock.fire("UNIT_COMBAT", "target", "WOUND", "", 5, 32)
        for _, token in ipairs({ ... }) do
            Mock.fire("UNIT_COMBAT", token, "WOUND", "", 5, 32)
        end
        Mock.advance(0.1)
    end
    function world.cast(spellID, castGUID)
        Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", castGUID, spellID)
    end
    function world.last()
        local recent = ns.Dots:Report().targets.recent
        return recent[#recent]
    end
    return world
end

scenario("two mobs of one name in a fight have their own bars: the target is matched to its nameplate, and a swap shows that mob's DoTs and no other's", function()
    local w = swapWorld()
    local ns, state = w.ns, w.state
    Mock.setCombat(true)
    state.secretGUIDs = true
    w.plate("nameplate1", "A", "Kobold Miner")
    w.plate("nameplate2", "B", "Kobold Miner")
    w.target("A", "Kobold Miner")
    equal(ns.Dots:Report().targetKey, "plate")
    equal(w.last().route, "the client says which plate")
    w.cast(172, "Cast-A1")
    check(ns.Dots:Get(1, Mock.now), "Corruption on the first")
    -- the other Kobold Miner: not the first one's Corruption
    w.target("B", "Kobold Miner")
    equal(ns.Dots:Get(1, Mock.now), nil, "another mob of the same name: its own, empty, bars")
    w.cast(348, "Cast-B1")
    check(ns.Dots:Get(2, Mock.now), "its Immolate")
    -- and back: the first one's Corruption, not the second one's Immolate
    w.target("A", "Kobold Miner")
    check(ns.Dots:Get(1, Mock.now), "back on the first: its Corruption")
    equal(ns.Dots:Get(2, Mock.now), nil, "and not the other one's Immolate")
    equal(ns.Dots:Report().standIns, 0, "nothing was guessed at")
    equal(ns.Dots:Report().targets.comparison, "plain")
    equal(ns.Dots:Report().targets.plates, 2)
    -- the second mob's plate goes and another mob takes the token: a new mob, no bars of the old one
    equal(ns.Dots:Report().timers, 2, "a Corruption on one, an Immolate on the other")
    w.plateGone("nameplate2")
    equal(ns.Dots:Report().timers, 1, "the plate went (the mob died or left): its bars with it")
    equal(ns.Dots:Report().targets.plates, 1)
    w.plate("nameplate2", "C", "Kobold Miner")
    equal(ns.Dots:Report().targets.plates, 2)
    w.target("C", "Kobold Miner")
    equal(ns.Dots:Get(2, Mock.now), nil, "the token went to another mob: not the dead one's Immolate")
    -- a target with no plate of its own (behind you) is none of the plates: nothing shown, nothing borrowed
    w.target("D", "Kobold Miner")
    equal(ns.Dots:Report().targetKey, "stand-in")
    equal(w.last().route, "no plate is the target's")
    equal(ns.Dots:Get(1, Mock.now), nil)
    equal(#Mock.errors, 0)
end)

scenario("the DoT of the pull follows into the fight: the plate was up before it, and what it stood for was written down then", function()
    local w = swapWorld()
    local ns, state = w.ns, w.state
    w.plate("nameplate1", "A", "Kobold Miner", "Creature-0-0-0-0-6-A")
    w.plate("nameplate2", "B", "Kobold Miner", "Creature-0-0-0-0-6-B")
    w.target("A", "Kobold Miner")
    equal(ns.Dots:Report().targetKey, "guid")
    w.cast(172, "Cast-A1")
    Mock.setCombat(true)
    state.secretGUIDs = true
    w.target("B", "Kobold Miner")
    equal(ns.Dots:Get(1, Mock.now), nil)
    w.target("A", "Kobold Miner")
    check(ns.Dots:Get(1, Mock.now), "the Corruption of the pull, found through the plate")
    equal(ns.Dots:Report().targetKey, "guid", "the plate stands for the GUID it had before the fight")
end)

scenario("a client that will not say which plate is the target's: a mob alone of its name is known at once; among several of one name nothing is borrowed, and the first hit that lands on the target and one plate together says which it is", function()
    local w = swapWorld()
    local ns, state = w.ns, w.state
    Mock.setCombat(true)
    state.secretGUIDs = true
    state.identitySecret = true -- UnitIsUnit: "secret when unit comparison is restricted"
    w.plate("nameplate1", "A", "Kobold Miner")
    w.plate("nameplate2", "B", "Kobold Miner")
    w.plate("nameplate3", "G", "Kobold Geomancer")
    -- alone of its name: its plate, at once
    w.target("G", "Kobold Geomancer")
    equal(ns.Dots:Report().targetKey, "plate")
    equal(w.last().route, "the only plate of that name")
    equal(ns.Dots:Report().targets.comparison, "secret")
    -- one of two Kobold Miners: which is not known yet - what is cast shows, under "this target"
    w.target("A", "Kobold Miner")
    equal(ns.Dots:Report().targetKey, "stand-in")
    equal(w.last().route, "several plates of that name"); equal(w.last().same, 2)
    w.cast(172, "Cast-A1")
    check(ns.Dots:Get(1, Mock.now), "shown while this target is the target")
    -- a hit lands on the target, and on nameplate1 in the same instant: that is its plate, bars and all
    w.hit("nameplate1")
    check(ns.Dots:Get(1, Mock.now), "the Corruption stays")
    equal(ns.Dots:Report().targetKey, "plate")
    equal(w.last().route, "a hit on the target and on one plate together")
    -- the other Miner: nothing borrowed from the first
    w.target("B", "Kobold Miner")
    equal(ns.Dots:Get(1, Mock.now), nil, "not the first one's Corruption")
    w.cast(348, "Cast-B1")
    w.hit("nameplate2")
    check(ns.Dots:Get(2, Mock.now), "its Immolate")
    -- back on the first: empty until its next tick says who it is - then its Corruption is there again
    w.target("A", "Kobold Miner")
    equal(ns.Dots:Get(1, Mock.now), nil, "not known yet: nothing rather than the wrong mob's")
    equal(ns.Dots:Get(2, Mock.now), nil)
    w.hit("nameplate1")
    check(ns.Dots:Get(1, Mock.now), "the tick named it: its Corruption is back")
    equal(ns.Dots:Get(2, Mock.now), nil, "and not the other one's Immolate")
    -- two plates hit in the same instant as the target say nothing
    w.target("B", "Kobold Miner")
    w.hit("nameplate1", "nameplate2")
    equal(ns.Dots:Get(2, Mock.now), nil)
    equal(ns.Dots:Get(1, Mock.now), nil)
    equal(ns.Dots:Report().targetKey, "stand-in", "it could be either")
    -- a hit heard before a swap is not held against the new target
    Mock.fire("UNIT_COMBAT", "target", "WOUND", "", 5, 32)
    Mock.fire("UNIT_COMBAT", "nameplate2", "WOUND", "", 5, 32)
    w.target("A", "Kobold Miner")
    Mock.advance(0.1)
    equal(ns.Dots:Get(2, Mock.now), nil, "the hit was the last target's")
    equal(ns.Dots:Report().targetKey, "stand-in")
    -- the target is hit while another plate dodges in the same instant: only the plate that was hit counts
    Mock.fire("UNIT_COMBAT", "target", "WOUND", "", 5, 32)
    Mock.fire("UNIT_COMBAT", "nameplate2", "DODGE", "", 0, 1)
    Mock.fire("UNIT_COMBAT", "nameplate1", "WOUND", "", 5, 32)
    Mock.advance(0.1)
    check(ns.Dots:Get(1, Mock.now), "placed by the hit: the first Miner's Corruption")
    equal(ns.Dots:Get(2, Mock.now), nil)
    equal(#Mock.errors, 0)
end)

scenario("a DoT with a cast time lands on the target it was begun on: switching targets before it finishes files it under the old one", function()
    local ns, state = start({ class = "WARLOCK", spellNames = { [172] = "Corruption", [348] = "Immolate" } })
    state.units.target = { id = "kobold", name = "Kobold", hostile = true }
    state.guids.target = "Creature-0-0-0-0-6-A"
    Mock.fire("PLAYER_TARGET_CHANGED")
    Mock.setCombat(true) -- in a fight: the aura walk is refused, so only the casts say what is on whom
    Mock.fireUnit("UNIT_SPELLCAST_START", "player", "player", "Cast-A1", 172)
    -- the target changes while the cast runs
    state.guids.target = "Creature-0-0-0-0-6-B"
    Mock.fire("PLAYER_TARGET_CHANGED")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-A1", 172)
    Mock.fireUnit("UNIT_SPELLCAST_STOP", "player", "player", "Cast-A1", 172)
    equal(ns.Dots:Get(1, Mock.now), nil, "nothing on B: the Corruption went to A")
    state.guids.target = "Creature-0-0-0-0-6-A"
    Mock.fire("PLAYER_TARGET_CHANGED")
    local dot = ns.Dots:Get(1, Mock.now)
    check(dot, "back on A: its Corruption"); equal(dot.total, 12)
    -- an instant (no START) goes to the current target; a cast that fails leaves nothing behind
    state.guids.target = "Creature-0-0-0-0-6-B"
    Mock.fire("PLAYER_TARGET_CHANGED")
    Mock.fireUnit("UNIT_SPELLCAST_START", "player", "player", "Cast-B1", 348)
    Mock.fireUnit("UNIT_SPELLCAST_INTERRUPTED", "player", "player", "Cast-B1", 348)
    Mock.fireUnit("UNIT_SPELLCAST_STOP", "player", "player", "Cast-B1", 348)
    equal(ns.Dots:Get(2, Mock.now), nil, "an interrupted cast is no DoT")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-B2", 348) -- instant: no START before it
    check(ns.Dots:Get(2, Mock.now), "the instant goes to the current target")
    -- a cast begun and finished on the same target, the ordinary case
    Mock.fireUnit("UNIT_SPELLCAST_START", "player", "player", "Cast-B3", 172)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-B3", 172)
    Mock.fireUnit("UNIT_SPELLCAST_STOP", "player", "player", "Cast-B3", 172)
    check(ns.Dots:Get(1, Mock.now), "B has its Corruption")
    Mock.setCombat(false)
    equal(#Mock.errors, 0)
end)

scenario("a pull's DoT and the fight's DoT share one bucket: the key is taken with the target and kept while the GUID turns secret", function()
    local ns, state = start({ class = "WARLOCK", spellNames = { [172] = "Corruption", [348] = "Immolate" } })
    state.units.target = { id = "kobold", name = "Kobold", hostile = true }
    state.guids.target = "Creature-0-0-0-0-6-K"
    Mock.fire("PLAYER_TARGET_CHANGED")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-P", 172) -- the pull, out of combat
    Mock.setCombat(true)
    state.secretGUIDs = true -- in the fight the client keeps the GUID to itself
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-F", 348)
    check(ns.Dots:Get(1, Mock.now) and ns.Dots:Get(2, Mock.now), "both bars, one target")
    equal(ns.Dots:Report().targetKey, "guid", "the key taken at the pull holds")
    Mock.setCombat(false)
    state.secretGUIDs = false
    equal(#Mock.errors, 0)
end)

scenario("a tracked spell whose duration nobody knows gets no bar at all", function()
    local ns, state = start({ class = "SHAMAN", spellNames = { [999] = "Invented Curse" } })
    SlashCmdList.AKFOREVERCOMBATTIMERS("dot add Invented Curse")
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-2", 999)

    -- adding does not displace the class default, so the new one takes the second slot
    equal(ns.Dots:SlotLabel("DOT2"), "Invented Curse")
    equal(ns.Dots:Get(2, Mock.now), nil, "a confident wrong number is worse than no bar")
end)

scenario("only the spells you asked for, and only as many bars as there are", function()
    local ns = start({ class = "SHAMAN" })
    equal(ns.Dots:SlotLabel("DOT1"), "Flame Shock", "a shaman starts with the obvious one")
    equal(ns.Dots:SlotLabel("DOT2"), nil, "and the other slots take no row")

    SlashCmdList.AKFOREVERCOMBATTIMERS("dot add Frost Shock")
    equal(ns.Dots:SlotLabel("DOT2"), "Frost Shock")
    SlashCmdList.AKFOREVERCOMBATTIMERS("dot remove Flame Shock")
    equal(ns.Dots:SlotLabel("DOT1"), "Frost Shock", "the list closes up behind it")

    SlashCmdList.AKFOREVERCOMBATTIMERS("dot reset")
    equal(ns.Dots:SlotLabel("DOT1"), "Flame Shock", "back to the class default")
end)

-- Rip and Rupture: bought with combo points, so no table and no memory can say how long one runs.
local RUPTURE = 1943

local function rogue(options)
    options = options or {}
    options.class, options.spellNames = "ROGUE", { [RUPTURE] = "Rupture" }
    return start(options)
end

scenario("a rogue and a druid get their own DoT without asking", function()
    local ns = rogue()
    equal(ns.Dots:SlotLabel("DOT1"), "Rupture")

    local druid = start({ class = "DRUID" })
    equal(druid.Dots:SlotLabel("DOT1"), "Moonfire")
    equal(druid.Dots:SlotLabel("DOT2"), "Rip")
end)

scenario("a warlock's Bane of Agony - Forever's name for Curse of Agony - gets its bar; a saved list with the old name is read as the new", function()
    local BANE, CORRUPTION = 980, 172
    local ns, state = start({ class = "WARLOCK", spellNames = { [BANE] = "Bane of Agony", [CORRUPTION] = "Corruption" } })
    equal(ns.Dots:SlotLabel("DOT1"), "Corruption"); equal(ns.Dots:SlotLabel("DOT2"), "Immolate"); equal(ns.Dots:SlotLabel("DOT3"), "Bane of Agony")
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", BANE)
    local dot = ns.Dots:Get(3, Mock.now)
    check(dot, "the third slot has the Bane")
    equal(dot.name, "Bane of Agony"); equal(dot.total, 24, "it runs as long as the curse did")
    -- Corruption runs twelve seconds at rank 1, fifteen at rank 2 (measured on Forever) and eighteen from rank 3
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-C", CORRUPTION)
    local corruption = ns.Dots:Get(1, Mock.now)
    check(corruption, "Corruption has the first slot"); equal(corruption.total, 12, "rank 1: twelve seconds")
    state.spellNames[6222], state.spellNames[6223], state.spellNames[25311] = "Corruption", "Corruption", "Corruption"
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-C2", 6222)
    equal(ns.Dots:Get(1, Mock.now).total, 15, "rank 2: fifteen")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-C3", 6223)
    equal(ns.Dots:Get(1, Mock.now).total, 18, "rank 3: eighteen")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-C7", 25311)
    equal(ns.Dots:Get(1, Mock.now).total, 18, "rank 7: eighteen")
    -- a warrior: Rend grows from nine seconds at rank 1 to twenty-one from rank 5
    local warrior, wstate = start({ class = "WARRIOR", spellNames = { [772] = "Rend", [6546] = "Rend", [6548] = "Rend", [11572] = "Rend" } })
    warrior.cdb.dots = { "Rend" }
    wstate.guids.target = "Creature-0-0-0-0-222-B"
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-R1", 772)
    equal(warrior.Dots:Get(1, Mock.now).total, 9, "Rend rank 1: nine")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-R2", 6546)
    equal(warrior.Dots:Get(1, Mock.now).total, 12, "Rend rank 2: twelve")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-R4", 6548)
    equal(warrior.Dots:Get(1, Mock.now).total, 18, "Rend rank 4: eighteen")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-R5", 11572)
    equal(warrior.Dots:Get(1, Mock.now).total, 21, "Rend rank 5: twenty-one")
    ns, state = start({ class = "WARLOCK", spellNames = { [BANE] = "Bane of Agony", [CORRUPTION] = "Corruption" } })
    state.guids.target = "Creature-0-0-0-0-111-A"
    -- a list saved under the old name
    ns.cdb.dots = { "Corruption", "Curse of Agony" }
    equal(ns.Dots:GetTracked()[2], "Bane of Agony")
    equal(ns.Dots:SlotLabel("DOT2"), "Bane of Agony")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-2", BANE)
    check(ns.Dots:Get(2, Mock.now), "the renamed list tracks it")
    equal(#Mock.errors, 0)
end)

scenario("a warlock's Siphon Life has the fourth bar and runs thirty seconds at every rank", function()
    local RANKS = { 18265, 18879, 18880, 18881 }
    local names = { [172] = "Corruption" }
    for _, id in ipairs(RANKS) do names[id] = "Siphon Life" end
    local ns, state = start({ class = "WARLOCK", spellNames = names })
    equal(ns.Dots:SlotLabel("DOT4"), "Siphon Life", "the fourth slot, after Corruption, Immolate and Bane of Agony")
    equal(ns.Dots:SlotLabel("DOT3"), "Bane of Agony", "the other three stay where they were")
    state.guids.target = "Creature-0-0-0-0-111-A"
    equal(ns.Dots:Get(4, Mock.now), nil, "nothing before it is cast")
    for index, id in ipairs(RANKS) do
        Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-S" .. index, id)
        local dot = ns.Dots:Get(4, Mock.now)
        check(dot, "rank " .. index .. " has a bar")
        equal(dot.name, "Siphon Life"); equal(dot.total, 30, "rank " .. index .. ": thirty seconds")
    end
    equal(ns.Dots:Get(1, Mock.now), nil, "Corruption's bar is not Siphon Life's")
    -- a list somebody saved keeps what it says: nothing is added behind their back
    ns.cdb.dots = { "Corruption", "Immolate" }
    equal(ns.Dots:SlotLabel("DOT4"), nil)
    -- and a list that names it elsewhere gets the thirty seconds there
    ns.cdb.dots = { "Siphon Life", "Corruption" }
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-S9", RANKS[1])
    equal(ns.Dots:Get(1, Mock.now).total, 30, "a saved list with it in the first slot")
    equal(#Mock.errors, 0)
end)

scenario("Siphon Life is a talent: a warlock without it has no empty fourth row, one who learns or casts it gets the row", function()
    local SIPHON = 18265
    local names = { [SIPHON] = "Siphon Life", [18881] = "Siphon Life", [172] = "Corruption" }
    -- the client says: not learned
    local ns, state = start({ class = "WARLOCK", spellNames = names, knownSpells = {} })
    equal(ns.Dots:SlotLabel("DOT4"), nil, "no row for a talent the character does not have")
    equal(ns.Dots:SlotLabel("DOT3"), "Bane of Agony", "the others are not asked about")
    local asked = state.knownAsked
    ns.Dots:SlotLabel("DOT4"); ns.Dots:SlotLabel("DOT4")
    equal(state.knownAsked, asked, "the answer is kept: the layout asks many times a second")
    -- the talent is taken: the spellbook changes, and the next look finds a higher rank's id just as well
    state.knownSpells[18881] = true
    Mock.fire("SPELLS_CHANGED")
    equal(ns.Dots:SlotLabel("DOT4"), "Siphon Life", "learned: the row is there")
    -- and unlearned again
    state.knownSpells[18881] = nil
    Mock.fire("SPELLS_CHANGED")
    equal(ns.Dots:SlotLabel("DOT4"), nil)
    -- a list of your own is never second-guessed
    ns.cdb.dots = { "Corruption", "Siphon Life" }
    equal(ns.Dots:SlotLabel("DOT2"), "Siphon Life", "you added it: it has its row")
    ns.cdb.dots = nil

    -- the client answers a secret: the row stays, and the question is asked again later
    ns, state = start({ class = "WARLOCK", spellNames = names, knownSpells = {} })
    state.knownSecret = true
    Mock.fire("SPELLS_CHANGED")
    equal(ns.Dots:SlotLabel("DOT4"), "Siphon Life", "it will not say: the row stays")
    state.knownSecret = false
    equal(ns.Dots:SlotLabel("DOT4"), nil, "and once it says no, the row goes")
    -- a cast settles it, whatever the client says
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-S1", SIPHON)
    equal(ns.Dots:SlotLabel("DOT4"), "Siphon Life", "it was cast, so it is known")
    equal(ns.Dots:Get(4, Mock.now).total, 30)
    Mock.fire("SPELLS_CHANGED")
    equal(ns.Dots:SlotLabel("DOT4"), "Siphon Life", "a cast outlasts a client that keeps saying no")
    equal(#Mock.errors, 0)
end)

scenario("a priest's Devouring Plague has the second bar and runs twenty-four seconds at every rank", function()
    local RANKS = { 2944, 19276, 19277, 19278, 19279, 19280 }
    local names = { [589] = "Shadow Word: Pain" }
    for _, id in ipairs(RANKS) do names[id] = "Devouring Plague" end
    local ns, state = start({ class = "PRIEST", spellNames = names })
    equal(ns.Dots:SlotLabel("DOT1"), "Shadow Word: Pain", "the first bar stays Shadow Word: Pain's")
    equal(ns.Dots:SlotLabel("DOT2"), "Devouring Plague", "the second slot, without asking")
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.setCombat(true) -- it is only ever cast in a fight: no aura has to teach its length
    for index, id in ipairs(RANKS) do
        Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-D" .. index, id)
        local dot = ns.Dots:Get(2, Mock.now)
        check(dot, "rank " .. index .. " has a bar")
        equal(dot.name, "Devouring Plague"); equal(dot.total, 24, "rank " .. index .. ": twenty-four seconds")
    end
    equal(ns.Dots:Get(1, Mock.now), nil, "Shadow Word: Pain's bar is not Devouring Plague's")
    equal(#Mock.errors, 0)
end)

scenario("Devouring Plague is not every priest's: one who has not learned it carries no empty second row", function()
    local names = { [2944] = "Devouring Plague", [19280] = "Devouring Plague", [589] = "Shadow Word: Pain" }
    local ns, state = start({ class = "PRIEST", spellNames = names, knownSpells = {} })
    equal(ns.Dots:SlotLabel("DOT2"), nil, "not learned: no row")
    equal(ns.Dots:SlotLabel("DOT1"), "Shadow Word: Pain", "the other is not asked about")
    state.knownSpells[19280] = true
    Mock.fire("SPELLS_CHANGED")
    equal(ns.Dots:SlotLabel("DOT2"), "Devouring Plague", "learned, at whatever rank: the row is there")
    state.knownSpells[19280] = nil
    Mock.fire("SPELLS_CHANGED")
    equal(ns.Dots:SlotLabel("DOT2"), nil)
    -- a cast settles it, whatever the client says
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-D1", 2944)
    equal(ns.Dots:SlotLabel("DOT2"), "Devouring Plague", "it was cast, so it is known")
    equal(ns.Dots:Get(2, Mock.now).total, 24)
    equal(#Mock.errors, 0)
end)

scenario("a spell nobody listed takes the length you give it: '/fct dot add <spell> <seconds>'", function()
    local ns, state = start({ class = "SHAMAN", spellNames = { [999] = "Invented Curse", [8050] = "Flame Shock" } })
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.printed = {}
    SlashCmdList.AKFOREVERCOMBATTIMERS("dot add Invented Curse")
    local said = table.concat(Mock.printed, "\n")
    check(said:find("no duration known yet", 1, true), "without a length it says there is none")
    check(said:find("/fct dot add Invented Curse <seconds>", 1, true), "and how to give one")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", 999)
    equal(ns.Dots:Get(2, Mock.now), nil, "still no bar: nothing was given")

    Mock.printed = {}
    SlashCmdList.AKFOREVERCOMBATTIMERS("dot add Invented Curse 20")
    equal(ns.Dots:SlotLabel("DOT2"), "Invented Curse", "the number is not part of the name, and the spell is listed once")
    equal(ns.Dots:SlotLabel("DOT3"), nil)
    check(table.concat(Mock.printed, "\n"):find("20 seconds (the length you gave)", 1, true), "the list says whose number it is")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-2", 999)
    equal(ns.Dots:Get(2, Mock.now).total, 20, "a bar of the length given")

    -- your number beats the table's, for a spell that has one
    SlashCmdList.AKFOREVERCOMBATTIMERS("dot add Flame Shock 15.5")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-3", 8050)
    local slot = ns.Dots:SlotLabel("DOT1") == "Flame Shock" and 1 or 2
    equal(ns.Dots:Get(slot, Mock.now).total, 15.5)
    -- adding it again without a number keeps the number; removing the spell forgets it
    SlashCmdList.AKFOREVERCOMBATTIMERS("dot add Invented Curse")
    equal(ns.cdb.dotSeconds["invented curse"], 20)
    SlashCmdList.AKFOREVERCOMBATTIMERS("dot remove Invented Curse")
    equal(ns.cdb.dotSeconds["invented curse"], nil)
    -- a length that is no length is refused and changes nothing
    Mock.printed = {}
    SlashCmdList.AKFOREVERCOMBATTIMERS("dot add Invented Curse 0")
    check(table.concat(Mock.printed, "\n"):find("usage: /fct dot", 1, true), "usage")
    equal(ns.Dots:IsTracked("invented curse"), false)
    -- reset: the class's own list, and the table's numbers
    SlashCmdList.AKFOREVERCOMBATTIMERS("dot reset")
    equal(ns.cdb.dotSeconds, nil)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-4", 8050)
    equal(ns.Dots:Get(1, Mock.now).total, 12, "Flame Shock runs the table's twelve again")
    equal(#Mock.errors, 0)
end)

scenario("a finisher DoT is timed by the points that bought it - secret length and all", function()
    local ns, state = rogue({ comboPoints = 3 })
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.setCombat(true) -- the auras are shut in here; the points are still ours to spend
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-3", RUPTURE)

    local dot = ns.Dots:Get(1, Mock.now)
    check(dot, "a three-point Rupture has a bar")
    equal(dot.source, "combo points")
    equal(dot.timesReadable, false, "its length may be shown but never read")
    equal(dot.secretEnd, 0, "the bar runs up to nought from a lower bound nobody may look at")
    equal(#Mock.errors, 0)

    -- and the bar draws: full at the cast, empty when the points' worth of seconds is gone
    ns.Bars:Update()
    local bar = ns.Bars.bars.DOT1
    equal(string.format("%.2f", Mock.barFraction(bar.status)), "1.00", "full the moment it lands")
    Mock.advance(6)
    ns.Bars:Update()
    equal(string.format("%.2f", Mock.barFraction(bar.status)), "0.50", "half gone after six of its twelve")
end)

scenario("a finisher's length is never remembered: the next cast may be bought with fewer points", function()
    local ns, state = rogue({ comboPoints = 5 })
    state.guids.target = "Creature-0-0-0-0-111-A"
    state.unitAuras.target = { { name = "Rupture", duration = 16, expirationTime = Mock.now + 16 } }
    Mock.fire("PLAYER_TARGET_CHANGED")

    local dot = ns.Dots:Get(1, Mock.now)
    check(dot, "out of a fight the aura is readable, and it is exact")
    equal(dot.total, 16, "sixteen seconds, with numbers on the bar")
    equal(dot.timesReadable, true)
    equal(ns.Dots:Report().learned.rupture, nil,
        "and nothing was learned from it - a two-point Rupture next time would be a lie")
end)

scenario("every real Rupture length is written down, because the table was only ever believed", function()
    local ns, state = rogue({ comboPoints = 5 })
    state.guids.target = "Creature-0-0-0-0-111-A"

    -- three casts, three different numbers of points, three real auras to read
    for _, length in ipairs({ 16, 10, 16 }) do
        state.unitAuras.target = { { name = "Rupture", duration = length,
            expirationTime = Mock.now + length } }
        Mock.fire("PLAYER_TARGET_CHANGED")
        Mock.advance(0.1)
    end

    local seen = ns.Dots:Report().observed.rupture
    equal(seen["16"], 2, "seen twice")
    equal(seen["10"], 1)
    equal(ns.Dots:Report().learned.rupture, nil, "and still nothing was learned as a fixed length")
end)

scenario("a client with no curves to offer simply gives a finisher no bar", function()
    local ns, state = rogue({ comboPoints = 3, noCurves = true })
    state.guids.target = "Creature-0-0-0-0-111-A"
    Mock.setCombat(true)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-4", RUPTURE)

    equal(ns.Dots:Get(1, Mock.now), nil, "no bar rather than one of invented length")
    equal(#Mock.errors, 0)
end)

------------------------------------------------------------------------
-- Reactive windows. UNIT_COMBAT names the victim by plain token and the outcome by name (measured:
-- readable in combat), so four of the five triggers are exact; Overpower's "target dodged" has to be
-- shown to be YOUR swing when you are in a group.
------------------------------------------------------------------------
local OVERPOWER, RIPOSTE, MONGOOSE = 7384, 14251, 1495

scenario("you parry: the Riposte window opens for five seconds, and closes the moment you use it", function()
    local ns, state = start({ class = "ROGUE", spellNames = { [RIPOSTE] = "Riposte" } })
    equal(ns.Reactive:SlotLabel("REACT1"), "Riposte", "a rogue starts with it")
    Mock.hit("player", "PARRY")

    local window = ns.Reactive:Get(1, Mock.now)
    check(window, "open")
    equal(window.total, 5)
    equal(window.timesReadable, true, "a constant of ours, counted with our own clock")
    local _, remaining = ns.Reactive:GetProgress(window, Mock.now + 2)
    equal(remaining, 3)

    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", RIPOSTE)
    equal(ns.Reactive:Get(1, Mock.now), nil, "used: gone from the bar as it is gone from you")
    equal(ns.Reactive.stats.closedByUse, 1)
end)

scenario("you dodge: Mongoose Bite; a window nobody used runs out on its own", function()
    local ns = start({ class = "HUNTER", spellNames = { [MONGOOSE] = "Mongoose Bite" } })
    equal(ns.Reactive:SlotLabel("REACT1"), "Mongoose Bite"); equal(ns.Reactive:SlotLabel("REACT2"), "Counterattack")
    Mock.hit("player", "DODGE")
    check(ns.Reactive:Get(1, Mock.now), "open")
    equal(ns.Reactive:Get(2, Mock.now), nil, "a dodge is not a parry: Counterattack stays shut")
    Mock.advance(5.5)
    equal(ns.Reactive:Get(1, Mock.now), nil)
    equal(ns.Reactive.stats.expired, 1)
end)

scenario("Revenge opens on a block, a dodge or a parry - anything you turned aside", function()
    local ns = start({ class = "WARRIOR" })
    equal(ns.Reactive:SlotLabel("REACT2"), "Revenge")
    for _, action in ipairs({ "BLOCK", "DODGE", "PARRY" }) do
        Mock.hit("player", action)
        check(ns.Reactive:Get(2, Mock.now), "Revenge opens on " .. action)
        Mock.advance(6)
    end
    equal(ns.Reactive.stats.opened, 3)
end)

-- Field report 2026-12-10: "i don't have revenge trained and not in def stance and getting the proc for it".
-- A window is for an ability you can press: learned, and in the stance it asks for.
local REVENGE, BATTLE, DEFENSIVE = 6572, 2457, 71
local STANCES = { { id = BATTLE, name = "Battle Stance" }, { id = DEFENSIVE, name = "Defensive Stance" } }

scenario("Revenge not learned: a block opens nothing and the bar takes no row - until it is learned", function()
    local ns, state = start({ class = "WARRIOR", spellbook = { Overpower = OVERPOWER } })
    equal(ns.Reactive:SlotLabel("REACT1"), "Overpower")
    equal(ns.Reactive:SlotLabel("REACT2"), nil, "no row for an ability the character has yet to learn")
    ns.Bars:Update()
    equal(ns.Bars.HasRow("REACT2"), false)
    for _, action in ipairs({ "BLOCK", "DODGE", "PARRY" }) do
        Mock.hit("player", action)
        equal(ns.Reactive:Get(2, Mock.now), nil, "nothing opens on " .. action)
    end
    equal(ns.Reactive.stats.opened, 0)
    equal(ns.Reactive.gates.notLearned, 3)
    equal(ns.Reactive:Report().known.revenge, "not found by name")
    Mock.hit("target", "DODGE")
    check(ns.Reactive:Get(1, Mock.now), "Overpower, which is learned, opens as ever")

    state.spellbook.Revenge = REVENGE -- the trainer
    Mock.fire("SPELLS_CHANGED")
    equal(ns.Reactive:SlotLabel("REACT2"), "Revenge", "learned: the row comes in")
    Mock.hit("player", "BLOCK")
    check(ns.Reactive:Get(2, Mock.now), "and a block opens it")
end)

scenario("a spell the book lists but the character has not learned is not learned either", function()
    local ns = start({ class = "WARRIOR", notKnown = { [REVENGE] = true } })
    equal(ns.Reactive:SlotLabel("REACT2"), nil)
    Mock.hit("player", "BLOCK")
    equal(ns.Reactive:Get(2, Mock.now), nil)
    equal(ns.Reactive:Report().known.revenge, "found by name, known: false")
    equal(ns.Reactive:Report().known.overpower, "found by name, known: true")
end)

scenario("a list of your own keeps its row for an ability not learned - but still opens nothing for it", function()
    local ns = start({ class = "ROGUE", spellbook = { Riposte = RIPOSTE } })
    SlashCmdList.AKFOREVERCOMBATTIMERS("react add Revenge")
    equal(ns.Reactive:SlotLabel("REACT2"), "Revenge", "what you added has its row")
    Mock.hit("player", "DODGE")
    equal(ns.Reactive:Get(2, Mock.now), nil)
    equal(ns.Reactive.gates.notLearned, 1)
end)

scenario("using an ability the client called not learned proves you have it", function()
    local ns = start({ class = "WARRIOR", spellbook = { Overpower = OVERPOWER }, spellNames = { [REVENGE] = "Revenge" } })
    equal(ns.Reactive:SlotLabel("REACT2"), nil)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", REVENGE)
    equal(ns.Reactive:SlotLabel("REACT2"), "Revenge", "the cast is the proof")
    Mock.hit("player", "PARRY")
    check(ns.Reactive:Get(2, Mock.now), "and from here on a parry opens it")
end)

scenario("a client that will not say what you have learned holds nothing back", function()
    local ns, state = start({ class = "WARRIOR", notKnown = { [REVENGE] = true } }, function(state) state.knownSecret = true end)
    equal(ns.Reactive:SlotLabel("REACT2"), "Revenge")
    Mock.hit("player", "BLOCK")
    check(ns.Reactive:Get(2, Mock.now), "open, as before the question existed")
    equal(ns.Reactive:Report().known.revenge, "found by name, known: secret", "the secret is named, never looked at")
    ns = start({ class = "WARRIOR", noSpellInfo = true })
    Mock.hit("player", "BLOCK")
    check(ns.Reactive:Get(2, Mock.now), "a client without the call: open")
    equal(ns.Reactive:Report().known.revenge, "no such call")
end)

scenario("Revenge asks for Defensive Stance: a block in Battle Stance opens nothing, in Defensive Stance it does", function()
    local ns = start({ class = "WARRIOR", stances = STANCES, stance = 1 })
    equal(ns.Reactive:SlotLabel("REACT2"), "Revenge", "learned, so the row is there in any stance")
    for _, action in ipairs({ "BLOCK", "DODGE", "PARRY" }) do
        Mock.hit("player", action)
        equal(ns.Reactive:Get(2, Mock.now), nil, "Battle Stance: nothing on " .. action)
    end
    equal(ns.Reactive.gates.wrongStance, 3)

    Mock.stance(2)
    Mock.hit("player", "BLOCK")
    check(ns.Reactive:Get(2, Mock.now), "Defensive Stance: open")
    equal(ns.Reactive:Report().stance.name, "defensive stance")
    equal(ns.Reactive:Report().stance.said, "plain")
end)

-- The user, 2026-12-10, asked whether Overpower needs Battle Stance on Forever: "Yes, Battle only".
scenario("Overpower asks for Battle Stance: a target dodge in Defensive or Berserker Stance opens nothing", function()
    local BERSERKER = 2458
    local three = { STANCES[1], STANCES[2], { id = BERSERKER, name = "Berserker Stance" } }
    local ns = start({ class = "WARRIOR", stances = three, stance = 1 })
    Mock.hit("target", "DODGE")
    check(ns.Reactive:Get(1, Mock.now), "Battle Stance: open")
    Mock.stance(3)
    equal(ns.Reactive:Get(1, Mock.now), nil, "leaving Battle Stance shuts it")
    equal(ns.Reactive.gates.shutByStance, 1)
    for index = 2, 3 do
        Mock.stance(index)
        Mock.hit("target", "DODGE")
        equal(ns.Reactive:Get(1, Mock.now), nil, three[index].name .. ": nothing")
    end
    equal(ns.Reactive.gates.wrongStance, 2)
    equal(ns.Reactive.stats.notYours, 0, "held back by the stance, not judged somebody else's")
    Mock.stance(1)
    Mock.hit("target", "DODGE")
    check(ns.Reactive:Get(1, Mock.now), "back in Battle Stance: open again")
end)

scenario("each stance rule is its own: Revenge used in Battle Stance drops Revenge's rule, not Overpower's", function()
    local ns = start({ class = "WARRIOR", stances = STANCES, stance = 1, spellNames = { [REVENGE] = "Revenge" } })
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", REVENGE)
    equal(ns.Reactive.gates.stanceDisproved, 1)
    Mock.stance(2)
    Mock.hit("target", "DODGE")
    equal(ns.Reactive:Get(1, Mock.now), nil, "Overpower still asks for Battle Stance")
end)

scenario("no stance at all is not Defensive Stance", function()
    local ns = start({ class = "WARRIOR", stances = STANCES, stance = 0 })
    Mock.hit("player", "BLOCK")
    equal(ns.Reactive:Get(2, Mock.now), nil)
end)

scenario("leaving Defensive Stance shuts an open Revenge window, and coming back does not reopen it", function()
    local ns = start({ class = "WARRIOR", stances = STANCES, stance = 2 })
    Mock.hit("player", "BLOCK")
    check(ns.Reactive:Get(2, Mock.now), "open")
    Mock.stance(1)
    equal(ns.Reactive:Get(2, Mock.now), nil, "you cannot press it from Battle Stance")
    equal(ns.Reactive.gates.shutByStance, 1)
    Mock.stance(2)
    equal(ns.Reactive:Get(2, Mock.now), nil)
    equal(ns.Reactive.stats.expired, 0, "shut, not run out")
end)

scenario("a stance the client hides in a fight: the last one it named stands until the stance changes, then nothing is held back", function()
    local ns, state = start({ class = "WARRIOR", stances = STANCES, stance = 1 })
    state.stanceSecret = true
    Mock.hit("player", "BLOCK")
    equal(ns.Reactive:Get(2, Mock.now), nil, "Battle Stance was the last word, and no change since")
    equal(ns.Reactive.gates.wrongStance, 1)

    Mock.stance(2) -- a change the client will not describe
    Mock.hit("player", "BLOCK")
    check(ns.Reactive:Get(2, Mock.now), "the last word is out of date: open rather than wrongly shut")
    equal(ns.Reactive.gates.stanceUnread, 1)
    equal(ns.Reactive:Report().stance.said, "secret")
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("a client hiding the stance from the first moment holds nothing back", function()
    local ns = start({ class = "WARRIOR", stances = STANCES, stance = 1 }, function(state) state.stanceSecret = true end)
    Mock.hit("player", "BLOCK")
    check(ns.Reactive:Get(2, Mock.now), "never named: open")
end)

scenario("Revenge used outside Defensive Stance proves the stance rule wrong on this client: it is dropped", function()
    local ns = start({ class = "WARRIOR", stances = STANCES, stance = 1, spellNames = { [REVENGE] = "Revenge" } })
    Mock.hit("player", "BLOCK")
    equal(ns.Reactive:Get(2, Mock.now), nil, "held back by the rule")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", REVENGE)
    equal(ns.Reactive.gates.stanceDisproved, 1)
    Mock.hit("player", "BLOCK")
    check(ns.Reactive:Get(2, Mock.now), "the game let you: the rule goes")
    equal(ns.Reactive:Report().stance.ruleDropped[1], "revenge")

    -- used IN the stance, the rule stands
    ns = start({ class = "WARRIOR", stances = STANCES, stance = 2, spellNames = { [REVENGE] = "Revenge" } })
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", REVENGE)
    Mock.stance(1)
    Mock.hit("player", "BLOCK")
    equal(ns.Reactive:Get(2, Mock.now), nil)
    equal(ns.Reactive.gates.stanceDisproved, 0)
end)

-- Nightfall. The user, 2026-11-20: "FCT needs to show nightfall procs like it does for overpower". The proc
-- is a buff (Shadow Trance) and buffs are hidden in a fight - but what it does is not: Shadow Bolt's cast
-- time reads 0 while it is up (C_Spell.GetSpellInfo, documented without a secrecy flag).
local SHADOW_TRANCE, SHADOW_BOLT = 17941, 686
local function warlock(options)
    options = options or {}
    options.class = "WARLOCK"
    options.spellNames = { [SHADOW_BOLT] = "Shadow Bolt" }
    return start(options, function(s) s.castTimes = { ["Shadow Bolt"] = 2500 } end)
end

scenario("Nightfall: Shadow Bolt goes instant in a fight - a ten second window opens, and closes when the Shadow Bolt is cast", function()
    local ns, state = warlock()
    equal(ns.Reactive:SlotLabel("REACT1"), "Nightfall", "a warlock starts with it")
    Mock.setCombat(true)
    equal(ns.Reactive:Get(1, Mock.now), nil, "no proc: no bar")
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 10, "Shadow Bolt")
    local window = ns.Reactive:Get(1, Mock.now)
    check(window, "open")
    equal(window.name, "Nightfall"); equal(window.total, 10)
    equal(window.why, "Shadow Bolt went instant")
    equal(window.texture, 130000 + SHADOW_TRANCE, "the proc's own icon")
    equal(window.timesReadable, true); equal(window.drains, true)
    local _, remaining = ns.Reactive:GetProgress(window, Mock.now + 3)
    equal(remaining, 7)
    -- more aura events while it is up do not start it again
    Mock.advance(3)
    Mock.fireUnit("UNIT_AURA", "player", "player", Mock.SECRET)
    equal(ns.Reactive:Get(1, Mock.now).endTime, window.endTime, "the window keeps its end")
    equal(ns.Reactive.stats.opened, 1)
    -- the Shadow Bolt goes off: gone from the bar at once, and the buff follows
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", SHADOW_BOLT)
    equal(ns.Reactive:Get(1, Mock.now), nil, "used")
    equal(ns.Reactive.stats.closedByUse, 1)
    Mock.procGone(SHADOW_TRANCE, "Shadow Bolt", 2500)
    Mock.advance(1)
    equal(ns.Reactive:Get(1, Mock.now), nil, "and it stays gone")
    equal(ns.Reactive.stats.procGone, 0, "used is not fallen off")
    -- the next proc is a new window
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 10, "Shadow Bolt")
    check(ns.Reactive:Get(1, Mock.now), "a second proc")
    equal(ns.Reactive.stats.opened, 2)
    equal(ns.Reactive:Report().procs.nightfall.castTime, 0, "what the client last said, for /fct diag")
end)

scenario("Nightfall nobody used runs out; one that falls off early goes with it; a Shadow Bolt that did not take it brings the bar back", function()
    local ns = warlock()
    Mock.setCombat(true)
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 10, "Shadow Bolt")
    Mock.advance(10.5)
    equal(ns.Reactive:Get(1, Mock.now), nil)
    equal(ns.Reactive.stats.expired, 1)
    -- the buff is still said to be up after our ten seconds (a longer one on Forever?): nothing reopens
    -- by itself from the same proc ... until the client says it went and came again
    Mock.fireUnit("UNIT_AURA", "player", "player", Mock.SECRET)
    equal(ns.Reactive:Get(1, Mock.now), nil, "our clock ended it: the same proc does not start over")
    Mock.procGone(SHADOW_TRANCE, "Shadow Bolt", 2500)
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 10, "Shadow Bolt")
    check(ns.Reactive:Get(1, Mock.now), "open again")
    -- it falls off early (dispelled, or the client's length is shorter than ours): Shadow Bolt has a cast
    -- time again, and the bar goes
    Mock.advance(4)
    Mock.procGone(SHADOW_TRANCE, "Shadow Bolt", 2500)
    equal(ns.Reactive:Get(1, Mock.now), nil, "no instant Shadow Bolt: no bar")
    equal(ns.Reactive.stats.procGone, 1)
    equal(ns.Reactive.stats.closedByUse, 0)
    -- a Shadow Bolt already being cast when the proc landed goes off and the proc is still there: the bar
    -- steps aside for the cast and comes back with the end it had
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 10, "Shadow Bolt")
    local ends = ns.Reactive:Get(1, Mock.now).endTime
    Mock.advance(1)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-2", SHADOW_BOLT)
    equal(ns.Reactive:Get(1, Mock.now), nil, "taken for used")
    Mock.fireUnit("UNIT_AURA", "player", "player", Mock.SECRET)
    equal(ns.Reactive:Get(1, Mock.now), nil, "too soon to say it was not")
    Mock.advance(0.6)
    local back = ns.Reactive:Get(1, Mock.now)
    check(back, "still instant after the cast settled: the proc is still yours")
    equal(back.endTime, ends, "with the end it had")
    equal(ns.Reactive.stats.opened, 3, "not a new window")
    equal(ns.Reactive.stats.closedByUse, 0, "and not a use after all")
    -- and one that was used, with no word from the client afterwards, does not come back
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-3", SHADOW_BOLT)
    Mock.state.auras[SHADOW_TRANCE] = nil
    Mock.state.castTimes["Shadow Bolt"] = 2500
    Mock.advance(0.6)
    equal(ns.Reactive:Get(1, Mock.now), nil)
end)

scenario("Nightfall out of a fight: the buff itself is read - its real end, and its real length for the next fight", function()
    local ns = warlock()
    -- eight seconds here, were Forever to have changed it
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 8, "Shadow Bolt")
    local window = ns.Reactive:Get(1, Mock.now)
    check(window, "open")
    equal(window.why, "the buff, read"); equal(window.total, 8); equal(window.endTime, Mock.now + 8)
    equal(ns.cdb.procSeconds.nightfall, 8, "learned")
    -- read again half way: the same window
    Mock.advance(3)
    Mock.fireUnit("UNIT_AURA", "player", "player", { isFullUpdate = false })
    equal(ns.Reactive:Get(1, Mock.now).endTime, window.endTime); equal(ns.Reactive.stats.opened, 1)
    -- gone, out of a fight: the aura list says so
    Mock.procGone(SHADOW_TRANCE, "Shadow Bolt", 2500)
    equal(ns.Reactive:Get(1, Mock.now), nil)
    -- the next fight's window is the length that was read
    Mock.setCombat(true)
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 8, "Shadow Bolt")
    equal(ns.Reactive:Get(1, Mock.now).total, 8)
    equal(ns.Reactive:Get(1, Mock.now).why, "Shadow Bolt went instant")
    Mock.procGone(SHADOW_TRANCE, "Shadow Bolt", 2500)
    -- a proc only noticed two seconds in (the client said nothing until then) counts its eight from there
    -- - and when the fight ends with it up, the real end takes over
    Mock.state.castTimeSecret = true
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 8, "Shadow Bolt")
    Mock.advance(2)
    Mock.state.castTimeSecret = false
    Mock.fireUnit("UNIT_AURA", "player", "player", Mock.SECRET)
    equal(ns.Reactive:Get(1, Mock.now).endTime, Mock.now + 8, "counted from when it was seen")
    Mock.advance(2)
    Mock.setCombat(false)
    equal(ns.Reactive:Get(1, Mock.now).why, "the buff, read")
    equal(ns.Reactive:Get(1, Mock.now).endTime, Mock.now + 4, "the buff's own end")
    equal(ns.Reactive:Get(1, Mock.now).total, 8)
end)

scenario("Nightfall on a client that hides the cast time, or has no such call: no bar and no error; other classes ask nothing", function()
    local ns, state = warlock()
    Mock.setCombat(true)
    state.castTimeSecret = true
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 10, "Shadow Bolt")
    equal(ns.Reactive:Get(1, Mock.now), nil, "nothing readable: nothing claimed")
    equal(ns.Reactive:Report().procs.nightfall.castTime, "secret")
    ns = warlock({ noSpellInfo = true })
    Mock.setCombat(true)
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 10, "Shadow Bolt")
    equal(ns.Reactive:Get(1, Mock.now), nil)
    equal(ns.Reactive:Report().procs.nightfall.castTime, "no such call")
    -- a warrior's buffs come and go without a question about Shadow Bolt
    ns, state = start({ class = "WARRIOR" }, function(s) s.castTimes = { ["Shadow Bolt"] = 2500 } end)
    Mock.setCombat(true)
    Mock.fireUnit("UNIT_AURA", "player", "player", Mock.SECRET)
    equal(state.spellInfoAsked or 0, 0)
    -- ... unless it asks for the bar: any class may
    SlashCmdList.AKFOREVERCOMBATTIMERS("react add Nightfall")
    equal(ns.Reactive:SlotLabel("REACT3"), "Nightfall")
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 10, "Shadow Bolt")
    check(ns.Reactive:Get(3, Mock.now), "open")
end)

scenario("a reactive window is a press-it-now moment: its bar lands with a white burst from a quarter larger, and its glow breathes while the window is open - faster in the last three seconds; every reactive bar, and no other", function()
    -- the user, 2026-11-21, of the Nightfall bar: "i like how that is working but could be a bit more flashy" -
    -- asked how: a flash when it lands and a pulse while it is up, on every reactive bar
    local ns = warlock()
    Mock.setCombat(true)
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 10, "Shadow Bolt")
    ns.Bars:Update()
    local bar = ns.Bars.bars.REACT1
    local look = bar.proc
    check(look and look:IsShown(), "the look is on")
    near(look.glow:GetAlpha(), 0.9, 0.001, "the burst at its brightest")
    near(look:GetScale(), 1.25, 0.001, "landing from a quarter larger")
    equal(look.glow.__blend or "ADD", "ADD", "light added over the bar, nothing covered")
    run(ns, 0.15)
    check(look:GetScale() > 1.01 and look:GetScale() < 1.24, "settling: " .. look:GetScale())
    run(ns, 0.2)
    equal(look:GetScale(), 1, "landed")
    check(look.glow:GetAlpha() <= 0.35 + 1e-9, "the burst is over: only the breath is left")
    -- the breath: up to about a third of the burst and back down to nothing, a little under once a second
    local function breaths(seconds)
        local count, high, low, above, elapsed = 0, 0, 1, true, 0
        while elapsed < seconds - 1e-9 do
            run(ns, 0.05)
            elapsed = elapsed + 0.05
            local alpha = look.glow:GetAlpha()
            high, low = math.max(high, alpha), math.min(low, alpha)
            if alpha > 0.2 and not above then
                count = count + 1
            end
            above = alpha > 0.2
        end
        return count, high, low
    end
    local slow, high, low = breaths(3.6)
    near(high, 0.35, 0.02, "the breath's brightest"); near(low, 0, 0.02, "and its dimmest")
    equal(slow, 4, "four breaths in 3.6 seconds")
    -- the last three seconds hurry
    run(ns, 3.05)
    local fast = breaths(2.8)
    equal(fast, 8, "eight breaths in 2.8 seconds")
    -- used: the look goes with the window, though the bar lingers
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", SHADOW_BOLT)
    Mock.procGone(SHADOW_TRANCE, "Shadow Bolt", 2500)
    ns.Bars:Update()
    equal(look.glow:GetAlpha(), 0); equal(look:GetScale(), 1)
    check(not look:IsShown(), "off")
    -- the next one lands with its burst again
    Mock.proc(SHADOW_TRANCE, "Shadow Trance", 10, "Shadow Bolt")
    ns.Bars:Update()
    check(look:IsShown(), "on again")
    near(look.glow:GetAlpha(), 0.9, 0.001)
    near(look:GetScale(), 1.25, 0.001)
    -- a cast bar of your own has no such look
    Mock.cast("player", { name = "Shadow Bolt", seconds = 3 })
    ns.Bars:Update()
    equal(ns.Bars.bars.CAST.proc, nil)
    -- a rogue's Riposte lands the same way
    ns = start({ class = "ROGUE", spellNames = { [RIPOSTE] = "Riposte" } })
    Mock.hit("player", "PARRY")
    ns.Bars:Update()
    near(ns.Bars.bars.REACT1.proc.glow:GetAlpha(), 0.9, 0.001, "Riposte too")
end)

scenario("Overpower, alone in the world: any dodge by the target is yours", function()
    local ns = start({ class = "WARRIOR" })
    Mock.hit("target", "DODGE")
    local window = ns.Reactive:Get(1, Mock.now)
    check(window, "open")
    equal(window.why, "solo")
end)

scenario("Overpower, in a group: a target dodge is only yours if it lines up with a swing of yours", function()
    local ns, state = start({ class = "WARRIOR" }, function(s) s.attackSpeed.player = { 2.6, nil, nil } end)
    state.inGroup = true

    -- somebody else's swing was dodged: nothing of yours happened near it
    Mock.hit("target", "DODGE")
    equal(ns.Reactive:Get(1, Mock.now), nil, "not yours")
    equal(ns.Reactive.stats.notYours, 1)

    -- your swing lands (the next one starts), and the dodge arrives on its heels
    Mock.swing(2.6, 0)
    Mock.advance(0.05)
    Mock.hit("target", "DODGE")
    local window = ns.Reactive:Get(1, Mock.now)
    check(window, "yours")
    equal(window.why, "your swing")
end)

scenario("Overpower, in a group: a melee ability of yours going off counts too", function()
    local ns, state = start({ class = "WARRIOR", spellNames = { [7384] = "Overpower", [845] = "Cleave" } })
    state.inGroup = true
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-2", 845)
    Mock.advance(0.2)
    Mock.hit("target", "DODGE")
    local window = ns.Reactive:Get(1, Mock.now)
    check(window, "yours")
    equal(window.why, "your ability")

    -- and using Overpower closes it
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-3", 7384)
    equal(ns.Reactive:Get(1, Mock.now), nil)
end)

scenario("an Overpower window belongs to the mob that dodged: a new target has not", function()
    local ns = start({ class = "WARRIOR" })
    Mock.hit("target", "DODGE")
    check(ns.Reactive:Get(1, Mock.now))
    Mock.fire("PLAYER_TARGET_CHANGED")
    equal(ns.Reactive:Get(1, Mock.now), nil)
end)

scenario("a secret UNIT_COMBAT payload opens nothing and raises nothing", function()
    local ns = start({ class = "WARRIOR" })
    Mock.fire("UNIT_COMBAT", "target", { __secretObject = true, __value = "DODGE" }, nil, 0, 1)
    equal(ns.Reactive:Get(1, Mock.now), nil)
    equal(ns.Reactive.stats.secretEvents, 1)
    equal(#Mock.errors, 0)
end)

scenario("/fct react: list, add, refuse the unknown, remove, reset", function()
    local ns = start({ class = "ROGUE" })
    SlashCmdList.AKFOREVERCOMBATTIMERS("react add Backstab")
    equal(ns.Reactive:SlotLabel("REACT2"), nil, "it does not know how to open a window for that, so it says no")
    SlashCmdList.AKFOREVERCOMBATTIMERS("react add Overpower")
    equal(ns.Reactive:SlotLabel("REACT2"), "Overpower")
    SlashCmdList.AKFOREVERCOMBATTIMERS("react remove Riposte")
    equal(ns.Reactive:SlotLabel("REACT1"), "Overpower", "the list closes up")
    SlashCmdList.AKFOREVERCOMBATTIMERS("react reset")
    equal(ns.Reactive:SlotLabel("REACT1"), "Riposte")
end)

scenario("a class with no reactive ability takes no rows for them", function()
    local ns = start({ class = "SHAMAN" })
    equal(ns.Reactive:SlotLabel("REACT1"), nil)
    ns.Bars:Update()
    equal(ns.Bars.HasRow("REACT1"), false)
end)

scenario("diagnostics, slash commands and logout run; the report is SavedVariables-safe", function()
    local ns, state = start()
    boar(state)
    Mock.setCombat(true)
    Mock.swing(2.6, MH)
    Mock.hit("player")
    Mock.cast("target", { secret = true, seconds = 3 }) -- secrets must never reach the saved report
    Mock.cast("player", { name = "Healing Wave", seconds = 2 })
    Mock.buff(5171, "Slice and Dice", 21)               -- in combat: its aura data is secret
    ns.Bars:Update()
    for _, command in ipairs({ "", "debug", "debug", "enemy", "enemy", "unlock", "lock", "reset", "show", "blizzard", "casts", "watch focus", "watch", "diag" }) do
        SlashCmdList.AKFOREVERCOMBATTIMERS(command)
    end
    Mock.fire("PLAYER_LOGOUT")

    local function assertPlain(value, path)
        local kind = type(value)
        if kind == "table" then
            for k, v in pairs(value) do
                check(type(k) == "string" or type(k) == "number", path .. ": bad key type " .. type(k))
                assertPlain(v, path .. "." .. tostring(k))
            end
        else
            check(kind == "string" or kind == "number" or kind == "boolean", path .. ": " .. kind .. " cannot be saved")
        end
    end
    assertPlain(AKForeverCombatTimersDB, "AKForeverCombatTimersDB")
    local diag = AKForeverCombatTimersDB.diag
    equal(diag.api["C_SwingTimer.EnableRangeCheck"], "function")
    equal(next(diag.blockedActions), nil, "no blocked actions")
    equal(diag.enemy.unitCombatEvents, 1)
    equal(diag.player.swings.MH.count, 1)
    -- three now: an instant that lands DURING a cast is kept rather than dropped, because that is
    -- how you tell whether a shot goes off mid-cast
    equal(#diag.casts.samples, 3)
    local during
    for _, s in ipairs(diag.casts.samples) do
        if s.duringCast then during = s end
    end
    check(during, "the instant that fired during a cast is recorded")
    check(tostring(during.path):find("DURING", 1, true))
    equal(diag.casts.samples[1].secretName, true); equal(diag.casts.samples[1].path, "SetTimerDuration")
    equal(diag.casts.samples[2].secretTimes, false); equal(diag.casts.samples[2].path, "numbers")
    equal(diag.casts.proven.player, true)
end)

scenario("the buff experiment: what an addon gets to see of Slice and Dice, out of combat and in a fight", function()
    start({ class = "ROGUE" })
    Mock.buff(5171, "Slice and Dice", 12)                    -- out of combat
    Mock.unbuff(5171)
    Mock.setCombat(true)
    Mock.buff(5171, "Slice and Dice", 21)                    -- in a fight
    Mock.buff(2983, "Sprint", 15, { neverSecret = true })    -- a spell Blizzard flagged "never secret"
    Mock.buff(1752, "Sinister Strike", 0)                    -- not a buff we watch
    SlashCmdList.AKFOREVERCOMBATTIMERS("diag")
    local samples = AKForeverCombatTimersDB.diag.buffs.samples
    equal(#samples, 3)
    equal(samples[1].combat, false); equal(samples[1].lookup.returned, 1)
    equal(samples[1].lookup.aura.duration, 12, "readable out of combat")
    equal(samples[1].lookupInstance.setTimerDuration, "accepted")

    equal(samples[2].combat, true)
    equal(samples[2].lookup.returned, 0, "by spell id the client returns NOTHING while the aura is secret")
    local added = samples[2].added1
    equal(samples[2].addedCount, 1)
    equal(added.aura.spellId, "<secret>"); equal(added.aura.expirationTime, "<secret>")
    equal(added.instance.duration, "secret object", "but the event names the instance, and its duration object ...")
    equal(added.instance.setTimerDuration, "accepted", "... can drive a bar")
    equal(samples[2].secrecy.spellSecretNow[1], true)

    equal(samples[3].spell, "Sprint"); equal(samples[3].lookup.returned, 1, "a never-secret spell stays readable in combat")
end)

scenario("a blocked action is recorded by name (and the harness catches it)", function()
    expectForbidden = true
    local ns = start()
    equal(#Mock.forbiddenCalls, 0, "a normal session triggers none")
    ns:On("COMBAT_LOG_EVENT_UNFILTERED", function() end) -- what v0.1.0's probe did
    equal(#Mock.forbiddenCalls, 1)
    equal(ns.blockedActions[1].fn, "Frame:RegisterEvent()")
    equal(ns.blockedActions[1].event, "ADDON_ACTION_FORBIDDEN")
    Mock.fire("ADDON_ACTION_BLOCKED", "SomeOtherAddon", "Frame:Show()")
    equal(#ns.blockedActions, 1, "other addons' blocks are not ours")
end)

scenario("renamed from ForeverSwingTimers: /fct is the command, /fst still works", function()
    start()
    equal(SLASH_AKFOREVERCOMBATTIMERS2, "/fct"); equal(SLASH_AKFOREVERCOMBATTIMERS3, "/fst")
    SlashCmdList.AKFOREVERCOMBATTIMERS("")
    local listed = false
    for _, line in ipairs(Mock.printed) do
        listed = listed or line:find("/fct ", 1, true) ~= nil
    end
    check(listed, "the command list speaks of /fct")
end)

scenario("survives a client that dropped an event", function()
    local ns = start({ unknownEvents = { PLAYER_SWING_RANGE_UPDATE = true, COMBAT_LOG_EVENT_UNFILTERED = true } })
    check(ns.unknownEvents.PLAYER_SWING_RANGE_UPDATE)
    Mock.swing(2.6, MH)
    check((ns.Swings:GetProgress("MH", Mock.now)))
end)

-- The character's profile ------------------------------------------------------------------------------------
-- Since client build 1.60.1.70170 (Oct 1 2026) the surname sits where the realm used to be: UnitFullName("player")
-- answers "Purrdee", "Bubson" instead of "Purrdee Bubson", "ClassicBetaPvE". The profile key must not care.
scenario("one profile per character: the full name and the realm, the same on the old client and on build 70170", function()
    local function keyWith(setup)
        return start(nil, setup).characterKey
    end
    equal(keyWith(function(s) s.surname = "Bubson" end), "Purrdee Bubson - TestRealm", "the old client: the name slot full, the realm slot the realm")
    equal(keyWith(function(s) s.surname = "Bubson"; s.freshLogin = true end), "Purrdee Bubson - TestRealm", "a fresh login on the old client: no realm slot yet")
    local ns = start(nil, function(s) s.surname = "Bubson"; s.build70170 = true end)
    equal(ns.characterKey, "Purrdee Bubson - TestRealm", "build 70170: the surname in the realm slot")
    equal(ns.cdb, AKForeverCombatTimersDB.chars["Purrdee Bubson - TestRealm"], "the profile sits in the account-wide table")
    equal(keyWith(function(s) s.surname = "Bubson"; s.build70170 = true; s.normalizedRealm = false end), "Purrdee Bubson - TestRealm", "no GetNormalizedRealmName: GetRealmName() squeezed")
    equal(keyWith(), "Purrdee - TestRealm", "no surname: name and realm")
end)

scenario("a cold login: no name when the addon loads; the profile is bound at PLAYER_LOGIN, never saved as Unknown, and an early write lands in it", function()
    local ns, state = Mock.install({ login = false })
    state.surname, state.build70170, state.coldLogin = "Bubson", true, true
    Mock.fire("ADDON_LOADED", "AKForeverCombatTimers")
    equal(ns.characterKey, nil, "nothing to bind to yet")
    ns.cdb.early = { note = "written before the name was known" } -- what a module might do between the two events
    state.coldLogin = false
    Mock.fire("PLAYER_LOGIN")
    Mock.fire("PLAYER_ENTERING_WORLD", true, false)
    equal(ns.characterKey, "Purrdee Bubson - TestRealm")
    local profile = AKForeverCombatTimersDB.chars["Purrdee Bubson - TestRealm"]
    equal(ns.cdb, profile, "bound to the saved table")
    equal(profile.early.note, "written before the name was known", "the stand-in's writes are folded in")
    local keys = {}
    for key in pairs(AKForeverCombatTimersDB.chars) do
        keys[#keys + 1] = key
    end
    equal(#keys, 1, "one profile and no 'Unknown - TestRealm': " .. table.concat(keys, ", "))
end)

scenario("the game names no realm: the character keeps the profile it has, a profile begun under the first name alone is folded into it, and the surname is never taken for a realm", function()
    -- the long-standing profile, the stray the days without a realm began, and another character
    local db = { chars = {
        ["Purrdee Bubson - TestRealm"] = { options = { fromOld = "old" }, place = { x = 1 } },
        ["Purrdee - Bubson"] = { options = { fromOld = "stray", fromStray = "stray" }, place = { x = 2, y = 2 } },
        ["Stabby Bubson - TestRealm"] = { options = { other = true } },
    } }
    local function asBubson(s) s.surname = "Bubson"; s.build70170 = true end
    local ns = start({ db = db, noRealm = true }, asBubson)
    equal(ns.characterKey, "Purrdee Bubson - TestRealm")
    equal(ns.cdb, db.chars["Purrdee Bubson - TestRealm"])
    equal(ns.cdb.options.fromOld, "old", "the long-standing profile wins")
    equal(ns.cdb.options.fromStray, "stray", "what was set in the days without a realm fills its gaps")
    equal(ns.cdb.place.x, 1); equal(ns.cdb.place.y, 2)
    equal(db.chars["Purrdee - Bubson"], nil, "the stray is gone")
    equal(db.chars["Stabby Bubson - TestRealm"].options.other, true, "another character's profile is left alone")
    local logged
    for _, entry in ipairs(ns.sessionLog) do
        if entry.k == "profile" then
            logged = entry.d
        end
    end
    check(logged and logged.realm == false and logged.adopted[1] == "Purrdee - Bubson", "the report says there was no realm, and what was folded")

    -- a character begun in those days has only the stray: it becomes the profile, under first and last name
    db = { chars = { ["Purrdee - Bubson"] = { options = { fromStray = "stray" } } } }
    ns = start({ db = db, noRealm = true }, asBubson)
    equal(ns.characterKey, "Purrdee Bubson")
    equal(ns.cdb.options.fromStray, "stray"); equal(db.chars["Purrdee - Bubson"], nil)
    -- no realm again the next day: the same profile, nothing new beside it
    ns = start({ db = db, noRealm = true }, asBubson)
    equal(ns.characterKey, "Purrdee Bubson")
    equal(ns.cdb.options.fromStray, "stray")
    -- the realm is named again: the profile goes under the full key, and is still the only one
    ns = start({ db = db }, asBubson)
    equal(ns.characterKey, "Purrdee Bubson - TestRealm")
    equal(ns.cdb.options.fromStray, "stray"); equal(db.chars["Purrdee Bubson"], nil)
    local count = 0
    for _ in pairs(db.chars) do
        count = count + 1
    end
    equal(count, 1, "one name, one profile")
end)

scenario("profiles under older spellings are adopted once: this profile keeps its values, the others fill its gaps and go", function()
    local db = { chars = {
        ["Purrdee Bubson - TestRealm"] = { options = { fromOld = "old" }, place = { x = 1 } },
        ["Purrdee - Bubson"] = { options = { fromOld = "new", fromNew = "new" }, place = { x = 2, y = 2 } },
        ["Purrdee Bubson - Test Realm"] = { options = { fromOld = "spaced", fromNew = "spaced", fromSpaced = "spaced" }, place = { w = 4 } },
        ["Unknown - TestRealm"] = { options = { fromOld = "cold", fromNew = "cold", fromCold = "cold" }, place = { y = 3, z = 3 }, extra = { deep = true } },
    } }
    local function asBubson(s) s.surname = "Bubson"; s.build70170 = true end
    local ns = start({ db = db }, asBubson)
    equal(ns.characterKey, "Purrdee Bubson - TestRealm")
    local cdb = ns.cdb
    equal(cdb, db.chars["Purrdee Bubson - TestRealm"])
    equal(cdb.options.fromOld, "old", "the long-standing profile wins")
    equal(cdb.options.fromNew, "new", "the build-70170 profile fills gaps before the others")
    equal(cdb.options.fromSpaced, "spaced"); equal(cdb.options.fromCold, "cold")
    equal(cdb.place.x, 1); equal(cdb.place.y, 2); equal(cdb.place.w, 4); equal(cdb.place.z, 3, "filled down into nested tables")
    equal(cdb.extra.deep, true)
    equal(db.chars["Purrdee - Bubson"], nil, "the older spellings are gone")
    equal(db.chars["Purrdee Bubson - Test Realm"], nil); equal(db.chars["Unknown - TestRealm"], nil)
    local logged
    for _, entry in ipairs(ns.sessionLog) do
        if entry.k == "profile" then
            logged = entry.d
        end
    end
    check(logged and logged.key == "Purrdee Bubson - TestRealm", "the adoption is in the session log")
    equal(logged.adopted[1], "Purrdee - Bubson"); equal(logged.adopted[2], "Purrdee Bubson - Test Realm"); equal(logged.adopted[3], "Unknown - TestRealm")

    -- a character first seen on build 70170 keeps that profile, under the full key
    local alt = start({ db = { chars = { ["Stabby - Bubson"] = { options = { fromNew = "new" } } } } }, function(s)
        s.playerName = "Stabby"; asBubson(s)
    end)
    equal(alt.characterKey, "Stabby Bubson - TestRealm")
    equal(alt.cdb.options.fromNew, "new"); equal(AKForeverCombatTimersDB.chars["Stabby - Bubson"], nil)

    -- an alt logging in afterwards finds nothing to adopt and leaves the first character's profile alone
    local other = start({ db = db }, function(s) s.playerName = "Stabby"; asBubson(s) end)
    equal(other.characterKey, "Stabby Bubson - TestRealm")
    equal(next(other.cdb.options), nil, "an empty profile of its own")
    equal(db.chars["Purrdee Bubson - TestRealm"].options.fromOld, "old")
end)

local WELL_RESTED = 429959 -- Well-Rested, as the probe saw it

local function restedBar(ns)
    ns.Bars:Update(); Mock.advance(0.2); ns.Bars:Update()
    return ns.Bars.bars.RESTED
end

scenario("Well Rested (the sleeping bag): a count-up over each minute toward the next stack - '1/3  0:41' - full at 3/3, then it lets go", function()
    local ns = start()
    check(not ns.Rested:Applies(), "no buff: no row")
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1)
    local bar = restedBar(ns)
    check(bar and bar.active, "the buff came: the bar is up")
    equal(bar.label:GetText(), "Well Rested")
    equal(bar.time:GetText(), "1/3  0:00")
    Mock.advance(30); ns.Bars:Update()
    near(bar.fraction, 0.5, 0.02, "half a minute in")
    equal(bar.time:GetText(), "1/3  0:30")
    Mock.advance(29.8); ns.Bars:Update()
    equal(bar.time:GetText(), "1/3  1:00")
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 2)
    ns.Bars:Update()
    equal(bar.time:GetText(), "2/3  0:00", "the second stack: a fresh minute")
    near(bar.fraction, 0, 0.02)
    Mock.advance(60)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 3)
    ns.Bars:Update()
    equal(bar.time:GetText(), "3/3"); near(bar.fraction, 1, 0.01, "full: done")
    equal(ns.Rested:InUse(), true)
    Mock.advance(6)
    equal(ns.Rested:InUse(), false, "a moment later it lets go")
    Mock.advance(100)
    check(not ns.Rested:Applies(), "and the row goes")
end)

scenario("Well Rested: out of the bag before the next stack - no stack well past the minute - the count-up stops; the buff gone, the bar goes", function()
    local ns = start()
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1)
    restedBar(ns)
    Mock.advance(70)
    equal(ns.Rested:InUse(), true, "a little past the minute: the stack may still come")
    Mock.advance(10)
    equal(ns.Rested:InUse(), false, "75 seconds and nothing: you got up")
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 2)
    equal(ns.Rested:InUse(), true, "back in the bag: the next stack starts it again")
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", nil)
    equal(ns.Rested:InUse(), false, "the buff gone")
    equal(ns.Rested.state.stacks, nil)
end)

scenario("Well Rested without a stack count from the client: a refreshed buff is the next stack", function()
    local ns = start()
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 0)
    Mock.state.auras[WELL_RESTED].expirationTime = 5000
    Mock.fireUnit("UNIT_AURA", "player", "player", { isFullUpdate = true })
    local bar = restedBar(ns)
    equal(bar.time:GetText(), "1/3  0:00")
    Mock.advance(60)
    Mock.state.auras[WELL_RESTED].expirationTime = 5060
    Mock.fireUnit("UNIT_AURA", "player", "player", { isFullUpdate = true })
    ns.Bars:Update()
    equal(bar.time:GetText(), "2/3  0:00")
    equal(ns.Rested.state.counted, true)
    Mock.fireUnit("UNIT_AURA", "player", "player", { isFullUpdate = true })
    equal(ns.Rested.state.stacks, 2, "the same expiry again is no new stack")
end)

scenario("Well Rested probe: '/fct rested probe' lists what came and went - the bag's cast, an aura while inside, the stack - and keeps it in the saved data", function()
    local ns = start()
    Mock.stackingBuff(5000, "Something you wear", 1)
    ns.cdb.restedProbe = {}
    Mock.fire("PLAYER_ENTERING_WORLD") -- a fresh first look (a zone change): what you already wear is no news
    equal(#ns.cdb.restedProbe, 0, "nothing logged for the first look")
    Mock.advance(1)
    Mock.state.spellNames[211527] = "Unroll Bag"
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", 211527)
    Mock.advance(2)
    Mock.stackingBuff(5001, "Snug Inside", 0) -- the aura we hope for
    Mock.advance(60)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 2)
    Mock.stackingBuff(5001, "Snug Inside", nil)
    local log = ns.cdb.restedProbe
    local seen = {}
    for _, entry in ipairs(log) do seen[#seen + 1] = entry.what .. " " .. tostring(entry.name) end
    equal(table.concat(seen, " | "), "cast Unroll Bag | buff on Snug Inside | buff on Well-Rested | stacks Well-Rested | buff off Snug Inside")
    Mock.printed = {}
    SlashCmdList.AKFOREVERCOMBATTIMERS("rested probe")
    local text = table.concat(Mock.printed, "\n")
    check(text:find("Unroll Bag", 1, true) and text:find("id 211527", 1, true), "the cast is listed: " .. text)
    check(text:find("Snug Inside", 1, true), "the aura is listed")
    check(text:find("on you now:", 1, true), "and what is on you now")
    equal(ns.Rested:GetName(), "Well-Rested", "'probe' is no buff name")
    -- in a fight nothing is read and nothing breaks
    Mock.state.inCombat = true
    Mock.stackingBuff(5002, "Battle Shout", 1)
    equal(#ns.cdb.restedProbe, #log)
    equal(#Mock.errors, 0)
end)

local BAG = 429961 -- Unroll Bag

-- lie down as the probe saw it: the bag's cast, resting on 8 seconds later
local function lieDown(ns)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", BAG)
    Mock.advance(8)
    Mock.state.resting = true
    _G.IsResting = function() return Mock.state.resting == true end
    Mock.fire("PLAYER_UPDATE_RESTING")
end

scenario("Well-Rested before the first stack: the bag's cast, then resting ('You feel rested') - the bar counts up at 0/3 toward the first stack, a minute later", function()
    local ns = start()
    lieDown(ns)
    local bar = restedBar(ns)
    check(bar and bar.active, "lying down: the bar is up before any stack")
    equal(bar.time:GetText(), "0/3  0:00")
    Mock.advance(30)
    Mock.fireUnit("UNIT_AURA", "player", "player", { isFullUpdate = true }) -- some other aura: no buff yet is no reset
    ns.Bars:Update()
    equal(bar.time:GetText(), "0/3  0:30")
    near(bar.fraction, 0.5, 0.02)
    Mock.advance(29.8)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1)
    ns.Bars:Update()
    equal(bar.time:GetText(), "1/3  0:00", "the first stack: the next minute starts")
    equal(ns.Rested.state.gains, 1)
end)

local function rest(on)
    Mock.state.resting = on
    _G.IsResting = function() return Mock.state.resting == true end
    Mock.fire("PLAYER_UPDATE_RESTING")
end

scenario("Well-Rested: resting with no other sign (somebody's bag, or an inn) - 0/3 asking 'Sleeping bag?'; the check keeps it, the X drops it", function()
    local ns = start()
    Mock.advance(10) -- (well after the loading screen)
    rest(true)
    local bar = restedBar(ns)
    check(bar and bar.active, "the bar is up, counting")
    equal(bar.time:GetText(), "0/3  0:00")
    equal(bar.label:GetText(), "Sleeping bag?")
    check(bar.ask:IsShown(), "the check and the X")
    bar.ask.yes:GetScript("OnClick")(bar.ask.yes)
    check(not bar.ask:IsShown(), "yes: the question goes")
    equal(bar.label:GetText(), "Well Rested")
    check(bar.active, "and the bar stays")
    -- out of the inn (resting off) before a stack: the bar goes
    rest(false)
    check(not ns.Rested:Applies(), "up again: no bar")
    -- in again; this time the X
    Mock.advance(10)
    rest(true)
    ns.Bars:Update()
    check(bar.ask:IsShown(), "asking again")
    bar.ask.no:GetScript("OnClick")(bar.ask.no)
    check(not ns.Rested:Applies(), "no: the bar goes")
    equal(#Mock.errors, 0)
end)

scenario("Well-Rested: no answer keeps it counting; the first stack ends the question; a sure start (the chat line, your cast) never asks", function()
    local ns = start()
    Mock.advance(10)
    rest(true)
    local bar = restedBar(ns)
    Mock.advance(30); ns.Bars:Update()
    equal(bar.time:GetText(), "0/3  0:30", "nobody clicked: still counting")
    check(bar.ask:IsShown())
    Mock.advance(30)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1)
    ns.Bars:Update()
    check(not bar.ask:IsShown(), "the stack came: it was a bag")
    equal(bar.time:GetText(), "1/3  0:00")
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", nil)
    rest(false)
    Mock.fire("CHAT_MSG_SYSTEM", "You feel rested.")
    rest(true)
    ns.Bars:Update()
    check(bar.active and not bar.ask:IsShown(), "the chat line: sure, no question")
    rest(false)
    lieDown(ns)
    ns.Bars:Update()
    check(bar.active and not bar.ask:IsShown(), "your own cast: sure, no question")
end)

scenario("Well-Rested: resting from a loading screen (login, hearth, portal) or a flight into a city asks nothing", function()
    local ns = start()
    Mock.advance(10)
    Mock.fire("PLAYER_ENTERING_WORLD")
    Mock.advance(2)
    rest(true)
    check(not ns.Rested:Applies(), "just after a loading screen: the city, not a bag")
    rest(false)
    Mock.advance(10)
    _G.UnitOnTaxi = function() return true end
    rest(true)
    check(not ns.Rested:Applies(), "on a flight: the city")
    _G.UnitOnTaxi = nil
    -- a bag cast long ago is no sure start: it asks
    rest(false)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", BAG)
    Mock.advance(31)
    rest(true)
    check(ns.Rested:Unsure(), "31 s after the cast: asked, not taken for sure")
end)

scenario("Well-Rested: up again before the first stack - 0/3 lets go well past the minute; the buff read by id though the name is spelled differently", function()
    local ns = start()
    lieDown(ns)
    restedBar(ns)
    Mock.advance(70)
    equal(ns.Rested:InUse(), true, "a little past the minute")
    Mock.advance(10)
    equal(ns.Rested:InUse(), false, "75 seconds and no stack: you got up")
    Mock.stackingBuff(WELL_RESTED, "Some Other Spelling", 1)
    equal(ns.Rested.state.stacks, 1, "found by spell id 429959")
    equal(#Mock.errors, 0)
end)

-- a /reload: the addon's memory goes, the character's saved data stays
local function forget(ns)
    local state = ns.Rested.state
    state.stacks, state.at, state.expires, state.counted, state.bagAt = nil, nil, nil, false, nil
end

scenario("Well-Rested after a reload: the bag cast, a /reload a second later (the first try in the game), resting - still 0/3", function()
    local ns = start()
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-1", BAG)
    Mock.advance(1)
    forget(ns)
    Mock.fire("PLAYER_ENTERING_WORLD")
    check(not ns.Rested:Applies(), "not resting yet: nothing")
    Mock.advance(7)
    Mock.state.resting = true
    _G.IsResting = function() return Mock.state.resting == true end
    Mock.fire("PLAYER_UPDATE_RESTING")
    local bar = restedBar(ns)
    check(bar and bar.active, "the cast came through the reload")
    equal(bar.time:GetText(), "0/3  0:00")
end)

scenario("Well-Rested: a reload while lying in the bag - the 0/3 count-up goes on from when you lay down", function()
    local ns = start()
    lieDown(ns)
    Mock.advance(20)
    forget(ns)
    Mock.fire("PLAYER_ENTERING_WORLD")
    local bar = restedBar(ns)
    check(bar and bar.active, "picked up again")
    equal(bar.time:GetText(), "0/3  0:20")
    Mock.advance(40)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1)
    ns.Bars:Update()
    equal(bar.time:GetText(), "1/3  0:00")
end)

scenario("Well-Rested: a reload in an inn long after a bag cast picks nothing up", function()
    local ns = start()
    lieDown(ns)
    Mock.advance(200)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", nil)
    forget(ns)
    Mock.fire("PLAYER_ENTERING_WORLD")
    check(not ns.Rested:Applies(), "the bag was minutes ago: no bar")
end)

scenario("Well-Rested in somebody else's bag: no cast of yours, just the chat line 'You feel rested.' - 0/3, and the probe says which event carried it", function()
    local ns = start()
    ns.cdb.restedProbe = {}
    Mock.fire("CHAT_MSG_SYSTEM", "Welcome to the realm!")
    Mock.fire("CHAT_MSG_SAY", "you feel rested", "Somebody") -- (a player saying it: not listened to)
    check(not ns.Rested:Applies(), "other lines start nothing")
    Mock.fire("CHAT_MSG_SYSTEM", "You feel rested.")
    local bar = restedBar(ns)
    check(bar and bar.active, "the bag's line: the bar is up")
    equal(bar.time:GetText(), "0/3  0:00")
    local last = ns.cdb.restedProbe[#ns.cdb.restedProbe]
    equal(last.what, "chat CHAT_MSG_SYSTEM")
    equal(last.name, "You feel rested.")
    Mock.advance(60)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1)
    ns.Bars:Update()
    equal(bar.time:GetText(), "1/3  0:00")
end)

scenario("Well-Rested: the line as a UI message (type, text) starts it too; a reload while lying there picks it up", function()
    local ns = start()
    Mock.fire("UI_INFO_MESSAGE", 0, "You feel rested.")
    check(ns.Rested:Applies(), "heard as a UI message")
    Mock.state.resting = true
    _G.IsResting = function() return Mock.state.resting == true end
    Mock.advance(15)
    forget(ns)
    Mock.fire("PLAYER_ENTERING_WORLD")
    local bar = restedBar(ns)
    equal(bar.time:GetText(), "0/3  0:15", "back after the reload where it was")
end)

scenario("Well-Rested: lying down already at 3/3 counts the minute up to the refresh - '3/3  0:41' - then full a moment and done; at 1/3 the minute toward 2/3 starts over", function()
    local ns = start()
    Mock.state.resting = true
    _G.IsResting = function() return Mock.state.resting == true end
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 3, 6000)
    Mock.advance(200)
    check(not ns.Rested:InUse(), "3/3 from long ago: no bar")
    Mock.fire("CHAT_MSG_SYSTEM", "You feel rested.")
    local bar = restedBar(ns)
    check(bar and bar.active, "lying down at 3/3: the bar counts")
    equal(bar.time:GetText(), "3/3  0:00")
    Mock.advance(41); ns.Bars:Update()
    equal(bar.time:GetText(), "3/3  0:41", "toward the refresh at the minute")
    near(bar.fraction, 41 / 60, 0.02)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 3, 6000) -- an aura update, the expiry where it was: no refresh
    ns.Bars:Update()
    equal(bar.time:GetText(), "3/3  0:41", "still counting")
    -- the refresh: the stacks stay 3, the expiry moves later
    Mock.advance(19)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 3, 6060)
    ns.Bars:Update()
    equal(bar.time:GetText(), "3/3"); near(bar.fraction, 1, 0.01, "refreshed: full")
    equal(ns.Rested.state.refreshes, 1)
    Mock.advance(6)
    equal(ns.Rested:InUse(), false, "and lets go a moment later - nothing tracked past that first refresh")
    -- lying down at 3/3, then up before the minute: the count-up goes
    Mock.advance(200)
    Mock.fire("CHAT_MSG_SYSTEM", "You feel rested.")
    Mock.advance(20)
    check(ns.Rested:InUse(), "counting")
    Mock.state.resting = false
    Mock.fire("PLAYER_UPDATE_RESTING")
    equal(ns.Rested:InUse(), false, "got up: gone")
    check(not ns.Rested:Applies(), "and no row")
    -- no refresh by the minute and a little more: gone too
    Mock.state.resting = true
    Mock.advance(200)
    Mock.fire("CHAT_MSG_SYSTEM", "You feel rested.")
    Mock.advance(80)
    equal(ns.Rested:InUse(), false, "no refresh came: gone")
    -- a reload while lying down at 3/3 picks the count-up up again
    Mock.advance(200)
    Mock.fire("CHAT_MSG_SYSTEM", "You feel rested.")
    Mock.advance(30)
    ns.Rested.state.stacks, ns.Rested.state.at, ns.Rested.state.refreshing = nil, nil, false -- the reload forgets
    Mock.fire("PLAYER_ENTERING_WORLD")
    ns.Bars:Update()
    equal(bar.time:GetText(), "3/3  0:30", "after the reload: on from when you lay down")
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1)
    Mock.advance(200)
    Mock.fire("CHAT_MSG_SYSTEM", "You feel rested.")
    ns.Bars:Update()
    equal(bar.time:GetText(), "1/3  0:00", "a stack left from before: the next minute starts as you lie down")
end)

scenario("Well-Rested at level 60 (the bag's bonus is experience): nothing shows and nothing is kept - not for the bag's cast and resting, the chat line, resting alone ('Sleeping bag?'), the buff itself or a reload; '/fct rested' says it is off", function()
    local ns = start({ level = 60 })
    ns.cdb.restedProbe = {}
    Mock.advance(10)
    lieDown(ns) -- your own bag
    local bar = restedBar(ns)
    check(not ns.Rested:Applies() and not ns.Rested:InUse(), "the bag's cast and resting: no row")
    check(not (bar and bar.active), "no bar")
    equal(ns.cdb.restedBagAt, nil, "the cast is not kept")
    equal(ns.cdb.restedLayAt, nil, "nor a moment you lay down")
    rest(false)
    Mock.advance(40)
    rest(true) -- resting with no other sign: an inn, a city
    ns.Bars:Update()
    equal(ns.Rested.state.stacks, nil, "resting alone: nothing started")
    check(not ns.Rested:Unsure(), "no 'Sleeping bag?'")
    check(not (bar and bar.ask and bar.ask:IsShown()), "no check and X")
    equal(ns.Rested.state.started, nil)
    Mock.fire("CHAT_MSG_SYSTEM", "You feel rested.") -- somebody's bag
    equal(ns.Rested.state.stacks, nil, "the chat line: nothing started")
    equal(ns.cdb.restedLayAt, nil)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1)
    ns.Bars:Update()
    equal(ns.Rested.state.stacks, nil, "the buff itself: not read")
    check(not ns.Rested:Applies() and not ns.Rested:InUse(), "and no row for it")
    equal((ns.Rested:GetProgress(Mock.now)), false)
    -- a reload, lying there with a moment saved from before the last level
    ns.cdb.restedLayAt = Mock.now - 5
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", nil)
    Mock.fire("PLAYER_ENTERING_WORLD")
    equal(ns.Rested.state.stacks, nil, "a reload picks nothing up")
    equal(#ns.cdb.restedProbe, 0, "and the probe keeps no log")
    Mock.printed = {}
    SlashCmdList.AKFOREVERCOMBATTIMERS("rested")
    local said = table.concat(Mock.printed, "\n")
    check(string.find(said, "level 60", 1, true), "the command says why: " .. said)
    equal(ns.Rested:Describe().retired, true, "and the report")
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("Well-Rested: at 59 it counts as ever; reaching 60 while lying in the bag takes the bar away at once - though the client still says 59 for that moment - and the next stack brings nothing back", function()
    local ns = start({ level = 59 })
    lieDown(ns)
    local bar = restedBar(ns)
    check(bar and bar.active, "59: the bar counts")
    equal(bar.time:GetText(), "0/3  0:00")
    equal(ns.Rested:Describe().retired, false)
    Mock.advance(20)
    Mock.fire("PLAYER_LEVEL_UP", 60) -- (UnitLevel is a moment behind the event: still 59)
    ns.Bars:Update()
    check(not ns.Rested:Applies() and not ns.Rested:InUse(), "60: gone at once")
    equal(ns.cdb.restedLayAt, nil, "nothing left for a reload to pick up")
    equal(ns.cdb.restedBagAt, nil, "nor the bag's cast")
    Mock.advance(40)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1) -- the client still says 59: the event's word stands
    ns.Bars:Update()
    equal(ns.Rested.state.stacks, nil, "the stack that was on its way: not read")
    check(not ns.Rested:Applies() and not ns.Rested:InUse(), "and no bar")
    Mock.state.playerLevel = 60
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 2)
    check(not ns.Rested:Applies(), "nor once the client says 60 itself")
    -- a level the client does not give leaves the count-up on; the moment it says 60, the bar goes
    local unknown = start({ level = 60 })
    Mock.state.playerLevel = nil
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1)
    check(unknown.Rested:InUse(), "no level from the client: counting as ever")
    Mock.state.playerLevel = 60
    check(not unknown.Rested:Applies() and not unknown.Rested:InUse(), "60 after all: gone")
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", nil)
    -- a level that is not the last changes nothing
    local young = start({ level = 30 })
    lieDown(young)
    Mock.fire("PLAYER_LEVEL_UP", 31)
    check(young.Rested:InUse(), "31: still counting")
    equal(#Mock.errors, 0, Mock.errors[1])
end)

local FOOD, PLAIN_FOOD, WELL_FED_ID = 433, 434, 19705
local BUFF_FOOD_WORDS = "Restores 61 health over 18 sec. Must remain seated while eating. If you spend at least 10 seconds eating you will become well fed and gain 2 Stamina and Spirit for 15 min."

local function fedBar(ns)
    ns.Bars:Update(); Mock.advance(0.2); ns.Bars:Update()
    return ns.Bars.bars.FED
end

scenario("Well-Rested: a step is getting up (the user, 2026-11-18: \"if the user actively moving/running we know they aren't getting the well rested buff so its the easiest tell\") - at 0/3 the bar goes at once; at 1/3 the count-up stops, and the next stack or lying down again starts it; lying down at 3/3 for the refresh is dropped", function()
    local ns = start()
    lieDown(ns)
    local bar = restedBar(ns)
    check(bar and bar.active, "lying down: counting")
    Mock.advance(20)
    Mock.setSpeed(7)
    check(not ns.Rested:Applies(), "a step at 0/3: up, no bar")
    equal(ns.cdb.restedLayAt, nil, "and a reload picks nothing up")
    Mock.setSpeed(0)
    Mock.advance(5)
    check(not ns.Rested:Applies(), "standing still again is not lying down")
    -- with a stack: the buff stays, the count-up to the next stack stops
    lieDown(ns)
    Mock.advance(60)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 1)
    ns.Bars:Update()
    equal(bar.time:GetText(), "1/3  0:00")
    Mock.advance(20)
    check(ns.Rested:InUse(), "lying there at 1/3: counting")
    Mock.setSpeed(7)
    equal(ns.Rested:InUse(), false, "a step at 1/3: nothing more is coming")
    equal(ns.Rested.state.stacks, 1, "the buff is still yours")
    equal(ns.cdb.restedLayAt, nil)
    Mock.setSpeed(0)
    Mock.advance(5)
    equal(ns.Rested:InUse(), false, "standing still again is not lying down")
    -- back in the bag: the next stack counts again; so does lying down again
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 2)
    equal(ns.Rested:InUse(), true, "a new stack: you are in the bag")
    Mock.advance(10)
    Mock.setSpeed(7); Mock.setSpeed(0)
    equal(ns.Rested:InUse(), false)
    Mock.fire("CHAT_MSG_SYSTEM", "You feel rested.")
    ns.Bars:Update()
    equal(ns.Rested:InUse(), true, "lying down again")
    equal(bar.time:GetText(), "2/3  0:00", "the minute starts over")
    -- at 3/3, lying down for the refresh: a step drops it
    Mock.advance(60)
    Mock.stackingBuff(WELL_RESTED, "Well-Rested", 3, 6000)
    Mock.advance(200)
    Mock.fire("CHAT_MSG_SYSTEM", "You feel rested.")
    Mock.advance(10)
    check(ns.Rested:InUse() and ns.Rested.state.refreshing, "counting to the refresh")
    Mock.setSpeed(7)
    equal(ns.Rested:InUse(), false, "up before the refresh")
    check(not ns.Rested.state.refreshing)
    check(not ns.Rested:Applies(), "and no row")
    equal(ns.Rested:Describe().steps, 4, "every step that ended a count-up is counted for the report")
    -- a step with nothing counting is nothing
    Mock.setSpeed(0); Mock.setSpeed(7)
    equal(ns.Rested:Describe().steps, 4)
    equal(#Mock.errors, 0)
end)

scenario("Well-Rested: resting that comes on while you are moving - walking into an inn or a city - asks nothing; standing still it still asks, and walking on answers it", function()
    local ns = start()
    Mock.advance(10) -- (well after the loading screen)
    Mock.setSpeed(7)
    rest(true)
    check(not ns.Rested:Applies(), "walking in: no bar, no question")
    equal(ns.Rested.state.stacks, nil)
    rest(false)
    Mock.setSpeed(0)
    Mock.advance(10)
    rest(true)
    local bar = restedBar(ns)
    check(bar and bar.active, "standing still: the bar asks")
    equal(bar.label:GetText(), "Sleeping bag?")
    Mock.advance(5)
    Mock.setSpeed(7)
    check(not ns.Rested:Applies(), "a step answers the question: no")
    -- the feet are heard as well as read: the speed unreadable, the client's own event still says moving
    Mock.setSpeed(0)
    rest(false)
    Mock.advance(10)
    Mock.fire("PLAYER_STARTED_MOVING")
    rest(true)
    check(not ns.Rested:Applies(), "moving by the event alone")
    Mock.fire("PLAYER_STOPPED_MOVING")
    rest(false)
    Mock.advance(10)
    rest(true)
    check(ns.Rested:Applies(), "stopped again: it asks")
    -- and read as well as heard: already running when the addon loaded (no event came), the speed says so
    ns.Rested:Dismiss()
    rest(false)
    Mock.advance(10)
    Mock.state.speed = 7
    rest(true)
    check(not ns.Rested:Applies(), "moving by the speed alone")
    equal(#Mock.errors, 0)
end)

scenario("Well-Rested: a step in the two seconds after lying down is the lying down itself (whether settling onto the bag counts as a step is not measured in the game)", function()
    local ns = start()
    lieDown(ns)
    Mock.advance(1)
    Mock.setSpeed(7); Mock.setSpeed(0)
    local bar = restedBar(ns)
    check(bar and bar.active, "still lying there")
    Mock.advance(2)
    Mock.setSpeed(7)
    check(not ns.Rested:Applies(), "a step after that is getting up")
    -- the probe keeps the step, for the saved report
    local seen = false
    for _, entry in ipairs(ns.cdb.restedProbe or {}) do
        if entry.what == "step" then seen = true end
    end
    check(seen, "the step that ended the count-up is in the probe's log")
    equal(#Mock.errors, 0)
end)

scenario("Well Fed (buff food): eating counts up toward Well Fed - '0:07' of the 10 seconds the food names - then full 'Well Fed' a moment, and it lets go", function()
    local ns, state = start()
    state.spellDescriptions = { [FOOD] = BUFF_FOOD_WORDS }
    check(not ns.Food:Applies(), "not eating: no row")
    Mock.buff(FOOD, "Food", 18)
    local bar = fedBar(ns)
    check(bar and bar.active, "eating buff food: the bar is up")
    equal(bar.label:GetText(), "Well Fed")
    Mock.advance(6.8); ns.Bars:Update()
    equal(bar.time:GetText(), "0:07")
    near(bar.fraction, 0.7, 0.02, "7 of the 10 seconds")
    equal(ns.Food:Describe().secondsFrom, "the food's words")
    Mock.advance(3)
    Mock.buff(WELL_FED_ID, "Well Fed", 900)
    ns.Bars:Update()
    equal(bar.time:GetText(), "Well Fed"); near(bar.fraction, 1, 0.01, "landed: full")
    equal(ns.cdb.fedGaps[1], 10, "the gap measured: 10 s")
    Mock.advance(6)
    equal(ns.Food:InUse(), false, "a moment later it lets go")
    Mock.unbuff(FOOD)
    Mock.advance(40)
    check(not ns.Food:Applies(), "and the row goes")
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("Well Fed: food whose words name no seconds counts over the gap measured last time (else 10); plain food gets no bar; eating stopped early drops it", function()
    local ns, state = start()
    state.spellDescriptions = { [FOOD] = "Restores health. Become well fed and gain 4 Stamina.",
        [PLAIN_FOOD] = "Restores 243 health over 21 sec. Must remain seated while eating." }
    Mock.buff(FOOD, "Food", 18)
    equal(ns.Food:Describe().seconds, 10, "nothing measured yet: 10")
    equal(ns.Food:Describe().secondsFrom, "assumed")
    Mock.advance(12)
    Mock.buff(WELL_FED_ID, "Well Fed", 900)
    Mock.unbuff(FOOD); Mock.unbuff(WELL_FED_ID)
    Mock.advance(100)
    Mock.buff(FOOD, "Food", 18)
    local bar = fedBar(ns)
    equal(ns.Food:Describe().seconds, 12, "the measured gap")
    equal(ns.Food:Describe().secondsFrom, "measured")
    Mock.advance(5.8); ns.Bars:Update()
    near(bar.fraction, 0.5, 0.02, "6 of 12")
    -- up before Well Fed: gone
    Mock.unbuff(FOOD)
    equal(ns.Food:InUse(), false, "stopped eating: gone")
    check(not ns.Food:Applies(), "and no row")
    -- plain food: no bar
    Mock.buff(PLAIN_FOOD, "Food", 21)
    check(not ns.Food:Applies() and not ns.Food:InUse(), "plain food: nothing")
    Mock.unbuff(PLAIN_FOOD)
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("Well Fed: the food's words not loaded yet - asked for, the bar counts as a guess meanwhile, and the words settle it when they arrive; eating while already Well Fed counts until the buff is refreshed", function()
    local ns, state = start()
    state.spellDescriptions = { [FOOD] = "", [PLAIN_FOOD] = "" }
    state.spellRequests = 0
    Mock.buff(FOOD, "Food", 18)
    check(ns.Food:InUse(), "words not loaded: the bar counts anyway, as a guess")
    equal(ns.Food:Describe().last.guess, true)
    equal(state.spellRequests > 0, true, "asked the client for them")
    Mock.fire("SPELL_DATA_LOAD_RESULT", 999, true)
    equal(ns.Food:Describe().last.guess, true, "another spell's words came, the food's did not: still a guess")
    state.spellDescriptions[FOOD] = BUFF_FOOD_WORDS
    Mock.fire("SPELL_DATA_LOAD_RESULT", FOOD, true)
    check(ns.Food:InUse(), "the words came and name Well Fed: the bar stays")
    equal(ns.Food:Describe().last.guess, false, "no guess any more")
    equal(ns.Food:Describe().secondsFrom, "the food's words")
    Mock.unbuff(FOOD)
    Mock.advance(5)
    -- plain food, words late: the guess goes the moment the words say it is plain
    Mock.buff(PLAIN_FOOD, "Food", 21)
    check(ns.Food:InUse(), "plain food, words not loaded: a guess")
    state.spellDescriptions[PLAIN_FOOD] = "Restores 243 health over 21 sec. Must remain seated while eating."
    Mock.fire("SPELL_DATA_LOAD_RESULT", PLAIN_FOOD, true)
    check(not ns.Food:InUse() and not ns.Food:Applies(), "its words name no Well Fed: the bar goes")
    Mock.unbuff(PLAIN_FOOD)
    -- words that turn up with no event to say so: the bar's own look, a second on, finds them
    local QUIET = 438
    Mock.advance(5)
    Mock.buff(QUIET, "Food", 21)
    check(ns.Food:InUse(), "words not loaded: a guess")
    state.spellDescriptions[QUIET] = "Restores 243 health over 21 sec."
    Mock.advance(1.5); ns.Bars:Update()
    check(not ns.Food:InUse(), "the words are there now and name no Well Fed: the bar goes, no event needed")
    Mock.unbuff(QUIET)
    Mock.advance(5)

    -- already Well Fed, eating again: counts until the expiry moves later
    Mock.buff(WELL_FED_ID, "Well Fed", 300)
    Mock.advance(10)
    Mock.buff(FOOD, "Food", 18)
    local bar = fedBar(ns)
    check(bar.active, "a refresh: counting")
    Mock.advance(4)
    Mock.fireUnit("UNIT_AURA", "player", "player", { isFullUpdate = true }) -- an aura update, Well Fed where it was
    ns.Bars:Update()
    equal(bar.time:GetText(), "0:04", "still counting: no refresh yet")
    Mock.advance(6)
    Mock.buff(WELL_FED_ID, "Well Fed", 900)
    ns.Bars:Update()
    equal(bar.time:GetText(), "Well Fed", "refreshed: full")
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("Well Fed: food whose words the client never gives counts up as a guess and is remembered once Well Fed lands; no Well Fed by the mark and it is remembered as plain food", function()
    local ns, state = start()
    state.spellDescriptions = {} -- nothing readable, ever (the game, 2026-11-15: the bar came only at the end)
    Mock.buff(FOOD, "Food", 18)
    local bar = fedBar(ns)
    check(bar.active, "unreadable words: the count-up shows from the first bite")
    Mock.advance(4.8); ns.Bars:Update()
    equal(bar.time:GetText(), "0:05")
    near(bar.fraction, 0.5, 0.02, "5 of the assumed 10")
    Mock.advance(5)
    Mock.buff(WELL_FED_ID, "Well Fed", 900)
    ns.Bars:Update()
    equal(bar.time:GetText(), "Well Fed", "landed")
    equal(ns.db.fedFoods[FOOD], true, "remembered for every character: this food makes you well fed")
    Mock.unbuff(FOOD); Mock.unbuff(WELL_FED_ID)
    Mock.advance(100)
    Mock.buff(FOOD, "Food", 18)
    check(ns.Food:InUse(), "the next time: counting")
    equal(ns.Food:Describe().last.guess, false, "and no guess: it is known")
    Mock.unbuff(FOOD)
    -- plain food with unreadable words: one guess, then never again
    Mock.buff(PLAIN_FOOD, "Food", 21)
    bar = fedBar(ns)
    check(bar.active, "unknown food: a guess")
    Mock.advance(12.5); ns.Bars:Update()
    check(ns.Food:InUse() and ns.Food:Applies(), "a little past the mark: still waiting")
    Mock.advance(1); ns.Bars:Update()
    check(not ns.Food:InUse() and not ns.Food:Applies(), "no Well Fed three seconds past the mark: the bar goes")
    equal(ns.db.fedFoods[PLAIN_FOOD], false, "remembered: plain food")
    Mock.unbuff(PLAIN_FOOD)
    Mock.advance(30)
    Mock.buff(PLAIN_FOOD, "Food", 21)
    check(not ns.Food:InUse() and not ns.Food:Applies(), "the next time: no bar")
    Mock.unbuff(PLAIN_FOOD)
    -- a guess you got up from before the mark teaches nothing
    local OTHER = 435
    Mock.buff(OTHER, "Food", 21)
    Mock.advance(5)
    Mock.unbuff(OTHER)
    equal(ns.db.fedFoods[OTHER], nil, "up before the mark: nothing learned")
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("Well Fed: food whose words are silent but makes you well fed is remembered - it counts from the first bite the next time, and other silent food counts as a guess from then on", function()
    local ns, state = start()
    local SILENT, OTHER_SILENT = 436, 437
    state.spellDescriptions = { [SILENT] = "Restores 61 health over 18 sec.", [OTHER_SILENT] = "Restores 243 health over 21 sec." }
    Mock.buff(SILENT, "Food", 18)
    check(not ns.Food:InUse(), "words that name no Well Fed: no bar ...")
    Mock.advance(10)
    Mock.buff(WELL_FED_ID, "Well Fed", 900)
    local bar = fedBar(ns)
    equal(bar.time:GetText(), "Well Fed", "... but Well Fed lands: the full bar at the end")
    equal(ns.db.fedFoods[SILENT], true, "remembered")
    equal(ns.db.fedWordsSilent, true, "and so is that the words cannot be trusted to say so")
    Mock.unbuff(SILENT); Mock.unbuff(WELL_FED_ID)
    Mock.advance(100)
    Mock.buff(SILENT, "Food", 18)
    bar = fedBar(ns)
    check(bar.active, "the same food again: counting from the first bite")
    Mock.advance(3.8); ns.Bars:Update()
    equal(bar.time:GetText(), "0:04")
    Mock.unbuff(SILENT)
    Mock.buff(OTHER_SILENT, "Food", 21)
    check(ns.Food:InUse(), "another food with silent words: a guess now")
    equal(ns.Food:Describe().last.guess, true)
    Mock.unbuff(OTHER_SILENT)
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("Well Fed: the food's use spell names Well Fed when the eating buff's own words do not; '/fct food' says what the last meal was taken for", function()
    local ns, state = start()
    local USE, EATING = 440, 441
    state.spellDescriptions = { [USE] = "Restores 61 health over 18 sec. If you spend at least 12 seconds eating you will become Well-Fed.",
        [EATING] = "Restores 3 health every 1 sec." }
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-7", USE)
    Mock.advance(0.3)
    Mock.buff(EATING, "Food", 18)
    local bar = fedBar(ns)
    check(bar.active, "the use spell's words: counting")
    equal(ns.Food:Describe().seconds, 12, "over the seconds they name ('Well-Fed' with a hyphen reads too)")
    equal(ns.Food:Describe().last.guess, false)
    equal(ns.Food:Describe().last.id, EATING)
    Mock.printed = {}
    SlashCmdList.AKFOREVERCOMBATTIMERS("food")
    local said = table.concat(Mock.printed, "\n")
    check(string.find(said, "441", 1, true), "the command names the eating buff: " .. said)
    check(string.find(said, "its words name Well Fed", 1, true), "and why it was taken for buff food: " .. said)
    Mock.unbuff(EATING)
    -- a cast long before the meal is not the food's
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-7", USE)
    Mock.advance(20)
    state.spellDescriptions[EATING] = "Restores 3 health every 1 sec."
    Mock.buff(EATING, "Food", 18) -- (the mock's own cast event carries the eating buff's id)
    check(not ns.Food:InUse(), "an old cast is not asked: silent words, no bar")
    Mock.unbuff(EATING)
    equal(#Mock.errors, 0, Mock.errors[1])
end)

------------------------------------------------------------------------
-- Cooldown bars: Shank
------------------------------------------------------------------------
local SHANK, SHANK2, PREPARATION = 1329283, 1329549, 14185

local function shanker(options)
    options = options or {}
    options.class = "ROGUE"
    options.spellNames = { [SHANK] = "Shank", [SHANK2] = "Shank", [PREPARATION] = "Preparation", [1752] = "Sinister Strike" }
    if options.spellbook == nil then
        options.spellbook = { Shank = SHANK, Riposte = 14251 }
    end
    return start(options)
end

local function shank(id)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-K", id or SHANK)
end

scenario("a rogue's Shank has a cooldown bar: ten seconds from the cast, filling until it can be pressed again", function()
    local ns = shanker()
    equal(ns.Cooldowns:SlotLabel("CD1"), "Shank", "a rogue who has Shank gets the row without asking")
    equal(ns.Cooldowns:SlotLabel("CD2"), nil, "and no second one")
    equal(ns.Cooldowns:Get(1, Mock.now), nil, "nothing before it is used")
    Mock.setCombat(true) -- nothing in here reads anything a fight hides
    shank()
    local cooldown = ns.Cooldowns:Get(1, Mock.now)
    check(cooldown, "the cast starts it")
    equal(cooldown.name, "Shank"); equal(cooldown.total, 10)
    ns.Bars:Update()
    local bar = ns.Bars.bars.CD1
    equal(bar:IsShown(), true); equal(bar.slotted, true, "a row of its own")
    equal(string.format("%.2f", Mock.barFraction(bar.status)), "0.00", "empty the moment it is used")
    Mock.advance(4); ns.Bars:Update()
    equal(string.format("%.2f", Mock.barFraction(bar.status)), "0.40", "it FILLS: four of ten seconds gone")
    equal(bar.time:GetText(), "6.0", "and says how long is left")
    Mock.advance(6.01)
    equal(ns.Cooldowns:Get(1, Mock.now), nil, "over: ready again")
    -- the second rank is the same ability
    shank(SHANK2)
    equal(ns.Cooldowns:Get(1, Mock.now).total, 10)
    -- another ability starts nothing
    Mock.advance(11)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-S", 1752)
    equal(ns.Cooldowns:Get(1, Mock.now), nil)
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("Preparation finishes Shank's cooldown, and the quick Shank after it teaches nothing", function()
    local ns = shanker()
    shank()
    Mock.advance(3)
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-P", PREPARATION)
    equal(ns.Cooldowns:Get(1, Mock.now), nil, "ready at once")
    Mock.advance(2.5)
    shank()
    equal(ns.Cooldowns:Get(1, Mock.now).total, 10, "five and a half seconds between two Shanks, but Preparation came between")
    equal(ns.cdb.cooldownLearned, nil)
    equal(ns.Cooldowns.stats.finishedEarly, 1)
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("a Shank sooner than the bar said proves a shorter cooldown (Flash of Steel): the bar runs on it from then on", function()
    local ns = shanker()
    shank()
    Mock.advance(7.6)
    check(ns.Cooldowns:Get(1, Mock.now), "the bar still says 2.4 seconds")
    shank() -- yet the game let it through
    near(ns.Cooldowns:Get(1, Mock.now).total, 7.6, 0.001, "so the cooldown is no longer than that")
    near(ns.cdb.cooldownLearned.shank, 7.6, 0.001, "kept for this character")
    Mock.advance(7.52)
    shank()
    near(ns.Cooldowns:Get(1, Mock.now).total, 7.52, 0.001, "a quicker press yet tightens it")
    Mock.advance(9)
    shank()
    near(ns.Cooldowns:Get(1, Mock.now).total, 7.52, 0.001, "a slow press loosens nothing")
    -- two events for one press are no cooldown of a tenth of a second
    Mock.advance(0.1)
    shank()
    near(ns.cdb.cooldownLearned.shank, 7.52, 0.001)
    -- a new session starts from what was learned
    Mock.printed = {}
    SlashCmdList.AKFOREVERCOMBATTIMERS("cd")
    check(table.concat(Mock.printed, "\n"):find("7.52 seconds (learned", 1, true), table.concat(Mock.printed, "\n"))
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("the game's own cooldown answer, where it gives a plain one, sets the bar straight; a secret or the global cooldown changes nothing", function()
    local ns, state = shanker()
    -- in a fight: secret
    state.cooldownsSecret = true
    shank()
    Mock.fire("SPELL_UPDATE_COOLDOWN")
    equal(ns.Cooldowns:Get(1, Mock.now).total, 10, "a secret is not looked at")
    check(ns.Cooldowns.stats.clientSecret > 0, "and is counted for the report")
    Mock.advance(11)
    -- the answer is only the global cooldown (it came before the spell's own): nothing
    state.cooldownsSecret = false
    shank()
    state.cooldowns = { [SHANK] = { startTime = Mock.now, duration = 1 } }
    Mock.fire("SPELL_UPDATE_COOLDOWN")
    equal(ns.Cooldowns:Get(1, Mock.now).total, 10)
    -- the spell's own, plain: 7.5 seconds with the talent
    state.cooldowns = { [SHANK] = { startTime = Mock.now, duration = 7.5 } }
    Mock.fire("SPELL_UPDATE_COOLDOWN")
    equal(ns.Cooldowns:Get(1, Mock.now).total, 7.5, "the game's word")
    equal(ns.cdb.cooldownLearned.shank, 7.5, "kept")
    Mock.advance(7.51)
    equal(ns.Cooldowns:Get(1, Mock.now), nil)
    -- an answer about an older use of it is not about the one on the bar
    state.cooldowns = { [SHANK] = { startTime = Mock.now - 30, duration = 20 } }
    shank()
    equal(ns.Cooldowns:Get(1, Mock.now).total, 7.5)
    -- a client without the call at all
    ns = shanker({ noSpellCooldown = true })
    shank()
    equal(ns.Cooldowns:Get(1, Mock.now).total, 10)
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("no Shank bar for a rogue who has not learned Shank; using it settles the question", function()
    local ns, state = shanker({ spellbook = { Riposte = 14251 } }) -- the spellbook has no Shank
    equal(ns.Cooldowns:SlotLabel("CD1"), nil, "not learned: no row")
    ns.Bars:Update()
    equal(ns.Bars.bars.CD1:IsShown(), false)
    equal(ns.Bars.bars.CD1.slotted, false, "nor a place in the block")
    local asked = state.spellbookAsked
    check(asked and asked > 0, "the spellbook was asked")
    ns.Cooldowns:SlotLabel("CD1"); ns.Cooldowns:SlotLabel("CD1")
    equal(state.spellbookAsked, asked, "the answer is kept: the layout asks many times a second")
    state.spellbook.Shank = SHANK
    Mock.fire("SPELLS_CHANGED")
    equal(ns.Cooldowns:SlotLabel("CD1"), "Shank", "trained: the row is there")
    -- the book lists it, the client says it is not known
    ns = shanker({ notKnown = { [SHANK] = true } })
    equal(ns.Cooldowns:SlotLabel("CD1"), nil)
    shank()
    equal(ns.Cooldowns:SlotLabel("CD1"), "Shank", "it was used, so it is known")
    equal(ns.Cooldowns:Get(1, Mock.now).total, 10)
    -- a list of your own is left as you made it
    ns = shanker({ spellbook = {} })
    SlashCmdList.AKFOREVERCOMBATTIMERS("cd add Shank")
    equal(ns.Cooldowns:SlotLabel("CD1"), "Shank")
    -- another class has no cooldown row
    ns = start({ class = "WARRIOR" })
    equal(ns.Cooldowns:SlotLabel("CD1"), nil)
    equal(#Mock.errors, 0, Mock.errors[1])
end)

scenario("'/fct cd': any ability with the length you give it, two bars at most, remove and reset", function()
    local ns, state = shanker()
    ns.cdb.cooldowns = nil
    Mock.printed = {}
    SlashCmdList.AKFOREVERCOMBATTIMERS("cd add Sinister Strike")
    local said = table.concat(Mock.printed, "\n")
    check(said:find("no length known", 1, true) and said:find("/fct cd add Sinister Strike <seconds>", 1, true), said)
    equal(ns.Cooldowns:SlotLabel("CD2"), "Sinister Strike", "added behind the class's own")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-S", 1752)
    equal(ns.Cooldowns:Get(2, Mock.now), nil, "no length, no bar")
    SlashCmdList.AKFOREVERCOMBATTIMERS("cd add Sinister Strike 20")
    equal(ns.Cooldowns:SlotLabel("CD2"), "Sinister Strike", "listed once, the number is not part of the name")
    Mock.fireUnit("UNIT_SPELLCAST_SUCCEEDED", "player", "player", "Cast-S", 1752)
    equal(ns.Cooldowns:Get(2, Mock.now).total, 20)
    -- your number is the last word: neither a quick second use nor the game overrules it
    SlashCmdList.AKFOREVERCOMBATTIMERS("cd add Shank 8")
    shank(); Mock.advance(6); shank()
    equal(ns.Cooldowns:Get(2, Mock.now).total, 8, "Shank moved behind, with eight seconds")
    state.cooldowns = { [SHANK] = { startTime = Mock.now, duration = 7.5 } }
    Mock.fire("SPELL_UPDATE_COOLDOWN")
    equal(ns.Cooldowns:Get(2, Mock.now).total, 8, "the game's answer does not overrule what you said")
    equal(ns.cdb.cooldownLearned, nil)
    state.cooldowns = nil
    -- full
    Mock.printed = {}
    SlashCmdList.AKFOREVERCOMBATTIMERS("cd add Kick 10")
    check(table.concat(Mock.printed, "\n"):find("already 2 cooldowns", 1, true), "two bars and no more")
    equal(#ns.cdb.cooldowns, 2)
    -- a length that is none
    Mock.printed = {}
    SlashCmdList.AKFOREVERCOMBATTIMERS("cd add Shank 0")
    check(table.concat(Mock.printed, "\n"):find("usage: /fct cd", 1, true), "usage")
    -- remove takes the bar and the length with it
    SlashCmdList.AKFOREVERCOMBATTIMERS("cd remove Shank")
    equal(ns.cdb.cooldownSeconds.shank, nil)
    equal(ns.Cooldowns:IsTracked("shank"), false)
    -- reset: the class's own list and the table's ten seconds
    SlashCmdList.AKFOREVERCOMBATTIMERS("cd reset")
    equal(ns.Cooldowns:SlotLabel("CD1"), "Shank")
    Mock.advance(30); shank()
    equal(ns.Cooldowns:Get(1, Mock.now).total, 10)
    -- the bar is a bar like any other: '/fct bar shank never' reaches it
    equal(ns.BarSettings:Resolve("shank"), "CD1"); equal(ns.BarSettings:Resolve("cd2"), "CD2")
    -- and the report carries it
    local report = ns.Diagnostics:Collect().cooldowns
    equal(report.tracked[1], "Shank"); check(report.stats.started > 0)
    equal(#Mock.errors, 0, Mock.errors[1])
end)

Mock.realPrint(string.format("\n%d passed, %d failed", passed, #failures))
os.exit(#failures == 0 and 0 or 1)
