#!/bin/sh
# install grimuah: fetch the latest release binary for this machine, check it
# against the release checksums, and put it on PATH
#
#   curl -fsSL https://raw.githubusercontent.com/CadeXLegend/grimuah/main/install.sh | sh
#
# flags
#
#   --small          install the release-small build instead of release-safe
#   --dir <path>     install into <path> instead of ~/.local/bin
#   --version <tag>  install <tag> instead of the latest release
#   --help           print this
#
# the release is checked before anything is written, so a download that was cut
# short or swapped never lands in the install directory
set -eu

repository="CadeXLegend/grimuah"
install_dir="${HOME}/.local/bin"
variant="release-safe"
wanted_tag=""

say() { printf '%s\n' "install.sh: $*"; }
die() { printf '%s\n' "install.sh: $*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
install grimuah: fetch the latest release binary for this machine, check it
against the release checksums, and put it on PATH

  curl -fsSL https://raw.githubusercontent.com/CadeXLegend/grimuah/main/install.sh | sh

flags

  --small          install the release-small build instead of release-safe
  --dir <path>     install into <path> instead of ~/.local/bin
  --version <tag>  install <tag> instead of the latest release
  --help           print this
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --small) variant="release-small" ;;
    --dir)
      [ "$#" -ge 2 ] || die "--dir needs a path"
      install_dir=$2
      shift
      ;;
    --version)
      [ "$#" -ge 2 ] || die "--version needs a tag"
      wanted_tag=$2
      shift
      ;;
    --help | -h)
      usage
      exit 0
      ;;
    *) die "unknown flag: $1 (try --help)" ;;
  esac
  shift
done

command -v curl >/dev/null 2>&1 || die "curl is needed to download the release"

# the names the release workflow publishes, which are the only platforms this
# script can install for
kernel=$(uname -s)
machine=$(uname -m)
case "$kernel" in
  Linux)
    case "$machine" in
      x86_64 | amd64) asset_platform="linux-x86_64" ;;
      *) die "no release build for linux-$machine, the releases carry linux-x86_64 and macos-arm64" ;;
    esac
    ;;
  Darwin)
    case "$machine" in
      arm64 | aarch64) asset_platform="macos-arm64" ;;
      *) die "no release build for macos-$machine, the releases carry linux-x86_64 and macos-arm64" ;;
    esac
    ;;
  *) die "no release build for $kernel, the releases carry linux-x86_64 and macos-arm64" ;;
esac

asset="grimuah-$asset_platform-$variant"
base="https://github.com/$repository/releases/download"

if [ -z "$wanted_tag" ]; then
  # the endpoint answers one line per field, so the tag is the one line that
  # carries it. a reply with no tag in it is a failure, not "latest"
  wanted_tag=$(curl -fsSL "https://api.github.com/repos/$repository/releases/latest" |
    sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -1)
  [ -n "$wanted_tag" ] || die "could not read the latest release from github, pass --version <tag> to pick one"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' INT TERM HUP

say "downloading $asset from $wanted_tag"
curl -fsSL -o "$work/checksums.txt" "$base/$wanted_tag/checksums.txt" ||
  die "could not download $base/$wanted_tag/checksums.txt"
curl -fsSL -o "$work/$asset" "$base/$wanted_tag/$asset" ||
  die "could not download $base/$wanted_tag/$asset"

# the release lists one digest per asset, and the listed name may carry the
# directory the workflow gathered the artifacts in, so only its last segment is
# compared
expected=$(awk -v asset="$asset" '{name = $2; sub(/.*\//, "", name); if (name == asset) {print $1; exit}}' "$work/checksums.txt")
[ -n "$expected" ] || die "checksums.txt for $wanted_tag states no digest for $asset"

if command -v sha256sum >/dev/null 2>&1; then
  actual=$(sha256sum "$work/$asset" | awk '{print $1}')
elif command -v shasum >/dev/null 2>&1; then
  actual=$(shasum -a 256 "$work/$asset" | awk '{print $1}')
else
  die "neither sha256sum nor shasum is here to check the download"
fi

expected=$(printf '%s' "$expected" | tr 'A-F' 'a-f')
[ "$expected" = "$actual" ] || die "$asset does not match the digest $wanted_tag publishes, nothing installed"

mkdir -p "$install_dir" || die "could not create $install_dir"
cp "$work/$asset" "$install_dir/grimuah.new" || die "could not write to $install_dir, pass --dir <path> to install somewhere writable"
chmod 755 "$install_dir/grimuah.new"
# the rename is what replaces an older binary, so a copy that fails halfway
# leaves the installed one alone
mv -f "$install_dir/grimuah.new" "$install_dir/grimuah"

say "installed grimuah $wanted_tag ($variant) to $install_dir/grimuah"

case ":${PATH}:" in
  *":$install_dir:"*) ;;
  *) say "note: $install_dir is not on PATH, add it to your shell profile to run grimuah by name" ;;
esac
