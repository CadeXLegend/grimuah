#!/usr/bin/env bash
# shared by the scripts that keep a stated number in step with what it counts
#
# sourced, never run: `rewrite_line <label> <file> <anchor> <line>`

# replace the whole line carrying `anchor` with `line`, and only when the result
# differs, so a clean tree is left untouched and the commit hook has nothing to
# stage. the anchor has to match exactly one line, because a second match means
# the prose moved and a silent rewrite would be the wrong repair
rewrite_line() {
  local label=$1 file=$2 anchor=$3 line=$4
  local rewritten
  rewritten=$(mktemp)
  if ! awk -v anchor="$anchor" -v line="$line" '
    index($0, anchor) > 0 { $0 = line; hits++ }
    { print }
    END { exit hits == 1 ? 0 : 1 }
  ' "$file" >"$rewritten"; then
    echo "$label: $file has no single line carrying '$anchor'" >&2
    rm -f "$rewritten"
    return 1
  fi
  if cmp -s "$file" "$rewritten"; then
    rm -f "$rewritten"
  else
    mv "$rewritten" "$file"
    echo "$label: rewrote $file"
  fi
}
