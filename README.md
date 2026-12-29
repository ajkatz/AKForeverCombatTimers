# AKForeverCombatTimers

*Called ForeverSwingTimers until v0.3.7 - with the target's casts and your own in the same block,
"swing timers" no longer covered it. `/fst` still works next to `/fct`.*

Swing timers and cast bars for **World of Warcraft: Forever** (Interface `16001`), in one block.

- **Your swings** - main hand, off hand and ranged, each on its own bar, driven by the
  client's own swing API. Replaces Blizzard's built-in timer (and puts it back on request). A bow, gun,
  crossbow or thrown weapon spends the **last half second of every cycle aiming** - stand still for it,
  or the shot waits - so its ranged bar runs in two phases: the **wait** (the cycle less the aim) fills
  the bar as a swing does, then the **aim** fills it again, quickly, as a red cast of half a second
  labelled "Aim". The wait is yours for a cast or a step. A wand has no aim and runs one plain phase.
  The aim follows your feet: it runs only while you stand still, a step restarts it, and once aimed the bar
  holds "aimed" until the shot's own event comes - the cooldown's end is not the shot. The feet are heard
  through the client's own `PLAYER_STARTED_MOVING` / `PLAYER_STOPPED_MOVING` events: `GetUnitSpeed` is a
  secret in a fight on this client. A wand winds up the same half second before each shot (measured: a
  wand's first shot came 0.63 s after the switch-on, a gun's 0.63 s), shown as a red "Wind-up" under the
  same rules for the feet; whether a step delays a wand's shot as it delays a gun's is still being measured
  (`autoShot.shotsWhileMoving` in `/fct diag`).
  The first shot of an engagement has no swing event before it, so its aim runs from the moment Auto Shot
  is switched on (`START_AUTOREPEAT_SPELL`); how long the first shot then took to come is kept in `/fct diag`.
  Switched off, the bar goes down, but the game's cooldown runs on: switched on again, the bar picks the cycle
  up where it stands, its wait first, and the half second never runs before the cooldown is up nor before
  the switch-on itself.
- **The enemy's swings** - a bar counting down to the next hit on you, or on the tank your
  target is attacking, or on the friendly you have targeted as a healer - and when nobody is hitting that
  one, on whoever in the group is being hit. A change of target throws nothing away.
- **Cast bars** (v0.3) - the target's cast on top of the block, your own cast at the bottom: spell
  icon, name, seconds left. Blizzard's two cast bars are switched off once ours has proven it works.
- **Interrupts** (v0.5.5) - when somebody stops a cast (your target's, or a mob yours), the cast bar holds
  for a second and a half, full and red: a white flash, "INTERRUPTED" slamming down with a shake, and who did
  it in their class colour. A cast its own caster stopped just ends.
- **Planned: heal timing** - mark when to start a heal so it lands just after the hit.

Status: **v0.5.4 (2026-10-19)** - the hunter's aim on the ranged bar (checked in the game on a gun and a wand), a mob
known again when you tab back to it in a fight, and - new and not yet checked in the game - the rule that a resisted
DoT draws no bar. Earlier: **v0.5.0 (2026-09-25)** - the first public release. New in it, and not yet checked in the game: the DoT bars
and the reactive windows (see their sections; Rupture and Rip lengths and the Overpower attribution are the parts to
watch, and `/fct dot` says what the game has taught it). Confirmed in the game on 2026-09-20:
*Slice and Dice* stays on the buff bar for its WHOLE duration in a fight (see *The buff bar*). Your own swing bars stand on a verified API and work in the game;
the enemy bar (v0.2 model) replays a real session with a median error of 0.05 s. The cast bars are
new and unproven in the game - see *Cast bars and secret values*.

## The block

```
      target cast        ^   the enemy's half grows UP from the seam
      incoming hit       |
 ---- seam --------------+-- what you position; it never moves when rows come and go
      main hand          |
      off hand           |   your half grows DOWN
      ranged             v
      buff (Slice and Dice ...)
      your cast
```

Every bar has a **mode** - `always`, `when used` (+ N seconds after) or `never` - its own **width and
height**, and a place in the **order** of its half. A bar that is `never`, or does not apply to the
character (off hand without an off-hand weapon, a buff bar that tracks nothing), takes no row; every
other bar keeps its row while idle, so nothing ever jumps. Bars **fade** in and out (`/fct fade off`:
they pop). "Used" means: a swing of that type is running / a cast is in progress / an enemy hit is
being timed / the buff is up. Being in combat is not "use".

The block is positioned by its seam: `/fct anchor left|center|right` says which point of it is
pinned (and lines up bars of different widths), `/fct center` centres it on the screen, and a block
dropped within 24 px of the centre line snaps onto it (`/fct snap off`). **`/fct grow up`** pins the
*floor* instead of the seam: the same picture, the same order, but the bottom of your bars sits where you
put the block, and rows that come and go push the seam and the enemy's half up - nothing of yours ever
reaches below that line. For a block that sits low on the screen. `/fct grow down` (the default) pins the
seam, as in the picture above. **`/fct reverse on`** turns the picture the other way up - your bars stack
*up* from the seam with your cast bar on top, the enemy's hang below - whichever of the two is pinned.

Locking no longer decides what is visible. Unlocked only adds a small blue **`timers` tab** next to
the seam (drag it to move the block, click it for the settings window), the seam as a hairline, and
faint corner marks on idle rows. Idle rows are click-through either way.

| | |
|---|---|
| `/fct config` | the settings window: order, mode, seconds, width, height per bar; alignment, centre, snap, fade, lock, test |
| `/fct bar` | list; `/fct bar mh always`, `bar oh never`, `bar rg used 10`, `bar cast width 260`, `bar cast height 18`, `bar cast up` / `down`, `bar reset` |
| `/fct order tcast enemy mh oh rg buff cast` | the whole order at once (each bar stays in its half) |
| `/fct buff` | what the buff bar tracks: `buff add <spell name>`, `buff remove <spell name>`, `buff reset` (rogues start with Slice and Dice) |
| `/fct plains` | the Plainsrunning readout: what it sees; `/fct plains <buff name>` if the buff is called otherwise |
| `/fct food` | the buff food count-up: what the last meal was taken for (buff food or plain) and why, and the foods remembered |
| `/fct rested` (`probe`: what came and went lately) | the sleeping bag's Well Rested count-up (lying down at 3/3 counts the minute to the refresh): what it sees; `/fct rested <buff name>` if the buff is called otherwise. Off from level 60: the bag's bonus is experience |
| `/fct bar fed ...` | the Well Fed count-up while you eat buff food (its own row, set like any bar); `/fct diag` -> `fed` says what it read |
| `/fct reset` | the block back at its default place |
| `/fct castlog`, `/fct casttime <spell>`, `/fct auras`, `/fct cpu` | for a bug report beside `/fct diag`: the last casts seen, whether a spell casts on this client, the buffs on you with every field, which addon is eating the frame |

**The buff bar.** Out of combat an aura is plainly readable: bar, icon and a countdown. **In a fight an
addon cannot touch your auras at all** - measured on this client (reports of 2026-09-20): a lookup by
spell returns nothing, `UNIT_AURA`'s payload is secret, and even the list of aura instance ids raises
*"Auras cannot be accessed when secret while tainted"*. A Slice and Dice cast in a fight therefore used
to show up only when the fight was over ("just the last 10 seconds").

Since v0.4.1 it runs on **the combo points you spent** instead. Those are secret as well - but
`UnitPowerPercent(unit, powerType, unmodified, curve)` makes the *client* put the secret value through a
curve of ours and hands back the (secret) result. Our curve is "points / 5 -> minus the seconds that many
points buy" (9 / 12 / 15 / 18 / 21), and the result is exactly what a status bar needs as its lower bound:
`SetMinMaxValues(<secret: -duration>, 0)` with `SetValue(-(seconds since the cast))` starts full and is
empty when the buff ends - without a single secret value being read. It is taken when the cast is
**sent** (the points are still there; without that event: the newest snapshot from before the cast).

* no countdown text in a fight: nothing can count down from a number we may not read. When the fight
  ends the real aura takes over, with its numbers; an estimate whose buff is gone by then is dropped;
* *Improved Slice and Dice* stretches the table: the factor is learned from the first real, readable
  aura (its duration is one of `seconds x factor`) and remembered per character;
* if this client turns out to let us read the value, plain numbers and a countdown are used instead.

`/fct diag` -> `buffs.bar` says how each bar came about, `buffs.estimates` what the curve route did.

**Item icons.** A cast that comes from an item (sharpening stone, bandage, hearthstone, a trinket)
shows the item's own icon instead of the spell's placeholder: your casts are readable, so the spell
id is matched against the "use" spells of what you carry and wear.

## Using it

On first login the bars are unlocked: drag the blue area, then `/fct lock`.

| Command | |
|---|---|
| `/fct unlock` / `/fct lock` | move the bars / fix them in place |
| `/fct test` | 15 seconds of moving test bars |
| `/fct show always` / `combat` | when the bars are visible (default: in combat or while a swing runs) |
| `/fct enemy` | toggle the incoming-hit bar |
| `/fct watch auto` / `focus` / `party2` ... | whose incoming hits to time (default: auto) |
| `/fct swing` | what the swing bars have measured: hidden speed changes guessed, and what a cast does to the swing after it |
| `/fct casts on` / `off`, `casts player on|off`, `casts target on|off` | the cast bars (default: both on) |
| `/fct casts blizzard show` / `hide` | Blizzard's own cast bars (default: hidden once ours has shown a cast; `show` puts them straight back) |
| `/fct interrupts on` / `off`, `interrupts test` | an interrupt held on the cast bar (default: on); `test` shows one on the target's bar |
| `/fct blizzard hide` / `show` | Blizzard's own swing timer (default: hidden, via the `showSwingTimer` CVar) |
| `/fct diag` | snapshot everything measured into SavedVariables, then `/reload` |

## Cast bars and secret values

Block order, top to bottom: **target cast | incoming hit | main hand | off hand | ranged | your
cast** - the enemy above, you below. Idle cast bars keep their (invisible) slot, so the swing bars
never jump when somebody starts casting; out of combat your cast shows without the swing bars.
While the block is **unlocked**, only the swing bars carry the blue tint and can be grabbed; an idle
cast slot is empty, click-through space with four faint corner marks where the bar will appear
(locked: nothing at all).

On this client cast information is `SecretWhenUnitSpellCastRestricted`: `UnitCastingInfo` may answer
with values an addon can pass on but not read. Whether that restriction is ever active in Forever is
not known yet, so the bars handle both, and `/fct diag` records per cast what was secret and which
display path the client accepted (`casts.samples[].path`):

| path | when | what you get |
|---|---|---|
| `numbers` | times readable | own arithmetic: spark, seconds left, pushback, channels drain |
| `SetTimerDuration` | times secret | `UnitCastingDuration(unit)` handed to `StatusBar:SetTimerDuration` - the client animates the bar. **Measured 2026-09-19: this is what every target cast uses** - enemy casts are secret in and out of combat (Blizzard: "secret if the unit ... is not the player or their pet"), your own are always readable |
| `SetMinMaxValues` | ... and the timer refuses addons | the secret start / end become the bar's bounds (documented `AllowedWhenTainted`), we feed it `GetTime()*1000` |
| `refused` | nothing accepted | a full bar with a plain "Casting" - and Blizzard's bar for that unit is left on |

**Seconds left on a secret cast** (v0.3.4) come from the same duration object: a *duration text
binding* (`C_DurationUtil.CreateDurationTextBinding` + a `C_StringUtil.CreateNumericRuleFormatter`
with `{ threshold = 0, step = 0.1, format = "%.1f" }`) lets the client itself keep writing the
countdown into our font string; if it refuses, `duration:FormatRemainingDuration(formatter)` is
written every frame (a secret string, straight into `SetText`); else no seconds. `/fct diag` records
which one was used (`casts.samples[].seconds`: `numbers` | `binding` | `format` | `none`).

**The buff experiment** (v0.3.4, diagnostics only): could a bar show how long *Slice and Dice* still
runs? Aura data is secret "when combat ... restrictions are in effect" unless the spell is flagged
never-secret, and a lookup by spell id returns nothing while it is secret. So when you cast a watched
buff (Slice and Dice, Sprint, Evasion, Lightning Shield) the next `UNIT_AURA` is examined: which
fields were readable, did the event name the aura instance, and can
`C_UnitAuras.GetAuraDuration("player", instanceID)` drive a status bar? Results: `/fct diag` ->
`buffs.samples`.

Name and icon go straight into `FontString:SetText` / `Texture:SetTexture` (both documented
`AllowedWhenTainted`) inside a pcall and are never looked at. One event frame per unit, because even
the unit in a cast event's payload may be secret. `UNIT_SPELLCAST_FAILED` only ends a cast when the
client agrees nothing is being cast (it also fires for a second spell you mash mid-cast).

Blizzard's bars: the player's has no off switch, and the target's `showTargetCastbar` CVar is tested
as `GetCVar(...) and ...` in this build - the string `"0"` is true in Lua, so it shows regardless.
Instead each one is taken off the screen the way ITS code tolerates - plain widget calls only, out
of combat, and only after OUR bar for that unit has displayed a cast; `/fct casts blizzard show`
puts both straight back:

| Blizzard's bar | how | why |
|---|---|---|
| yours (`PlayerCastingBarFrame`) | **parked**: `SetParent` to a frame that is never shown - only while the bar is hidden | its code never asks for its parent; moving it while shown would fire Blizzard's OnHide / OnShow (managed-frame container) from our call |
| the target's (`TargetFrameSpellBar`) | **shrunk** to nothing with `SetScale` | it must keep its parent: `TargetSpellBarMixin:AdjustPosition()` calls `self:GetParent():ShouldAnchorSpellBarToAuraContainer()` at every aura change; Blizzard never sets this bar's scale |

What the game said along the way (2026-09-19):

- v0.3.0 asked `bar:IsEventRegistered(...)`: on Blizzard's cast bars that answers addon code with a
  **secret boolean**, and `if secret then` is a Lua error. Rule since then: whatever a getter on one
  of Blizzard's frames returns goes through `issecretvalue` before it is looked at - and
  `a and b or c` counts as looking. `UnregisterAllEvents()` was dropped with it: the API docs tie it
  to "forbidden aspects" (`EventRegistrations`), a security model we cannot predict.
- v0.3.1 parked the target's bar as well: `TargetFrame.lua:824: attempt to call a nil value` inside
  Blizzard's aura layout - the `GetParent()` call in the table above. Rule: before re-parenting one
  of Blizzard's frames, grep its code for `GetParent()`. The test mock now fails on either mistake. Registering `UNIT_SPELLCAST_*` is safe: unlike
`COMBAT_LOG_EVENT_UNFILTERED` those events carry no `HasRestrictions` flag in the API docs.

## DoT bars

How much longer your damage-over-time spells have left on what you are fighting - Flame Shock, Serpent
Sting, Shadow Word: Pain and so on. One bar each, up to four, ordered and sized like any other bar.

```
/fct dot                     what has a bar, and how long each one is believed to run
/fct dot add Flame Shock     give a spell a bar
/fct dot add Some Curse 20   a spell the addon does not list, with the seconds it runs
/fct dot remove Flame Shock  take it away
/fct dot reset               back to the defaults for your class
```

A spell that is on no list needs its length from somewhere. A readable aura teaches it - but only out of a
fight, and a DoT that is only ever cast in one (a priest's Devouring Plague had no bar for that reason, until
it was listed) never shows one. So you can say it yourself: the number after the name. Your number is the
last word on that spell until you remove it.

**These are the one kind of timer that works properly in a fight**, and it is worth saying why. A buff of
yours cannot be found in combat at all on this client - the aura lookup returns nothing and the instance
ids raise - which is why Slice and Dice has to be estimated through a curve and comes out as a bar with
no numbers on it. A DoT needs none of that, because **its duration is a constant we already know** and
**your own casts are never secret**. A cast plus a known duration is a real countdown with real seconds,
whatever the client will or will not say about the aura.

The aura is still read whenever the client allows it, because it is the truth and the above is only
arithmetic. A readable aura corrects the clock *and teaches* how long that spell runs for this character,
which is how ranks, talents and anything else that stretches a DoT get accounted for without a table of
every case. A spell nothing has taught us and that is not in the table gets **no bar** rather than a
confident wrong number.

**Rip and Rupture are a case of their own.** Their length is bought with combo points, and the points
are secret - so no table and no remembered value can say how long one is running. Learn sixteen seconds
from a five-point Rupture, cast a two-point one, and the bar would lie with a straight face. So for
these: never a table duration, never a learned one. Out of a fight the aura is readable and the bar is
exact, with numbers. In a fight the buff bar's trick applies unchanged - the client puts the secret
points through a curve of ours and hands back a secret length, which a status bar takes as its lower
bound without anybody reading it. That bar runs the right length with no numbers on it, which is the
honest best this client allows.

Timers are kept per enemy GUID, so a mob you DoTted a minute ago still has its clock when you target it
again; the bars themselves only ever show your current target. A mob that dies loses its timers at once, even
while its corpse stays targeted (`UnitIsDeadOrGhost` is not secret-flagged). Out of a fight - or in one, when the
client itself says auras are not secret right now - a tracked DoT the aura walk no longer finds is treated as
over (dispelled, ended early); when the walk is refused or auras are hidden, an empty walk proves nothing and
nothing is dropped. Where the client will not give a readable
GUID - an enemy player, most likely - nothing is filed at all, rather than guessing whose DoT it was.

**A resisted cast draws no bar.** A cast that succeeded may still have been resisted. The combat log is shut
to addons, but `UNIT_COMBAT` is not: it names what just happened to the target, and it comes in the same
breath as the cast's success. So for a second after a DoT is cast the target's word is waited for - a
resist, immunity or miss in the spell's school takes the bar down again; damage of that school marks it
landed; a swing or another school at the same moment says nothing, and a word a second late is some other
spell's. Bleeds (Rend, Rupture, Rip) are physical like a white swing, so their miss cannot be told apart and
nothing is waited for.

## Cooldown bars

How long until an ability can be pressed again - first of all a rogue's **Shank**: the bar fills over its
ten seconds and is full when Shank is ready.

```
/fct cd                   what has a bar, and the length in use
/fct cd add Kick 10       any other ability, with its cooldown in seconds (two bars at most)
/fct cd remove Kick       take it away
/fct cd reset             back to your class's own, and forget what was learned
/fct bar shank never      switch the Shank bar off
```

The game's own cooldown answer is secret in a fight, so the bar stands on your casts, like the DoT bars: a
cast plus a known length. Preparation finishes Shank's cooldown, and its cast is heard. What a talent takes
off (Flash of Steel, up to 2.5 seconds) cannot be read in a fight - but an ability cannot be used before its
cooldown is over, so **a second use sooner than the bar said proves the shorter cooldown**. The shortest gap
seen is kept per character and the bar runs on it from then on; the first talented Shank still shows ten
seconds. Out of a fight, a plain answer from the game sets the bar straight. A length you gave yourself
(`/fct cd add Shank 7.5`) overrules both. The row is only there for a rogue who has learned Shank.

*New and not yet checked in the game.* `/fct diag` records what the game said (`cooldowns.known`,
`cooldowns.stats`: answers plain / secret / none).

## Reactive windows

How long you still have to press **Overpower, Revenge, Mongoose Bite, Counterattack or Riposte** - the
abilities that only open for a few seconds after a dodge, a parry or a block - and how long a warlock's
**Nightfall** proc (the instant Shadow Bolt) is still there. One bar each, up to three. They are
press-it-now moments, so the bar does not just appear: it lands with a white burst and its glow breathes
for as long as the window is open, faster in the last three seconds.

```
/fct react                    what has a bar, and the counts
/fct react add Revenge        give one a bar (only the six above: it has to know what opens it)
/fct react remove Revenge
/fct react reset              back to your class's defaults
```

The combat log is forbidden to addons on this client, but `UNIT_COMBAT` is not - *"this unit was just
hit / dodged / parried / blocked"*, by name, readable in combat (measured: 306 events, none secret). It
names the **victim**, which is exactly right for four of the five: you dodged, you parried, you blocked.
The window is a constant we know (five seconds), so the bar counts real numbers down with nothing secret
anywhere, and it closes the moment you *use* the ability - your own casts are never secret.

**Overpower is the wrinkle.** It opens when the target dodges *your* attack, and "target dodged" cannot
say whose. Alone, it is you. In a group the dodge has to line up with a swing of yours - and this addon
owns the swing timers: `PLAYER_SWING` fires the instant a swing lands, and your melee abilities arrive on
`UNIT_SPELLCAST_SUCCEEDED`. A target dodge within 0.4s of either is yours; anything else is counted as
somebody else's in `/fct react` rather than shown. Nothing else in the game is placed to make that call.

**Only what you can press.** A window opens for an ability you have learned (the game finds a spell by
name only in your own spellbook), Revenge only in Defensive Stance and Overpower only in Battle Stance -
a block in Battle Stance opens no Revenge, and leaving the stance shuts an open window. Your class's bar for an ability you have yet
to learn takes no row until you learn it. Where the game will not say what you know or which stance you
are in, nothing is held back, and using the ability overrules either answer. *New and not yet seen in the
game:* `/fct diag` records what the client said (`reactive.known`, `reactive.stance`, `reactive.gates`).

**Nightfall is a proc, not a dodge.** It is a buff (Shadow Trance), and buffs cannot be read in a fight -
but what it does can: while it is up, Shadow Bolt's cast time reads zero. So whenever your auras change
the addon asks "is Shadow Bolt instant?": yes opens the bar (ten seconds, counted from that moment), no
closes it, and so does casting the Shadow Bolt. A Shadow Bolt that was already being cast when the proc
landed does not take it - the bar steps aside for half a second and comes back. Out of a fight the buff
itself is read: its real end, and its real length for the fights to come. *New and not yet seen in the
game:* `/fct diag` records what the client said (`reactive.procs`).

## How it works

```
Core.lua         events, message bus, one account-wide saved table, session log, slash commands
Swings.lua       your swings: PLAYER_SWING(duration, type) + range + attack speed rescaling
Incoming.lua     enemy swings: watched-unit resolution, UNIT_COMBAT hit model, self-scoring
UI/Bars.lua      the bars (plain frames only - nothing protected, nothing blocked in combat)
Blizzard.lua     switches Blizzard's timer off/on through its CVar
Diagnostics.lua  /fct diag -> AKForeverCombatTimersDB.diag (measurements, errors, blocked actions)
```

**Your swings.** Forever ships `C_SwingTimer`: the `PLAYER_SWING` event carries the swing's
duration and type (`Enum.PlayerSwingType`: MainHand / OffHand / Ranged), and
`PLAYER_SWING_RANGE_UPDATE` says when the target is out of reach. Blizzard's own bar is
plain `GetTime()` arithmetic on that event, and so is this one. When `UNIT_ATTACK_SPEED`
fires, the rest of a running swing is rescaled by new/old speed. In a fight the new speed is a secret
(measured 2026-12-06), so it is taken from what earlier swings showed: a change heard between two swings,
and the second announced with another duration, is a sample of "from this pace to that one", kept per
character; the change seen most often at the current pace is the guess, and the next swing scores it
(`player.paces` in `/fct diag`). A melee swing that is due and has not come holds the bar full ("ready"):
late swings were measured in steps of half a second. What a cast with a cast time does to the swing after
it is not known yet - each cast is recorded against the swings around it (`player.castSwings`, `/fct swing`).

**The enemy's swings.** There is no swing API for other units, the combat log is restricted
for addons, and `UnitAttackSpeed(target)` is secret whenever unit stats are restricted. What
the client still announces is `UNIT_COMBAT`: *this unit was hit / dodged / parried / blocked
/ missed*, with the damage school. It names the victim, never the attacker, so the timer
follows **hits landing on a unit**. Every unit that can be heard has a book of its own (you, your pet,
the group, a friend you target, and your enemy's victim under the token `targettarget` - so nobody has
to say who that victim is), and the bar shows one:

| You have targeted | The bar is for |
|---|---|
| a hostile | whoever it is attacking - you, your pet, a group member, else "its victim" |
| a friendly | that friendly (healer watching the tank) |
| nothing | you |

When nobody is hitting that unit, the bar shows whoever in the group is being hit (the one already shown
while that lasts, else the one hit last). A change of target wipes nothing; all books are cleared a few
seconds after the fight.

The swing interval is the median gap between recent hits (0.7-6s, hits within 0.25s count
as one). Confidence falls as the rhythm gets irregular - several attackers on one victim,
or special attacks mixed in - and the bar dims below 40%. If the target's attack speed *is*
readable it seeds the timer before the second hit.

Every prediction is scored against the hit that actually arrives; `/fct diag` reports the
mean error. That number, not opinion, decides how the model changes.

## Measured so far (rogue, open world, 2026-09-19, 306 UNIT_COMBAT events)

| Question | Answer |
|---|---|
| Does `PLAYER_SWING` fire per swing? | Yes (105 swings). Our timer ends within **41 ms** of the next swing on average, never more than 100 ms. The event's duration (1.60) is 0.1 s shorter than `UnitAttackSpeed` (1.70). |
| Is `UNIT_COMBAT` readable in combat? | **Yes**, none of 306 events were secret (outdoors). It also fires for the `targettarget` and `nameplateN` tokens - we match the watched token exactly, so nothing is counted twice. |
| Is the target's attack speed readable? | **Out of combat yes, in combat secret.** So it is noted before the pull and kept. |
| Is the combat log available? | No - registering for it is a forbidden action (see below). |

Replaying that session's real hits (`lua tests/replay.lua tests/sample-session-2026-09-19.lua 2.0`):

| Model | median error | within 0.25 s | within 0.5 s | worst |
|---|---|---|---|---|
| v0.1: one rhythm per victim | 0.084 s | 16 / 27 | 18 / 27 | several seconds |
| v0.2: one track per attacker, speed unknown | 0.066 s | 17 / 21 | 19 / 21 | 2.99 s |
| v0.2 with the mob's speed kept from before the pull | **0.045 s** | 16 / 20 | **19 / 20** | **0.63 s** |

Small sample (29 hits), and the same data motivated the redesign - the next session is the real
test. v0.2 scores fewer hits because a new attacker's first hit is counted as *unannounced*
rather than as a prediction; `/fct diag` reports predicted / late / new-attacker counts.

Still open: dungeons and raids ("restricted maps"), haste/slow effects on your own swings, reading
your own cast (for heal timing).

## The experiment

Fight a few things, then `/fct diag`, `/reload`, and read
`WTF/Account/<account>/SavedVariables/AKForeverCombatTimers.lua` (`AKForeverCombatTimersDB.diag`).

1. `player.swings` / log `swing` entries: does `PLAYER_SWING` fire per swing, for each hand?
   What is the logged `drift` (how far off the previous timer was when the next swing came)?
2. After a haste proc or slow: does the client re-send `PLAYER_SWING`, or is our
   `swing_rescaled` the only correction? Compare the two in the log.
3. `enemy.rawSamples`: does `UNIT_COMBAT` arrive readable **in combat**? **Inside a dungeon?**
   Which `action` / `school` values do melee swings, avoided swings and specials carry?
4. `enemy.unitCombatSecretEvents`: ever above zero? Where?
5. `enemy.meanAbsErrorSeconds` on a single mob, on a pack, on a boss.
6. `enemy.prior` / log `target_attack_speed`: is a hostile's attack speed ever readable?
7. ~~Does the combat log reach addons anywhere?~~ **No.** Merely registering
   `COMBAT_LOG_EVENT_UNFILTERED` is a forbidden action in the Forever client: v0.1.0's probe
   raised the "blocked from an action only available to the Blizzard UI" dialog (2026-09-18).
   The probe is gone, the test mock now refuses that registration the way the client does,
   and `diag.blockedActions` names the function if anything is ever blocked again.
8. `cast`: is your own cast readable (needed for heal timing)?

## Saved settings on the Forever beta

All data, per-character included, lives in one account-wide table; the per-character part is keyed by
the character's full name and realm and comes back on your next login. Client build 1.60.1.70170
(Oct 1 2026) reads addon settings back again; it also moved a character's surname into the realm slot
of `UnitName`, which split profiles for a day. Profiles saved under either spelling, and those of a cold
login, are folded into one the first time each character logs in (`/fct diag` says what was adopted).

The builds before that one never read SavedVariables back; `tools/Install-SavedStateBridge.ps1`
installed a companion addon that loaded the saved file as code before this addon started. It is no
longer needed: `-Remove` takes it out again. Never delete the companion folder with
`Remove-Item -Recurse` in Windows PowerShell 5.1: it follows the junction into the real SavedVariables
folder.

## Tests

```powershell
lua tests/run.lua
```

`tests/wowmock.lua` is a strict stand-in for the client (unknown widget methods fail, any
addon error fails the scenario). It encodes our assumptions about the API; passing tests
prove the logic, the experiment above proves the assumptions.
