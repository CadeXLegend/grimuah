#!/usr/bin/env bash
# decide the version a push to main releases, from the conventional commits since
# the last tag
#
# a `!` after the type or scope, or a `BREAKING CHANGE:` footer, is a breaking
# change. before 1.0 it takes the minor slot, so 1.0.0 stays a decision rather
# than an accident, and after 1.0 it takes the major
#
# writes `release`, `create_tag`, `version` and `tag` to $GITHUB_OUTPUT, or to
# stdout when it is run by hand
set -euo pipefail

cd "$(dirname "$0")/.." || exit 1

emit() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s\n' "$1" >> "$GITHUB_OUTPUT"; else printf '%s\n' "$1"; fi
}

release=false
create_tag=false
version=""
tag=""

last_tag="$(git describe --tags --abbrev=0 2>/dev/null || true)"
head_sha="$(git rev-parse HEAD)"

# the release commit carries its own tag, and this is what stops it triggering a
# second release when it is pushed back to main
if [ -n "$last_tag" ] && [ "$(git rev-list -n1 "$last_tag")" = "$head_sha" ]; then
  if [ "${GITHUB_EVENT_NAME:-}" = "workflow_dispatch" ]; then
    # a dispatch on an already-tagged commit republishes that tag instead of
    # computing a new one
    release=true
    version="${last_tag#v}"
    tag="$last_tag"
  fi
  emit "release=$release"
  emit "create_tag=$create_tag"
  emit "version=$version"
  emit "tag=$tag"
  exit 0
fi

if [ -n "$last_tag" ]; then range="$last_tag..HEAD"; else range="HEAD"; fi

subjects="$(git log --format='%s' "$range")"
bodies="$(git log --format='%b' "$range")"

bump=none
if grep -qE '^[a-zA-Z]+(\([^)]*\))?!:' <<<"$subjects" || grep -qi 'BREAKING CHANGE:' <<<"$bodies"; then
  bump=breaking
elif grep -qE '^feat(\([^)]*\))?:' <<<"$subjects"; then
  bump=feature
elif grep -qE '^(fix|perf)(\([^)]*\))?:' <<<"$subjects"; then
  bump=fix
fi

if [ "$bump" != none ]; then
  current="$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' package.json | head -1)"
  IFS=. read -r major minor patch <<<"$current"

  case "$bump" in
    breaking)
      if [ "$major" -eq 0 ]; then
        minor=$((minor + 1))
        patch=0
      else
        major=$((major + 1))
        minor=0
        patch=0
      fi
      ;;
    feature)
      minor=$((minor + 1))
      patch=0
      ;;
    fix)
      patch=$((patch + 1))
      ;;
  esac

  release=true
  create_tag=true
  version="$major.$minor.$patch"
  tag="v$major.$minor.$patch"
fi

emit "release=$release"
emit "create_tag=$create_tag"
emit "version=$version"
emit "tag=$tag"
