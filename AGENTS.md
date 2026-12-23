# Agent guidance

## Documentation

- See [docs/README.md](docs/README.md) for the project map and docs outline.
- Keep this file to repository instructions; put technical references in `docs/`.

## Versions and commits

- Never bump versions: LibStub minor, data schema or addon TOC.
- No AI attribution (including `Co-authored-by` trailers) in commit messages.
- Never commit `LibNavMesh.DEBUG` as `true`; leave local debug enables unstaged.

## Code style and formatting

- Indent with spaces, not tabs.
- Follow the existing Lua style.
- Put Lua constants in the constants section at the top of the file; debug-only constants may stay with debug code.
- At the top of each file, alias every Lua standard-library or WoW API function it uses, for performance. Keep unused aliases; they are harmless.
- In Markdown, put each prose paragraph on one source line with no hard wrapping; keep required structure in lists, tables and code blocks.
- Wrap Lua lines only past 180 characters; tables and chains of logical or bitwise operators may span lines at any length.
- Keep `if` and `then` on one line; body and `end` on their own lines.
- Put a blank line before a code block that follows code, but not at the start of a function or enclosing block; local declarations and comments directly above a block belong to it.
- Comment a block, in one short line, only when its behavior is not obvious from the code. A comment for a whole block goes above its locals and code; one for a single statement or declaration goes on its line.
- Use Lua Language Server annotations for public APIs and nontrivial internal functions and objects: classes or aliases for structured data, parameters, returns and fields; reuse WoW API types for Blizzard objects.
- Choose `.` or `:` deliberately for every function: `:` only when it meaningfully reads or writes state through `self`, otherwise `.`; never `:` just because the function is on the library table.

## Lua

- Stay compatible with the WoW addon environment (Lua 5.1).
- Keep C function calls off the path-search hot path (everything a query runs per node, leaf, portal or segment step): `%` instead of `math.floor`, comparisons instead of `min`/`max`/`abs`, integer tile indices instead of string keys, no `bit` calls. Only `string.byte` and `math.sqrt` are allowed there; in game every C call or Lua helper call costs several table reads (see [docs/BENCHMARKS.md](docs/BENCHMARKS.md#in-game-operation-costs-2026-12-12)).
- LibStub gives every consuming addon the same library table: keep per-call and per-consumer state out of library fields, and query scratch state local to each invocation.

## Performance measurements

- Measure every feature, optimization and bug fix before and after, on all four axes (lower is better), and report them in a new entry at the end of [docs/BENCHMARKS.md](docs/BENCHMARKS.md):
  - synchronous search speed (ms) on every benchmark route;
  - memory allocated per query (MB);
  - addon memory footprint with all data loaded, before any search (MB);
  - total generated data size on disk (MB).
- Use the desktop Lua 5.1 tools in [docs/PATH_SEARCH_OPTIMIZATION.md](docs/PATH_SEARCH_OPTIMIZATION.md#measuring), plus in-game figures when available. If any axis gets worse, say so and why.
- In `tools/compiler`, keep allocations and needless copies out of hot loops, and if a map's total compile time grows, say so.

## Coordinates and assets

- Keep coordinate systems distinct in public APIs: WoW planar world coordinates use `worldX` (vertical on map) and `worldY` (horizontal on map); UI-map-local coordinates use `x` (horizontal) and `y` (vertical). Document local-coordinate APIs explicitly and convert with WoW map conversion APIs.
- `export/` holds exported data assets and `data/` generated navigation data; do not modify, regenerate or reorganize either unless the task requires it.
