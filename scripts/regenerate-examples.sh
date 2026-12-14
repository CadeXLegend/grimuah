#!/usr/bin/env bash
# regenerate examples/generated/ from scratch
# the hand-written examples beside it, architecture-configs/ and patterns/, are
# tracked source and are never touched here
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1
rm -rf examples/generated
mkdir -p examples/generated
for preset in $(ls src/preset_data/*.json | xargs -n1 basename -s .json); do
  ./zig-out/bin/grimuah init "examples/generated/$preset" --preset "$preset" 2>/dev/null <<< ""
done
echo "regenerated examples/generated/ for all presets"
