# Agent guidance

## Documentation

- Read [docs/README.md](docs/README.md) for the project map and technical documentation outline.
- Keep this file focused on instructions for working in the repository; put detailed technical references in `docs/`.

## Versions and commits

- Agents are not authorized to bump project versions, including the LibStub minor version, data schema version or the addon TOC version.
- Do not add AI attribution, including `Co-authored-by` trailers, to commit messages.
- Never commit `LibNavMesh.DEBUG` as `true`; keep any local change that enables debugging unstaged.

## Code style and formatting

- Use spaces for indentation; do not use tabs.
- Keep Lua constants in the constants section at the top of the file, except debug-only constants, which may remain with debug code.
- Alias every Lua standard-library or WoW API function used by a file at the top of that file for performance.
- In Markdown files, keep each prose paragraph on one source line; do not hard-wrap to a visual width. Let editors soft-wrap prose, while preserving required structure in lists, tables, and code blocks.
- Follow the existing Lua style.
- Wrap Lua lines only when the unwrapped line would exceed 180 characters; tables and chains of logical or bitwise operators may use multi-line layouts regardless of length.
- In Lua, keep `if` and its `then` on the same line, and put the block body and `end` on separate lines.
- Put a blank line before a code block when code precedes it, but not at the start of a function or enclosing block. Treat local declarations and comments immediately above the block as part of it.
- Do not remove unused local aliases; they are harmless and may be kept for consistency.
- Add a short, single-line comment describing a code block only when its behavior is not obvious from reading the code.
- Place a comment about an entire block above its local declarations and code; place a comment specific to one statement or declaration on the same line as it.
- Use Lua Language Server annotations for public APIs and nontrivial internal functions and objects. Define classes or aliases for structured data, annotate parameters, returns, and fields, and reuse WoW API types for Blizzard-provided objects.
- Choose `.` or `:` deliberately for every public and private Lua function. Use `.` when the function does not need its receiver; use `:` only when it meaningfully reads or writes state through `self`. Do not use `:` just because a function is attached to the library table.

## Lua

- Preserve compatibility with the World of Warcraft addon environment (Lua 5.1).
- Keep C function calls off the path-search hot path (everything a query runs per node, leaf, portal or segment step): use `%` arithmetic instead of `math.floor`, comparisons instead of `min`/`max`/`abs`, integer tile indices instead of string keys, and no `bit` library calls. Only `string.byte` and `math.sqrt` are acceptable there; in game every C call, and every Lua helper call, costs several table reads (see [docs/path-search-optimization.md](docs/path-search-optimization.md#in-game-operation-costs-2026-12-12)).
- LibStub returns the same library table to every consuming addon. Keep per-call and per-consumer state out of shared library fields; keep query scratch state local to each invocation.

## Performance measurements

- Measure every new feature, optimization and bug fix on all four axes, before and after the change, and report them in the change's docs entry (lower is better on each):
  - synchronous search speed, in milliseconds, on every benchmark route;
  - search memory usage, in megabytes, allocated per query;
  - initial addon memory footprint before any search, in megabytes, with all data loaded;
  - total data size on disk, in megabytes, for all generated data.
- Use the desktop Lua 5.1 tools in [docs/path-search-optimization.md](docs/path-search-optimization.md#measuring) and add in-game figures when available. A change that worsens any axis must say so and why.

## Coordinates and assets

- Keep coordinate systems distinct in public APIs: WoW planar world coordinates use `worldX` for the vertical-on-map axis and `worldY` for the horizontal-on-map axis; UI-map-local coordinates use `x` horizontal and `y` vertical. Document local-coordinate APIs explicitly and use WoW map conversion APIs between coordinate systems.
- Treat `export/` as exported data assets and `data/` as generated navigation data. Do not modify, regenerate, or reorganize either unless the task specifically requires it.
