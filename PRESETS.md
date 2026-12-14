# presets

a preset is a starting surface graph for a common project archetype

five ship inside the binary, so `grimuah init` needs no network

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
grimuah upgrade                     # an existing project, re-detected
```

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

a question is skipped when the chosen preset already has that surface

adding `lib` shifts it to depth 0 and pushes the existing surfaces down

adding `middleware` inserts it between services and components in the dag order

answer with `y` to add a surface, or press enter to skip it
