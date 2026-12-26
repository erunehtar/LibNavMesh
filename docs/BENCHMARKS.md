# Benchmarks

Dated measurements of the library, oldest first: search speed, memory per query, initial footprint and data size on disk, with what changed between them. The routes are the benchmark routes `stormwind-blackrock`, `stratholme-thandol` and `plaguelands-stranglethorn`, measured with the tools in `tools/benchmarks/`. Terms such as leaf, cell map, portal, entrance, edge and hub are defined in the [glossary](GLOSSARY.md). Entries with their full measurements up to 2026-12-13 are in the Git history of `docs/path-search-optimization.md`.

## What Made the Search Fast (2026-12-11 to 2026-12-13)

From 3,030 ms to 91 ms for stormwind-blackrock on terrain-only data, 2026-12-11 to 2026-12-13:

- **The cluster graph** (3,030 to about 160 ms). With a straight-line heuristic, A\* over the leaves floods every dead end, because mountains make routes about three times longer than the straight line. Clusters of 32 cells were the best balance: 16 enlarge the abstract search, 64 the endpoint floods and refinement.
- **Reachability hubs** (226 s to 38 ms for an unreachable destination). No group of entrances dominates, so one "main component" would not do; 16 hubs prove most answers before the search, at 8 bytes per entrance, or 20 with a pair of masks per fall tier.
- **Portals instead of triangle centroids.** Centroids of large merged leaves distort costs so much that the search chose a wrong corridor.
- **Entrances group only mutually reachable portals,** which costs more entrances than grouping by position, but loses no connection next to steep terrain.
- **Pulling tight, what did not help:** walking only the part of a trial line near the corner (the final check then failed too often, 5% more instructions), trying places past the middle of the range (no clear gain), and testing first where the last line was blocked (2% fewer, for 50 lines of code).
- **A second smoothing pass with a short look-ahead.** Trying the next 32 waypoints instead of every later one takes a third fewer instructions for smoothing on stormwind-blackrock, for the same travel time on 12,769 test routes.
- **Straight-line hops.** Most hops need no portal search; that removed about two thirds of them for routes about 0.1% longer.
- **Reading packed data in place,** with as few C calls and table allocations as possible: search leaves are arrays, portal lists are shared per query, an expanded node is marked by negating its cost, and the heap push is inlined in the two hottest loops. Relaxing edges inline instead of through a closure, and caching cluster blocks per query, cut the cluster search by about a quarter.

## In-Game Operation Costs (2026-12-12)

A temporary debug command (since removed) timed single operations in game, about one million of each, and reported nanoseconds per operation over an empty loop. Results, net of the loop:

| Operation | In game | Desktop Lua 5.1 |
| --- | --- | --- |
| `j % 7`, `array[j]`, `record.field`, `weak[record]` | 4–12 ns | 4–8 ns |
| `(j - j % 7) / 7`, `j < 100 and j or 100` | 13–15 ns | 5–10 ns |
| `hash[key]`, key about 1e9 (hash part) | 24 ns | 16 ns |
| `2 ^ (j % 8)` | 26 ns | 16 ns |
| Lua function call | 44 ns | 15 ns |
| `sqrt`, `floor`, `min`, `bit.band` | 45–53 ns | 17–23 ns |
| `byte(s, j)` | 62 ns | 33 ns |
| `byte(s, j, j + 3)` and decode | 116 ns | 56 ns |
| New three-element table | 189 ns | 172 ns |
| Number-to-string key `(j % 64) .. "_31"` and lookup | 291 ns | 227 ns |

Every C function call, and every Lua function call, costs about four to five table reads in game; the gap is larger than on the desktop. Hot code should avoid `floor`, `min`, `max`, `abs` and small helper calls, decode each packed value once, and never build string keys. Packed strings use 1 byte per byte, against 16 bytes per array value and about 40 per hash entry, so tables are only worth it for small or query-scoped data.

## Phase Breakdown (2026-12-13)

Shares of a warm query, measured on terrain-only data, before walkable surfaces and water; measure again before tuning:

| Phase | stormwind-blackrock | stratholme-thandol |
| --- | --- | --- |
| Query, median | 87 ms | 152 ms |
| Endpoint floods | 9% | 11% |
| Cluster search, about 6 µs per expansion | 56% | 37% |
| Portal searches of hops that no straight line walks | 25% | 31% |
| Greedy smoothing pass | 3% | 4% |
| Exhaustive smoothing pass | 6% | 16% |
| Verification, straight-line checks, the rest | 1% | 2% |

It was taken by wrapping the phase functions with `debug.setupvalue`, found by searching upvalues recursively from `FindPathCore`. `os.clock` ticks in whole milliseconds on Windows, so use means, not medians, for phases shorter than that.

## Cleanup (2026-12-16)

Before and after the cleanup of the library, compiler and tools. Desktop Lua 5.1; each time is the range of three alternating rounds of `measure.lua`:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock, 77 points | 245 to 267 ms, 20.65 MiB | 245 to 246 ms, 20.65 MiB |
| stratholme-thandol, 132 points | 371 to 391 ms, 28.89 MiB | 364 to 367 ms, 28.89 MiB |
| plaguelands-stranglethorn, 336 points | 1,611 to 1,615 ms, 85.60 MiB | 1,599 to 1,709 ms, 85.60 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 86.8 / 114.0 / 5.0 MiB | 85.1 / 111.7 / 4.9 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 225.8 / 295.1 / 12.2 MiB | 221.0 / 289.1 / 11.9 MiB |
| Disk, all data | 533.1 MiB | 521.9 MiB |

- **Search speed and memory are unchanged.** The 1,709 ms is the first of the three rounds; the other two took 1,599 and 1,600 ms.
- **Footprint and disk shrink by about 2%,** because layer pieces no longer store heights, which only the removed `worldZ` of endpoints read.
- **Routes are identical,** to the last digit of every waypoint, on 3,000 random queries per map up to 1,200 yd, the three benchmark routes and the Blackrock Mountain ramp.
- Not measured in game.

## Compressed Tile Files (2026-12-16)

Packed fields are stored as zlib data in Base64 instead of escaped Lua strings, and decoded by `RegisterTile` as each tile loads. Desktop Lua 5.1, the medians of three alternating rounds before and after, on a busier machine than the other figures:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock | 289 to 302 ms, 20.65 MiB | 275 to 299 ms, 20.65 MiB |
| stratholme-thandol | 419 to 448 ms, 28.89 MiB | 416 to 462 ms, 28.89 MiB |
| plaguelands-stranglethorn | 1,890 to 2,019 ms, 85.60 MiB | 1,822 to 1,975 ms, 85.60 MiB |
| Initial footprint, Azeroth | 84.9 MiB | 85.0 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 221.0 / 289.1 / 11.9 MiB | 52.4 / 71.5 / 3.3 MiB |
| Disk, all data | 521.9 MiB | 127.2 MiB |
| Loading all three maps | 4,657 to 5,483 ms | 2,499 to 2,605 ms |

- **The data is the same:** every field of all 1,754 tiles decodes to its former bytes, so search speed and memory differ only by noise. The footprint grows by under 0.1 MiB, for the decoding code.
- **Confirmed working in game,** where the client's own decoder does the work; load time there was not measured.

## Slides Instead of Walkable Steep Ground (2026-12-18)

Steep ground is absent from the data, and the ways down it are [slides](PATH_SEARCH.md#slides). Desktop Lua 5.1, with the default fall limit; each time is the range of the medians of three alternating rounds of `measure.lua`:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock, 77 and 81 points | 246 to 248 ms, 20.65 MiB | 227 to 229 ms, 18.65 MiB |
| stratholme-thandol, 132 and 175 points | 361 to 364 ms, 28.89 MiB | 354 to 358 ms, 26.74 MiB |
| plaguelands-stranglethorn, 336 and 405 points | 1,598 to 1,610 ms, 85.60 MiB | 1,566 to 1,584 ms, 82.04 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 84.9 / 111.7 / 4.9 MiB | 62.2 / 78.6 / 2.9 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 52.4 / 71.5 / 3.3 MiB | 32.1 / 40.1 / 1.3 MiB |
| Disk, all data | 127.2 MiB | 73.5 MiB |

- **Every axis improves.** Searches are 2 to 8% faster and allocate 4 to 10% less.
- **The data shrinks by 42%,** because a triangle's uphill direction is no longer stored: `fineTriangles` falls from 35,749 to 3,528 bytes per tile on Azeroth, while `slides` adds 3,243.
- **Routes change on purpose.** On 3,400 to 3,800 random queries per map that had a route before, 5% (2991) to 9% (Azeroth) have none under the default limit, and the rest take 5% (2991), 13% (Azeroth) and 20% (Kalimdor) more travel time in total. Between flight points, 2% have none, and the rest take 2% (Azeroth) and 8% (Kalimdor) longer.
- **No route failed verification,** on 2,000 random queries per map with the default limit and 3,000 per map with each of the limits 20, 30, 65 and 82 yd.
- **In game,** see the [reference](#in-game-reference-2026-12-18) below. The version before the change was not measured there.

## In-Game Reference (2026-12-18)

The figures to compare later in-game measurements with, taken with [slides](#slides-instead-of-walkable-steep-ground-2026-12-18) in place but before the [clearance](#clearance-from-obstacles-2026-12-18); they replace all earlier in-game figures. Each is taken over 12 synchronous `FindPath` calls, 3 seconds apart:

| Route | Median | Slowest | Desktop | Ratio |
| --- | --- | --- | --- | --- |
| stormwind-blackrock | 424 ms | 433 ms | 228 ms | 1.86 |
| stratholme-thandol | 671 ms | 694 ms | 355 ms | 1.89 |
| plaguelands-stranglethorn | 2,903 ms | 3,018 ms | 1,571 ms | 1.85 |

The initial footprint with all three maps loaded is 144.0 MiB, by `GetAddOnMemoryUsage` right after a reload; the desktop footprints of the three maps add up to 143.7 MiB.

The times were measured with this macro, with each route's coordinates. Line 12 is the result: the count, the median, the slowest, and an error code or nil:

```text
/run local t,d={},debugprofilestop C_Timer.NewTicker(3,function()local s,_,e=d(),LibStub("LibNavMesh").FindPath({mapID=0,worldX=-9143.166,worldY=376.158},{mapID=0,worldX=-7952.633,worldY=-1139.558})t[#t+1]=d()-s sort(t)print("SB",#t,t[6],t[#t],e)end,12)
```

## Clearance From Obstacles (2026-12-18)

The compiler keeps routes twice the player's radius from obstacles [where there is room](WORLD_FEATURES.md#clearance). Desktop Lua 5.1; each time is the median of the medians of eight rounds of `measure.lua`, with the range in parentheses, and the order of before and after swapped every round:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock, 81 points | 228 ms (225 to 248), 18.65 MiB | 233 ms (225 to 248), 18.45 MiB |
| stratholme-thandol, 175 and 183 points | 361 ms (354 to 384), 26.74 MiB | 367 ms (356 to 386), 26.89 MiB |
| plaguelands-stranglethorn, 405 and 446 points | 1,598 ms (1,561 to 1,699), 82.04 MiB | 1,647 ms (1,621 to 1,720), 83.24 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 62.2 / 78.6 / 2.9 MiB | 61.8 / 77.7 / 2.9 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 32.1 / 40.1 / 1.3 MiB | 31.9 / 39.8 / 1.3 MiB |
| Disk, all data | 73.5 MiB | 73.0 MiB |

- **The longest search is about 3% slower,** in seven of the eight rounds. The other two are 2% slower by their medians, which is within the noise. Two searches allocate 1% more. Both are the price of the clearance: routes have more points, and more ground cells carry a mask, 9% more bytes of `groundMasks` per tile on Azeroth.
- **Footprint and disk shrink by about 1%,** because the dropped floors leave fewer layer pieces and links.
- **Routes keep clear.** The stormwind-blackrock route spends 18 yd within 0.75 yd of collision instead of 55.
- **Travel takes 0.1 to 0.2% longer** in total, over about 12,770 random and flight point routes on the three maps. One of them has no route anymore, and 10 take over 5% and 3 s longer.
- **Routes have more small kinks,** where they turn left and right within a few yards: 18 to 39% more, depending on the set of routes.
- **Compiling the three maps takes 5 min 51 s** instead of 3 min 46 s.
- Not measured in game.

## Straighter Corners (2026-12-20)

Two changes against small left and right kinks. A segment may step between the ground and a layer piece, or between two pieces, wherever they touch, other than at the tile's [link gaps](NAVMESH_COMPILER.md#linkgaps); before, it could only do so at the one point stored per link. And the corners that smoothing leaves are [pulled tight](PATH_SEARCH.md#smoothing-and-verification) instead of staying where the search passed. Desktop Lua 5.1; each time is the median of the medians of eight rounds of `measure.lua`, with the range in parentheses, and the order of before and after swapped every round:

| Axis | Before | After |
| --- | --- | --- |
| stormwind-blackrock, 81 and 59 points | 241 ms (234 to 245), 18.45 MiB | 334 ms (316 to 348), 18.20 MiB |
| stratholme-thandol, 183 and 164 points | 380 ms (363 to 390), 26.89 MiB | 476 ms (451 to 502), 26.35 MiB |
| plaguelands-stranglethorn, 446 and 398 points | 1,722 ms (1,641 to 1,740), 83.24 MiB | 1,548 ms (1,528 to 1,588), 77.33 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 61.8 / 77.7 / 2.9 MiB | 62.2 / 79.0 / 2.9 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 31.9 / 39.8 / 1.3 MiB | 32.2 / 40.5 / 1.3 MiB |
| Disk, all data | 73.0 MiB | 74.0 MiB |

- **Short and medium searches are slower, the longest is faster:** 39% and 25% more time, and 10% less. The time goes to pulling tight, which adds 20 million Lua instructions to the 46 million of a search on stormwind-blackrock. The second smoothing pass now looks only 32 waypoints ahead, which saves more the longer the route is.
- **Routes have 72% fewer small kinks** other than at slides: 31,832 before, 21,370 with the crossings alone and 9,013 with both, over 12,769 random and flight point routes on the three maps. Those left lie at about 620 places that many of the routes share.
- **Travel is 0.8 to 1.3% faster** in total, depending on the set of routes. No route is lost, and none is more than 1.5 s slower.
- **Searches allocate 1 to 7% less.**
- **Footprint and disk grow by up to 2%,** the price of `linkGaps`: 499 bytes per tile on Azeroth and 1,299 on Kalimdor.
- **In game,** stormwind-blackrock takes 593 ms (median of 12, slowest 612), stratholme-thandol 861 ms (slowest 895) and plaguelands-stranglethorn 2,709 ms (slowest 2,825), against 424, 671 and 2,903 ms in the [reference](#in-game-reference-2026-12-18), which predates the clearance.

## Search Speed Baseline (2026-12-20)

The starting point of the work on search speed, with the library and data of the [straighter corners](#straighter-corners-2026-12-20); nothing changed. Desktop Lua 5.1; each time is the median of the medians of eight rounds of `measure.lua`, with the range in parentheses:

| Axis | Baseline |
| --- | --- |
| stormwind-blackrock, 59 points | 335 ms (313 to 374), 18.20 MiB |
| stratholme-thandol, 164 points | 476 ms (446 to 520), 26.35 MiB |
| plaguelands-stranglethorn, 398 points | 1,547 ms (1,447 to 1,705), 77.33 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 62.2 / 79.0 / 2.9 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 32.2 / 40.5 / 1.3 MiB |
| Disk, all data | 74.0 MiB |

Where the instructions go, by [`profile.lua`](PATH_SEARCH_OPTIMIZATION.md#measuring), as a share of each query's Lua instructions:

| Phase | stormwind-blackrock (76.7 M) | stratholme-thandol (112.2 M) | plaguelands-stranglethorn (347.4 M) |
| --- | --- | --- | --- |
| Pulling tight | 32% | 28% | 27% |
| Exhaustive smoothing | 18% | 23% | 20% |
| Cluster search | 16% | 9% | 18% |
| Hop portal searches | 14% | 15% | 14% |
| Assembly | 8% | 11% | 10% |
| Greedy smoothing | 5% | 7% | 8% |
| Endpoint floods | 4% | 3% | 1% |
| Verification and the rest | 3% | 3% | 3% |

- **Segment tests are 57 to 62% of all instructions,** run by pulling tight, both smoothing passes, assembly and verification.
- **Most memory goes to the searches and assembly:** on plaguelands-stranglethorn, the hop portal searches allocate 28.5 MiB, the cluster search 20.4 MiB and assembly 14.6 MiB.
- **Routes shrink a lot after the search:** on stormwind-blackrock, 1,282 search nodes become 1,541 assembled points, then 88, 63 and 59 after the two smoothing passes and pulling tight.
- **Route quality,** by `quality.lua` over the 12,770 queries in `tools/benchmarks/queries/`: one query has no route, and there are 9,013 small kinks other than at slides.
- Not measured in game; the figures there are those of the [straighter corners](#straighter-corners-2026-12-20).

## Faster Segment Tests (2026-12-20)

Stage 1 of the work on search speed: the segment tests do the same work with fewer instructions, and routes are byte-identical to the [baseline](#search-speed-baseline-2026-12-20). The ground walk reads each leaf's triangle codes from the tile instead of creating search leaves, tests a second triangle only next to a diagonal, keeps the tile's fields while it stays on the tile and walks the mask inline. The walk over the ground and layer pieces keeps the cell's state from sample to sample and locates a sample from scratch only when it leaves the cell. A query remembers the last walkable segment from each route point, which replaces the leg cache of pulling tight, and verification walks each segment once while measuring it. Desktop Lua 5.1; each time is the median of the medians of eight alternating rounds of `measure.lua`, with the range in parentheses:

| Axis | Baseline | Faster segment tests | Baseline in game | Faster segment tests in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 59 points | 334 ms (315 to 354), 18.20 MiB | 284 ms (280 to 300), 17.38 MiB | 593 ms (slowest 612) | 494 ms (slowest 511) |
| stratholme-thandol, 164 points | 475 ms (451 to 502), 26.35 MiB | 397 ms (392 to 421), 26.42 MiB | 861 ms (slowest 895) | 698 ms (slowest 720) |
| plaguelands-stranglethorn, 398 points | 1,544 ms (1,504 to 1,689), 77.33 MiB | 1,297 ms (1,279 to 1,351), 77.04 MiB | 2,709 ms (slowest 2,825) | 2,255 ms (slowest 2,338) |
| Initial footprint, Azeroth / Kalimdor / 2991 | 62.2 / 79.0 / 2.9 MiB | 62.2 / 79.0 / 2.9 MiB | | |
| Disk, all data | 74.0 MiB | 74.0 MiB | | |

In game, each time is the median of 12 synchronous calls with the [macro](#in-game-reference-2026-12-18); the baseline's are those of the [straighter corners](#straighter-corners-2026-12-20).

Lua instructions per query, by [`profile.lua`](PATH_SEARCH_OPTIMIZATION.md#measuring):

| Phase | stormwind-blackrock | stratholme-thandol | plaguelands-stranglethorn |
| --- | --- | --- | --- |
| Whole query | 76.7 → 61.4 M | 112.2 → 87.8 M | 347.4 → 276.9 M |
| Pulling tight | 24.2 → 16.4 M | 31.9 → 21.8 M | 92.9 → 62.7 M |
| Exhaustive smoothing | 13.6 → 8.9 M | 26.2 → 17.7 M | 68.9 → 47.4 M |
| Greedy smoothing | 4.0 → 2.6 M | 8.3 → 4.6 M | 27.1 → 14.7 M |
| Verification | 1.5 → 0.5 M | 2.5 → 0.8 M | 7.5 → 2.5 M |

- **Searches are 15 to 17% faster,** from 20 to 22% fewer instructions. Segment tests fall from 57 to 62% of the instructions to 46 to 51%.
- **Allocation falls by 4.5% on stormwind-blackrock and 0.4% on plaguelands-stranglethorn, and grows by 0.3% on stratholme-thandol:** segment tests no longer create search leaves, but the remembered segments take two tables per query. Remembering every segment tested, rather than the last one from each point, saved 1% more instructions but allocated up to 0.5 MiB more, so it was not kept.
- **Footprint and disk are unchanged.**
- **Routes are byte-identical** to the baseline on the three benchmark routes and over the 12,770 queries of `quality.lua`.
- **In game, searches are 17 to 19% faster.** That is 1.74 to 1.76 times the desktop times, against 1.75 to 1.81 before, as the change also removes Lua and C calls, which cost more in game.

## Stored Hop Paths (2026-12-20)

Stage 2 of the work on search speed: the compiler stores the straightened path of every edge of the cluster graphs in [`clusterPaths`](NAVMESH_COMPILER.md#cluster-paths), and a query follows the stored path of each hop instead of searching the cluster's portal graph again. The compiler places crossings and tests segments exactly as the runtime does, and walks a step between two crossings over its leaf's samples as route assembly does, so a stored path passes the runtime's checks; a hop whose path is missing, or fails them, falls back to the portal search. Desktop Lua 5.1; each time is the median of the medians of eight alternating rounds of `measure.lua`, with the range in parentheses:

| Axis | Faster segment tests | Stored hop paths | Faster segment tests in game | Stored hop paths in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 59 and 68 points | 270 ms (268 to 275), 17.38 MiB | 188 ms (187 to 190), 7.36 MiB | 494 ms (slowest 511) | 346 ms (slowest 371) |
| stratholme-thandol, 164 and 165 points | 377 ms (375 to 381), 26.42 MiB | 238 ms (238 to 241), 8.85 MiB | 698 ms (slowest 720) | 447 ms (slowest 474) |
| plaguelands-stranglethorn, 398 and 391 points | 1,236 ms (1,229 to 1,262), 77.04 MiB | 842 ms (838 to 856), 33.53 MiB | 2,255 ms (slowest 2,338) | 1,552 ms (slowest 1,626) |
| Initial footprint, Azeroth / Kalimdor / 2991 | 62.2 / 79.0 / 2.9 MiB | 110.7 / 135.2 / 4.6 MiB | | 250 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 32.2 / 40.5 / 1.3 MiB | 45.3 / 55.9 / 1.7 MiB | | |
| Disk, all data | 74.0 MiB | 102.9 MiB | | |

In game, each time is the median of 12 synchronous calls with the [macro](#in-game-reference-2026-12-18); the earlier figures are those of the [faster segment tests](#faster-segment-tests-2026-12-20). The footprint is `GetAddOnMemoryUsage` right after a reload.

Lua instructions per query, by [`profile.lua`](PATH_SEARCH_OPTIMIZATION.md#measuring):

| Phase | stormwind-blackrock | stratholme-thandol | plaguelands-stranglethorn |
| --- | --- | --- | --- |
| Whole query | 61.4 → 45.7 M | 87.8 → 61.0 M | 276.9 → 202.0 M |
| Hop portal searches | 10.9 → 0 M | 16.5 → 0 M | 47.7 → 1.0 M |
| Stored hop paths | 0 → 0.06 M | 0 → 0.08 M | 0 → 0.22 M |
| Stored path tests | 0 → 0.47 M | 0 → 0.85 M | 0 → 2.43 M |
| Assembly | 5.6 → 0.5 M | 11.8 → 0.2 M | 31.9 → 0.7 M |
| Greedy smoothing | 2.6 → 1.1 M | 4.6 → 1.5 M | 14.7 → 5.9 M |
| Exhaustive smoothing | 8.9 → 10.1 M | 17.7 → 19.1 M | 47.4 → 50.6 M |
| Pulling tight | 16.4 → 16.6 M | 21.8 → 23.9 M | 62.7 → 68.9 M |
| Verification | 0.5 → 0.5 M | 0.8 → 0.9 M | 2.5 → 2.5 M |

- **Searches are 30 to 37% faster** on the desktop and 30 to 36% faster in game, from 26 to 31% fewer instructions. The hop portal searches, 17 to 19% of the instructions before, are gone except where a stored path is missing or fails, and the assembled route falls from 1,541 to 242 points on stormwind-blackrock. That is 1.84 to 1.88 times the desktop times in game, against 1.74 to 1.76 before, as the work left is mostly segment tests.
- **Allocation falls by 57 to 67%,** since the hop searches no longer create search leaves and nodes.
- **Following a stored path costs 1.0 to 1.4% of the instructions,** almost all of it testing the path's segments before it is taken, 148 to 690 tests per route, since stored positions are rounded and the entrances' surfaces are only chosen at runtime. `profile.lua` now reports these tests as their own phase; before, it counted them as verification.
- **Exhaustive smoothing and pulling tight take 6 to 9% more instructions together,** while greedy smoothing takes 58 to 66% fewer: the assembled route has far fewer points, farther apart, so each segment test walks further. Verification is unchanged, one test per route segment.
- **The initial footprint grows by 48.5 MiB on Azeroth (78%) and 56.2 MiB on Kalimdor (71%), and the data on disk by 28.9 MiB (39%).** This is the price of the change: `clusterPaths` takes 69,143 decoded bytes per tile on Azeroth, three times `clusterGraph`, and every tile is loaded in full. In game, the addon takes 250 MiB with all three maps loaded.
- **Routes are as good or better.** On the 12,770 queries of `quality.lua`, no route is lost or gained; the total travel time is 0.998 to 0.999 of before on every set, the median ratio 1.000 and the worst single route 1.147. Judged in game, the routes are the best so far.
- **Stored paths are used almost everywhere.** The compiler leaves 0.7% of the edges without a path, and 0.3 to 0.8% of the stored paths followed fall back at runtime, on random queries; all of them involve layer pieces, from rounding stored positions to 1/64 of a sample.

## Slide Anchors in Stored Paths (2026-12-20)

A correctness fix to the [stored hop paths](#stored-hop-paths-2026-12-20). The compiler's straightening could drop a slide's mouth when a straight line to its landing was walkable, so a path into a slide no longer took it: the edge was priced as that walk, and the runtime, which ends a hop into a slide at its mouth, joined the last stored point to the mouth with a segment that was never tested. Straightening now keeps every slide's mouth and landing and never cuts across them (see [Straightened Lengths](WORLD_FEATURES.md#straightened-lengths)). The library is unchanged; only the data was recompiled. Desktop Lua 5.1; each time is the median of the medians of eight alternating rounds of `measure.lua`, with the range in parentheses:

| Axis | Stored hop paths | Slide anchors | Stored hop paths in game | Slide anchors in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 68 and 65 points | 187 ms (185 to 189), 7.36 MiB | 187 ms (186 to 189), 7.40 MiB | 346 ms (slowest 371) | 350 ms (slowest 369) |
| stratholme-thandol, 165 and 165 points | 238 ms (237 to 242), 8.85 MiB | 238 ms (237 to 241), 8.85 MiB | 447 ms (slowest 474) | 453 ms (slowest 477) |
| plaguelands-stranglethorn, 391 and 389 points | 849 ms (841 to 852), 33.53 MiB | 841 ms (834 to 853), 33.33 MiB | 1,552 ms (slowest 1,626) | 1,575 ms (slowest 1,614) |
| Initial footprint, Azeroth / Kalimdor / 2991 | 110.7 / 135.2 / 4.6 MiB | 111.5 / 136.1 / 4.6 MiB | | |
| Disk, Azeroth / Kalimdor / 2991 | 45.3 / 56.0 / 1.7 MiB | 45.4 / 56.1 / 1.7 MiB | | |
| Disk, all data | 103.0 MiB | 103.3 MiB | | |

In game, each time is the median of 12 synchronous calls with the [macro](#in-game-reference-2026-12-18), on another day than the stored hop paths' figures.

- **Search speed is unchanged on the desktop,** within 1% on every route, and the instructions per query are the same within 0.8% by `profile.lua`. On plaguelands-stranglethorn, one of the two hops that fell back to the portal search now follows its stored path. In game the three routes took 1 to 1.5% longer, in the same direction on all three but within the spread between game sessions.
- **Allocation is unchanged,** within 0.6% either way.
- **The footprint grows by 0.8 MiB on Azeroth and 0.9 MiB on Kalimdor, and the data on disk by 0.3 MiB.** Paths keep the two points of every slide they take, so the stored path points grow by 1.7%, and edges near slides are priced higher, so 0.6% more edges survive pruning.
- **Routes are as good or better.** On the 12,770 queries of `quality.lua`, no route is lost or gained, and the total travel time is 0.9999 to 1.0001 of before on every set. The best route is 0.601 of its time before, a random one on 2991, and on Kalimdor one drops from 48.6 to 35.3 s by walking straight where the old route took four slides it had priced too cheaply; the worst is 1.040, an 18 s route that now reaches a slide's mouth. Small kinks other than at slides rise from 5,507 to 5,745 on the Kalimdor taxi set, all at one place in Felwood where 238 routes now take a real slide across a strip of terrain just over 50°; the kink is the turn onto the slide. Judged in game, the routes are right.
- **Not every fallback was from rounding,** as the stored hop paths' entry assumed. Of the two on the benchmark routes, the one on plain ground was this defect; the other is a layer-piece segment that grazes an edge within the 1/64-sample rounding of stored positions, and remains.

## Exact Ties in Stored Paths (2026-12-21)

A correctness fix to the [stored hop paths](#stored-hop-paths-2026-12-20). The last fallback on the benchmark routes, a layer-piece segment in Stranglethorn, was not from rounding: stored points lie on the half-sample grid, and that segment runs exactly through the corner of four samples, one of them off the piece. The sample walk checks one of the two side samples there, and which one depends on how rounding breaks the tie: the compiler's walk passed, the game's failed. The compiler now finds a segment that runs exactly through a sample corner or along a sample line, in integers on that grid, and keeps it only if it passes whichever way each tie breaks, in the layer-piece walk and in the ground's masked cells (see [Straightened Lengths](WORLD_FEATURES.md#straightened-lengths)). The library is unchanged; only the data was recompiled. Desktop Lua 5.1; each time is the median of the medians of eight alternating rounds of `measure.lua`, with the range in parentheses:

| Axis | Slide anchors | Exact ties | Slide anchors in game | Exact ties in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 65 and 65 points | 188 ms (186 to 194), 7.40 MiB | 188 ms (187 to 195), 7.40 MiB | 350 ms (slowest 369) | 346 ms (slowest 362) |
| stratholme-thandol, 165 and 165 points | 238 ms (236 to 243), 8.85 MiB | 237 ms (235 to 239), 8.84 MiB | 453 ms (slowest 477) | 440 ms (slowest 466) |
| plaguelands-stranglethorn, 389 and 391 points | 842 ms (832 to 853), 33.33 MiB | 832 ms (828 to 849), 32.94 MiB | 1,575 ms (slowest 1,614) | 1,540 ms (slowest 1,579) |
| Initial footprint, Azeroth / Kalimdor / 2991 | 111.5 / 136.1 / 4.6 MiB | 112.6 / 137.9 / 4.7 MiB | | 255 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 45.4 / 56.1 / 1.7 MiB | 45.7 / 56.6 / 1.7 MiB | | |
| Disk, all data | 103.3 MiB | 104.1 MiB | | |

In game, each time is the median of 12 synchronous calls with the [macro](#in-game-reference-2026-12-18), on another day than the slide anchors' figures, and the footprint is the addon's memory after a fresh load.

- **Search speed is unchanged on the desktop** on stormwind-blackrock and stratholme-thandol, and 1.1% faster on plaguelands-stranglethorn, whose last hop that fell back to the portal search now follows its stored path. In game the three routes took 1 to 3% less time, within the spread between game sessions.
- **Allocation is unchanged,** except 1.2% less on plaguelands-stranglethorn, for the same reason.
- **The footprint grows by 1.1 MiB on Azeroth and 1.8 MiB on Kalimdor, and the data on disk by 0.8 MiB.** Ties are common, not rare: a step between two diagonal sample centers always runs through a corner. Many such segments had passed only because the compiler's rounding happened to check the held side, so stored path points grow by 1.4% on Azeroth and 1.8% on Kalimdor, and edges priced higher survive pruning more often, 0.9% more on Azeroth and 1.5% on Kalimdor.
- **No fallback remains on the benchmark routes:** all 79, 78 and 242 hops between entrances follow their stored paths.
- **Routes are unchanged in quality.** On the 12,770 queries of `quality.lua`, no route is lost or gained, and the total travel time is 0.9998 to 1.0000 of before on every set. Small kinks other than at slides fall on four sets, from 5,745 to 5,668 on the Kalimdor taxi set and from 2,211 to 2,024 on the Azeroth taxi set, and rise from 291 to 305 on 2991. The worst route is 1.096 of its time before, a 22 s random one on Azeroth through the same entrances: its stored path changed, and smoothing, which only joins route points, now keeps 7 points where it kept 3, although the old 3-point route is still walkable; the others are at most 1.026. Judged in game, the routes are right.

## Shorter Look-Ahead (2026-12-21)

Stage 3 of the work on search speed, first step: the second [smoothing](PATH_SEARCH.md#smoothing-and-verification) pass looks 16 waypoints ahead instead of 32. Nearly all its work is failed tries: every waypoint it keeps first tests each farther one in the look-ahead, so its cost grows with the look-ahead, not with what it finds. Over the 12,770 queries of `quality.lua`, 99% of its skips reach 8 waypoints or fewer and none more than 18. The data is unchanged. Desktop Lua 5.1; each time is the median of the medians of eight alternating rounds of `measure.lua`, with the range in parentheses:

| Axis | Exact ties | Look-ahead 16 | Exact ties in game | Look-ahead 16 in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 65 and 65 points | 188 ms (187 to 191), 7.40 MiB | 172 ms (171 to 173), 7.40 MiB | 346 ms (slowest 362) | 318 ms (slowest 334) |
| stratholme-thandol, 165 and 165 points | 236 ms (234 to 237), 8.84 MiB | 207 ms (206 to 209), 8.84 MiB | 440 ms (slowest 466) | 388 ms (slowest 413) |
| plaguelands-stranglethorn, 391 and 391 points | 829 ms (825 to 842), 32.94 MiB | 746 ms (742 to 757), 32.94 MiB | 1,540 ms (slowest 1,579) | 1,387 ms (slowest 1,439) |
| Initial footprint, Azeroth / Kalimdor / 2991 | 112.6 / 137.9 / 4.7 MiB | 112.6 / 137.9 / 4.7 MiB | 255 MiB, all three | 255 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 45.7 / 56.6 / 1.7 MiB | 45.7 / 56.6 / 1.7 MiB | | |
| Disk, all data | 104.1 MiB | 104.1 MiB | | |

In game, each time is the median of 12 synchronous calls with the [macro](#in-game-reference-2026-12-18), and the footprint is the addon's memory after a fresh load.

- **Searches are 8 to 12% faster,** on the desktop and in game alike: 8.5, 12.1 and 10.0% on the desktop, and 8, 12 and 10% in game. By `profile.lua`, a query takes 10, 15 and 13% fewer instructions, and the second pass runs about half as many segment tests: 981 instead of 1,839, 2,688 instead of 5,183 and 6,237 instead of 12,469.
- **Allocation, footprint and disk are unchanged.**
- **One route changed.** Over the 12,770 queries, no route is lost or gained, small kinks are unchanged, and only one route's time moved: a random one on Azeroth, from 86.11 to 86.24 s, with 5 more waypoints. Judged in game, it is right.
- **The second pass is still needed.** Without it, 97 random routes on Azeroth were over 1% slower and the worst 60%. Moving each [entrance](GLOSSARY.md) crossing to the best point of its entrance, which can lie up to 60 yd from the representative portal the search goes through, fixes some of the routes the pass repairs but does not make the pass unnecessary (see [Tried and Rejected](PATH_SEARCH_OPTIMIZATION.md#tried-and-rejected)).

## Reachability from Flight Points (2026-12-22)

The compiler keeps only the floors a player can reach, flooded from the flight points of flight masters along walking and stored slides, instead of from open sky (see [Unreachable Ground](WORLD_FEATURES.md#unreachable-ground)). Bare steep terrain joins no component, and is dropped where it touches only dropped ground: left in place, a steep sample sealed under the top of a ramp kept the ramp from covering a [buried cliff](WORLD_FEATURES.md#buried-cliffs) and cut it off from the ground above, at Darkcloud Pinnacle in Thousand Needles. Links no longer name a ground triangle coded absent. The library is unchanged. Desktop Lua 5.1; each time is the median of the medians of eight alternating rounds of `measure.lua`, with the range in parentheses. The open-sky and flight-point columns are one pair of runs, the flight-point and steep-ground columns another. In game, each time is the median of 12 synchronous calls with the [macro](#in-game-reference-2026-12-18), and the footprint is the addon's memory after a fresh load:

| Axis | Open sky | Flight points | Flight points and steep ground | Flight points and steep ground in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock | 177.5 ms (175 to 183), 7.42 MiB, 65 points | 163 ms (162 to 165), 7.34 MiB, 72 points | 167 ms (164 to 178), 7.24 MiB, 64 points | 300 ms (slowest 319) |
| stratholme-thandol | 210.5 ms (209 to 214), 8.84 MiB, 165 points | 206.5 ms (202 to 213), 8.31 MiB, 165 points | 203.5 ms (202 to 214), 8.31 MiB, 165 points | 371 ms (slowest 392) |
| plaguelands-stranglethorn | 762.5 ms (754 to 767), 32.94 MiB, 391 points | 732 ms (727 to 803), 30.98 MiB, 394 points | 727 ms (720 to 762), 30.96 MiB, 392 points | 1,324 ms (slowest 1,342) |
| Initial footprint, Azeroth / Kalimdor / 2991 | 115.1 / 137.9 / 4.7 MiB | 83.6 / 91.8 / 4.7 MiB | 83.0 / 91.0 / 4.7 MiB | 178 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 46.0 / 56.6 / 1.7 MiB | 34.7 / 38.5 / 1.7 MiB | 34.1 / 37.7 / 1.7 MiB | |
| Disk, all data | | 74.94 MiB | 73.50 MiB | |

- **Footprint and disk drop by about a third:** 28% less memory on Azeroth and 34% on Kalimdor, and 30% less on disk for the three maps, since the scenery no player reaches is gone. Dropping steep ground that touches only dropped ground takes off another 16.3 million samples on Azeroth, 33.5 million on Kalimdor and 2.8 million on map 2991, for a further 0.7 and 0.9% of footprint.
- **Searches are 3 to 6% faster** than with open-sky culling (5.9, 3.3 and 4.7%), and allocate 2 to 6% less. In game they are 4 to 6% faster than with the open-sky data of [Shorter Look-Ahead](#shorter-look-ahead-2026-12-21): 300, 371 and 1,324 ms instead of 318, 388 and 1,387 ms. The addon takes 178 MiB after a fresh load instead of 255 MiB, 30% less.
- **stormwind-blackrock is 2.5% slower than with flight points alone,** 167 instead of 163 ms. Its route changed: 2.1 s quicker to travel (781.0 instead of 783.1 s), with one slide instead of two and twice as long on layer pieces (345 instead of 175 validation samples), whose segments cost more to test. The search expands as many nodes, 11,185 instead of 11,215.
- **Routes.** From open sky to flight points, 401 random routes are lost on Azeroth and 495 on Kalimdor, all with an end on dropped ground, and none is gained; the taxi sets and map 2991 lose none. Routes from the Ironforge flight point take about 98 s longer, rightly: they used to cross the terrain buried under the city, and now walk out through its gates. From flight points alone to the final data, no route is lost or gained over the 12,770 queries. Kalimdor's taxi routes take 1.8% less time in total, those to Feathermoon most, since the ramp up to Darkcloud Pinnacle reaches the ground above again; no route is over 0.8% slower.

## Function-Local Aliases (2026-12-23)

A cleanup of table reads outside the node search, which already had none. The segment walks and the stored hop paths called `Surface` functions and read `SURFACE` constants through their tables each time: the layer-piece walk per cell entered, per surface or piece change and, for the ground look-ahead, per sample; the stored paths per point; the ground walk's travel record per cell. Each function now copies what it uses in its loop to a function local, which costs nothing against the main chunk's 200 locals; the travel record's is read only when travel is recorded. Nine top-level aliases that nothing used are removed. The data is unchanged. Desktop Lua 5.1; each time is the median of the medians of eight alternating rounds of `measure.lua`, with the range in parentheses. In game, each time is the median of 12 synchronous calls with the [macro](#in-game-reference-2026-12-18), and the footprint is the addon's memory after a fresh load; the figures before are those of [Reachability from Flight Points](#reachability-from-flight-points-2026-12-22), from another session:

| Axis | Before | Function locals | Before in game | Function locals in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 64 points | 167.5 ms (165 to 168), 7.24 MiB | 166 ms (165 to 168), 7.24 MiB | 300 ms (slowest 319) | 302 ms (slowest 320) |
| stratholme-thandol, 165 points | 204 ms (202 to 205), 8.31 MiB | 204 ms (203 to 205), 8.31 MiB | 371 ms (slowest 392) | 375 ms (slowest 395) |
| plaguelands-stranglethorn, 392 points | 725.5 ms (721 to 729), 30.96 MiB | 724 ms (721 to 728), 30.96 MiB | 1,324 ms (slowest 1,342) | 1,317 ms (slowest 1,366) |
| Initial footprint, Azeroth / Kalimdor / 2991 | 83.0 / 91.0 / 4.6 MiB | 83.0 / 91.0 / 4.6 MiB | 178 MiB, all three | 178 MiB, all three |
| Disk, all data | 73.49 MiB | 73.49 MiB | | |

- **Search speed is unchanged,** within the rounds' noise: 0.9, 0.0 and 0.2% faster on the desktop, and 0.5 and 1.1% slower and 0.5% faster in game, within the spread between game sessions. The reads removed are few next to a query's work, and the layer-piece walk's seven reads up front on every call do not show as a cost.
- **Allocation, footprint and disk are unchanged.**
- **Routes are unchanged:** `compare_libraries.lua` prints byte-identical waypoints before and after on stormwind-blackrock, and the other two routes keep their point counts.

## Lighter Pulling Tight (2026-12-23)

Stage 3 of the work on search speed, second step: [pulling tight](PATH_SEARCH.md#smoothing-and-verification) allocates less and splits corners more coarsely. By `profile.lua`, pulling tight took 39 to 46% of a query's instructions, and splitting corners 14 to 19% of that, although only 2, 6 and 22 of 62, 120 and 314 splits were kept. The places tried while pulling or splitting a corner now reuse their route points instead of allocating new ones, and a split places its two corners to within 0.5 yd instead of 0.05 yd, as the next pass pulls a kept split's corners tight anyway. Settling the first pass to 0.5 yd as well took 14 to 30% more instructions for pulling tight and was dropped (see [Tried and Rejected](PATH_SEARCH_OPTIMIZATION.md#tried-and-rejected)). The data is unchanged. Desktop Lua 5.1; each time is the median of the medians of eight alternating rounds of `measure.lua`, with the range in parentheses. In game, each time is the median of 12 synchronous calls with the [macro](#in-game-reference-2026-12-18), and the footprint is the addon's memory after a fresh load; the figures before are those of [Function-Local Aliases](#function-local-aliases-2026-12-23):

| Axis | Before | Lighter pulling tight | Before in game | Lighter pulling tight in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 64 and 64 points | 167.5 ms (166 to 169), 7.24 MiB | 163.5 ms (162 to 165), 6.38 MiB | 302 ms (slowest 320) | 295 ms (slowest 310) |
| stratholme-thandol, 165 and 164 points | 204.5 ms (204 to 205), 8.31 MiB | 197 ms (196 to 198), 6.60 MiB | 375 ms (slowest 395) | 366 ms (slowest 379) |
| plaguelands-stranglethorn, 392 and 390 points | 726.5 ms (721 to 735), 30.96 MiB | 704 ms (699 to 707), 26.74 MiB | 1,317 ms (slowest 1,366) | 1,258 ms (slowest 1,341) |
| Initial footprint, Azeroth | 83.0 MiB | 83.0 MiB | 178 MiB, all three | 178 MiB, all three |
| Disk, all data | 73.49 MiB | 73.49 MiB | | |

- **Searches are 2 to 5% faster:** 2.4, 3.7 and 3.1% on the desktop, and 2.3, 2.4 and 4.5% in game. By `profile.lua`, a query takes 2.7 to 3.1% fewer instructions, all from the coarser split; reusing route points saves allocation but not instructions.
- **Allocation is 12 to 21% lower:** pulling tight allocates 0.13, 0.22 and 0.48 MiB instead of 0.99, 1.92 and 4.69 MiB.
- **Footprint and disk are unchanged.**
- **Routes barely change.** Reusing route points alone leaves all 12,770 routes of `quality.lua` byte-identical. With the coarser split, no route is lost or gained, the total travel time is 1.0000 of before on every set, and the worst route is 1.011 of its time before, a 9.7 s random one on Azeroth that takes 0.1 s longer; 0.2 to 0.3% fewer waypoints remain, and small kinks rise by one on 2991 and on the Kalimdor random set. Judged in game, the routes look the same.

## Entrance Midpoints on Cluster Blocks (2026-12-23)

Stage 4 of the work on search speed, first step: the cluster search reads each entrance's midpoint and two clusters from the cached cluster block instead of decoding them per query. By `profile.lua`, decoding them took about a fifth of the cluster search's instructions, and its four context tables, `portalX`, `portalY`, `entranceClusterA` and `entranceClusterB`, took 1.7, 1.7 and 12.4 MiB of what a query allocates. A block now holds four arrays, filled the first time a search reaches each entrance and kept for every later query; links, slides and entrances whose two tiles are not both loaded are still decoded per query. The data is unchanged. Desktop Lua 5.1; each time is the median of the medians of three alternating rounds of `measure.lua`, with the range in parentheses. In game, each time is the median of 12 synchronous calls with the [macro](#in-game-reference-2026-12-18), and the footprint is the addon's memory after a fresh load; the figures before are those of [Lighter Pulling Tight](#lighter-pulling-tight-2026-12-23):

| Axis | Before | Entrance midpoints | Before in game | Entrance midpoints in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 64 points | 170 ms (162 to 171), 6.38 MiB | 164 ms (163 to 165), 5.29 MiB | 295 ms (slowest 310) | 286 ms (slowest 313) |
| stratholme-thandol, 164 points | 208 ms (197 to 210), 6.60 MiB | 200 ms (199 to 203), 5.51 MiB | 366 ms (slowest 379) | 351 ms (slowest 373) |
| plaguelands-stranglethorn, 390 points | 736 ms (731 to 738), 26.74 MiB | 715 ms (694 to 722), 19.87 MiB | 1,258 ms (slowest 1,341) | 1,213 ms (slowest 1,317) |
| Initial footprint, Azeroth | 83.0 MiB | 83.0 MiB | 178 MiB, all three | 178 MiB, all three |
| Disk, all data | 73.49 MiB | 73.49 MiB | | |

- **Searches are 3 to 4% faster:** 3.5, 3.8 and 2.9% on the desktop, within a few percent of the rounds' noise, and 3.1, 4.1 and 3.6% in game. By `profile.lua`, a query takes 2.6, 2.0 and 3.4% fewer instructions, and the cluster search 9.7, 10.8 and 9.2% fewer.
- **Allocation is 17 to 26% lower:** the cluster search allocates 1.65, 1.69 and 12.13 MiB instead of 2.75, 2.78 and 20.26 MiB.
- **Footprint and disk are unchanged,** but the cluster block cache, which fills as searches reach new clusters and is never freed, grows: after the three benchmark routes, its 3,879 blocks and 98,383 entrances take 22.6 MiB instead of 12.0 MiB.
- **Routes are unchanged:** all 12,770 routes of `quality.lua` are byte-identical.

## Landmark Bounds (2026-12-23)

Stage 4 of the work on search speed, second step: the cluster search bounds the time left with [landmarks](PATH_SEARCH.md#landmarks) as well as with the straight line. The compiler picks 8 entrances per map and stores the travel time of every entrance from and to each, in the new field [`landmarkTimes`](NAVMESH_COMPILER.md#landmark-times). The maps are recompiled for it; the same compile also takes the default run-to-swim ratio it prunes edges at from the two speeds, instead of from a rounded literal, which changes some tiles slightly. Desktop Lua 5.1; each time is the median of the medians of three alternating rounds of `measure.lua`, with the range in parentheses. In game, each time is the median of 12 synchronous calls with the [macro](#in-game-reference-2026-12-18), and the footprint is the addon's memory after a fresh load; the figures before are those of [Entrance Midpoints on Cluster Blocks](#entrance-midpoints-on-cluster-blocks-2026-12-23), from another session:

| Axis | Before | Landmark bounds | Before in game | Landmark bounds in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 64 points | 157 ms (156 to 159), 5.29 MiB | 121 ms (121 to 122), 4.41 MiB | 286 ms (slowest 313) | 223 ms (slowest 234) |
| stratholme-thandol, 164 points | 192 ms (190 to 193), 5.51 MiB | 152 ms (152 to 153), 4.37 MiB | 351 ms (slowest 373) | 282 ms (slowest 303) |
| plaguelands-stranglethorn, 390 points | 670 ms (669 to 687), 19.87 MiB | 500 ms (498 to 501), 14.30 MiB | 1,213 ms (slowest 1,317) | 917 ms (slowest 970) |
| Initial footprint, Azeroth / Kalimdor / 2991 | 83.0 / 91.0 / 4.7 MiB | 88.2 / 97.1 / 4.9 MiB | 178 MiB, all three | 190 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 34.1 / 37.7 / 1.7 MiB | 37.9 / 42.2 / 1.9 MiB | | |
| Disk, all data | 73.5 MiB | 82.1 MiB | | |

- **Searches are 21 to 25% faster:** 22.9, 20.8 and 25.4% on the desktop, and 22, 20 and 24% in game. By `profile.lua`, a query takes 19, 17 and 20% fewer instructions, and the cluster search 70, 95 and 58% fewer: it expands 1,806, 175 and 15,391 entrances instead of 6,863, 5,873 and 36,324.
- **Allocation is 17 to 28% lower,** all in the cluster search.
- **Footprint and disk get worse:** 11.5 MiB more in memory (6%) and 8.5 MiB more on disk (12%) for the three maps. This is the price of the change: `landmarkTimes` takes 7,174 decoded bytes per tile on Azeroth.
- **Compile time grows by about 1 s per large map:** choosing the landmarks takes 0.7 s on Azeroth and 1.0 s on Kalimdor.
- **Over the 12,770 queries,** the cluster search expands 41 and 38% of the entrances it did on the flight point sets of Azeroth and Kalimdor, 54 and 60% on their random sets and 46% on 2991. No query expands more than before.
- **Other speeds gain less.** On samples of the query sets, a mount leaves 38 to 53% of the expansions, swimming as fast as running 68 to 95%, and no extra penalty for deep water 99 to 100%.
- **Routes barely change.** No route is lost or gained, and the total travel time is 0.9999 to 1.0000 of before on every set. Rounding makes some cluster routes costlier, by 0.24 s at most. Three random routes on Azeroth are 1.0 to 1.9% slower, by 0.8 to 1.3 s: two of them follow a cheaper cluster route than before that smooths into a slower one, and the third a cluster route 0.09 s costlier. The best route is 0.826 of its time before, a random one on Kalimdor. Judged in game, the routes are right.

## Flights (2026-12-23)

A query may use the [flights](WORLD_FEATURES.md#step-3-travel-links) between the flight points its caller passes, from the new generated file `flights.lua` of each continent. The figures before are those of the version without flights. stormwind-blackrock now ends at -7802.323, -1133.700, about 150 yd past its old destination, on both sides of the desktop comparison. Desktop Lua 5.1; each time is the median of the medians of three alternating rounds, with their range in parentheses. In game, each time is the median of 12 synchronous calls.

Without flight points, a query walks as before:

| Axis | Before | Flights | Before in game | Flights in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 69 points | 118 ms (118 to 120), 3.84 MiB | 118 ms (118 to 120), 3.84 MiB | 223 ms, old destination | 221 ms, old destination |
| stratholme-thandol, 164 points | 152 ms (151 to 153), 4.37 MiB | 152 ms (152 to 152), 4.38 MiB | 282 ms | 278 ms |
| plaguelands-stranglethorn, 390 points | 503 ms (502 to 506), 14.30 MiB | 502 ms (498 to 505), 14.31 MiB | 917 ms | 913 ms |
| Initial footprint, Azeroth / Kalimdor / 2991 | 88.2 / 97.0 / 4.9 MiB | 88.3 / 97.1 / 5.0 MiB | 190 MiB, all three | 190 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 37.9 / 42.2 / 1.9 MiB | 37.9 / 42.3 / 1.9 MiB | | |
| Disk, all data | 82.06 MiB | 82.09 MiB | | |

With every flight point of both factions, against walking with the same version. The in-game figures are from `/libnavmesh benchmark all`, without and with `flights all`:

| Route | Walking | All flights | Walking in game | All flights in game | Travel time |
| --- | --- | --- | --- | --- | --- |
| stormwind-blackrock | 118 ms, 3.84 MiB | 78 ms, 4.25 MiB | 215 ms (slowest 227) | 148 ms (slowest 160) | 803 s to 509 s |
| stratholme-thandol | 152 ms, 4.38 MiB | 80 ms, 6.90 MiB | 278 ms (slowest 291) | 143 ms (slowest 156) | 1,003 s to 605 s |
| plaguelands-stranglethorn | 502 ms, 14.31 MiB | 120 ms, 7.93 MiB | 913 ms (slowest 963) | 219 ms (slowest 231) | 3,073 s to 1,102 s |
| goldshire-westfall | 65 ms, 3.70 MiB | 65 ms, 3.79 MiB | 116 ms (slowest 134) | 117 ms (slowest 132) | 212 s, walking |
| no-route | 13 ms, 1.51 MiB | 21 ms, 1.88 MiB | 24 ms (slowest 25) | 38 ms (slowest 47) | none |

- **Walking costs the same:** the times differ by less than the rounds' noise, and all 12,770 routes of `quality.lua` are byte-identical.
- **Flights make long searches faster:** 34, 47 and 76% on the desktop and 31, 48 and 76% in game, as two short walks replace a long one. Where walking stays the fastest, allowing flights costs nothing measurable.
- **Allocation is higher on two of the three long routes,** by 0.41 and 2.52 MiB, for the ground explored around the flight points; on the longest it falls by 6.38 MiB.
- **A query without a route costs more:** 62% on the desktop and 60% in game, 14 ms, to rule out every walk to and from the flight points. Comparing the hubs in one direction only, and searching walks before the others of their route were ruled out, took 399 ms in game and 25.75 MiB.
- **Footprint and disk grow slightly:** by at most 0.1 MiB per map in memory and by 24 KiB on disk in total.

## Boats, Zeppelins and Skyboats (2026-12-24)

A query may use the [transports](WORLD_FEATURES.md#transport-links) of the faction its caller names, within a map and between maps, from the stops now in each map's `travel_links.lua`, formerly `flights.lua`. When a walk from the origin or to the destination is ruled out, the search also checks all the others at that end at once. The figures before are those of the version with flights only. Desktop Lua 5.1, with all three maps loaded; each time is the median of the medians of three rounds. In game, each time is the median of 12 synchronous calls of `/libnavmesh benchmark`.

Without a faction, a query costs the same as before, or less when it finds no route:

| Axis | Before | Transports | Before in game | Transports in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 69 points | 118 ms, 3.84 MiB | 118 ms, 3.84 MiB | 215 ms | 214 ms |
| stratholme-thandol, 164 points | 152 ms, 4.38 MiB | 152 ms, 4.38 MiB | 278 ms | 279 ms |
| plaguelands-stranglethorn, 390 points | 502 ms, 14.30 MiB | 500 ms, 14.30 MiB | 913 ms | 915 ms |
| goldshire-westfall, 22 points | 65 ms, 3.70 MiB | 65 ms, 3.70 MiB | 116 ms | 118 ms |
| no-route | 13 ms, 1.51 MiB | 13 ms, 1.51 MiB | 24 ms | 24 ms |
| no-route, all flights | 21 ms, 1.88 MiB | 15 ms, 1.69 MiB | 39 ms | 30 ms |
| Initial footprint, Azeroth / Kalimdor / 2991 | 88.2 / 97.1 / 4.9 MiB | 88.3 / 97.1 / 5.0 MiB | 190 MiB, all three | 190 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 37.9 / 42.3 / 1.9 MiB | 37.9 / 42.3 / 1.9 MiB | | |
| Disk, all data | 82.09 MiB | 82.10 MiB | | |

With every flight point of both factions, without and with transports. `faction all` allows both factions' transports, more than any player can use:

| Route | Flights | Flights, Alliance / Horde | Flights in game | Flights, `faction all` in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock | 78 ms, 4.27 MiB | 79 / 79 ms, 4.49 / 4.49 MiB | 149 ms (slowest 159) | 151 ms (slowest 165) |
| stratholme-thandol | 80 ms, 6.92 MiB | 81 / 82 ms, 7.13 / 7.11 MiB | 147 ms (slowest 158) | 148 ms (slowest 162) |
| plaguelands-stranglethorn | 121 ms, 7.95 MiB | 123 / 121 ms, 8.23 / 8.25 MiB | 222 ms (slowest 230) | 227 ms (slowest 233) |
| goldshire-westfall | 66 ms, 3.81 MiB | 66 / 66 ms, 3.96 / 3.95 MiB | 119 ms (slowest 132) | 120 ms (slowest 133) |
| no-route | 15 ms, 1.69 MiB | 19 / 19 ms, 1.97 / 1.95 MiB | 30 ms (slowest 41) | 38 ms (slowest 55) |

Routes that ride, each with its own faction:

| Route | Walking and transports | With all flights | Without flights in game | With all flights in game | Travel time |
| --- | --- | --- | --- | --- | --- |
| stormwind-diremaul, between maps | 300 ms, 8.05 MiB | 177 ms, 9.80 MiB | 562 ms (slowest 597) | 334 ms (slowest 346) | 2,196 s with 3 transports; 1,183 s with 2 flights and 1 transport |
| undercity-gromgol, within a map | 74 ms, 4.23 MiB | 75 ms, 4.47 MiB | 138 ms (slowest 156) | 143 ms (slowest 159) | 400 s with 1 transport |

- **Walking routes are unchanged:** all 12,770 routes of `quality.lua` are byte-identical.
- **Allowing transports that do not help costs little:** at most 2 ms on the desktop and 6 ms in game on the routes that exist, and 0.14 to 0.30 MiB per query.
- **Transports can make long searches faster:** without flights, plaguelands-stranglethorn takes the zeppelin from the Undercity to Grom'gol with `faction all`, in 389 ms in game instead of 915 ms, and its travel time falls from 3,073 s to 1,341 s.
- **A query without a route costs 24% less in game with flights,** 30 ms instead of 39 ms, and 35 to 36 ms with the transports of one faction. Ruling out one walk per solving of the small graph took 95 to 107 ms with them, since they grow that graph from 34 to 83 or 88 nodes. On 360 random queries with transports, within and between the three maps, checking the walks at once changed no route.
- **Footprint and disk grow slightly:** by at most 0.1 MiB per map in memory and by 10 KiB on disk in total. All 1,754 tiles are byte-identical.
- **Compile time** of the three maps is 6:03 instead of 6:04, from one run each. Map 2991, which had no travel link file before, takes 26.7 s instead of 22.7 s; Azeroth and Kalimdor take no longer.

## Swum Layer Pieces in Edge Lengths (2026-12-24)

A correctness fix to the lengths of cluster edges. Where a segment crossed layer pieces, the compiler counted all of their length as walked, while the runtime counts each piece by its movement class. Water stored as swum layer pieces, such as Stormwind's canals, therefore cost the cluster search no more than a street, and straightening cut dry paths across it. The figures before are those of [Boats, Zeppelins and Skyboats](#boats-zeppelins-and-skyboats-2026-12-24). Desktop Lua 5.1, with all three maps loaded; each time is the median of the medians of three rounds.

| Axis | Before | Fixed |
| --- | --- | --- |
| stormwind-blackrock, 69 points | 118 ms, 3.84 MiB | 119 ms, 3.84 MiB |
| stratholme-thandol, 164 points | 152 ms, 4.38 MiB | 152 ms, 4.38 MiB |
| plaguelands-stranglethorn, 390 points | 500 ms, 14.30 MiB | 502 ms, 14.31 MiB |
| goldshire-westfall, 22 points | 65 ms, 3.70 MiB | 66 ms, 3.70 MiB |
| no-route | 13 ms, 1.51 MiB | 13 ms, 1.51 MiB |
| stormwind-diremaul, walking and transports | 300 ms, 8.05 MiB | 291 ms, 8.13 MiB |
| undercity-gromgol, walking and transports | 74 ms, 4.23 MiB | 74 ms, 4.23 MiB |
| Initial footprint, Azeroth / Kalimdor / 2991 | 88.3 / 97.1 / 5.0 MiB | 87.7 / 97.1 / 5.0 MiB |
| Disk, Azeroth / Kalimdor / 2991 | 37.9 / 42.3 / 1.9 MiB | 37.9 / 42.2 / 1.9 MiB |
| Disk, all data | 82.10 MiB | 82.02 MiB |

- **Stormwind's canals are no longer a shortcut:** from -8829.835, 626.555 to -8648.57, 1332.42 the route takes 143.8 s on the streets instead of 157.7 s with 196 yd swum; the best portal route takes 142.6 s. stormwind-diremaul stays out of the canal too, and takes 2,186 s instead of 2,196 s.
- **Speed is unchanged:** the differences of 1 to 2 ms are within the noise of a few percent. stormwind-diremaul allocates 0.08 MiB more, for a different route.
- **Other routes barely change:** `quality.lua` loses no route. On Azeroth, one random query is over 0.5% slower, by 0.4 s: two dry routes tie to within 0.03 s in the cluster search, and smoothing shortens the other one more. Travel times on Kalimdor are unchanged, and the data of map 2991 is byte-identical.
- **Data changes** in 272 files of Azeroth and 9 of Kalimdor. `validate_map.lua` now fails when an edge stores no swimming but its path swims more than 5 yd; it rejects 15 tiles of the old Azeroth data.
- **Compile time** of the three maps is 6:04 instead of 6:03, from one run each.

## Endpoints Snapped to Building Floors (2026-12-24)

A correctness fix to locating endpoints. An endpoint that no floor holds moved only to terrain; it now moves to the nearest walkable surface, terrain or layer piece. The distance to a sample, of a layer piece or of a masked triangle, is measured to its edge instead of its center, and the moved point also offers the other floors there. The figures before are those of [Swum Layer Pieces in Edge Lengths](#swum-layer-pieces-in-edge-lengths-2026-12-24), and in game those of [Boats, Zeppelins and Skyboats](#boats-zeppelins-and-skyboats-2026-12-24). Desktop Lua 5.1, with all three maps loaded; each time is the median of the medians of three rounds. In game, each time is the median of 12 synchronous calls of `/libnavmesh benchmark`.

| Axis | Before | Fixed | Before in game | Fixed in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 69 points | 119 ms, 3.84 MiB | 118 ms, 3.84 MiB | 214 ms | 217 ms |
| stratholme-thandol, 164 points | 152 ms, 4.38 MiB | 152 ms, 4.38 MiB | 279 ms | 281 ms |
| plaguelands-stranglethorn, 390 points | 502 ms, 14.31 MiB | 504 ms, 14.31 MiB | 915 ms | 917 ms |
| goldshire-westfall, 22 points before and 25 now | 66 ms, 3.70 MiB | 70 ms, 3.51 MiB | 118 ms | 125 ms |
| no-route | 13 ms, 1.51 MiB | 13 ms, 1.51 MiB | 24 ms | 24 ms |
| stormwind-diremaul, walking and transports | 291 ms, 8.13 MiB | 292 ms, 8.13 MiB | 562 ms | 544 ms |
| undercity-gromgol, walking and transports | 74 ms, 4.23 MiB | 74 ms, 4.23 MiB | 138 ms | 140 ms |
| Initial footprint, Azeroth / Kalimdor / 2991 | 87.7 / 97.1 / 5.0 MiB | 87.7 / 97.1 / 5.0 MiB | 190 MiB, all three | 189 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 37.9 / 42.2 / 1.9 MiB | 37.9 / 42.2 / 1.9 MiB | | |
| Disk, all data | 82.02 MiB | 82.02 MiB | | |

With every flight point of both factions, in game, without and with the transports of both factions:

| Route | Flights before | Flights | Flights, `faction all` before | Flights, `faction all` |
| --- | --- | --- | --- | --- |
| stormwind-blackrock | 149 ms | 149 ms | 151 ms | 152 ms |
| stratholme-thandol | 147 ms | 144 ms | 148 ms | 147 ms |
| plaguelands-stranglethorn | 222 ms | 220 ms | 227 ms | 227 ms |
| goldshire-westfall | 119 ms | 124 ms | 120 ms | 127 ms |
| no-route | 30 ms | 29 ms | 38 ms | 37 ms |
| stormwind-diremaul | 334 ms | 303 ms | | 311 ms |
| undercity-gromgol | 143 ms | 143 ms | | 144 ms |

- **More endpoints have a route:** `quality.lua` gains 51 routes on Azeroth and 11 on Kalimdor in the random sets and loses none. From -8878.443, 667.429 in Stormwind, 0.35 yd off the floor, every route used to fail.
- **goldshire-westfall is slower, 6% on the desktop and 4 to 6% in game, because its route changed:** its destination is on no walkable surface, and moves 1.4 yd to a layer piece instead of 13.3 yd to terrain. The route is longer, 218.4 s instead of 212.2 s of travel. It is the only benchmark route with a moved endpoint.
- **A snap costs more:** reading the layer pieces adds 0.2 to 1.0 ms on the desktop at three points with a surface within 1.5 yd, and 6.4 ms, 6.9 instead of 0.5 ms, at one whose nearest surface is about 30 yd away.
- **Some routes start or end elsewhere:** between ground and a floor on the two sides of a barrier, the nearer one is taken even when the way from it is longer, as in one random query on map 2991, 16.5 s instead of 1.6 s.
- **stormwind-diremaul in game** is faster for the earlier fix to its route's edge lengths, which was not measured in game.

## Exact Tile Origins (2026-12-25)

A correctness fix to the data and the search. A tile's origin came from its exported vertices, which are rounded, so it could lie up to 0.0013 yd off the 533⅓ yd grid, and the search tolerated gaps of up to 0.01 yd at tile borders to cover it. The origin now comes from the tile's index, and the tolerances only cover rounding, 0.000001 yd or grid units. The in-game figures before are those of [Endpoints Snapped to Building Floors](#endpoints-snapped-to-building-floors-2026-12-24). Desktop Lua 5.1, with all three maps loaded; each time is the median of the medians of three rounds that alternate the two versions. In game, each time is the median of 12 synchronous calls.

| Axis | Before | Exact origins | Before in game | Exact origins in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 69 points before and 68 now | 118 ms, 3.84 MiB | 116 ms, 3.83 MiB | 217 ms | 211 ms |
| stratholme-thandol, 164 and 163 points | 152 ms, 4.38 MiB | 154 ms, 4.38 MiB | 281 ms | 282 ms |
| plaguelands-stranglethorn, 390 and 392 points | 502 ms, 14.31 MiB | 515 ms, 14.91 MiB | 917 ms | 948 ms |
| goldshire-westfall, 25 points | 69 ms, 3.51 MiB | 72 ms, 3.64 MiB | 125 ms | 128 ms |
| no-route | 13 ms, 1.51 MiB | 13 ms, 1.51 MiB | 24 ms | 24 ms |
| stormwind-diremaul, walking and transports | 290 ms, 8.13 MiB | 294 ms, 8.14 MiB | 544 ms | 548 ms |
| undercity-gromgol, walking and transports | 74 ms, 4.23 MiB | 76 ms, 4.23 MiB | 140 ms | 143 ms |
| Initial footprint, Azeroth / Kalimdor / 2991 | 87.7 / 97.1 / 4.9 MiB | 88.2 / 97.6 / 5.0 MiB | 189 MiB, all three | 190 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 37.9 / 42.2 / 1.9 MiB | 38.0 / 42.3 / 1.9 MiB | | |
| Disk, all data | 82.02 MiB | 82.21 MiB | | |

With every flight point of both factions, in game:

| Route | Flights before | Flights |
| --- | --- | --- |
| stormwind-blackrock | 149 ms | 148 ms |
| stratholme-thandol | 144 ms | 139 ms |
| plaguelands-stranglethorn | 220 ms | 217 ms |
| goldshire-westfall | 124 ms | 129 ms |
| no-route | 29 ms | 29 ms |
| stormwind-diremaul | 303 ms | 315 ms |
| undercity-gromgol | 143 ms | 146 ms |

- **Two routes are slower on the desktop beyond noise:** plaguelands-stranglethorn by 3%, as its search expands 7% more nodes, which also allocates 4% more, and goldshire-westfall by 4%, with 4% more allocated, for a route of the same time. Edge costs shift slightly with the origins, and with them the order of the search.
- **Data and footprint grow** by 0.2% and 0.5%.
- **No route is lost or gained** over the 11,933 routed queries of `quality.lua`, and the total travel time of each set changes by 0.01% or less.
- **Near ties can go to the slower route.** The search compares routes through portal midpoints, before they are straightened, so a shift of a few hundredths of a second can change its choice. The largest losses are 10.8 to 12.4 s on Azeroth and 11.8 to 14.3 s on Kalimdor, where the faster route can still be walked but its cost in the search is within about 0.03 s of the slower one's. On Azeroth, a slide's mouth moved by one raster sample, as the middle of its edge is equally far from two.

## True Wall Distance and Floor Heights (2026-12-26)

Two correctness fixes to the compiler, measured together. Collision blocked a floor when it came within the player's radius along each axis, a square that reaches 41% too far at its corners; it now blocks within a circle. A floor merged with a steep edge was lifted to the edge's top, so routes could climb steep sides sample by sample; it now keeps the height of its highest walkable surface. The square hid much of the second fault, so the first fix alone routes over tree roots. The in-game figures before are those of [Exact Tile Origins](#exact-tile-origins-2026-12-25). Desktop Lua 5.1, with all three maps loaded; each time is the median of the medians of three rounds that alternate the two versions. In game, each time is the median of 12 synchronous calls.

| Axis | Before | Both fixes | Before in game | Both fixes in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 68 points before and 64 now | 113 ms, 3.83 MiB | 98 ms, 3.47 MiB | 211 ms | 175 ms |
| stratholme-thandol, 163 and 171 points | 154 ms, 4.38 MiB | 151 ms, 4.38 MiB | 282 ms | 269 ms |
| plaguelands-stranglethorn, 392 and 408 points | 512 ms, 14.91 MiB | 444 ms, 11.26 MiB | 948 ms | 777 ms |
| goldshire-westfall, 25 and 24 points | 70 ms, 3.64 MiB | 66 ms, 3.62 MiB | 128 ms | 116 ms |
| no-route | 13 ms, 1.51 MiB | 13 ms, 1.49 MiB | 24 ms | 23 ms |
| stormwind-diremaul, walking and transports | 290 ms, 8.14 MiB | 307 ms, 8.14 MiB | 548 ms | 556 ms |
| undercity-gromgol, walking and transports | 75 ms, 4.23 MiB | 78 ms, 4.22 MiB | 143 ms | 144 ms |
| Initial footprint, Azeroth / Kalimdor / 2991 | 88.2 / 97.6 / 5.0 MiB | 84.9 / 94.0 / 4.8 MiB | 190 MiB, all three | 183 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 38.0 / 42.3 / 1.9 MiB | 36.6 / 40.9 / 1.8 MiB | | |
| Disk, all data | 82.21 MiB | 79.34 MiB | | |

With every flight point of both factions, in game:

| Route | Flights before | Flights |
| --- | --- | --- |
| stormwind-blackrock | 148 ms | 149 ms |
| stratholme-thandol | 139 ms | 127 ms |
| plaguelands-stranglethorn | 217 ms | 220 ms |
| goldshire-westfall | 129 ms | 116 ms |
| no-route | 29 ms | 28 ms |
| stormwind-diremaul | 315 ms | 335 ms |
| undercity-gromgol | 146 ms | 145 ms |

- **stormwind-diremaul is slower:** 6% on the desktop, though only 1% in two of the three rounds, 1% in game, and 6% in game with flights. undercity-gromgol is 4% slower on the desktop and level in game. The cause was not looked into; neither allocates more.
- **The walking routes on Azeroth are faster:** the search expands 10% fewer nodes on stormwind-blackrock, 2% fewer on stratholme-thandol and 45% fewer on plaguelands-stranglethorn.
- **Data and footprint shrink** by 3.5% and 3.7%.
- **Compiling takes longer:** 171 s instead of 150 s on Azeroth and 212 s instead of 191 s on Kalimdor, but 25 s instead of 27 s on map 2991, in one run each.
- **Two routes are lost and two gained** over the 11,933 routed queries of `quality.lua`, and the total travel time of each set changes by -0.08% to 0.02%. The one lost on Kalimdor climbed about 2.5 yd up an edge, and may come back once steep triangles that floors only partly cover are handled. The one lost on map 2991 is a known fault at a cave wall.
- **Routes are straighter:** kinks other than at slides fall by 33% over all sets, from 8,565 to 5,764.
- **Some routes are slower:** the largest losses are 44.9 s and 26.6 s on Azeroth, 15.8 s on map 2991 and 10.6 s on Kalimdor. The one on map 2991 used to climb a steep side; the cause of the 26.6 s is unknown.
- **stormwind-blackrock takes another way,** up to 85 yd from the old one and 0.3 s faster.

## Clearance from the Foot of Steep Collision (2026-12-26)

A correctness fix to the compiler. The clearance counted only collision more than step height above the floor, so a route could pass at the player's radius from the foot of a sloping tree root, where a player catches. A steep triangle that rises past step height now counts from its foot. The in-game figures before are those of [True Wall Distance and Floor Heights](#true-wall-distance-and-floor-heights-2026-12-26). Desktop Lua 5.1, with all three maps loaded; each time is the median of the medians of three rounds that alternate the two versions. In game, each time is the median of 12 synchronous calls.

| Axis | Before | From the foot | Before in game | From the foot in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 64 points | 95 ms, 3.47 MiB | 102 ms, 3.49 MiB | 175 ms | 188 ms |
| stratholme-thandol, 171 points before and 163 now | 147 ms, 4.38 MiB | 146 ms, 4.40 MiB | 269 ms | 271 ms |
| plaguelands-stranglethorn, 408 and 419 points | 424 ms, 11.26 MiB | 434 ms, 11.48 MiB | 777 ms | 809 ms |
| goldshire-westfall, 24 and 25 points | 64 ms, 3.62 MiB | 64 ms, 3.62 MiB | 116 ms | 118 ms |
| no-route | 12 ms, 1.49 MiB | 12 ms, 1.49 MiB | 23 ms | 22 ms |
| stormwind-diremaul, walking and transports | 293 ms, 8.14 MiB | 293 ms, 8.17 MiB | 556 ms | 556 ms |
| undercity-gromgol, walking and transports | 75 ms, 4.22 MiB | 75 ms, 4.23 MiB | 144 ms | 143 ms |
| Initial footprint, Azeroth / Kalimdor / 2991 | 84.9 / 94.0 / 4.8 MiB | 85.9 / 95.4 / 4.8 MiB | 183 MiB, all three | 186 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 36.6 / 40.9 / 1.8 MiB | 37.0 / 41.5 / 1.8 MiB | | |
| Disk, all data | 79.34 MiB | 80.36 MiB | | |

With every flight point of both factions, in game:

| Route | Flights before | Flights |
| --- | --- | --- |
| stormwind-blackrock | 149 ms | 148 ms |
| stratholme-thandol | 127 ms | 134 ms |
| plaguelands-stranglethorn | 220 ms | 219 ms |
| goldshire-westfall | 116 ms | 118 ms |
| no-route | 28 ms | 27 ms |
| stormwind-diremaul | 335 ms | 331 ms |
| undercity-gromgol | 145 ms | 145 ms |

- **Two walking routes are slower:** stormwind-blackrock by 7% on the desktop and in game, and plaguelands-stranglethorn by 2% on the desktop and 4% in game. Both expand slightly fewer nodes than before; the cause was not looked into. With flights, stratholme-thandol is 5% slower in game.
- **Data and footprint grow** by 1.3%: the clearance drops 18% more floors on Azeroth, which leaves more cells partly blocked.
- **Routes keep farther from collision, so they are longer:** the total travel time of each set of `quality.lua` grows by 0.04 to 0.07%.
- **One route is lost and none gained** over the 11,933 routed queries. The one lost, on Kalimdor, ends beside an obstacle, where a single sample left at the corner of a cell now counts as a place to stand but connects to nothing, and the destination snaps to it. The ground around it is still reached.
- **31 routes are slower by more than 2% and 0.5 s.** For 23 the ends are the same: of the 16 checked, 15 can still walk the old route within 0.5 s of its old time, but the search, which compares routes before they are straightened, picks another. For the other 8 an end snaps elsewhere; the largest loss, 20.1 s on map 2991, is a destination that now snaps to the other side of an obstacle.

## Cut-Off Ground as Layer Pieces (2026-12-26)

A correctness fix to the compiler. Ground cut off from the largest piece of its triangle, floors that cover part of a steep triangle, and ground that touches only at the corner of a cell were closed to routes. They now become layer pieces where a route needs them; those that lead nowhere or double another way are dropped. The figures before are those of [Clearance from the Foot of Steep Collision](#clearance-from-the-foot-of-steep-collision-2026-12-26), with the desktop times measured again. Desktop Lua 5.1, with all three maps loaded; each time is the median of the medians of three rounds that alternate the two versions. In game, each time is the median of 12 synchronous calls.

| Axis | Before | Layer pieces | Before in game | Layer pieces in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 64 points before and 83 now | 102 ms, 3.49 MiB | 122 ms, 3.60 MiB | 188 ms | 220 ms |
| stratholme-thandol, 163 and 162 points | 146 ms, 4.40 MiB | 157 ms, 4.45 MiB | 271 ms | 283 ms |
| plaguelands-stranglethorn, 419 and 425 points | 434 ms, 11.48 MiB | 456 ms, 11.56 MiB | 809 ms | 827 ms |
| goldshire-westfall, 25 points | 64 ms, 3.62 MiB | 70 ms, 3.61 MiB | 118 ms | 133 ms |
| no-route | 12 ms, 1.49 MiB | 12 ms, 1.50 MiB | 22 ms | 23 ms |
| stormwind-diremaul, walking and transports | 295 ms, 8.17 MiB | 298 ms, 8.10 MiB | 556 ms | 555 ms |
| undercity-gromgol, walking and transports | 76 ms, 4.23 MiB | 76 ms, 4.23 MiB | 143 ms | 142 ms |
| Initial footprint, Azeroth / Kalimdor / 2991 | 85.9 / 95.4 / 4.8 MiB | 91.8 / 101.6 / 5.1 MiB | 186 MiB, all three | 198 MiB, all three |
| Disk, Azeroth / Kalimdor / 2991 | 37.0 / 41.5 / 1.8 MiB | 39.1 / 43.6 / 1.9 MiB | | |
| Disk, all data | 80.36 MiB | 84.66 MiB | | |

With every flight point of both factions, in game:

| Route | Flights before | Flights |
| --- | --- | --- |
| stormwind-blackrock | 148 ms | 149 ms |
| stratholme-thandol | 134 ms | 134 ms |
| plaguelands-stranglethorn | 219 ms | 223 ms |
| goldshire-westfall | 118 ms | 125 ms |
| no-route | 27 ms | 28 ms |
| stormwind-diremaul | 331 ms | 308 ms |
| undercity-gromgol | 145 ms | 144 ms |

- **The four walking routes are slower:** 5 to 20% on the desktop, 2 to 17% in game. By `profile.lua`, stormwind-blackrock takes 5.0 M more instructions, 4.2 M of them in segment tests, mostly while pulling the route tight. Most of that comes from its new way through eastern Elwynn, up to 75 yd from the old one and 1.5 s faster in all, which passes more obstacles. Walking the old route leg by leg takes 7% more instructions on the new data: 11% more cells on Azeroth are partly blocked, and a segment test reads those sample by sample.
- **Data and footprint grow** by 5% and 7%. On Azeroth the reachable layer pieces grow from 336,023 to 391,084 and their links from 1.12 to 1.36 million. Keeping every piece instead, needed or not, took 92.5 MiB on disk and made stormwind-blackrock 37% slower in game.
- **Six routes are gained and none lost** over the queries of `quality.lua`, three on Azeroth and three on Kalimdor, one of them the route the previous change lost. The total travel time falls by 1.9% and 1.1% over the random sets of Azeroth and Kalimdor, and by 0.1 to 0.2% over the others.
- **Some routes are slower:** the largest losses are 7.8 s of 3,686 s between flight points and 7.2 s of 19.9 s in a random query. In six queries checked where dropping pieces made a route slower, every leg of the faster route can still be walked, but the search picks another.
- **Kinks other than at slides grow** by 22% over all sets, from 6,223 to 7,615, most of them at a few places that many routes between flight points share.

## Mask Rows in Segment Tests (2026-12-26)

Segment tests do the same work with less reading. In a partly blocked cell, the walk over the ground tests all the samples it passes in a row of the mask with one read and one comparison, instead of one of each per sample. The walk over the ground and layer pieces no longer walks its last run on the ground a second time for its cost, which the first walk already gave. The data is unchanged. The figures before are those of [Cut-Off Ground as Layer Pieces](#cut-off-ground-as-layer-pieces-2026-12-26), not measured again. Desktop Lua 5.1, with all three maps loaded; each time is the median of the medians of three rounds. In game, each time is the median of 12 synchronous calls.

| Axis | Before | Mask rows | Before in game | Mask rows in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 83 points | 122 ms, 3.60 MiB | 114 ms, 3.60 MiB | 220 ms | 207 ms |
| stratholme-thandol, 162 points | 157 ms, 4.45 MiB | 154 ms, 4.45 MiB | 283 ms | 281 ms |
| plaguelands-stranglethorn, 425 points | 456 ms, 11.56 MiB | 450 ms, 11.56 MiB | 827 ms | 821 ms |
| goldshire-westfall, 25 points | 70 ms, 3.61 MiB | 68 ms, 3.61 MiB | 133 ms | 122 ms |
| no-route | 12 ms, 1.50 MiB | 13 ms, 1.50 MiB | 23 ms | 23 ms |
| stormwind-diremaul, walking and transports | 298 ms, 8.10 MiB | 294 ms, 8.10 MiB | 555 ms | 546 ms |
| undercity-gromgol, walking and transports | 76 ms, 4.23 MiB | 75 ms, 4.23 MiB | 142 ms | 142 ms |
| Initial footprint, all three maps | | | 198 MiB | 198 MiB |
| Disk, all data | 84.66 MiB | 84.66 MiB | | |

With every flight point of both factions, in game:

| Route | Flights before | Flights |
| --- | --- | --- |
| stormwind-blackrock | 149 ms | 146 ms |
| stratholme-thandol | 134 ms | 133 ms |
| plaguelands-stranglethorn | 223 ms | 221 ms |
| goldshire-westfall | 125 ms | 122 ms |
| no-route | 28 ms | 28 ms |
| stormwind-diremaul | 308 ms | 310 ms |
| undercity-gromgol | 144 ms | 145 ms |

- **The walking routes are up to 7% faster on the desktop and 8% in game,** most on stormwind-blackrock and goldshire-westfall. Instructions fall by 6.9, 0.8, 0.8 and 3.7% on the four walking routes, in the order of the table. A row saves the most where a segment runs along the rows; one that runs across them passes one or two samples in each.
- **The increases are within the noise:** 1 ms on no-route on the desktop, where the clock counts whole milliseconds, and 1 to 2 ms on two routes with flights.
- **Allocation, footprint and disk are unchanged.**
- **Routes barely change.** Over the 12,770 queries of `quality.lua`, none is lost or gained, and six differ, each by less than 1 ms of travel time.

## Funnel for Ground Runs (2026-12-26)

[Pulling tight](PATH_SEARCH.md#smoothing-and-verification) straightens the runs of a route that stay on the ground at one pace with a funnel, instead of moving each corner by trial segment tests. Corners at layer pieces, slides and water are still moved by trial. A sliced search may now yield every 125 segment tests instead of 500. The data is unchanged. The figures before are those of [Mask Rows in Segment Tests](#mask-rows-in-segment-tests-2026-12-26), not measured again. Desktop Lua 5.1, with all three maps loaded; each time is the median of the medians of three rounds. In game, each time is the median of 12 synchronous calls.

| Axis | Before | Funnel | Before in game | Funnel in game |
| --- | --- | --- | --- | --- |
| stormwind-blackrock, 83 to 79 points | 114 ms, 3.60 MiB | 100 ms, 3.88 MiB | 207 ms | 186 ms |
| stratholme-thandol, 162 to 151 points | 154 ms, 4.45 MiB | 141 ms, 4.77 MiB | 281 ms | 260 ms |
| plaguelands-stranglethorn, 425 to 385 points | 450 ms, 11.56 MiB | 407 ms, 12.28 MiB | 821 ms | 755 ms |
| goldshire-westfall, 25 to 23 points | 68 ms, 3.61 MiB | 68 ms, 3.67 MiB | 122 ms | 122 ms |
| no-route | 13 ms, 1.50 MiB | 13 ms, 1.50 MiB | 23 ms | 23 ms |
| stormwind-diremaul, walking and transports | 294 ms, 8.10 MiB | 272 ms, 8.59 MiB | 546 ms | 514 ms |
| undercity-gromgol, walking and transports | 75 ms, 4.23 MiB | 73 ms, 4.26 MiB | 142 ms | 137 ms |
| Initial footprint, all three maps | | | 198 MiB | 198 MiB |
| Disk, all data | 84.66 MiB | 84.66 MiB | | |

With every flight point of both factions, in game:

| Route | Flights before | Flights |
| --- | --- | --- |
| stormwind-blackrock | 146 ms | 148 ms |
| stratholme-thandol | 133 ms | 127 ms |
| plaguelands-stranglethorn | 221 ms | 217 ms |
| goldshire-westfall | 122 ms | 125 ms |
| no-route | 28 ms | 28 ms |
| stormwind-diremaul | 310 ms | 309 ms |
| undercity-gromgol | 145 ms | 140 ms |

- **The long walking routes are 8 to 12% faster on the desktop and 8 to 10% in game,** and stormwind-diremaul 7 and 6%. No route is slower on the desktop. Instructions fall by 13, 8 and 8% on the three long walking routes, in the order of the table, and rise by 2% on goldshire-westfall, whose time stays the same. With flights, two routes take 2 to 3 ms more and four take less.
- **Allocation is 2 to 8% higher on the walking routes, 6% on stormwind-diremaul and 1% on undercity-gromgol:** the funnel makes a table per corner it finds and remembers the free regions of masked cells. Footprint and disk are unchanged.
- **Total travel time is slightly lower on every query set of `quality.lua`,** by 0.003 to 0.02%, and none of the 12,770 queries is lost or gained. Routes have 5 to 7% fewer waypoints and 5 to 28% fewer small kinks.
- **30 routes are over 1% slower and 45 over 1% faster.** On 26 of the 30, blocked ground lies between the old and the new route: the run now passes an obstacle on its other side. The worst goes from 2.2 to 3.9 s. The other four lose less than 0.1 s each.
- **Asynchronous searches yield more evenly:** the longest stretch of pulling tight between two yields has 54 to 70% fewer instructions on the walking routes.

## Remembered Blocked Places (2026-12-26)

A query remembers the last 4 places that blocked a segment on the ground, and rejects later segments through them without walking them (see [Smoothing and Verification](PATH_SEARCH.md#smoothing-and-verification)). The data is unchanged. The figures before are those of [Funnel for Ground Runs](#funnel-for-ground-runs-2026-12-26), not measured again, except the instructions. Desktop Lua 5.1, with all three maps loaded; each time is the median of the medians of three rounds. In game, each time is the median of 12 synchronous calls.

| Axis | Before | Remembered | Instructions | Before in game | Remembered in game |
| --- | --- | --- | --- | --- | --- |
| stormwind-blackrock, 79 points | 100 ms, 3.88 MiB | 96 ms, 3.88 MiB | 22.3 to 20.9 M | 186 ms | 177 ms |
| stratholme-thandol, 151 points | 141 ms, 4.77 MiB | 134 ms, 4.77 MiB | 31.8 to 29.6 M | 260 ms | 246 ms |
| plaguelands-stranglethorn, 385 points | 407 ms, 12.28 MiB | 387 ms, 12.28 MiB | 92.9 to 85.9 M | 755 ms | 710 ms |
| goldshire-westfall, 23 points | 68 ms, 3.67 MiB | 66 ms, 3.67 MiB | 14.1 to 13.5 M | 122 ms | 120 ms |
| no-route | 13 ms, 1.50 MiB | 13 ms, 1.50 MiB | 2.1 to 2.1 M | 23 ms | 23 ms |
| stormwind-diremaul, walking and transports | 272 ms, 8.59 MiB | 265 ms, 8.59 MiB | 61.9 to 59.3 M | 514 ms | 503 ms |
| undercity-gromgol, walking and transports | 73 ms, 4.26 MiB | 74 ms, 4.26 MiB | 14.3 to 14.4 M | 137 ms | 140 ms |
| Initial footprint, all three maps | | | | 198 MiB | 198 MiB |
| Disk, all data | 84.66 MiB | 84.66 MiB | | | |

With every flight point of both factions, in game:

| Route | Flights before | Flights |
| --- | --- | --- |
| stormwind-blackrock | 148 ms | 147 ms |
| stratholme-thandol | 127 ms | 126 ms |
| plaguelands-stranglethorn | 217 ms | 217 ms |
| goldshire-westfall | 125 ms | 120 ms |
| no-route | 28 ms | 28 ms |
| stormwind-diremaul | 309 ms | 303 ms |
| undercity-gromgol | 140 ms | 143 ms |

- **The long walking routes are 4 to 5% faster on the desktop and 5 to 6% in game,** goldshire-westfall and stormwind-diremaul 2 to 3%. Instructions fall by 7 to 8% on the long walking routes and by 4% on the other two.
- **undercity-gromgol is 1 ms slower on the desktop and 3 ms in game.** It takes 0.6% more instructions, as remembering places there costs slightly more than the rejected segments save; that explains under 1 ms, and the rest is likely noise.
- **About half of the failed tests of the second smoothing pass are rejected:** 55, 44 and 49% on stormwind-blackrock, stratholme-thandol and plaguelands-stranglethorn.
- **Allocation, footprint and disk are unchanged,** as the four places are reused.
- **Routes are identical** on all 12,770 queries of `quality.lua`, and walking every rejected segment anyway found none that was walkable.
