# presets

a preset is a starting surface graph for a common project archetype

five ship inside the binary, so `grimuah init` works offline and asks nothing before writing a tree

| preset | surfaces | root `lib/` |
| --- | --- | --- |
| `default` | `utils`, `services`, `components` | no |
| `webapp` | `lib`, `utils`, `services`, `components`, `pages` | yes |
| `cli` | `lib`, `utils`, `services`, `commands` | yes |
| `backend` | `lib`, `db`, `middleware`, `services` | yes |
| `bot` | `lib`, `db`, `services`, `middleware`, `components`, `commands`, `tasks`, `handlers` | yes |

no `--preset` flag uses the `default` preset

```
grimuah init my-project --preset webapp
```

## what the shapes mean

`default` is three surfaces under `src/` and nothing else, so a small library gets a graph without a framework's opinion baked in

`webapp` adds the root `lib/` that every other preset carries, and `pages` at the bottom of the graph, because a page imports from components and services and nothing imports back into it

`cli` swaps `components` out for `commands`, which is the same position in the graph under the name it goes by in a terminal

`backend` puts `db` above `services` and `middleware` between `services` and the surface that consumes requests, so the request pipeline has a place to live that is neither storage nor business logic

`bot` is the widest graph, because a bot has an event pipeline, a command surface, background work, and handlers at the edge, and each of those is a different distance from storage

[CONCEPTS.md](CONCEPTS.md#the-dag-in-practice) defines what `dagOrder` and depth mean, and the preset files in [src/preset_data/](src/preset_data/) are the graphs themselves

## interactive refinement

after the preset is chosen, `grimuah init` asks up to six yes or no questions, and each one adds a surface the preset does not already have

| question | surface it adds |
| --- | --- |
| `lib` | root-level framework utilities (`Outcome`, registries), importable by everything |
| `db` | a database layer, with `db/repositories/` and `db/migrations/` |
| `pages` | a web UI surface, deepest `dagOrder`, importing from components and services |
| `commands` | a CLI or bot interaction surface, deepest `dagOrder`, importing from all shallower surfaces |
| `middleware` | a request pipeline surface, between services and components |
| `tasks` | background job processing, importing from lib, db, middleware and services |

a question is skipped when the chosen preset already has that surface, which is why `default` asks six and `bot` asks two

adding `lib` shifts it to depth 0 and pushes the existing surfaces down

adding `middleware` inserts it between services and components in the dag order

answer with `y` to add a surface, or press enter to skip it

## seeing one

```
zig build
pnpm regen:examples
```

that writes all five presets into `examples/generated/`, which stays out of git because the templates it is built from are already tracked

`grimuah upgrade` re-detects the closest preset for an existing project; [COMMANDS.md](COMMANDS.md#upgrade) covers what it keeps
