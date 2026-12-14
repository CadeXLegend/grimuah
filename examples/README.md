# examples

worked examples for the three things a readme cannot carry well: a full config, a full surface, and a full scaffold

| folder | what it holds | in git |
| --- | --- | --- |
| `architecture-configs/` | complete `architecture.config.json` files, one per tuning case | yes |
| `patterns/` | one surface carrying every resident type, plus the JSDoc convention for a regex-patterns module | yes |
| `generated/` | the five preset scaffolds `grimuah init` writes, regenerated on demand | no |

`examples/generated/` is gitignored, because `pnpm regen:examples` rebuilds it from `src/preset_data/` and the binary, and a committed copy goes stale the moment a template changes

```
zig build
pnpm regen:examples
```

the two folders above it are hand-written source, so an edit there is a real edit and a reviewer sees it as one
