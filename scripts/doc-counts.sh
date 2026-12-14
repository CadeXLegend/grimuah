#!/usr/bin/env bash
# keep the counts the docs state in step with the things they count
#
# `rule-docs.sh` owns the rule table's own numbers. this script owns the rest:
# the gate counts the performance skill quotes, and what each frozen corpus
# holds
#
# every number here is read from a run or from the tree, because a count typed
# by hand goes stale on the next commit that lands. a failing suite stops the
# rewrite, so a number from a half-finished run never reaches a doc
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1

# shellcheck source=lib/rewrite-line.sh
source "$(dirname "$0")/lib/rewrite-line.sh"

skill=.agents/skills/optimise-grimuah-performance/SKILL.md
oracle=tests/oracle/README.md

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# the unit suite states its total in the build summary, the e2e suite on its
# last line. both are run here rather than trusted from a note
if ! zig build test --summary all 2>&1 | tee "$work/tests.log"; then
  echo "doc-counts: zig build test failed" >&2
  exit 1
fi
tests_pattern='s/.*; \([0-9][0-9]*\)\/[0-9][0-9]* tests passed.*/\1/p'
tests=$(sed -n "$tests_pattern" "$work/tests.log" | tail -1)

if ! bash scripts/test-e2e.sh 2>&1 | tee "$work/e2e.log"; then
  echo "doc-counts: scripts/test-e2e.sh failed" >&2
  exit 1
fi
checks_pattern='s/^\([0-9][0-9]*\) passed, 0 failed$/\1/p'
checks=$(sed -n "$checks_pattern" "$work/e2e.log" | tail -1)

# a missing count means the output shape moved, which would otherwise rewrite a
# doc with an empty number and call it done
if [ -z "$tests" ] || [ -z "$checks" ]; then
  echo "doc-counts: could not read a count from the suite output" >&2
  exit 1
fi

# the tree is the source of truth for the rest. tracked files only, so a local
# scratch file in the corpus cannot inflate a fixture count
rules=$(grep -c '^        \.name = "' src/rules.zig)
lint_files=$(git ls-files tests/lint-corpus | wc -l | tr -d ' ')
lint_lintable=$(git ls-files 'tests/lint-corpus/*.ts' \
  'tests/lint-corpus/*.tsx' | wc -l | tr -d ' ')
hygiene_files=$(git ls-files tests/hygiene-corpus | wc -l | tr -d ' ')
lint_rows=$(wc -l <tests/oracle/lint-corpus.tsv | tr -d ' ')
hygiene_rows=$(wc -l <tests/oracle/hygiene-corpus.tsv | tr -d ' ')

rewrite_line doc-counts "$skill" '- `zig build test`: ' \
  "- \`zig build test\`: $tests tests"
rewrite_line doc-counts "$skill" '- `bash scripts/test-e2e.sh`: ' \
  "- \`bash scripts/test-e2e.sh\`: $checks checks"
rewrite_line doc-counts "$skill" '- `src/rules.zig`: ' \
  "- \`src/rules.zig\`: $rules rule entries"
rewrite_line doc-counts "$skill" '- `tests/lint-corpus`: ' \
  "- \`tests/lint-corpus\`: $lint_files files, $lint_lintable lintable"
rewrite_line doc-counts "$skill" '- `tests/hygiene-corpus`: ' \
  "- \`tests/hygiene-corpus\`: $hygiene_files files"
rewrite_line doc-counts "$skill" '- `tests/oracle/lint-corpus.tsv`: ' \
  "- \`tests/oracle/lint-corpus.tsv\`: $lint_rows rows"
rewrite_line doc-counts "$skill" '- `tests/oracle/hygiene-corpus.tsv`: ' \
  "- \`tests/oracle/hygiene-corpus.tsv\`: $hygiene_rows rows"

# the oracle readme states the same two corpora beside the file each one pins
lint_row="| \`lint-corpus.tsv\` | \`tests/lint-corpus\`"
lint_row+=" ($lint_files fixtures, grimuah's own rules) | $lint_rows |"
rewrite_line doc-counts "$oracle" '| `lint-corpus.tsv` |' "$lint_row"

hygiene_row="| \`hygiene-corpus.tsv\` | \`tests/hygiene-corpus\`"
hygiene_row+=" ($hygiene_files fixtures, the 5 rules that mirror biome's"
hygiene_row+=" built-ins) | $hygiene_rows |"
rewrite_line doc-counts "$oracle" '| `hygiene-corpus.tsv` |' "$hygiene_row"
