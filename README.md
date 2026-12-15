<p align="center">
  <img
    width="400"
    src="media/logo.png"
    alt="grimuah"
  />
</p>

<p align="center">
  <a href="https://ziglang.org/"><img src="https://img.shields.io/badge/language-Zig-%23F7A41D" alt="Zig" /></a>
  <a href="https://www.typescriptlang.org/"><img src="https://img.shields.io/badge/TypeScript-6.0-3178C6" alt="TypeScript" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="license MIT" /></a>
  <a href="https://github.com/CadeXLegend/grimuah/actions/workflows/build.yaml"><img src="https://img.shields.io/github/actions/workflow/status/CadeXLegend/grimuah/build.yaml" alt="build" /></a>
  <a href="https://github.com/CadeXLegend/grimuah/releases"><img src="https://img.shields.io/github/v/release/CadeXLegend/grimuah?color=blue" alt="release" /></a>
</p>

<p align="center">The grimoire for codebase architecture 🤌</p>

## ⚡ At a glance

<table>
  <tr>
    <td valign="top">
      <ul>
        <li><strong>Fast:</strong> a 330-file app checks in about 200 ms.</li>
        <li><strong>Tiny:</strong> under a megabyte.</li>
        <li><strong>Easy:</strong> self-updating, one command to setup a scaffold, can hook into any pipeline.</li>
        <li><strong>Customisable:</strong> every surface, layer, and rule toggle lives in <code>architecture.config.json</code>.</li>
        <li><strong>Opinionated:</strong> immutability-first principles, errors as values with <a href="src/templates/outcome.ts">Outcome</a>, data-function separation, config-driven values, and more.</li>
        <li><strong>Agent-friendly:</strong> five skills are in the binary; add them with <code>grimuah skills install</code>.</li>
      </ul>
    </td>
    <td valign="top" width="480">
      <img src="media/demo.gif" alt="grimuah check fails a service that imports a UI component" width="480">
    </td>
  </tr>
</table>

## 📦 Install

Updating grimuah is as simple as `grimuah self-update`.

```sh
curl -fsSL https://raw.githubusercontent.com/CadeXLegend/grimuah/main/install.sh | sh
```

| flag              | what it does                                                 |
| ----------------- | ------------------------------------------------------------ |
| `--small`         | Install the `release-small` build instead of `release-safe`. |
| `--dir <path>`    | Install into `<path>` instead of `~/.local/bin`.             |
| `--version <tag>` | Install `<tag>` instead of the latest release.               |

| build           | Tradeoff         | size on linux x86_64 |
| --------------- | ---------------- | -------------------- |
| `release-safe`  | bigger size      | ~978 kb              |
| `release-small` | no safety checks | ~566 kb              |

## 🪄 Spinning up a project

```sh
grimuah summon myproject --preset webapp # or grimuah init myproject
cd myproject
pnpm install
```

Summoning a project:

- Scaffolds the folder structure
- Creates the:
  -  `architecture.config.json`
  - `architecture.schema.json`
  - `tsconfig.json`
  - `package.json`
  - `.gitignore`
- Sets up husky pre-commit hooks

Five presets ship in the binary, and up to six yes or no questions add optional
surfaces on top.

[PRESETS.md](PRESETS.md) has five graphs. Every preset
summoned is viewable in [examples/presets/](examples/presets/).

## 🧩 Adding grimuah to an existing project

1. Run the `adopt` command, it will choose a preset based on your folders
  
   ```sh
   grimuah adopt # you can use the flag --preset <name> to choose a specific preset instead
   ```

2. Run `grimuah check` for the first time to see if there's any errors or warnings.
3. Once it's clear, enable `resilience` in the `architecture.config.json`.
4. Repeat step 2.
5. Enable `behavioural` in the `architecture.config.json`.
6. Repeat step 2.
7. Optional: Add `grimuah check` to your pre-commit hook when the tree is clean or add in the husky pre-commit hook that comes with grimuah.

## 📐 Why a config file

Most projects treat folders as glorified buckets with hidden social contracts.

Nothing stops a component from reaching into the database layer, or a service from handling
presentation logic, grimuah changes that.

`architecture.config.json` declares each folder as a
surface:

- the suffix its files carry
- the shared members it may hold
- its position in the import graph
- the list of imports the surface allows

```json
{
  "name": "services",
  "path": "src/services",
  "depth": 1,
  "dagOrder": 2,
  "suffixes": [".service.ts"],
  "innateMembers": [
    ".types.ts",
    ".config.ts",
    ".spec.ts",
    ".regex-patterns.ts"
  ],
  "allowedImports": []
}
```

The command `grimuah check` enforces the graph rules laid out in the `architecture.config.json` and the rules for each layer:

- cosmetic
- structural
- resilience
- behavioural
- hygiene

See [examples](examples/) for complete configs, the five presets as summoned, and a dedicated surface example.

## 🛠️ Commands

> [!TIP]
>  You can view every command in more detail, including their flags in [COMMANDS.md](COMMANDS.md)

| command            | what it does                                                                                   |
| ------------------ | ---------------------------------------------------------------------------------------------- |
| `check`            | runs static analysis on the codebase using the configured rules and structural graph           |
| `rules`            | lists every rule that can be toggled                                                           |
| `add <surface>`    | adds a new folder for the project and registers it in the architecture config and rules engine |
| `remove <surface>` | deletes a surface and unwires it from the config                                               |
| `sync`             | syncs the project's architecture config to the closest preset from the current release         |
| `summon <name>`    | scaffolds a new project from a preset                                                          |
| `adopt`            | registers an existing project's folders as surfaces                                            |
| `skills`           | lists or installs the agent skills carried in the binary                                       |
| `self-update`      | replaces the binary with the latest release                                                    |

> `upgrade` is an alias of `sync`, and `init` of `summon`

## 📚 Further reading

| document                       | what it covers                                                                                         |
| ------------------------------ | ------------------------------------------------------------------------------------------------------ |
| [COMMANDS.md](COMMANDS.md)     | every command and its flags                                                                            |
| [PRESETS.md](PRESETS.md)       | the five preset graphs                                                                                 |
| [CONCEPTS.md](CONCEPTS.md)     | identity, surfaces, innate members, the dag, the config file, and the two enforcement tiers            |
| [RULES.md](RULES.md)           | every rule, grouped by layer, with its severity                                                        |
| [PHILOSOPHY.md](PHILOSOPHY.md) | the reasoning behind the approach this project takes to its rules, structures, concepts, and execution |

## 📄 License

MIT, see [LICENSE](LICENSE).
