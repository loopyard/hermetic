#!/usr/bin/env bash
# Model-checks Peer.tla: the faithful model both ways round (must pass), then
# the historical bug (must fail C2) and C3 as the spec wants it (must fail
# today). Then Casts.tla, acknowledged casts before they are built: the design
# (must pass), the switches (must pass), and three controls (must fail).
# Exits non-zero if any of those comes out otherwise.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tools="$here/../.tools"
jar="$tools/tla2tools.jar"
java="${JAVA:-/opt/homebrew/opt/openjdk/bin/java}"
[ -x "$java" ] || java=java

mkdir -p "$tools"
if [ ! -f "$jar" ]; then
  curl -fsSL -o "$jar" https://github.com/tlaplus/tlaplus/releases/latest/download/tla2tools.jar
fi

status=0
only="${1:-}"   # ./run.sh Casts runs only the configs whose names start with Casts
tlc() {  # tlc CONFIG EXPECT [MODULE]   (EXPECT: pass, or the name of the invariant that must break)
  local cfg="$1" expect="$2" spec="${3:-Peer.tla}" log="$tools/states/$1.log"
  [ -n "$only" ] && [[ "$cfg" != "$only"* ]] && return
  mkdir -p "$tools/states"
  echo "== $cfg (expect: $expect)"
  (cd "$here" && "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto \
     -metadir "$tools/states/$cfg" -config "$cfg" "$spec") > "$log" 2>&1
  grep -E "states generated|depth of the complete|violated|Finished in" "$log"
  if [ "$expect" = pass ]; then
    grep -q "No error has been found" "$log" || { echo "!! $cfg: expected no error, see $log"; status=1; }
  else
    grep -q "Invariant $expect is violated" "$log" || { echo "!! $cfg: expected $expect to be violated, see $log"; status=1; }
  fi
}

tlc Peer.cfg pass
tlc PeerServerAsks.cfg pass
tlc PeerBroken.cfg C2
tlc PeerC3Red.cfg C3Red
tlc Casts.cfg pass Casts.tla
tlc Casts3.cfg pass Casts.tla
tlc CastsUp.cfg pass Casts.tla
tlc CastsGap.cfg pass Casts.tla
tlc CastsGreedy.cfg pass Casts.tla
tlc CastsGapSeen.cfg NoGap Casts.tla
tlc CastsA3Red.cfg A3Red Casts.tla
tlc CastsAckOnReceipt.cfg A2 Casts.tla
exit $status
