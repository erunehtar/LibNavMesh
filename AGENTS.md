# Agent guidance

- Read [docs/README.md](docs/README.md) for the project map and technical documentation outline.
- Keep this file focused on instructions for working in the repository; put detailed technical references in `docs/`.
- In Markdown files, keep each prose paragraph on one source line; do not hard-wrap to a visual width. Let editors soft-wrap prose, while preserving required structure in lists, tables, and code blocks.
- Preserve compatibility with the World of Warcraft addon environment (Lua 5.1) and follow the existing Lua style.
- Agents are not authorized to bump project versions, including the LibStub minor version or the addon TOC version.
- In Lua, keep `if` and its `then` on the same line, and never put `return` on the same line as `if`.
- Do not remove unused local aliases; they are harmless and may be kept for consistency.
- Never commit `LibNavMesh.DEBUG` as `true`; keep any local change that enables debugging unstaged.
- Keep coordinate systems distinct in public APIs: WoW planar world coordinates use `worldX` for the vertical-on-map axis and `worldY` for the horizontal-on-map axis; UI-map-local coordinates use `x` horizontal and `y` vertical. Document local-coordinate APIs explicitly and use WoW map conversion APIs between coordinate systems.
- Use Lua Language Server annotations for public APIs and nontrivial internal functions and objects. Define classes or aliases for structured data, annotate parameters, returns, and fields, and reuse WoW API types for Blizzard-provided objects.
- Choose `.` or `:` deliberately for every public and private Lua function. Use `.` when the function does not need its receiver; use `:` only when it meaningfully reads or writes state through `self`. Do not use `:` just because a function is attached to the library table.
- LibStub returns the same library table to every consuming addon. Keep per-call and per-consumer state out of shared library fields; keep query scratch state local to each invocation.
- Treat `export/` as exported data assets. Do not modify, regenerate, or reorganize them unless the task specifically requires it.
- Distinguish verified format details from assumptions when documenting asset files. These directories are large and their contents may change independently of the library code.
