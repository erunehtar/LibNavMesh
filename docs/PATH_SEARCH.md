# Path Search

How `FindPath` turns the compiled tiles into a route at runtime. The data it reads is described in [NAVMESH_COMPILER.md](NAVMESH_COMPILER.md#current-tile-schema), the terms in the [glossary](GLOSSARY.md), and performance work in [PATH_SEARCH_OPTIMIZATION.md](PATH_SEARCH_OPTIMIZATION.md).

`FindPath` runs the search in one call. `FindPathAsync` runs the same search in a coroutine that gives up the frame when its time budget is spent, with queued searches advanced in order.

## Portal Graph

`FindPath` searches a graph of portals. A portal is the full shared edge between two adjacent leaves, located at its midpoint; it belongs to the smaller leaf, or to the one with the lower key when both have the same size. Moving through a leaf from one of its portals to another costs the time to travel the straight line between their midpoints at the leaf's pace. Steep ground has no leaves; the only ways down it are [slides](#slides). Portals are discovered lazily from the cell maps, crossing tile seams and size changes.

## Travel Time

Every cost is in seconds: a length times a pace, in seconds per yard, chosen per query. `Surface.GetPaces` makes three paces, for ground, swum water and deep water, from the speeds in the query's options or the player's current ones, the second and fourth values of `GetUnitSpeed("player")`; the deep one includes the penalty. Both water paces also count 1% more than the real time (`TRAVEL.SWIM_PENALTY`), so that of two routes that nearly tie, the search takes the dry one. A leaf stores the pace of its class when the query first reaches it, a triangle's from its code and a layer piece's from its [record](NAVMESH_COMPILER.md#layerpieces), so the search multiplies by one number per step, and the heuristic is the straight-line distance times the fastest pace, which no route beats; the cluster search raises it with [landmarks](#landmarks). Cluster edges store lengths, which the search converts with the same paces; a cluster with mixed water stores a length per class.

Ground is usually the fastest, but not always: in an aquatic form water is. Each shortcut is therefore judged by time, not only by whether it can be walked:

- **Hops.** A hop of the abstract route without a stored path, such as one from an endpoint, is replaced by a straight line only if the line is no slower than the hop's compiled path, which may go around water the line would cross.
- **Smoothing.** A straight segment replaces part of the route only if it is no slower than that part. A segment that is all at the fastest pace cannot be, so on dry land nothing else is computed.
- **One leaf.** Two endpoints in one leaf of a slower class, such as open water, are joined straight only if no way around is faster.

The verification walk over the finished route also adds up its walked and swum lengths, which give the time `GetPathTime` returns, without the penalties, and its longest stretch of deep water.

## Cluster Graph

The map is divided into clusters of 32 by 32 fine cells (about 133 yd), 16 per tile, by each leaf's origin cell. Border portals between two clusters are grouped into entrances: contiguous portals on the same border line, spanning at most 60 yd, where a portal joins the group's first portal (its representative) only if bounded searches show that both can reach each other within 1.5 times their gap plus 4 yd, in both directions and on both sides of the border. Steep terrain therefore never merges portals that are not mutually reachable.

For every entrance the compiler runs Dijkstra over the portal graph inside each of its clusters and stores directed costs to the cluster's other entrances, as the length of the path straightened as the runtime straightens a route (see [Straightened Lengths](WORLD_FEATURES.md#straightened-lengths)). An edge i→k is dropped when a route through another entrance j is at most 1 yd plus 1% longer. Each tile stores its clusters as described in [Cluster Graph Layout](NAVMESH_COMPILER.md#cluster-graph-layout), and a map is searched hierarchically only when every registered tile of it carries a cluster graph. The straightened path of every kept edge is stored too, in [`clusterPaths`](NAVMESH_COMPILER.md#cluster-paths), so a query follows it instead of searching the cluster again.

## Reachability Hubs

Slides are one-way: steep ground can be descended but not climbed. Reachability between entrances is therefore directed, and an unreachable destination would otherwise make the abstract search exhaust everything the origin can reach, which can be half a continent. The compiler finds the strongly connected groups of entrances (sets that can all reach each other) and takes the 16 largest of each map as hubs. Each entrance records a 16-bit mask of the hubs it can reach and a mask of the hubs that can reach it; an entrance whose two masks share a bit belongs to that hub. More can be reached with higher falls, so hubs and masks are computed for each fall tier.

## Landmarks

Mountains and water make routes much longer than the straight line, so a straight-line heuristic lets the cluster search explore far to the wrong side. The compiler therefore stores the travel time of every entrance from and to 8 landmarks per map, in [`landmarkTimes`](NAVMESH_COMPILER.md#landmark-times). For a landmark L, an entrance v and the destination t, two bounds on the time left follow from the triangle inequality:

- **From the landmark:** `time(L, t) - time(L, v)`, since going from L to t is no slower than going through v.
- **To the landmark:** `time(v, L) - time(t, L)`, since going from v to L is no slower than going through t.

The destination is no entrance, so its times are the least that its cluster's entrances allow, each with the cost its flood found from there to the destination. The search takes the largest of the straight-line bound and the landmark bounds it kept:

- **Choosing bounds.** Before the search, `Surface.ChooseLandmarkBounds` works out all 16 bounds at the origin's entrances and keeps the 6 that promise the most. The search reads those of an entrance when it first reaches it, straight from the packed field, and remembers the result for the query.
- **Other speeds.** Stored times are at the default speeds and penalties. They are scaled by the lowest ratio of the query's paces to the default ones, so no option makes a bound too high. The more the ratios differ, the less the landmarks help: with no extra penalty for deep water they save almost nothing.
- **Fall limits.** The times use the edges of every fall tier, so they hold for any limit.
- **Rounding.** Times are rounded to the field's unit, 110 ms on Azeroth. Each bound gives up one unit for that, but two neighboring entrances can still disagree by a unit, so a cluster route can cost slightly more than the best one.

Landmarks are used only when every registered tile of the map has them, with the same landmark count and time unit. A tile without them would leave a gap in the bounds, and the search never reopens an entrance it expanded too early.

## Walkable Surfaces

The search reads the [surface fields](NAVMESH_COMPILER.md#surface-fields) in place. A masked cell's triangles open a side only where the cell's open bits say their largest pieces touch, so the portal graph stays a graph of real paths; an unmasked triangle next to a masked cell takes that cell's bit. Each layer piece is a leaf of its own, keyed `2^28 + (tileIndex * 16384 + cell) * 256 + node`, in the cluster of its cell. Its portals are its links: a link portal lies between the centers of the link's two samples, is keyed `2^30 + tileIndex * 2^18 + link` by the record of its owner (the piece, or the lower-keyed piece when both nodes are pieces), and joins the two leaves without a side, so entering a leaf through a link skips none of its portals. The compiler builds the cluster graph over the same leaves and keys, so cluster entrances include link portals. Search geometry stays at portal midpoints; where a route actually crosses is chosen when the route is assembled.

## Slides

A slide is a node of its own, keyed `2^31 + tileIndex * 2^18 + cluster * 2^14 + index` by its place in its tile's [`slides`](NAVMESH_COMPILER.md#slides). A query registers the slides of a cluster when it first looks at a leaf there, and skips every slide whose drop is not less than its `maxFallHeight`. The comparison is strict on purpose: a fall of exactly the limit is refused.

- **Forward,** the search walks from a leaf's portals to the mouth of each slide on it, adds the slide's length at the ground pace, and goes on from the landing. It never enters a slide from its landing.
- **Backward,** for the flood around the destination, it walks from the landing's leaf to the slide and goes on from the mouth. A slide's cost is counted at its landing in both directions, so that the two floods add up. Slides that come from another cluster are found among the cluster's entrances.
- **In the cluster graph,** a query uses the highest fall tier that is not above its `maxFallHeight`: 13, 30, 65 or 82 yd. Within the clusters of the endpoints it applies the exact limit. A limit between two tiers can therefore miss a slide on a long route, but never takes one that is too high.
- **In the route,** a slide becomes two waypoints, its mouth and its landing, and smoothing keeps both. Verification accepts the segment between them only as that slide.

The limit is for a single fall. The search does not add up the damage of several falls.

## Query

1. **Locate both endpoints.** An endpoint up to 0.000001 grid units outside its tile's grid is accepted, so that a point that rounding puts between two tiles still lands on the nearest grid edge; on a boundary it takes a containing triangle, the one with the nearest centroid first. In a masked cell the ground holds an endpoint only on a sample of its triangle's largest piece. Where floors overlap, an endpoint takes the ground, or the lowest layer piece where there is no ground.
2. **Snap an endpoint that no floor holds.** Square rings of cells around it, crossing into neighboring tiles, are searched up to the query's `snapRadius` (40 yd by default) for the nearest walkable surface: ground, which steep ground is not, or a layer piece. The endpoint moves there, slightly inside the edge of the triangle or sample; the ground wins an exact tie. The moved point is then located as in step 1, so where floors overlap it also takes the ground or the lowest layer piece, and the others are tried as in step 7. The route starts or ends at the moved point, so verification still holds. That point can lie on the far side of a wall. If nothing is in range, or the radius is 0, the query returns `NO_PATH` with the message "no walkable surface within 40 yd of the origin" (or destination).
3. **Join two endpoints in one leaf** by a straight segment, unless the leaf is water and a way around it may be faster.
4. **Flood the endpoints' clusters** over the portal graph, the origin's forward and the destination's backward, to connect them to their entrances. A destination that no entrance of its cluster reaches has no route from outside, and the query ends there.
5. **Search the cluster graph** with A\*, whose heuristic is the straight line or the best [landmark](#landmarks) bound, whichever is larger. If a hub is reachable from an origin entrance and reaches a destination entrance, a route is certain and the search runs normally. Otherwise every route avoids all hubs, so the search skips hub entrances: it either finds such a route or fails after a few thousand entrances at most.
6. **Refine each hop.** A hop between two entrances follows the path the compiler stored for the edge the cluster search took, found among the entrance's edges by its target and cost. A hop from the origin or to the destination follows the tree of that endpoint's flood, unless it can be walked in a straight line on the ground, when the segment passes the walkability test used for smoothing and is no slower. A hop without a stored path, or whose stored path fails the segment test, is searched with A\* over portals, limited to its cluster.
7. **Try the other floors.** If there is no route and other layer pieces lie under an endpoint, the query runs again on them, bottom up, and returns the first route found (see [Overlapping Floors](WORLD_FEATURES.md#overlapping-floors)).

A query with flight points or transports runs these steps once per walk it searches, and steps 6 and on only for the walks its route keeps; see [Travel Link Search](WORLD_FEATURES.md#travel-link-search).

A flat A\* over the whole portal graph serves maps without a cluster graph and hops that cannot be refined. It also gives the best portal route to compare the cluster search with, through `route.lua --flat`.

## Smoothing and Verification

**Assembly.** The search's nodes are first turned into route points. A triangle portal on a masked side is crossed between the two facing samples nearest its midpoint that lie in both triangles' largest pieces, and a link portal at its link's crossing. Each point records the surface walked into and out of it, the ground or a layer piece, taken from the leaf that consecutive nodes share. A link point lies on both surfaces of its link, so a segment may reach or leave it on either. A hop whose straight segment fails, such as one around a wall inside a masked triangle, is walked over the samples of its leaf instead: from the hop's start straight to any held sample within one sample of its crossing that the segment test accepts, over neighboring samples, diagonally only past two held samples, then straight from a sample with the same allowance to the hop's end. A step that fails the segment test is banned and the walk sought again, so assembly never emits a segment that verification will reject. A hop with a stored path takes its points, each with its surfaces. The compiler built them with the runtime's segment test, crossings and leaf walks, but stored positions are rounded to 1/64 sample and an entrance's surfaces are chosen at runtime; so the whole path is tested, from the entrance's point with the surfaces assembly gives it, when the hop is refined, and a hop whose path fails is searched over portals instead.

**Smoothing.** A greedy pass walks forward from each waypoint and keeps the farthest later waypoint reachable by a straight segment. Reachability is not monotonic along a route, so a second pass retries each of the next 16 waypoints, farthest first. Over 12,770 test routes, 99% of its skips reach 8 waypoints or fewer and none more than 18; looking 32 ahead changed one route by 0.1 s, and 8 made some up to 29% slower. Its cost is mostly failed tries, so it grows with the look-ahead, not with what it finds.

**Pulling tight.** Smoothing only keeps or drops points the search passed, which lie in the middle of portals, so the corners left stand off what they go around, and routes kink between them. Each run of legs that stays on the ground at one pace is straightened with a funnel:

1. Loose corners are cut first: a straight line from one neighbor to a place on the corner's other leg replaces the corner when it is walkable and saves at least 0.05 s. A funnel never leaves the side of an obstacle it starts on, so this is where a run can still change sides.
2. The legs are walked over convex free regions, and the opening between each two is recorded. A region is a merged leaf, a fine cell, the triangles of one code on one side of a diagonal, or in a masked cell the rectangle of free samples grown around the leg. Nothing of this is stored in the data.
3. The [simple funnel algorithm](https://digestingduck.blogspot.com/2010/03/simple-stupid-funnel-algorithm.html) finds the shortest way through the openings in one pass, without a segment test. Its corners keep 0.005 yd from the ends of the openings, the distance to which the segment test looks beside a cell line.
4. A corner may lie at the end of an opening with free ground beyond it. Such a corner is moved past that end, and the legs around it are walked and pulled straight again, until something holds every corner or a round saves less than 0.0001 s. Lines past the corners that are held are then tried once more, as in step 1.
5. A corner almost in line with its neighbors is dropped, and two that turn the same way are merged where their outer legs meet, when that adds less than 0.05 s in all. The run must then pass the segment test and be no slower than before; otherwise the funnel's own corners are taken, or else the run stays as it was.

The other corners, at layer pieces, slides and changes between ground and water, are moved by trial. Such a corner is pulled along the leg after it, as far as the waypoint before it still reaches it in a straight line, then the same way along the leg before it. Around a single edge, that leaves it on the edge. A corner that still stands off, as one corner cannot follow an obstacle with several, is cut into two when that saves at least 0.05 s; the two are placed to within 0.5 yd, as most cuts are not kept and the next pass pulls those that are tight. A corner no longer needed is dropped. Corners whose neighbors moved by 0.05 yd or more are done again, for at most 12 passes. A place is searched for by halving the leg, to within 0.05 yd sideways of the other leg, and while searching only the new line is tested, from the corner's end, where obstacles are. The place found must pass the segment test on both legs and make the route faster, so a route only improves, and verification accepts it as it does any other. The mouth and landing of a slide do not move. The clearance from obstacles is part of the data, so a corner at the edge of the walkable ground still keeps it.

**The segment test.** A segment is walkable only if every leaf it crosses is checked exactly:

- On the ground, the segment is split at each leaf's diagonals, and every triangle it covers must be present and not steep. In a masked cell, every raster sample the segment passes through must be walkable.
- On layer pieces, it goes from sample to sample. It ignores its first and last 0.000001 yd, as rounding can put a link crossing on a tile seam inside the neighboring tile's raster.
- It steps from one surface to another, between the ground and a piece or between the pieces of two cells, wherever the surface it is on is linked to one holding the next sample, unless the two are a step too high apart there (see [linkGaps](NAVMESH_COMPILER.md#linkgaps)). It does not have to pass the link's own crossing.
- It stays on the ground as long as the ground allows. Where the ground ends, it goes on sample by sample from 1.5 samples before the leaf that blocks it, to find the piece that continues there; it fails at once when neither the cell where the ground ends nor the one before it has layers, as only those have links. Each stretch of ground is then checked by the rule for the ground.
- A segment that only ends on a diagonal or leaf boundary, within 0.000001 yd, touches the triangle beyond it without entering it, so that triangle is not checked. A segment lying on a cell line within 0.000001 yd is also checked 0.005 yd to either side, so that triangles on both sides of the line must allow it.
- Tile origins lie exactly on the 533⅓ yd grid, so only rounding can leave a gap or overlap at a seam, far below the tolerances of 0.000001 yd or grid units. A segment crossing such a gap resumes where it enters the next tile's grid, in the tile it is heading into, and a segment that ends in the gap only touches the seam.

A query remembers the last walkable segment tested from each route point, with its cost, so smoothing and pulling tight do not walk the same segment twice in a row.

It also remembers the last 4 places that blocked a segment on the ground: an empty group of cells, a cell or triangle, or in a masked cell the rectangle of blocked samples grown around the first one hit. A later segment that passes through one is rejected without being walked, which settles about half of the failed tests of the second smoothing pass. Cells with layer pieces are not remembered, as a segment may pass over them on a piece. A segment that only touches a place, within 0.0001 yd, is walked, so the outcome of a test never changes.

**Verification.** Every segment of the finished route is checked again with the same test, which measures it as it walks; if any fails, the query returns `NO_PATH` instead of a route that could break the rules.

## Debug Commands

With `LibNavMesh.DEBUG` set to `true` locally, `/libnavmesh path ...` builds and prints routes through map waypoints and displays them on the World Map and the minimap, `/libnavmesh path add world [mapID] <worldX> <worldY>` adds a waypoint by [world coordinates](COORDINATES.md) instead of map position (on the player's world map without a `mapID`), `/libnavmesh path faction <alliance|horde|all|none>` sets the faction whose transports the selected route may take (`all` takes both factions', which only debugging allows), `/libnavmesh path flights <all|none|nodeID ...>` the flight points it may fly between (`all` takes both factions'), `/libnavmesh benchmark` times the [benchmark routes](PATH_SEARCH_OPTIMIZATION.md#measuring), `/libnavmesh measure` records the player's movement (see [PLAYER_MOVEMENT.md](PLAYER_MOVEMENT.md#swimming)), and `/libnavmesh clear` removes every debug route. Each prints its usage.
