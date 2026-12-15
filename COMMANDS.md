# commands

nine commands, one binary, nothing to install beside it

run `grimuah` with no arguments to print the usage, and `grimuah --version` to print the version this binary was built from

| command | what it does |
| --- | --- |
| `init` (`summon`) | scaffold a new project |
| `adopt` | register an existing project's folders as surfaces |
| `check` | run the pre-passes and the rule engine over an existing project |
| `add` | create a surface and wire it into the config |
| `remove` | delete a surface and unwire it |
| `sync` (`upgrade`) | sync a project to the closest preset |
| `self-update` | replace the binary with the latest release |
| `rules` | print every rule ID a config can switch |
| `skills` | list or install the agent skills carried in the binary |

---

## init

```
grimuah init [name] [--preset <name>] [-p <name>]
```

`summon` is the same command, and either spelling scaffolds the same project

it writes the folder structure, `architecture.config.json`, `architecture.schema.json`, `tsconfig.json`, `package.json`, `.gitignore`, and the husky pre-commit hooks

templates produce output that needs no reformatting

the preset is one of `default`, `webapp`, `cli`, `backend` or `bot`, and no flag means `default`

interactive refinement then asks up to six yes or no questions about the surfaces the preset does not already carry

[PRESETS.md](PRESETS.md) has the five graphs and the refinement questions

```
grimuah summon my-project --preset webapp
cd my-project
pnpm install
```

## adopt

```
grimuah adopt [--preset <name>] [--force]
```

registers the folders a project already has. it reads every directory any preset names, picks the preset whose surfaces are present, and writes `architecture.config.json` and `architecture.schema.json`

the surfaces come out numbered from zero in the preset's order, so a directory that is missing leaves no gap in the `dagOrder`

the layers start as `cosmetic` and `structural` on, `resilience` and `behavioural` off, because the first two describe the shape the tree already has and the last two rewrite code

directories under the source roots that no surface covers are printed as the `grimuah add` command to run for each, because a directory that is in no surface is covered by no import or naming rule

the source tree, `package.json`, `tsconfig.json` and the git hooks are left alone, and an existing `architecture.config.json` is kept unless `--force` is passed

`--preset <name>` picks the graph instead of detecting it, and a preset with none of its directories present stops with the list of the ones it expects

## check

```
grimuah check
```

runs both enforcement tiers over the current project and exits non-zero when anything fails

the CLI pre-passes handle the file-path and file-content rules on a worker thread, then the rule engine handles the token-level and tree-level rules on the remaining cores

neither tier spawns a subprocess

findings print as `path:line: [layer] message`

an error-severity finding fails the run

a warning-severity finding prints without failing it

a pre-pass is skipped by turning its layer off in the config, and [CONCEPTS.md](CONCEPTS.md#the-enforcement-tiers) has what each tier owns

a scaffolded project runs it through `pnpm check`, and its husky hook runs `pnpm typecheck` and an em-dash guard first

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

the rules regenerate against the new surface on the next `grimuah check`

## remove

```
grimuah remove <surface-name>
```

deletes the surface directory

strips the surface out of `architecture.config.json`, including every `allowedImports` entry that named it across all surfaces

compacts the remaining `dagOrder` values

## sync

```
grimuah sync
```

`upgrade` is an alias, and either spelling does the same

detects the closest matching preset and adds any of its surfaces the project does not have yet

user modifications survive, including layer toggles, rule toggles, exemptions and custom surfaces

a project already at the closest preset is reported as up to date

## self-update

```
grimuah self-update [--check] [--force]
```

reads the latest release from github, downloads the asset that matches the build this binary was made as, checks it against the release's `checksums.txt`, and renames it over the binary that is running

the build is kept: a `release-safe` binary updates to `release-safe` and a `release-small` one to `release-small`, so the safety checks a project was graded against do not change under it

`--check` reports whether a newer release exists and writes nothing

`--force` installs the latest release even when this build is not older than it

the downloads go through `curl`, which [install.sh](install.sh) needs as well, and the exit code is non-zero when nothing was installed

a binary built here rather than from a release has no published counterpart, so it says so and stops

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

the skills are embedded in the binary, so an upgrade needs no network
