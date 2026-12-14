# Sourced by run.sh and traces.sh: TLC, pinned to one release and checked
# against its SHA-256 before every use. To move to another release, change
# both lines below together.
tla_version="v1.7.4"
tla_sha256="936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tools="$here/../.tools"
jar="$tools/tla2tools-$tla_version.jar"
java="${JAVA:-/opt/homebrew/opt/openjdk/bin/java}"
command -v "$java" > /dev/null 2>&1 || java=java

sha256() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

mkdir -p "$tools"
if [ ! -f "$jar" ]; then
  curl -fsSL -o "$jar.part" \
    "https://github.com/tlaplus/tlaplus/releases/download/$tla_version/tla2tools.jar" \
    && mv "$jar.part" "$jar"
fi
if [ "$(sha256 "$jar")" != "$tla_sha256" ]; then
  echo "!! $jar does not match the pinned SHA-256 ($tla_sha256); delete it to fetch again" >&2
  exit 1
fi
