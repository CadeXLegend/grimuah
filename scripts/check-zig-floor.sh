#!/usr/bin/env bash
# the oldest zig ci tests and the floor `build.zig.zon` declares are one claim
# written twice, so a bump to either leaves the other behind: this reads both
# files and fails when they disagree, naming the version each one carries
set -euo pipefail

cd "$(dirname "$0")/.." || exit 1

declared=$(sed -n 's/.*minimum_zig_version *= *"\([^"]*\)".*/\1/p' build.zig.zon | sed -n '1p')
matrix_floor=$(sed -n 's/^ *zig: *\[\(.*\)\].*$/\1/p' .github/workflows/build.yaml \
    | tr -d '" ' | tr ',' '\n' | sed '/^$/d' | sort -V | sed -n '1p')

if [ -z "$declared" ]; then
    echo "check-zig-floor: build.zig.zon carries no readable minimum_zig_version" >&2
    exit 1
fi

if [ -z "$matrix_floor" ]; then
    echo "check-zig-floor: .github/workflows/build.yaml carries no readable zig matrix list" >&2
    exit 1
fi

if [ "$matrix_floor" != "$declared" ]; then
    echo "check-zig-floor: ci tests down to $matrix_floor, build.zig.zon declares minimum_zig_version $declared" >&2
    echo "check-zig-floor: start the matrix in .github/workflows/build.yaml at $declared, or declare $matrix_floor in build.zig.zon" >&2
    exit 1
fi
