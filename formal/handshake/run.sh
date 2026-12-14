#!/bin/sh
# Checks the handshake model over plain TCP and over TLS with Tamarin.
# Usage: formal/handshake/run.sh   (needs tamarin-prover, maude on PATH)
set -eu
cd "$(dirname "$0")"
mkdir -p out
tamarin-prover --version | head -1

for mode in tcp tls; do
  flag=""
  [ "$mode" = tls ] && flag="-D=TLS"
  echo "== $mode"
  start=$(date +%s)
  tamarin-prover --prove $flag handshake.spthy \
    --output="out/handshake-$mode.spthy" > "out/$mode.log" 2>&1 || true
  end=$(date +%s)
  # The summary at the end of the log: one line per lemma.
  sed -n '/^summary of summaries/,$p' "out/$mode.log" | grep -E 'verified|falsified|analysis incomplete'
  echo "   ($((end - start)) s)"
done
