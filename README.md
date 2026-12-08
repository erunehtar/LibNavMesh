# LibNavMesh

LibNavMesh is a reusable library for World of Warcraft addons that provides real-time navigation mesh capabilities. It helps addons reason about traversable terrain and find paths through the game world.

## Goals

- Provide navigation and pathfinding capabilities that WoW addons can use.
- Support real-time navigation queries within the constraints of the WoW addon environment.
- Offer a reusable library that addon authors can integrate into their projects.

## Installation

Include `LibNavMesh.lua` in your addon and load it before code that uses the library. Retrieve the library through LibStub:

```lua
local LibNavMesh = LibStub("LibNavMesh")
```

## Technical documentation

See [AGENTS.md](AGENTS.md) for repository-specific guidance for coding agents and [docs/README.md](docs/README.md) for the project map and technical documentation outline.

## License

LibNavMesh is released under the MIT License. See the [LICENSE](LICENSE) file for details.
