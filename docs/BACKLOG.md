# Backlog

Work held for later, one section per item, written so it can be picked up without other context. Remove an item once it ships; Git keeps its history.

## Compiler

### Re-encode only the cells the restore loop changes

- **Area:** compiler, `CullSurfaces` in [navmesh_compile.cpp](../tools/compiler/navmesh_compile.cpp).
- **Goal:** cut compile time. Tile compile plus culling take about 85% of Kalimdor's compile time.
- **Current behavior:** `CullSurfaces` runs `encode()` once. If the clearance margin removed any floor (`margin` has an entry with `kept == false`), it builds the wide graph with `connect()` and enters the restore loop (`while (true)` after the first `encode()`). Each pass calls `dropMargin(true)`, then `encode()` and `connect()` again on the whole tile, and restores the floors the clearance cut off. A tile can run `encode()` up to 4 times. This happens in both tile rounds: the first compile (`CompileTile`) and the resume from the cache (`ResumeTile`).
- **Idea:** after the first pass, re-encode and reconnect only the cells whose floors changed in that pass, plus the neighbors their pieces and edges reach, and keep the rest of the encoding and graph from the previous pass.
- **Risks:** the output must stay byte-identical to `data/`. Piece numbering and span order (`pieceOfSpan`, `out.pieces`) come from a whole-tile encode, and the restore loop maps wide pieces to narrow ones by span order, so a partial encode has to reproduce the same numbering. This is the hardest part, and why it's deferred.
- **Before starting:** bring a plan for keeping the numbering identical before changing code. Count how many tiles enter the restore loop, and how many passes each runs, to size the gain.
- **Done when:** `2991`, `azeroth` and `kalimdor` compile byte-identical to `data/` (see [NAVMESH_COMPILER.md](NAVMESH_COMPILER.md)), and each map's total compile time is reported before and after.
