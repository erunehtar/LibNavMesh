# Player Movement

The player's size, speeds, climbing limits, jumps and falls, as far as they matter to the navigation data. All distances are in yards and all values are for WoW Forever unless a row names another source. Each value says where it comes from: client data, an in-game measurement, or a reference that is still unverified. The plan for using these values in the compiler and the search is in [world-features.md](world-features.md); the coordinate axes are in [coordinates.md](coordinates.md).

## Status

| Quantity | Value | Status | Used by the data today |
| --- | --- | --- | --- |
| Collision radius | 0.3472 yd | Client data, read per version by the compiler | Yes: obstacles |
| Collision height | 2.4274 yd | Client data, read per version by the compiler | Yes: obstacles |
| Slope limit | 50° | Emulator reference | Yes: steep triangles |
| Step height | 1.15 yd: 1.134 walked, 1.169 blocked; lower for gnomes, see below | Measured in game | Yes: obstacles |
| Run speed | 7.0 yd/s | Measured | No; costs are in yards |
| Jump reach on flat ground | About 5.8 yd at run speed | Measured | No |
| Jump height | About 1.64 yd | Computed from unverified constants; to measure | No |
| Safe fall height | 13 yd, 30 yd with perks | Player experience; to confirm | No |

## Collision Cylinder

The client collides the player as an upright cylinder. Its width and height come from the DB2 tables each export carries at its version root, such as `export/wowf/1.60.1.71346/`, and the compiler reads them there for every build it compiles rather than using built-in values:

1. The playable races are the `ChrRaces` rows whose `Flags` hold both bits of `0x600000`. The bits' meaning is inferred: in `wowf/1.60.1.71346` they select exactly races 1 to 8, 95 and 96 and no other row. The compiler prints the races it selected and fails if none match; if a later build breaks the match, the rule is revisited rather than replaced by a fixed list.
2. `ChrRaceXChrModel` links each race to its `ChrModel` rows, one per sex (rows 1 to 16, 218 and 219 here).
3. `ChrModel.DisplayID` leads to `CreatureDisplayInfo`, whose `ModelID` names the `CreatureModelData` row; its `CollisionWidth` and `CollisionHeight` are scaled by `CreatureDisplayInfo.CreatureModelScale` and `CreatureModelData.ModelScale`.

A missing table, column or row on that path stops the compiler with an error naming the file. The values below are those of `wowf/1.60.1.71346`, where every scale on the path is 1; the original-style models in `ChrModel` rows 257 to 272 have the same values.

| Race | Male width / height | Female width / height |
| --- | --- | --- |
| Human, Orc, Night Elf, Undead, Tauren | 0.6111 / 2.0313 | 0.6111 / 2.0313 |
| Skyborne (races 95 and 96) | 0.6111 / 2.0313 | 0.6111 / 2.0313 |
| Dwarf | 0.6111 / 1.6066 | 0.4444 / 1.5278 |
| Gnome | 0.6944 / 1.0556 | 0.6111 / 1.1002 |
| Troll | 0.6111 / 2.0313 | 0.6130 / 2.4274 |

`CollisionWidth` is a diameter: half the common width, 0.3056 yd, is the well-known human bounding radius of 0.306. The cylinder does not follow the visual model, so tauren use the common 2.0313 yd despite their size.

Compiled routes must suit every race, so the compiler uses the largest values:

- **Radius** 0.3472 yd, half the gnome male width.
- **Height** 2.4274 yd, the troll female height.
- **Narrowest passable gap** 0.6944 yd, twice the radius.

The radius was checked in game on 2026-12-13 with a level 1 human female, whose listed radius is 0.3056 yd: walked head-on into the north wall of the Lion's Pride Inn in Goldshire at 11 points between worldY 9.4 and −6.1, she stopped 0.29 to 0.38 yd from the exported wall collision, 0.31 yd at the median, with the reported positions rounded to 0.1 yd. The client therefore collides with the exported collision mesh at the listed radius, and a gap is passable when it is wider than twice the player's radius. The same test with a level 1 gnome male, the widest player at a listed radius of 0.3472 yd, against a straight wall on the lower floor of Anvilmar in Coldridge Valley (worldY 368.5, worldX −6051.1 to −6061.1): at the 7 of 9 points where the floor under him is exported he stopped 0.35 yd from the wall collision; at the other two the floor mesh has an opening and his height is unknown. The compiled 0.6944 yd gap width is therefore the client's.

The terrain grid step is 2.083 yd and a fine cell is 4.17 yd (see the [glossary](glossary.md#terrain-and-tiles)), so a gap the player fits through can be narrower than one triangle. The obstacle pass therefore rasterizes collision at about a quarter of a yard (grid step / 8, 0.26 yd, matching the emulators' 0.2667 yd voxel) before deciding which triangles to block; see [world-features.md](world-features.md#carving-current-data).

## Walking

### Slope Limit

A player cannot walk up a surface steeper than 50 degrees but can walk down or across it. The compiler marks such triangles steep and stores their uphill direction, and the search forbids any move with an uphill component on them (see [path-search.md](path-search.md) and the [uphill rule](glossary.md#search-graph)). The 50° figure follows the CMaNGOS Classic source, whose comment describes 50 to 60° as "walkable for mobs, unwalkable for players"; it has not been measured against the client. Climbing steep slopes by repeated jumping is an exploit and is out of scope.

### Step Height

The step height is the largest rise a player walks onto without jumping, such as a stair riser or a curb. It is not in the client data; it is built into the movement code. Emulator references disagree: CMaNGOS Classic uses a `walkableClimb` of 1.067 yd, TrinityCore 1.6 yd ("allows npcs to walk over some fences").

It is derived in two steps:

1. From the export: gather the stair riser heights in WMO collision meshes, repeated horizontal treads separated by vertical faces. Players walk up all ordinary stairs, so the largest common riser is a lower bound. Done on 2026-12-13 over the 1,029 WMO collision meshes of `wowf/1.60.1.71346`, counting only upward-facing treads that have a tread of equal rise both above and below them: risers are dense up to 0.30 yd, with peaks at 0.28 and 0.42 yd, and almost all are at most 0.56 yd. A handful of tiered surfaces of 0.64 to 0.76 yd (the Scarlet Monastery dais, Uldaman, Gnomeregan) may be decorative rather than stairs. The lower bound is therefore 0.56 yd. A first scan that paired any stacked horizontal faces, ceilings included, gave risers up to 2 yd and was discarded.
2. In game: walk onto exported ledges of known rise above that bound, such as crates and curbs near Goldshire. The limit lies between the highest rise walked without jumping and the lowest rise that blocks; test more ledges between the two until the gap is under about 0.05 yd, and take the highest rise walked.

Measured on 2026-12-13 with a level 1 human female (collision height 2.0313 yd) near Goldshire, each rise computed from the exported collision and terrain at the reported position (`/run print(UnitPosition("player"))`):

| Object | Position (worldX, worldY) | Rise | Result |
| --- | --- | --- | --- |
| Planter by the Lion's Pride Inn | −9476.1, 6.4 | 0.41–0.47 yd | Walked up |
| Small lumber pile, every side | −9387.1, −80.5 | up to 0.59–0.68 yd | Walked up |
| Window planter on the inn | −9483.0, 23.1 | 0.64–0.68 yd | Walked up |
| Crate by the inn, every side | −9464.4, 42.5 | up to 0.78–0.82 yd | Walked up |
| Window planter near the lumber pile | −9372.8, −83.9 | 0.83 yd | Walked up |
| Low stone wall north-east of Goldshire | −9344.4, 190.5 | 1.11 yd | Walked up |
| Same wall, north-east edge | −9345.9, 188.2 | 1.134 yd | Walked up, facing south-west |
| Same wall, south-west edge | −9346.1, 188.4 | 1.169 yd | Blocked, facing north |

The decisive pair is one wall segment (`elwynnstonefence`, placement 353184), 0.5 yd thick on flat ground, whose top tilts 5° across its width: its north-east edge is 1.134 yd above the ground and its south-west edge 1.169 yd. For a human female the step height therefore lies between 1.134 and 1.169 yd; the compiler uses 1.15 yd, a round value inside that range. It is above CMaNGOS's 1.067 yd and below TrinityCore's 1.6 yd.

The test was repeated on 2026-12-13 with a level 1 gnome female (collision height 1.1002 yd) at the stone fence south of Kharanos:

| Object | Position (worldX, worldY) | Rise | Result |
| --- | --- | --- | --- |
| Fence post (placement 158845), every side | −6258.6, 284.4 | 1.00–1.09 yd | Walked up |
| Fence rail | −6251.6, 305.9 | 1.02 yd | Walked up |
| Fence post (placement 158850), north, west and south | −6261.1, 295.6 | 1.10–1.16 yd | Blocked |
| Fence post further north | −6246.9, 323.0 | 1.11–1.13 yd | Blocked |

The gnome walked onto every ledge a human did up to 1.09 yd, so the step height does not scale with height, but it was blocked from 1.10 yd, at 1.11 to 1.13 yd where a human walks. The step height is therefore the smaller of the constant and the player's own collision height, which is below it only for gnomes (1.0556 yd male, 1.1002 yd female). The compiler nevertheless uses 1.15 yd for every race, a decision taken on 2026-12-13: capping it at the gnome male's height would carve the few objects between 1.0556 and 1.15 yd out of every player's routes, while a gnome meeting one simply jumps.

Neither error is safe. A value too high lets routes climb ledges that block in game; a value too low turns low walkable surfaces such as WMO floors and paving into obstacles.

### Headroom

A position is walkable only if the player's cylinder fits above it. The obstacle pass uses the band from step height to player height above the ground: collision inside `(ground + stepHeight, ground + playerHeight]` within the player's radius blocks the ground, collision up to step height counts as ground, and collision entirely below the ground or above the band is ignored. The terrain under a deck lower than the player's height becomes unwalkable, and the deck itself becomes a walkable layer once the step 1 heightfield replaces the obstacle pass (see [world-features.md](world-features.md#step-1-walkable-surfaces)).

### Speeds

Base run speed was measured in game on 2026-12-13 at 7.0 yd/s (6.99 to 7.02 over 2 s intervals), matching `GetUnitSpeed("player")`. Mount and talent bonuses multiply it: a 40% increase gives 9.8 yd/s, 60% gives 11.2 yd/s.

Speeds are not known to be the same in every build, so each measured speed is recorded with the version it was measured on (`wowf/1.60.1.71346` for the values here) and measured again before the runtime's per-project defaults use them for a new version; queries may pass the character's own speeds, and the data holds none (see [world-features.md](world-features.md#step-2-decisions)).

Search costs are planar distances in yards today, so speed does not affect routes yet. Step 2 of [world-features.md](world-features.md#step-2-costs-in-time-and-liquids) changes costs to seconds; the heuristic then divides the straight-line distance by the fastest speed so that it stays admissible.

### Swimming

The base swim speed is 4.7222218513489 yd/s by `GetUnitSpeed`, 4.737 yd/s by position over one 2 s window at the surface, and 4.70 yd/s on average over six windows underwater (4.67 to 4.75), so one speed serves both (measured 2026-12-15 in Duskwood on WoW Forever). Deep water, where fatigue applies, is swimmable at a time penalty (decided 2026-12-14, see [world-features.md](world-features.md#step-2-decisions)). Lava and slime are compiled as blocking for now. Water too shallow to swim in does not slow the player, so it counts as ground (user, 2026-12-15).

Swimming starts at a depth of 1.52 yd for most characters: 75% of the character's 2.03 yd collision height. Three crossings in each direction at a walk (2.5 yd/s) with a human male, near worldX −9617, worldY 1256 on 2026-12-15, give exported water depths of 1.53, 1.52 and 1.53 yd where swimming started and 1.49, 1.48 and 1.50 yd where it ended. Each reading is taken just after the change, so the true depth lies between the two groups, 1.49 to 1.53 yd. An earlier crossing at a run read 1.56 yd (worldX −10485.4, worldY 699.5), later into the water as expected at that speed. The user had reported 75 to 80% of the height.

The depth should scale with the height, though only a human male has been measured; scaled mounts and size buffs would shift it the same way. By collision height in `wowf/1.60.1.71427`, every playable race and sex is 2.03 yd tall except gnomes (1.06 and 1.10 yd), dwarves (1.61 and 1.53 yd) and female trolls (2.43 yd), so at 75% the depth would be about 0.8 yd for gnomes, 1.15 to 1.2 yd for dwarves and 1.8 yd for female trolls.

A player leaves the water over an object's surface as over terrain: the user walked out of the water up the side of a sunken boat where it is not too steep (zone map position 50.0, 7.8, zone to confirm, believed to be Westfall; 2026-12-15). A player can also jump out of the water onto a surface, as over a fence on the ground (user, 2026-12-15); the jump seems to start from the feet, so the height reached above the water is the normal jump height less the submerged part of the body (user's observation, not measured). By eye, the jump reaches about 0.5 yd above the water (user, 2026-12-15). At the surface only the head and the top of the shoulders are out of the water (user, 2026-12-15), which fits feet about 1.52 yd under, the swim depth. From that depth, 0.5 yd above the water needs a jump of about 2.0 yd, more than the unverified 1.64 yd apex on the ground. A higher launch speed in water would explain it: the commonly cited value is 9.10 yd/s against 7.96 on the ground (from memory, not checked against the client), an apex of 2.14 yd, or about 0.6 yd above the water. Those exits belong with [jumps](#jumping), so until jumps are modeled, routes leave the water only over walkable slopes.

The highest ledge reached from the water so far is about 1.4 yd above it (user, 2026-12-15): at the Stormwind docks (zone map position 23.8, 57.6; near worldX −8662.5, worldY 1309.7) three wooden beams stand in water whose surface is at height 0. By the exported collision mesh `sw_harbor_docks_set0`, their tops are 1.33 yd at the rim to 1.57 yd at the center, 1.79 to 2.05 yd, and 4.35 to 4.58 yd above the water. The player could get onto the lowest only, barely, with what looked like a slight push from the game. The limit is therefore between about 1.3 and 1.8 yd, probably near the low end. It took the user many tries, so this is the extreme, not a height routes should rely on; the height that works every time is lower and not measured. That is higher than the feet seem to rise, so a player seems to be lifted onto an edge somewhat above the feet; whether the same happens on land is to be measured.

With `LibNavMesh.DEBUG` on, `/libnavmesh measure` starts and stops a recorder that samples `UnitPosition`, `IsSwimming` and `GetUnitSpeed` every frame and prints:

- `swimming starts` and `swimming ends`, with the position there, from which the exported terrain and liquid heights give the depth at which a player swims; the heights it prints are always 0, because the client gives addons no player height;
- after every 2 s of one kind of movement at one speed, the planar and 3D rates, `GetUnitSpeed` and the height change, labeled `ground` or `swim`;
- each breath or fatigue timer (`BREATH`, `EXHAUSTION`) starting or stopping, with the position.

To measure:

1. **Swim speed.** Swim straight at the surface for a few windows, then straight underwater at a constant depth; the planar rate at the surface and the 3D rate underwater are the speeds.
2. **Swim depth.** Walk slowly from a gently sloping shore into a still lake, such as Crystal Lake in Elwynn Forest, and out again, several times; report each `swimming starts` and `swimming ends` line.
3. **Fatigue.** Done for the edge, which matches the `deep` bits (see [Inputs Found](world-features.md#inputs-found)): swimming back out of deep water prints a second `EXHAUSTION starts`, when the bar begins to refill, and `EXHAUSTION stops` when it is full. The bar lasts about 60 s, then the player loses about 20% of maximum health every 2 s (timed by the user, 2026-12-15), so death follows about 10 s later. At the base swim speed that is about 283 yd of deep water unharmed and about 330 yd at most. The bar refills faster than it drains: about 2.5 s after roughly 10 s of fatigue.

## Jumping

Jumps are not modeled yet; the rules and their data are planned in [world-features.md](world-features.md#jumps-and-drops).

### Measurements

- **Reach on flat ground**: about 5.8 yd at base run speed, measured in game on 2026-12-13. A script recorded the player's position every frame and printed the distance from leaving the ground to landing: 17 jumps read 5.73 to 5.87 yd, mean about 5.79. The 0.07 yd spread is one frame of movement, so the true value is near the mean rather than the maximum.
- **Height**: very close to the height of the fence around Princess's pen at the Brackwell Pumpkin Patch in Elwynn Forest, which players hop over. That fence's collision mesh in the export gives a first estimate, to confirm in game.

### Ballistics

The commonly cited constants, not yet verified against the client, agree with the measured reach:

| Quantity | Value | Formula |
| --- | --- | --- |
| Gravity `g` | 19.29 yd/s² (TrinityCore: 19.2911) | |
| Launch speed `v` | 7.96 yd/s | |
| Time to apex | 0.413 s | `v / g` |
| Airtime on flat ground | 0.825 s | `2v / g` |
| Apex height | 1.64 yd | `v² / 2g` |
| Reach at 7.0 yd/s | 5.77 yd | `airtime × speed` |
| Reach at +40% (9.8 yd/s) | 8.1 yd | |
| Reach at +60% (11.2 yd/s) | 9.2 yd | |

Airtime does not depend on horizontal speed, so reach scales linearly with it. The apex is a second estimate of the jump height, to compare with the Brackwell fence. Jumping up a ledge of height `h` shortens the airtime to the time the body is above `h` on the way down, so reach onto a ledge is less than on flat ground.

### Rules

- **Step**: a rise up to the step height is ordinary walking in both directions.
- **Jump up**: a rise above the step height and up to the jump height is passable both ways, upward by jumping.
- **Drop**: a rise above the jump height is passable only downward, within the chosen fall limit.
- **Jump over**: an obstacle whose top is below the jump height above the ground on both sides, and whose depth along the move fits in a jump's reach, is passable both ways.

Jumps and drops should cost more than walking the same distance, so routes do not use them for trivial gains.

## Falling

Falls of up to 13 yd do no damage, and a fall of about 65 yd costs about 99% of a character's health. Rogues with Safe Fall and druids with Feline Grace get 17 yd more on both thresholds. These figures come from player experience; confirm them in game.

| Drop height | Without the perks | With Safe Fall or Feline Grace |
| --- | --- | --- |
| Up to 13 yd | No damage | No damage |
| 13 to 30 yd | Damage | No damage |
| 30 to 65 yd | Heavy damage | Damage |
| Over 65 yd | Fatal or nearly so | Heavy damage, up to about 82 yd |

Skyborne have the racial Walk on Air, which acts like a slow fall; its effect on these thresholds is still to measure in game, and it belongs with Safe Fall and Feline Grace as a per-query perk. Drops up to 13 yd are safe for everyone and can be compiled as plain one-way moves; storing a bucket per drop, about 2 bits, would let a query pick its limit at runtime.

## Still to Measure

- Jump height, at the Brackwell fence.
- Jump reach onto ledges of known height, to check the ballistic model.
- Swim depth of a gnome, dwarf or female troll, with `/libnavmesh measure`, to check that it scales with height (see [Swimming](#swimming)). Optional: one depth serves everyone.
- Whether a player jumping on land is also lifted onto ledges higher than the feet rise, as seems to happen from the water (see [Swimming](#swimming)).
- Safe fall thresholds, with and without the perks, and Walk on Air.
- The 50° slope limit against the client.
