#!/usr/bin/env bash
# Installs Tamarin and Maude on a Linux x86_64 runner from pinned release
# assets, each checked against a SHA-256 before it is unpacked. To move to
# another release, change the versions and sums together, and the
# TAMARIN_EXPECT in ci.yml.
#   .github/scripts/install-tamarin.sh [install-dir, default $HOME/.tamarin]
set -euo pipefail

tamarin_version="1.12.0"
tamarin_sha256="201be06f469e47cff554df6ca93db8366fc2c69d70c61fcbd1370a1074b469c6"
maude_version="3.5.1"
maude_sha256="72ed1ca87e3b3d0dfc6ee1436baf154bf04c45ff97d521bec040c5e8dfc8f92c"

dir="${1:-$HOME/.tamarin}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$dir/bin"

fetch() { # url sha256 file
  curl -fsSL --retry 3 -o "$work/$3" "$1"
  echo "$2  $work/$3" | sha256sum -c -
}

fetch "https://github.com/tamarin-prover/tamarin-prover/releases/download/$tamarin_version/tamarin-prover-$tamarin_version-linux64-ubuntu.tar.gz" \
  "$tamarin_sha256" tamarin.tar.gz
tar -xzf "$work/tamarin.tar.gz" -C "$dir/bin" tamarin-prover

fetch "https://github.com/maude-lang/Maude/releases/download/Maude$maude_version/Maude-$maude_version-linux-x86_64.zip" \
  "$maude_sha256" maude.zip
# Maude finds prelude.maude beside its binary, so they go in one place.
unzip -q -o "$work/maude.zip" -d "$dir/bin"
chmod +x "$dir/bin/maude"

export PATH="$dir/bin:$PATH"
found="$(tamarin-prover --version 2>&1 | sed -n 's/.*tamarin-prover \([0-9][0-9.]*\),.*/\1/p' | head -1)"
[ "$found" = "$tamarin_version" ] || { echo "!! tamarin-prover is '$found', pinned $tamarin_version" >&2; exit 1; }
maude --version | grep -qx "$maude_version" || { echo "!! maude is not $maude_version" >&2; exit 1; }
echo "installed tamarin-prover $found and maude $maude_version in $dir/bin"
