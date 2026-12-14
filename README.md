# grimuah 📖👩‍🍳💋🤌

[![Zig](https://img.shields.io/badge/language-Zig-%23F7A41D)](https://ziglang.org/)
[![TypeScript](https://img.shields.io/badge/TypeScript-6.0-3178C6)](https://www.typescriptlang.org/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)
[![Build](https://img.shields.io/github/actions/workflow/status/CadeXLegend/grimuah/build.yaml)](https://github.com/CadeXLegend/grimuah/actions/workflows/build.yaml)
[![Release](https://img.shields.io/github/v/release/CadeXLegend/grimuah?color=blue)](https://github.com/CadeXLegend/grimuah/releases)

the grimoire for codebase architecture 🤌

turns a folder layout into a rule the build enforces

one self-contained zig binary, zero runtime dependencies

under a megabyte stripped, no subprocess, no other linter, no plugin directory to keep in step

---

most projects treat folders as glorified buckets with hidden social contracts

nothing stops a component from reaching into the database layer, or a service from handling presentation logic, and the rule that says it may not lives in a wiki page nobody reads

grimuah puts that rule in a file

`architecture.config.json` declares each folder as a surface: the suffix its files carry, the shared members it may also hold, its position in the import graph, and the one list of imports the graph does not already allow

then `grimuah check` enforces it, on the import graph and on every file under it

a violation reads like this

```
./src/utils/parse.util.ts:0: [structural] surface 'utils' (dagOrder 0) importing from 'services' (dagOrder 1) -- 'services' is not in 'utils's allowedImports
grimuah check: 1 violation(s) found
```

the folder named `utils` sits at the shallow end of the graph, and the import it just made points deeper. the fix is an `allowedImports` entry if the edge is real, or moving the code if it is not

one surface of a real config looks like this, and [examples/architecture-configs/](examples/architecture-configs/) has the rest as complete files

```json
{
  "name": "utils",
  "path": "src/utils",
  "depth": 1,
  "dagOrder": 0,
  "suffixes": [".util.ts"],
  "innateMembers": [".types.ts", ".config.ts", ".spec.ts", ".regex-patterns.ts"],
  "allowedImports": []
}
```

on top of the graph sits a rule engine: no `null` standing in for a value that is not there, no `switch` statement, no `let`, no `any`, no chained cast, no duplicated function body, plus limits on file size, nesting and optional members

[CONCEPTS.md](CONCEPTS.md) is the mental model, and [RULES.md](RULES.md) lists every rule with its severity

---

## table of contents

- [install](#install)
- [summon a project](#summon-a-project)
- [enforce the architecture](#enforce-the-architecture)
- [documentation map](#documentation-map)

---

## install

grab the prebuilt binary from [releases](https://github.com/CadeXLegend/grimuah/releases), or build from source with zig 0.17

```
git clone https://github.com/CadeXLegend/grimuah.git
cd grimuah
zig build -p ~/.local
```

the binary lands in `~/.local/bin/grimuah`, so make sure that directory is on your `PATH`

two release builds ship per platform

| build | the trade | size on linux x86_64 |
| --- | --- | --- |
| `release-safe` | every safety check kept, so a bounds or overflow violation traps instead of reading undefined memory | ~924 kb |
| `release-small` | the safety checks come out, so it is about 43% smaller and about 9% slower | ~527 kb |

both are stripped, against the ~6.7 mb an unstripped binary carries

a local `zig build` is a debug build, so it keeps its symbols and full panic stack traces, and `-Dstrip=false` keeps both in a release build

## summon a project

```
grimuah summon my-project --preset webapp
cd my-project
pnpm install
```

`init` and `summon` are the same command, so pick whichever flavour you like

it writes the folder structure, `architecture.config.json`, `architecture.schema.json`, `tsconfig.json`, `package.json`, `.gitignore`, and the husky pre-commit hooks

five presets ship in the binary, and up to six yes or no questions add the optional surfaces on top

[PRESETS.md](PRESETS.md) has the five graphs and the questions each one asks

## enforce the architecture

```
grimuah check        # the pre-passes plus the rule engine, in one process
grimuah rules        # every rule name a config can turn off
grimuah add guard    # new surface, rules regenerate
grimuah upgrade      # sync to the closest preset
```

a scaffolded project runs the same check through `pnpm check`

`grimuah check` needs no subprocess and no other linter, so it is the only lint step a project needs

[COMMANDS.md](COMMANDS.md) documents every command, its flags and what it writes

## documentation map

| document | what it covers |
| --- | --- |
| [COMMANDS.md](COMMANDS.md) | every command, its flags, and what it writes |
| [PRESETS.md](PRESETS.md) | the five preset graphs and the interactive refinement |
| [CONCEPTS.md](CONCEPTS.md) | identity, surfaces, innate members, the dag, the config file, and the two enforcement tiers |
| [RULES.md](RULES.md) | every rule, grouped by layer, with its severity, plus how to turn a single rule off |
| [PHILOSOPHY.md](PHILOSOPHY.md) | why the rules exist and what the generator optimises for |
| [examples/](examples/) | complete configs, a worked surface, and the generated preset scaffolds |

## license

MIT, see [LICENSE](LICENSE)
