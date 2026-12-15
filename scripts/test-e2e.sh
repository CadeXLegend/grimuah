#!/usr/bin/env bash
# e2e: end-to-end test for grimuah (architecture generator)
# Auto-cleanup via trap
# 60+ checks across init/check/add/remove/upgrade/layers/skills/oracle
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GRIMUAH="${GRIMUAH:-$ROOT/zig-out/bin/grimuah}"
TMPDIR="$(mktemp -d /tmp/grimuah-e2e-XXXXXXXX)"
P1="$TMPDIR/p1"
PASS=0; FAIL=0

cleanup() { rm -rf "$TMPDIR"; }
trap cleanup EXIT

ok()     { PASS=$((PASS+1)); echo "  ok $*"; }
fail()   { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
achk()   { cd "$P1" && "$GRIMUAH" check 2>&1 || true; }
dagok(){ jq -e '[.surfaces[].dagOrder] | sort == [range(length)]' "$1" >/dev/null; }

# ── 1. init default ──
"$GRIMUAH" init "$P1" --preset default 2>/dev/null <<< ""
for f in architecture.config.json tsconfig.json package.json .gitignore; do
  test -f "$P1/$f" && ok "$f" || fail "missing $f"
done
for d in utils services components; do
  test -d "$P1/src/$d" && ok "src/$d" || fail "missing src/$d"
  ls "$P1/src/$d"/*.spec.ts >/dev/null 2>&1 && ok "src/$d: spec" || fail "src/$d: no spec"
done

s=$(jq '.surfaces | length' "$P1/architecture.config.json"); test "$s" -eq 3 && ok "3 surfaces" || fail "expected 3, got $s"
dagok "$P1/architecture.config.json" && ok "dagOrder sequential" || fail "dagOrder not sequential"

# all src/ surfaces have depth 1
jq -e '[.surfaces[].depth] | map(. == 1) | all' "$P1/architecture.config.json" >/dev/null && ok "all surfaces depth 1" || fail "some surfaces not depth 1"

# every surface ships a spec beside its placeholder, so no surface is a one-file
# directory and a fresh scaffold clears its own check
( cd "$P1" && "$GRIMUAH" check >/dev/null 2>&1 ) && ok "fresh scaffold checks clean" || fail "fresh scaffold reports findings"

# ── 2. generated .gitignore ──
for entry in node_modules/ dist/ .pi .rpiv; do
  grep -q "$entry" "$P1/.gitignore" && ok ".gitignore: $entry" || fail ".gitignore: missing $entry"
done

# ── 3. generated .husky/ ──
test -f "$P1/.husky/pre-commit"           && ok ".husky/pre-commit"       || fail ".husky/pre-commit missing"
test -f "$P1/.husky/check-em-dash.sh"     && ok ".husky/check-em-dash.sh" || fail ".husky/check-em-dash.sh missing"
# no formatter ships with the scaffold, so no hook may call one
test -f "$P1/.husky/format-on-commit.sh"  && fail "format-on-commit.sh should not ship" || ok "no format-on-commit.sh"
grep -qE 'pnpm (lint|format)|biome' "$P1/.husky/pre-commit" && fail "pre-commit calls a missing script" || ok "pre-commit calls only shipped scripts"

# ── 4. package.json scripts ──
test "$(jq -r '.scripts.check' "$P1/package.json")" = "grimuah check" && ok "package.json: check runs grimuah" || fail "package.json: check is not grimuah check"
jq -e '[.scripts[] | select(test("biome"))] | length == 0' "$P1/package.json" >/dev/null && ok "package.json: no biome script" || fail "package.json: biome script left"
jq -e '.scripts.prepare' "$P1/package.json"   >/dev/null && ok "package.json: prepare script"  || fail "package.json: prepare missing"
jq -e '.scripts.release' "$P1/package.json"   >/dev/null && ok "package.json: release script"  || fail "package.json: release missing"
jq -e '.devDependencies.husky' "$P1/package.json"       >/dev/null && ok "package.json: husky dep"   || fail "package.json: husky missing"
jq -e '.devDependencies.typescript' "$P1/package.json"  >/dev/null && ok "package.json: typescript" || fail "package.json: typescript missing"
jq -e '.scripts.test' "$P1/package.json" >/dev/null && ok "package.json: test script" || fail "package.json: test missing"
jq -e '.devDependencies["commit-and-tag-version"]' "$P1/package.json" >/dev/null && ok "package.json: commit-and-tag-version" || fail "package.json: catv missing"

# ── 5. init bot ──
"$GRIMUAH" init "$TMPDIR/p2" --preset bot 2>/dev/null <<< "n"
s=$(jq '.surfaces | length' "$TMPDIR/p2/architecture.config.json"); test "$s" -eq 8 && ok "bot: 8 surfaces" || fail "bot: expected 8, got $s"
dagok "$TMPDIR/p2/architecture.config.json" && ok "bot: dagOrder 0-7" || fail "bot: dagOrder not sequential"
jq -e '.rootLib.enabled' "$TMPDIR/p2/architecture.config.json" >/dev/null && ok "bot: rootLib enabled" || fail "bot: rootLib missing"
# lib has depth 0, everything else depth 1
libd=$(jq -r '.surfaces[] | select(.name=="lib") | .depth' "$TMPDIR/p2/architecture.config.json")
test "$libd" = "0" && ok "bot: lib depth 0" || fail "bot: lib depth $libd"
alld1=$(jq '[.surfaces[] | select(.name!="lib") | .depth] | map(. == 1) | all' "$TMPDIR/p2/architecture.config.json")
test "$alld1" = "true" && ok "bot: all other surfaces depth 1" || fail "bot: some surfaces not depth 1"

# ── 6. init backend (middleware preset, tasks optional) ──
"$GRIMUAH" init "$TMPDIR/p3" --preset backend 2>/dev/null <<< ""
s=$(jq '.surfaces | length' "$TMPDIR/p3/architecture.config.json"); test "$s" -eq 4 && ok "backend: 4 surfaces (tasks not added)" || fail "backend: expected 4, got $s"
jq -e '.surfaces[] | select(.name=="middleware")' "$TMPDIR/p3/architecture.config.json" >/dev/null && ok "backend: has middleware" || fail "backend: middleware missing"
jq -e '.surfaces[] | select(.name=="tasks")' "$TMPDIR/p3/architecture.config.json" >/dev/null && fail "backend: tasks should not be present" || ok "backend: tasks not in preset"
jq -e '.rootLib.enabled' "$TMPDIR/p3/architecture.config.json" >/dev/null && ok "backend: rootLib enabled" || fail "backend: rootLib missing"
dagok "$TMPDIR/p3/architecture.config.json" && ok "backend: dagOrder sequential" || fail "backend: dagOrder not sequential"

# the absence rules and the one file they exempt. the shipped pattern has to name
# `undefined` to lift one into an outcome, so lib/outcome.ts is allowed to and the
# scaffold stays clean; a copy of it beside the original is not, which is what
# keeps the exemption from being a rule that silently never fires
p3out=$(cd "$TMPDIR/p3" && "$GRIMUAH" check 2>&1 || true)
echo "$p3out" | grep -q "names an absence" && fail "backend: shipped pattern trips undefined-literal" || ok "backend: shipped pattern exempt from undefined-literal"
echo "$p3out" | grep -q "do not use null"   && fail "backend: shipped pattern trips null-literal"      || ok "backend: shipped pattern exempt from null-literal"
echo "$p3out" | grep -q "is optional"       && fail "backend: shipped pattern declares an optional declaration" || ok "backend: shipped pattern declares nothing optional"
cp "$TMPDIR/p3/lib/outcome.ts" "$TMPDIR/p3/lib/beside.ts"
p3copy=$(cd "$TMPDIR/p3" && "$GRIMUAH" check 2>&1 || true)
echo "$p3copy" | grep -q "lib/beside.ts.*names an absence" && ok "backend: the exemption is the file, not the surface" || fail "backend: a copy of the pattern was exempted too"
rm "$TMPDIR/p3/lib/beside.ts"

# the carve-out machinery, end to end: an entry silences its rule in the file it
# names and nowhere else, a path that matches nothing is reported, and a rewrite of
# the config keeps the section
cat > "$TMPDIR/p3/src/services/row.service.ts" <<'ROW'
export const readRow = (row: Record<string, string>): string | null => (row.id === undefined ? null : row.id);
ROW
p3exempt=$(cd "$TMPDIR/p3" && "$GRIMUAH" check 2>&1 || true)
echo "$p3exempt" | grep -q "row.service.ts.*null" && ok "exemptions: the file reports before the carve-out" || fail "exemptions: fixture did not report"
jq '.exemptions = [{"rule": "null-literal", "paths": ["src/services/row.service.ts"], "reason": "a driver hands back null"}]' \
  "$TMPDIR/p3/architecture.config.json" > "$TMPDIR/p3/cfg.json"
mv "$TMPDIR/p3/cfg.json" "$TMPDIR/p3/architecture.config.json"
p3carved=$(cd "$TMPDIR/p3" && "$GRIMUAH" check 2>&1 || true)
echo "$p3carved" | grep -q "row.service.ts.*do not use null" && fail "exemptions: the carve-out did not hold" || ok "exemptions: the carved file is silent"
echo "$p3carved" | grep -q "row.service.ts.*names an absence" && ok "exemptions: the carve-out is the rule, not the file" || fail "exemptions: the file went quiet for every rule"
jq '.exemptions += [{"rule": "null-literal", "paths": ["src/services/moved-away.ts"], "reason": "the file this used to name"}]' \
  "$TMPDIR/p3/architecture.config.json" > "$TMPDIR/p3/cfg.json"
mv "$TMPDIR/p3/cfg.json" "$TMPDIR/p3/architecture.config.json"
p3stale=$(cd "$TMPDIR/p3" && "$GRIMUAH" check 2>&1 || true)
echo "$p3stale" | grep -q "moved-away.ts.*matches no file" && ok "exemptions: a stale carve-out is reported" || fail "exemptions: a stale carve-out went unreported"
"$GRIMUAH" add tasks --path src/tasks >/dev/null 2>&1 <<< "" || true
jq -e '.exemptions | length == 2' "$TMPDIR/p3/architecture.config.json" >/dev/null && ok "exemptions: a rewrite of the config keeps the section" || fail "exemptions: the rewrite dropped the section"

# ── 7. init backend with tasks answered yes ──
printf 'n\nn\ny\n' | "$GRIMUAH" init "$TMPDIR/p3-tasks" --preset backend 2>/dev/null
s=$(jq '.surfaces | length' "$TMPDIR/p3-tasks/architecture.config.json"); test "$s" -eq 5 && ok "backend+tasks: 5 surfaces" || fail "backend+tasks: expected 5, got $s"
jq -e '.surfaces[] | select(.name=="tasks")' "$TMPDIR/p3-tasks/architecture.config.json" >/dev/null && ok "backend+tasks: tasks added" || fail "backend+tasks: tasks missing"
dagok "$TMPDIR/p3-tasks/architecture.config.json" && ok "backend+tasks: dagOrder sequential" || fail "backend+tasks: dagOrder not sequential"

# ── 7. tsconfig ──
t=$(jq -r '.compilerOptions.target' "$P1/tsconfig.json");     test "$t" = "esnext"   && ok "tsconfig target esnext"     || fail "tsconfig target: $t"
m=$(jq -r '.compilerOptions.module' "$P1/tsconfig.json");     test "$m" = "ES2022"   && ok "tsconfig module ES2022"     || fail "tsconfig module: $m"
jq -e '.compilerOptions.noImplicitOverride' "$P1/tsconfig.json"        >/dev/null && ok "tsconfig noImplicitOverride"   || fail "tsconfig noImplicitOverride missing"
jq -e '.compilerOptions.noPropertyAccessFromIndexSignature' "$P1/tsconfig.json" >/dev/null && ok "tsconfig noPropertyAccessFromIndexSignature" || fail "tsconfig missing"
jq -e '.compilerOptions.noImplicitReturns' "$P1/tsconfig.json"         >/dev/null && ok "tsconfig noImplicitReturns"    || fail "tsconfig noImplicitReturns missing"
jq -e '.compilerOptions.noFallthroughCasesInSwitch' "$P1/tsconfig.json">/dev/null && ok "tsconfig noFallthroughCasesInSwitch" || fail "tsconfig missing"
jq -e '.compilerOptions.forceConsistentCasingInFileNames' "$P1/tsconfig.json" >/dev/null && ok "tsconfig forceConsistentCasingInFileNames" || fail "tsconfig missing"
jq -e '.exclude | index("**/*.spec.ts")' "$P1/tsconfig.json" >/dev/null && ok "tsconfig excludes scaffolded specs" || fail "tsconfig does not exclude specs"
jq -e '.compilerOptions.esModuleInterop' "$P1/tsconfig.json"          >/dev/null && ok "tsconfig esModuleInterop"      || fail "tsconfig esModuleInterop missing"
# lib/ holds the shipped outcome pattern and lib is a source root, so the
# include has to reach it and rootDir has to stay unset: a single rootDir
# cannot hold two source roots and tsc rejects the file as outside it
jq -e '[.include[] | select(. == "lib/**/*.ts")] | length == 1' "$P1/tsconfig.json" >/dev/null && ok "tsconfig includes lib" || fail "tsconfig does not include lib/**/*.ts"
jq -e '.compilerOptions.rootDir == null' "$P1/tsconfig.json" >/dev/null && ok "tsconfig sets no rootDir" || fail "tsconfig rootDir blocks the two source roots"
# exactOptionalPropertyTypes is not part of the strict default, so it is stated
# here: a fresh scaffold of every preset typechecks clean with it on
jq -e '.compilerOptions.exactOptionalPropertyTypes' "$P1/tsconfig.json" >/dev/null && ok "tsconfig exactOptionalPropertyTypes" || fail "tsconfig exactOptionalPropertyTypes missing"
jq -e '.compilerOptions.erasableSyntaxOnly' "$P1/tsconfig.json" >/dev/null && ok "tsconfig erasableSyntaxOnly" || fail "tsconfig erasableSyntaxOnly missing"
# strict should not be explicitly set (it is default in TS 6.0)
jq '.compilerOptions | has("strict")' "$P1/tsconfig.json" | grep -q false && ok "tsconfig strict not explicit" || fail "tsconfig strict is explicit"

# the shipped pattern must run as native TypeScript without transformation flags
if node --input-type=module - "$TMPDIR/p3/lib/outcome.ts" <<'JS'
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
const outcome = await import(pathToFileURL(process.argv[2]).href);
const expected = {
  ArrayFailureReason: { IndexOutOfBounds: 'IndexOutOfBounds', EmptyArray: 'EmptyArray' },
  OperationFailureReason: { NotFound: 'NotFound', ValidationError: 'ValidationError', ApiError: 'ApiError', Timeout: 'Timeout' },
  InputFailureReason: { EmptyValue: 'EmptyValue', InvalidFormat: 'InvalidFormat' },
  AbsenceFailureReason: { Missing: 'Missing', NotConfigured: 'NotConfigured' },
  JsonParseFailureReason: { InvalidJson: 'InvalidJson' },
};
for (const [name, value] of Object.entries(expected)) {
  assert.deepEqual(outcome[name], value);
  assert.ok(Object.isFrozen(outcome[name]));
}
assert.deepEqual(outcome.safeJsonParse('{"value":1}'), { succeeded: true, result: { value: 1 } });
assert.deepEqual(outcome.safeJsonParse('{'), { succeeded: false, reason: 'InvalidJson' });
JS
then ok "native TypeScript: generated failure names, values and helper behavior preserved"
else fail "native TypeScript: generated outcome pattern cannot run unchanged"
fi

jq '.include = ["lib/**/*.ts"]' "$TMPDIR/p3/tsconfig.json" > "$TMPDIR/p3/tsconfig.reason-types.json"
cat > "$TMPDIR/p3/lib/reason-types.ts" <<'TS'
import { ArrayFailureReason, OperationFailureReason, InputFailureReason, AbsenceFailureReason, JsonParseFailureReason } from './outcome.ts';
const reasons: readonly [ArrayFailureReason, OperationFailureReason, InputFailureReason, AbsenceFailureReason, JsonParseFailureReason] = [
  ArrayFailureReason.EmptyArray, OperationFailureReason.ApiError, InputFailureReason.InvalidFormat,
  AbsenceFailureReason.Missing, JsonParseFailureReason.InvalidJson,
];
export const invalidJson: JsonParseFailureReason = reasons[4];
TS
if "$ROOT/node_modules/.bin/tsc" --project "$TMPDIR/p3/tsconfig.reason-types.json" > "$TMPDIR/reason-types.log" 2>&1; then
  ok "const vocabulary: all five names retain value and type imports"
else
  fail "const vocabulary: generated value and type names changed"
  tail -20 "$TMPDIR/reason-types.log"
fi
printf '\nArrayFailureReason.EmptyArray = "changed";\nconst invalid: ArrayFailureReason = "not-a-reason";\n' >> "$TMPDIR/p3/lib/reason-types.ts"
if "$ROOT/node_modules/.bin/tsc" --project "$TMPDIR/p3/tsconfig.reason-types.json" > "$TMPDIR/reason-types-negative.log" 2>&1; then
  fail "const vocabulary: compiler accepted invalid mutation and reason"
elif grep -q 'TS2540' "$TMPDIR/reason-types-negative.log" && grep -q 'TS2322' "$TMPDIR/reason-types-negative.log"; then
  ok "const vocabulary: compiler rejects mutation and unknown reasons"
else
  fail "const vocabulary: compiler failed for an unrelated reason"
  tail -20 "$TMPDIR/reason-types-negative.log"
fi
rm "$TMPDIR/p3/lib/reason-types.ts" "$TMPDIR/p3/tsconfig.reason-types.json"

for preset in default webapp cli backend bot; do
  generated="$TMPDIR/erasable-$preset"
  "$GRIMUAH" init "$generated" --preset "$preset" 2>/dev/null <<< ""
  if "$ROOT/node_modules/.bin/tsc" --project "$generated/tsconfig.json" > "$TMPDIR/typecheck-$preset.log" 2>&1; then
    ok "erasable TypeScript: $preset scaffold typechecks"
  else
    fail "erasable TypeScript: $preset scaffold does not typecheck"
    tail -20 "$TMPDIR/typecheck-$preset.log"
  fi
done

# ── 8. example file suffixes ──
test -f "$P1/src/utils/example.util.ts"          && ok "example.util.ts"          || fail "missing example.util.ts"
test -f "$P1/src/services/example.service.ts"    && ok "example.service.ts"       || fail "missing example.service.ts"
test -f "$P1/src/components/example.component.ts"&& ok "example.component.ts"      || fail "missing example.component.ts"

# ── 9. no biome output ──
test -f "$P1/biome.json" && fail "biome.json should not be written" || ok "no biome.json"
test -d "$P1/.grimuah-rules" && fail ".grimuah-rules should not be written" || ok "no .grimuah-rules"

# ── 10. the scaffold carries no subprocess and no other linter ──
grep -rqE 'biome' "$P1/src" "$P1/package.json" "$P1/.husky" && fail "scaffold still references biome" || ok "scaffold references no other linter"

# ── 11. grimuah check clean ──
echo "// extra" > "$P1/src/utils/second.util.ts"
echo "// extra" > "$P1/src/services/second.service.ts"
echo "// extra" > "$P1/src/components/second.component.ts"
achk | grep -q "grimuah check: clean" && ok "grimuah check: clean on multi-file" || fail "grimuah check not clean"

# ── 14. grimuah check catches wrong suffix ──
echo "junk" > "$P1/src/services/wrong.txt"
achk | grep -qE "wrong\.txt.*does not match" && ok "grimuah check: catches wrong suffix" || fail "grimuah check: missed wrong suffix"
rm "$P1/src/services/wrong.txt"

# ── 15. grimuah check catches centralized dirs ──
mkdir -p "$P1/src/config"
echo "export {}" > "$P1/src/config/app.config.ts"
achk | grep -q "centralized.*config/" && ok "grimuah check: catches centralized config/" || fail "grimuah check: missed centralized dir"
rm -rf "$P1/src/config"

# ── 16. grimuah check catches import firewall ──
echo "import { x } from '../components';" > "$P1/src/services/import-test.service.ts"
achk | grep -q "importing from 'components'" && ok "grimuah check: catches import firewall" || fail "grimuah check: missed import violation"
rm "$P1/src/services/import-test.service.ts"

# ── 16b. grimuah check catches the three rules no other engine could compile ──
printf 'export const f = (): number => {\n  let x = 1;\n  return x;\n};\n' > "$P1/src/utils/let.util.ts"
achk | grep -q "do not use let" && ok "grimuah check: catches let" || fail "grimuah check: missed let"
printf 'export const g = (x: number): number => {\n  switch (x) {\n    case 1: return 1;\n    default: return 0;\n  }\n};\n' > "$P1/src/utils/switch.util.ts"
achk | grep -q "do not use switch" && ok "grimuah check: catches switch" || fail "grimuah check: missed switch"
# byte escapes, because $'\u2014' only encodes UTF-8 when the runner's locale does
printf 'export const s = "a %s b";\n' $'\xe2\x80\x94' > "$P1/src/utils/emdash.util.ts"
achk | grep -q "do not use em-dashes" && ok "grimuah check: catches em-dash" || fail "grimuah check: missed em-dash"
rm -f "$P1/src/utils/let.util.ts" "$P1/src/utils/switch.util.ts" "$P1/src/utils/emdash.util.ts"
achk | grep -q "grimuah check: clean" && ok "grimuah check: clean again after the three rules" || fail "grimuah check: not clean after cleanup"

# the old enum-oriented rule ids remain valid but cannot disable the new ban
cat > "$P1/src/utils/vocabulary.util.ts" <<'VOCABULARY'
export const Mode = { Active: 'active', Pending: 'pending' } as const;
export type Mode = (typeof Mode)[keyof typeof Mode];
export type ResultKind = 'Ready' | 'Stopped';
VOCABULARY
achk > "$TMPDIR/const-vocabulary.log"
grep -q 'use enum\|Declare a string enum' "$TMPDIR/const-vocabulary.log" && fail "enum policy: const objects or unions still recommend enums" || ok "enum policy: const objects and type-only unions accepted"
jq '.rules = {"as-const": false, "literal-union-enum": false, "enum-placement": false}' "$P1/architecture.config.json" > "$P1/tmp.json"
mv "$P1/tmp.json" "$P1/architecture.config.json"
printf 'export enum Legacy { Active = "active" }\nexport const enum LegacyConst { Pending = "pending" }\n' > "$P1/src/utils/vocabulary.util.ts"
achk > "$TMPDIR/enum-ban.log"
grep -q 'has no rule for' "$TMPDIR/enum-ban.log" && fail "enum policy: deprecated ids rejected" || ok "enum policy: deprecated ids remain compatible"
test "$(grep -c 'TypeScript enum declarations' "$TMPDIR/enum-ban.log")" -eq 2 && ok "enum policy: deprecated toggles do not disable either enum form" || fail "enum policy: executable enum escaped the new ban"
jq '.exemptions += [{"rule": "literal-union-enum", "paths": ["src/utils/vocabulary.util.ts"], "reason": "legacy consumer config"}]' "$P1/architecture.config.json" > "$P1/tmp.json"
mv "$P1/tmp.json" "$P1/architecture.config.json"
achk > "$TMPDIR/enum-exemption.log"
grep -q 'TypeScript enum declarations' "$TMPDIR/enum-exemption.log" && ok "enum policy: deprecated exemptions do not disable enum-declaration" || fail "enum policy: legacy exemption disabled the new rule"
jq 'del(.rules) | .exemptions |= map(select(.reason != "legacy consumer config"))' "$P1/architecture.config.json" > "$P1/tmp.json"
mv "$P1/tmp.json" "$P1/architecture.config.json"
rm "$P1/src/utils/vocabulary.util.ts"

# ── 17. add ──
cd "$P1" && "$GRIMUAH" add validators 2>/dev/null || true
test -d "$P1/src/validators" && ok "add: creates dir" || fail "add: no dir"
test -f "$P1/src/validators/example.validator.ts" && ok "add: example.validator.ts" || fail "add: no example"
test -f "$P1/src/validators/example.validator.spec.ts" && ok "add: spec beside the example" || fail "add: no spec"
jq -e '[.surfaces[] | select(.name=="validators") | .innateMembers[]] | index(".regex-patterns.ts")' "$P1/architecture.config.json" >/dev/null && ok "add: regex-patterns innate" || fail "add: regex-patterns missing"
jq -e '.surfaces[] | select(.name=="validators")' "$P1/architecture.config.json" >/dev/null && ok "add: surface in config" || fail "add: missing from config"
test "$(jq -c '.surfaces[] | select(.name=="validators") | .allowedImports' "$P1/architecture.config.json")" = "[]" && ok "add: no imports the DAG already implies" || fail "add: wrote a redundant allowedImports entry"

# ── 18. add suffix heuristics ──
cd "$P1" && "$GRIMUAH" add guards 2>/dev/null || true
test "$(jq -r '.surfaces[] | select(.name=="guards") | .suffixes[0]' "$P1/architecture.config.json")" = ".guard.ts" && ok "add guards: .guard.ts" || fail "add guards"
cd "$P1" && "$GRIMUAH" add states 2>/dev/null || true
test "$(jq -r '.surfaces[] | select(.name=="states") | .suffixes[0]' "$P1/architecture.config.json")" = ".state.ts" && ok "add states: .state.ts" || fail "add states"
cd "$P1" && "$GRIMUAH" add repositories 2>/dev/null || true
test "$(jq -r '.surfaces[] | select(.name=="repositories") | .suffixes[0]' "$P1/architecture.config.json")" = ".repo.ts" && ok "add repos: .repo.ts" || fail "add repos"

# ── 19. add rejects duplicate ──
cd "$P1" && "$GRIMUAH" add validators 2>&1 | grep -q "already exists" && ok "add: rejects duplicate" || fail "add: duplicate allowed"

# ── 20. remove ──
cd "$P1" && "$GRIMUAH" remove validators 2>&1 | grep -q "removed surface" && ok "remove: succeeded" || fail "remove: failed"
test ! -d "$P1/src/validators" && ok "remove: dir deleted" || fail "remove: dir left"
jq -e '.surfaces[] | select(.name=="validators")' "$P1/architecture.config.json" >/dev/null 2>&1 && fail "remove: surface left in config" || ok "remove: stripped from config"

# ── 21. remove non-existent ──
cd "$P1" && "$GRIMUAH" remove nonexistent 2>&1 | grep -q "not found" && ok "remove: errors on missing" || fail "remove: no error"

# ── 22. upgrade "already up to date" ──
cd "$P1" && "$GRIMUAH" upgrade 2>&1 | grep -q "already up to date" && ok "upgrade: already up to date" || fail "upgrade: unexpected"

# ── 23. upgrade preserves user-added surface ──
cd "$P1" && "$GRIMUAH" add custom 2>/dev/null || true
jq -e '.surfaces[] | select(.name=="custom")' "$P1/architecture.config.json" >/dev/null && ok "upgrade: custom surface added via add" || fail "upgrade: custom surface not added"
cd "$P1" && "$GRIMUAH" upgrade 2>&1 | grep -q "already up to date" && ok "upgrade: preserves user surface" || fail "upgrade: user surface issue"
cd "$P1" && "$GRIMUAH" sync 2>&1 | grep -q "already up to date" && ok "sync: the alias answers the same" || fail "sync: the alias did not answer"
jq -e '.surfaces[] | select(.name=="custom")' "$P1/architecture.config.json" >/dev/null && ok "  custom surface still in config" || fail "  custom surface removed"

# ── 24. disable layers ──
cd "$P1"
jq '.layers.cosmetic = false | .layers.structural = false | .layers.resilience = false | .layers.behavioural = false' architecture.config.json > tmp.json
mv tmp.json architecture.config.json
achk | grep -q "grimuah check: clean" && ok "all layers disabled: clean" || fail "all layers disabled: still flagged"
jq '.layers.cosmetic = true | .layers.structural = true | .layers.resilience = true | .layers.behavioural = true' architecture.config.json > tmp.json
mv tmp.json architecture.config.json

# ── 25. a redundant allowedImports entry ──
# the corpus cannot carry this one: its fixtures go under src/probe, which is no
# surface, and every scaffold's own lists are empty since the generators stopped
# writing implied entries. the check writes one instead
cd "$P1"
jq '.surfaces = [.surfaces[] | if .name == "components" then .allowedImports = ["utils"] else . end]' architecture.config.json > tmp.json
mv tmp.json architecture.config.json
achk | grep -q "grants 'utils' (dagOrder 0), which the dag already permits" && ok "check: catches a redundant allowedImports entry" || fail "check: missed a redundant allowedImports entry"
jq '.surfaces = [.surfaces[] | if .name == "components" then .allowedImports = [] else . end]' architecture.config.json > tmp.json
mv tmp.json architecture.config.json
achk | grep -q "which the dag already permits" && fail "check: redundant entry survived its removal" || ok "check: clean again after the entry is removed"

# ── 26. per-rule toggles ──
# a layer is a category and every rule inside it has its own name, so the config
# turns one rule off without touching the rest of its layer
cd "$P1"
printf 'export const label = "before \xe2\x80\x94 after";\nexport function toggled(): string { let value = "x"; return value; }\n' > src/utils/toggled.util.ts
achk | grep -q "do not use em-dashes" && ok "toggles: the rule reports while it is on" || fail "toggles: the rule did not report"

jq '.rules = {"em-dash": false}' architecture.config.json > tmp.json && mv tmp.json architecture.config.json
achk > "$TMPDIR/toggled.log" 2>&1 || true
grep -q "do not use em-dashes" "$TMPDIR/toggled.log" && fail "toggles: the rule still reports after being named off" || ok "toggles: the named rule stops reporting"
grep -q "do not use let" "$TMPDIR/toggled.log" && ok "toggles: the rules beside it keep reporting" || fail "toggles: the rest of the layer stopped too"

# a rule named on inside a layer that is off stays off, because the layer is the
# gate and the rule only narrows it
jq '.layers.cosmetic = false | .rules = {"em-dash": true}' architecture.config.json > tmp.json && mv tmp.json architecture.config.json
achk | grep -q "do not use em-dashes" && fail "toggles: a rule outlived its disabled layer" || ok "toggles: a disabled layer still wins"
jq '.layers.cosmetic = true' architecture.config.json > tmp.json && mv tmp.json architecture.config.json

# a name the table does not have is a typo that would leave the rule it meant to
# silence running, so the run stops with the name it could not match
jq '.rules = {"em-dashes": false}' architecture.config.json > tmp.json && mv tmp.json architecture.config.json
achk | grep -q "has no rule for" && ok "toggles: a name with no rule stops the run" || fail "toggles: an unknown rule name was accepted"

# the commands that rewrite the config have to carry the section, or a user's
# toggles disappear the first time they add a surface
jq '.rules = {"em-dash": false}' architecture.config.json > tmp.json && mv tmp.json architecture.config.json
"$GRIMUAH" add toggled-surface >/dev/null 2>&1 || true
"$GRIMUAH" remove toggled-surface >/dev/null 2>&1 || true
jq -e '.rules == {"em-dash": false}' architecture.config.json >/dev/null && ok "toggles: a rewrite of the config keeps the section" || fail "toggles: the rewrite dropped the section"
jq -e '.sourceRoots == ["src"]' architecture.config.json >/dev/null && ok "toggles: the rewrite keeps the declared source roots" || fail "toggles: the rewrite dropped the source roots"
jq 'del(.rules)' architecture.config.json > tmp.json && mv tmp.json architecture.config.json
rm -f src/utils/toggled.util.ts
# the scaffold carries surfaces of one file each, so the run is never clean here:
# what has to be gone is every finding the fixture produced
achk | grep -q "toggled.util.ts" && fail "toggles: a finding outlived the removed fixture" || ok "toggles: no finding is left over the removed fixture"

# ── 27. rule listing ──
# the listing is the discovery path for the config keys, and it reads no config,
# so it answers the same question in any directory
cd "$TMPDIR"
"$GRIMUAH" rules 2>&1 | grep -q "em-dash" && ok "rules: lists a rule name" || fail "rules: name missing"
"$GRIMUAH" rules 2>&1 | grep -q "^hygiene" && ok "rules: groups by layer" || fail "rules: no layer heading"
"$GRIMUAH" rules 2>&1 | grep -q '"rules": { "<name>": false }' && ok "rules: says how a name is used" || fail "rules: no usage line"
# every rule of the table has to appear, or a name nobody can find is a rule
# nobody can turn off. the schema lists the same set, so the two count against
# each other rather than against a number that goes stale
listed=$("$GRIMUAH" rules 2>&1 | grep -cE '^  [a-z][a-z-]+ +[a-z]+ +')
schema_rows=$(jq '.properties.rules.properties | length' "$ROOT/src/architecture.schema.json")
test "$listed" -eq "$schema_rows" && ok "rules: lists all $listed rules" || fail "rules: listed $listed of $schema_rows rows"

# ── 28. skills ──
# the skills are embedded in the binary, so what it hands over has to be the file
# the repository carries. the count comes off the tree rather than a number, so a
# skill added to skills/ and not embedded fails here
cd "$TMPDIR"
shipped=$(find "$ROOT/skills" -mindepth 2 -name SKILL.md | wc -l | tr -d ' ')
listed=$("$GRIMUAH" skills list 2>&1 | grep -cE '^  grimuah-[a-z-]+$' || true)
test "$listed" -eq "$shipped" && ok "skills: lists all $shipped skills" || fail "skills: listed $listed of $shipped"

unlisted=0
for skill_dir in "$ROOT"/skills/*/; do
  skill_name=$(basename "$skill_dir")
  "$GRIMUAH" skills list 2>&1 | grep -q "^  $skill_name$" || unlisted=1
done
test "$unlisted" -eq 0 && ok "skills: every folder is listed" || fail "skills: a folder is missing from the listing"

"$GRIMUAH" skills install >/dev/null 2>&1 || true
test "$(find "$TMPDIR/.agents/skills" -name SKILL.md | wc -l | tr -d ' ')" -eq "$shipped" && ok "skills install: writes every skill" || fail "skills install: wrong file count"

identical=0
for skill_dir in "$ROOT"/skills/*/; do
  skill_name=$(basename "$skill_dir")
  cmp -s "$skill_dir/SKILL.md" "$TMPDIR/.agents/skills/$skill_name/SKILL.md" || identical=1
done
test "$identical" -eq 0 && ok "skills install: byte-identical to the tree" || fail "skills install: content differs from the tree"

"$GRIMUAH" skills install 2>&1 | grep -q "skipped" && ok "skills install: keeps an existing file" || fail "skills install: overwrote without --force"
printf 'hand edited\n' > "$TMPDIR/.agents/skills/grimuah-setup/SKILL.md"
"$GRIMUAH" skills install >/dev/null 2>&1 || true
grep -q "hand edited" "$TMPDIR/.agents/skills/grimuah-setup/SKILL.md" && ok "skills install: kept the hand edit" || fail "skills install: lost the hand edit"
"$GRIMUAH" skills install --force >/dev/null 2>&1 || true
cmp -s "$ROOT/skills/grimuah-setup/SKILL.md" "$TMPDIR/.agents/skills/grimuah-setup/SKILL.md" && ok "skills install --force: rewrote the edit" || fail "skills install --force: left the edit"

"$GRIMUAH" skills install grimuah-setup --path vendor/skills >/dev/null 2>&1 || true
test -f "$TMPDIR/vendor/skills/grimuah-setup/SKILL.md" && ok "skills install --path: honoured" || fail "skills install --path: ignored"
if "$GRIMUAH" skills install no-such-skill >/dev/null 2>&1; then fail "skills install: unknown name accepted"; else ok "skills install: unknown name fails"; fi

# ── 28b. patterns keep a copy of the shipped outcome template ──
# the example imports a real `lib/outcome.ts` instead of reaching into
# src/templates, so the copy has to be the template byte for byte
diff -q "$ROOT/src/templates/outcome.ts" "$ROOT/examples/patterns/lib/outcome.ts" >/dev/null \
  && ok "patterns: outcome copy matches the template" \
  || fail "patterns: outcome copy drifted from src/templates/outcome.ts"

# ── 28c. version and self-update ──
# the suite runs the debug build, which has no published counterpart, so the
# update itself stops before any network and only its opening line is checked
manifest_version=$(jq -r .version "$ROOT/package.json")
if [ "$("$GRIMUAH" --version 2>&1)" = "grimuah $manifest_version" ]; then
  ok "version: matches package.json"
else
  fail "version: reported $("$GRIMUAH" --version 2>&1), package.json says $manifest_version"
fi
"$GRIMUAH" 2>&1 | grep -q "grimuah self-update" && ok "usage: lists self-update" || fail "usage: self-update missing"
# the update is run with no curl on PATH, so it stops before any network whatever
# build this is: a debug build has no published counterpart, a release build has
# no downloader. the suite stays offline either way
if PATH=/nonexistent "$GRIMUAH" self-update >"$TMPDIR/self-update.log" 2>&1; then
  fail "self-update: reported success with nothing to update from"
else
  grep -q "^self-update: " "$TMPDIR/self-update.log" &&
    ok "self-update: fails with a reason when it cannot update" ||
    fail "self-update: failed without a reason"
fi

# ── 28d. adopt an existing project ──
# adopt registers the folders a tree already has, so the fixture is a bare tree
# with two known surface directories and one no preset names
AD="$TMPDIR/adopt"
mkdir -p "$AD/src/utils" "$AD/src/services" "$AD/src/http"
printf 'export function respond(): string {\n  return "ok";\n}\n' > "$AD/src/http/respond.http.ts"
(cd "$AD" && "$GRIMUAH" adopt) >"$TMPDIR/adopt.log" 2>&1 || true
test -f "$AD/architecture.config.json" && ok "adopt: writes the config" || fail "adopt: no config"
test -f "$AD/architecture.schema.json" && ok "adopt: writes the schema" || fail "adopt: no schema"
test "$(jq '.surfaces | length' "$AD/architecture.config.json")" -eq 2 &&
  ok "adopt: registers the two known surfaces" || fail "adopt: wrong surface count"
jq -e '[.surfaces[].dagOrder] | sort == [range(length)]' "$AD/architecture.config.json" >/dev/null &&
  ok "adopt: dagOrder is gapless" || fail "adopt: dagOrder has a gap"
jq -e '.layers.cosmetic and .layers.structural and (.layers.resilience | not) and (.layers.behavioural | not)' \
  "$AD/architecture.config.json" >/dev/null &&
  ok "adopt: starts with the two structural layers" || fail "adopt: wrong layer defaults"
grep -q "src/http" "$TMPDIR/adopt.log" && ok "adopt: names the unregistered directory" || fail "adopt: no unregistered line"
test -f "$AD/src/http/respond.http.ts" && ok "adopt: leaves the tree alone" || fail "adopt: touched a source file"
if (cd "$AD" && "$GRIMUAH" adopt) >/dev/null 2>&1; then
  fail "adopt: overwrote a config without --force"
else
  ok "adopt: keeps an existing config"
fi
(cd "$AD" && "$GRIMUAH" adopt --force) >/dev/null 2>&1 && ok "adopt: --force rewrites it" || fail "adopt: --force failed"
(cd "$AD" && "$GRIMUAH" adopt --preset nope) >/dev/null 2>&1 && fail "adopt: an unknown preset was accepted" || ok "adopt: an unknown preset fails"
adopt_log=$(cd "$AD" && "$GRIMUAH" check 2>&1 || true)
case "$adopt_log" in
  *"grimuah check:"*) ok "adopt: the adopted project checks" ;;
  *) fail "adopt: check did not run on the adopted project" ;;
esac

# ── 29. frozen oracle ──
oracle_log="$TMPDIR/oracle.log"
if bash "$ROOT/tests/oracle/check.sh" >"$oracle_log" 2>&1; then
  ok "frozen oracle: corpus findings unchanged"
else
  fail "frozen oracle: corpus findings changed"
  tail -20 "$oracle_log"
fi

echo ""
echo "$PASS passed, $FAIL failed"
test "$FAIL" -eq 0
