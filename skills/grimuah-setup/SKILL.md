---
name: "grimuah-setup"
description: "Install grimuah and scaffold a project with it: binary install, preset choice, the interactive surface questions, and the exact state a fresh scaffold is in. Use when starting a new grimuah project, when choosing a preset, or when a fresh scaffold reports violations the first time check runs."
version: 1
created: "2026-09-20"
updated: "2026-09-20"
---
## When to Use
Use this skill to install the binary and to run `grimuah summon` (alias: `init`) for a new project. Also use it when a freshly scaffolded project reports findings on its first `grimuah check`, because that state is expected and this skill says why.

Do not use it for an existing TypeScript repo that must adopt grimuah, that is the migrate skill. Do not use it to decide what belongs in a surface, that is the architecture skill.

## Procedure
1. Install the binary. `curl -fsSL https://raw.githubusercontent.com/CadeXLegend/grimuah/main/install.sh | sh` downloads the latest release, checks it against the release checksums, and writes `~/.local/bin/grimuah`, so that directory must be on `PATH`. Add `--small` to take the smaller build, `--dir <path>` to install elsewhere, or `--version <tag>` to pin a release. `grimuah self-update` then updates the binary in place, keeping the build it already is, and `grimuah self-update --check` asks whether a newer release exists. Building from source needs zig 0.17 and `git clone https://github.com/CadeXLegend/grimuah.git && cd grimuah && zig build -p ~/.local`, but that produces a debug build with symbols and full panic traces, and it is about 4x slower, so do not judge `check` speed from it. Each platform ships `release-safe` (every safety check kept, about 978 kb on linux x86_64, the recommended one) and `release-small` (checks removed, about 42% smaller and about 9% slower).

2. Pick the preset before you run anything.

| Preset  | Surfaces                                                              | Root lib |
| ------- | --------------------------------------------------------------------- | -------- |
| default | utils, services, components                                            | no       |
| webapp  | lib, utils, services, components, pages                                | yes      |
| cli     | lib, utils, services, commands                                         | yes      |
| backend | lib, db, middleware, services                                          | yes      |
| bot     | lib, db, services, middleware, components, commands, tasks, handlers    | yes      |

3. Scaffold: `grimuah summon my-project --preset webapp`. No `--preset` flag uses `default`. An unknown preset name stops with the five valid names. A surface that the preset already carries is not asked about, and the remaining optional surfaces are offered as up to six yes or no questions in this order: `lib`, `db`, `pages`, `commands`, `middleware`, `tasks`. Redirect stdin from `/dev/null` when a script must run unattended, every question then takes its default of no.

4. Read `architecture.config.json` before writing any code. It declares the surfaces, their `dagOrder`, their legal suffixes, their innate members, and their `allowedImports`, plus the four layer toggles and the `rootLib` block. The architecture skill explains what those fields mean.

5. Install dependencies and commit the scaffold as one commit, so the generator output and your first hand-written file stay separable later. `pnpm install` runs the generated `prepare` script, which wires husky.

6. The first `grimuah check` already passes. `init` writes an `example<suffix>.ts` per surface and an `example<suffix>.spec.ts` beside it, so no surface is the one-file leaf the singleton rule reports. If a surface does end up holding a single file, the singleton finding means what it says: give it a second real file, merge it into the surface that consumes it, or drop the surface from the config.

7. The scaffolded hook runs `pnpm typecheck` and `.husky/check-em-dash.sh` only. A fresh scaffold passes `grimuah check`, so adding it to the hook is safe from the first commit rather than something to defer.

8. Grow and shrink the project with the config commands rather than by hand. `grimuah add <surface> [--path <dir>]` creates the directory, an `example<suffix>.ts` with its spec beside it, and the config entry at the deepest `dagOrder`. `grimuah remove <surface>` deletes the directory and strips the surface from every `allowedImports` list. `grimuah upgrade` finds the closest preset, adds the surfaces it has and the project lacks, and leaves custom surfaces and layer or rule toggles alone.

9. Verify the install before writing code: `grimuah rules` prints the rule table, which proves the binary runs.

## Pitfalls
- The generated `tsconfig.json` enables `erasableSyntaxOnly: true`. This compiler guard rejects non-erasable syntax, including executable TypeScript enums. Generated failure vocabularies use frozen const objects paired with same-named derived value types.
- `grimuah check` in a directory with no `architecture.config.json` prints that it could not load the config and tells you to scaffold, it does not lint anything else.
- The `default` preset has no `rootLib`, so it has no `lib` surface and no `lib/outcome.ts`. A project that wants the outcome pattern needs a preset with `rootLib` enabled, or an added surface.
- The scaffolded `tsconfig.json` excludes `**/*.spec.ts`, because the scaffolded tests run through node's type stripping and the project carries no `@types/node`. Install `@types/node`, add `"types": ["node"]`, and drop the exclusion when you want the tests typechecked.
- `grimuah add` writes `// TODO: implement` as the example file body. A surface left with only that file still fails the singleton check, and the comment is not a plan.
- The generated `.gitignore` ignores `.pi` and `.rpiv`, and keeps `.env.example` while ignoring the other `.env` files.
- The generated `package.json` declares only husky, typescript and commit-and-tag-version. Nothing else, no test runner and no bundler, so add those yourself.
- `upgrade` reports `upgrade: already up to date` when the closest preset is fully present. It does not upgrade a custom surface into a preset surface.

## Verification
1. `grimuah rules` prints the grouped rule table and exits 0.
2. `grimuah check` in the scaffolded project prints `grimuah check: clean` once every surface holds two or more files.
3. `pnpm check` runs the same check through the generated script.
4. `pnpm typecheck` exits 0 on the scaffold as generated.
5. The first commit passes the hook, which runs typecheck and the em-dash guard.
