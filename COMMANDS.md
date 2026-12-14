# commands

seven commands, one binary, nothing to install beside it

run `grimuah` with no arguments to print the usage

| command | what it does |
| --- | --- |
| `init` (`summon`) | scaffold a new project |
| `check` | run the pre-passes and the rule engine over an existing project |
| `add` | create a surface and wire it into the config |
| `remove` | delete a surface and unwire it |
| `upgrade` | sync a project to the closest preset |
| `rules` | print every rule ID a config can switch |
| `skills` | list or install the agent skills carried in the binary |

---

## init

```
grimuah init [name] [--preset <name>] [-p <name>]
```

`summon` is the same command, and either spelling scaffolds the same project

it writes the folder structure, `architecture.config.json`, `architecture.schema.json`, `tsconfig.json`, `package.json`, `.gitignore`, and the husky pre-commit hooks

templates produce output that needs no reformatting, so a fresh project is formatted on the first commit

the preset is one of `default`, `webapp`, `cli`, `backend` or `bot`, and no flag means `default`

interactive refinement then asks up to six yes or no questions about the surfaces the preset does not already carry

[PRESETS.md](PRESETS.md) has the five graphs, the questions each one skips, and where the surfaces land in the dag

```
grimuah summon my-project --preset webapp
cd my-project
pnpm install
```

## check

```
grimuah check
```

runs both enforcement tiers over the current project and exits non-zero when anything fails

the CLI pre-passes handle the file-path and file-content rules on a worker thread, then the rule engine handles the token-level and tree-level rules on the remaining cores

neither tier spawns a subprocess, so this is the only lint step a project needs

findings print as `path:line: [layer] message`

an error-severity finding fails the run, and a warning-severity finding prints without failing it

a pre-pass is skipped by turning its layer off in the config, and [CONCEPTS.md](CONCEPTS.md#the-enforcement-tiers) has what each tier owns

a scaffolded project runs it through `pnpm check`, and its husky hook runs `pnpm typecheck` and an em-dash guard first, so a fresh project commits clean before the architecture rules are tuned

## add

```
grimuah add <surface-name> [--path <dir>]
```

creates the surface directory with an example file and updates `architecture.config.json`

the behaviour suffix comes from a name heuristic

| name | suffix |
| --- | --- |
| `validators` | `.validator.ts` |
| `guards` | `.guard.ts` |
| `states` | `.state.ts` |
| `repositories` | `.repo.ts` |
| anything else | `.<singular>.ts`, with a trailing `s` dropped |

every surface also gets `.config.ts`, `.regex-patterns.ts` and the rest of the innate members

run `grimuah check` afterwards to see the rules regenerate against the new surface

## remove

```
grimuah remove <surface-name>
```

deletes the surface directory

strips the surface out of `architecture.config.json`, including every `allowedImports` entry that named it across all surfaces

compacts the remaining `dagOrder` values so the graph has no hole where the surface was

## upgrade

```
grimuah upgrade
```

detects the closest matching preset and adds any of its surfaces the project does not have yet

user modifications survive, including layer toggles, rule toggles, exemptions and custom surfaces

a project already at the closest preset is reported as up to date

## rules

```
grimuah rules
```

prints the registered rule IDs by layer, with each name, severity and message

the names are the keys `architecture.config.json` turns a rule off with

`as-const`, `literal-union-enum` and `enum-placement` print as deprecated no-op compatibility entries: their toggles and exemptions still parse, and they cannot disable `enum-declaration` or `constant-object-placement`

[RULES.md](RULES.md) documents every rule, and [examples/architecture-configs/](examples/architecture-configs/) has the toggle cases as whole config files

## skills

```
grimuah skills list
grimuah skills install [name...] [--path <dir>] [--force]
```

`list` prints every agent skill the binary carries, with the sentence an agent matches on

`install` writes each named skill, or all of them, to `<dir>/<name>/SKILL.md`

`<dir>` defaults to `.agents/skills`, and an existing file is kept unless `--force` is passed

the skills are embedded in the binary, so an upgrade hands over the version it shipped with and no network is needed
