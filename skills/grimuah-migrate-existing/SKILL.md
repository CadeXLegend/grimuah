---
name: "grimuah-migrate-existing"
description: "Adopt grimuah inside an existing TypeScript repository, layer by layer, without a big-bang rewrite: build the config, register existing directories as surfaces, rename to suffixes, and turn the layers on as the code converges."
version: 1
created: "2026-09-20"
updated: "2026-09-23"
---
## When to Use
Use this skill when the repository already exists and grimuah must move in: a legacy `src/` tree, a service that predates the rules, or a monorepo where only one package is ready to be gated.

Do not use it for a greenfield project, where scaffolding is faster (that is the setup skill).

## Procedure
1. Inventory the trees before touching anything. List the top-level source directories and what each one does, and note which ones already have a single role (routers, repositories, UI) and which are drawers holding everything. The drawers are the ones that need split work rather than a surface entry.

2. Run `grimuah adopt` at the repository root. It reads every directory any preset names, picks the preset whose surfaces are present, registers the ones that exist and writes `architecture.config.json` and `architecture.schema.json` with `dagOrder` numbered from zero, so a directory that is missing leaves no gap. It leaves the source tree, `package.json`, `tsconfig.json` and the git hooks alone, and it refuses to overwrite a config already in place unless `--force` is passed. Pass `--preset <name>` when the detection picked the wrong graph.

3. Read what it printed. Directories under the source roots that no surface covers come back as a list, each one a `grimuah add <name> --path <dir>` to run. `grimuah add` appends the surface at the deepest `dagOrder` and writes an `example<suffix>.ts` and its spec into the directory, so delete both in an existing tree, and move the surface up the `dagOrder` list when the folder belongs lower.

4. Commit the config and the schema, so the migration has a baseline. `grimuah check` reads `architecture.config.json` from the current directory, so it must run at the repo root. Add `"check": "grimuah check"` to the existing `package.json` scripts, keeping whatever name the project already uses for other gates.

5. Narrow `sourceRoots` when the tree is bigger than the part you are converging: it lists the trees grimuah looks at, and `rootLib` adds one shared root. Only paths under those roots are linted at all, so a repo with a legacy `scripts/` or a generated `vendor/` tree can simply not declare it. `adopt` fills it with the preset roots that exist; start with the one subtree you intend to converge this week, and extend it as each tree goes clean. A config with no `sourceRoots` derives one lint root per surface instead.

6. The config `adopt` wrote starts at stage 1 of the table below, with the layers that describe the shape of the code rather than the code itself:

| Stage | Layers | What it asks of you |
| ----- | ------ | ------------------- |
| 1 | `cosmetic`, `structural` | file names, file locations, and the direction of imports |
| 2 | plus `resilience` | rewrite `let`, `switch`, C-style `for`, `==`, `null`, `undefined`, `as any`, executable `enum` and `const enum`, and give every optional property, parameter, method and class member a default or a definition |
| 3 | plus `behavioural` | convert `throw` into returned outcomes, handle every `catch` |
| 4 | plus the pre-commit gate | add `grimuah check` to the hook once the tree is clean |

Set the stage in `architecture.config.json` by turning the not-yet-adopted layers off. Nothing else changes, and the checks that do run report the truth about the tree.

7. Land stage one as one mechanical pass per surface: rename files to the surface's suffixes (`.service.ts`, `.repo.ts`, `.component.ts`, `.util.ts`), update the imports that named the old paths, and dissolve any central `config/`, `types/` or `models/` directory into the surfaces that consume its contents. That last step is the one that usually changes the code rather than the paths, and it is worth splitting across pull requests per surface.

8. Give every surface two or more files as you go, since the singleton rule reports a one-file surface and an empty one. A directory whose single file is real has three honest endings: it gains a second real file, it merges into the surface that consumes it, or it stops being a surface and its file moves somewhere that is.

9. Land stage two file by file. Use these replacements:
   - `const` for `let`, except for module-level mutable caches
   - a `Record` dispatch table for `switch`
   - `map`, `filter`, `reduce`, or non-accumulating `for..of` for `for (;;)`
   - the intended type for `as any`
   - a const object with `as const` for executable `enum` or `const enum`

   Keep type-only literal unions without a runtime object. Use `Object.freeze` only for shallow runtime immutability. The object remains at runtime, while `as const` and types erase.

   For named runtime vocabularies, obey `constant-object-placement`. If `config_weight >= 4` or the matching sibling config exists, move the vocabulary to its owning `.config.ts`.

   Absence is the one that changes a signature rather than a line: `null`, `undefined` and a `?` on a property or a parameter all go, and a value that may not be there becomes an `Outcome` from `lib/outcome.ts`, lifted with `fromUndefined` where it enters. Land that part with stage three, since it is the same signature-changing pass.

   When migrating generated failure vocabularies, preserve exported value names, exported type names, member keys, and values. Pair each const object with a same-named derived value type, such as `type Reason = typeof Reason[keyof typeof Reason]`. The five generated failure vocabularies use frozen objects with these paired types. Replace member-specific type references such as `Reason.Member` with `typeof Reason.Member`. A const object does not automatically reproduce numeric-enum reverse mappings.

10. Land stage three last, because it is the only stage that changes function signatures. Move the shipped `lib/outcome.ts` in as-is, then convert the fallible functions one surface at a time, starting at the deepest surface so the callers can be updated in the same pass.

11. Turn `grimuah check` on in the pre-commit hook only when the tree is clean, and keep the hook's existing commands. Until then, run it in CI as an informational step or not at all, but never as a blocking gate that everyone learns to bypass.

## Pitfalls
- `as-const`, `literal-union-enum`, and `enum-placement` remain DEPRECATED NO-OP compatibility IDs. Existing toggles and exemptions parse but cannot disable `enum-declaration` or `constant-object-placement`. Use the new IDs for their own toggles or exemptions.
- Generated compiler configs and the repository template compiler config enable `erasableSyntaxOnly: true`. Preserve this compiler guard against non-erasable syntax. Node 24's optional transform flag does not change the flag-free policy, and Node 26 removed that flag.
- Ambient third-party enum contracts are not executable declarations. Preserve them, Zig enums, historical descriptions, and intentional enum-negative fixtures.
- The generator leaves one `example<suffix>.ts` per surface, plus the spec beside it. Delete both in an existing directory, and remember the surface still counts as a singleton until a second real file lands.
- `grimuah add` never moves or renames files. Registering a surface and renaming its contents are two separate passes.
- `grimuah check` in a directory with no config, or in a subdirectory of the repo, does not walk upward looking for one. Run it at the root.
- Turning a layer off does not silence the surface and edge model entirely: the firewall and singleton checks live in the pre-pass tier, and the structural toggle is the switch over them, so keep `structural` on from stage one.
- A `depth` value that does not match the real nesting is harmless, while `dagOrder` decides what the firewall allows. Expect to spend the time on `dagOrder` and to leave `depth` approximate.
- Monorepo paths work as surfaces exactly as they are: `packages/core` and `apps/web` are legal surface paths, and each needs a place in the `dagOrder` sequence.
- An import firewall failure in a legacy tree is usually a real cycle or a genuine layering violation, not a config gap. Adding `allowedImports` entries until it goes quiet converts the gate into decoration, so fix the direction instead.
- The 500-line file limit and the duplication family will fire constantly on old code. They are warnings, so they do not block the migration, but extracting the shared helper once clears several of them at a time.

## Verification
1. `grimuah check` exits 0 at the repository root, with every remaining printed line deliberate.
2. `pnpm typecheck` exits 0, which proves the renames did not break imports.
3. Every adopted tree is covered by a `sourceRoots` entry or the `rootLib` path, and every tree left out is left out on purpose.
4. Every surface in the config holds two or more files, or has been removed from the config.
5. The commit or pull request that turns a layer on says which layer and which surface it covered.
