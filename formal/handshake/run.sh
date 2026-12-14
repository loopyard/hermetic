#!/bin/sh
# Checks the handshake model with Tamarin, over plain TCP and over TLS.
# Each lemma runs on its own, with a time limit, so one slow lemma can't
# hide the others. Logs and attack traces go to out/. Exits 1 if any
# verdict differs from the expected one below (or none came in time).
# Usage: formal/handshake/run.sh [seconds-per-lemma, default 300]
#          [tcp|tls|tls-noverify|tcp-check|tls-noverify-check|tls-nobind|
#           tcp-oldrefusal|tcp-oldlive|tcp-conflate|tcp-windowout ...]
set -u
cd "$(dirname "$0")"
limit=${1:-300}
shift 2>/dev/null || true
modes=${*:-tcp tls tls-noverify tcp-check tls-noverify-check tls-nobind tcp-oldrefusal tcp-oldlive tcp-conflate tcp-windowout}
mkdir -p out
tamarin-prover --version 2>/dev/null | grep -E '^tamarin-prover|^maude' | head -2

common="exec_same exec_diff welcome_injective_agreement proof_injective_agreement
  ready_injective_agreement window_agreement_client window_agreement_server hello_secrecy instance_secrecy app_data_origin
  server_auth_with_compromised_client intended_server refusal_authentic
  live_replaced_authentic stop_no_replay"

# Lemmas expected to be falsified (an attack). Everything else must be
# verified (for exists-trace lemmas, verified means the trace exists).
falsified() {
  case "$1:$2" in
    tcp:hello_secrecy|tcp:instance_secrecy|tcp:app_data_origin) return 0 ;;
    tcp:server_auth_with_compromised_client|tcp:intended_server) return 0 ;;
    tls:server_auth_with_compromised_client) return 0 ;;
    tls-noverify:intended_server) return 0 ;;
    tcp-check:server_auth_with_compromised_client) return 0 ;;
    tls-noverify-check:server_auth_with_compromised_client) return 0 ;;
    tls-nobind:*|tcp-oldrefusal:*|tcp-oldlive:*|tcp-windowout:*) return 0 ;;
    # One label for all MACs: a welcome MAC passes for ready, refused or
    # replaced. The welcome and proof agreements still hold.
    tcp-conflate:ready_injective_agreement|tcp-conflate:refusal_authentic) return 0 ;;
    tcp-conflate:live_replaced_authentic) return 0 ;;
  esac
  return 1
}

status=0
for mode in $modes; do
  case "$mode" in
    tls) flag="-D=TLS"; lemmas="$common relay_server_side relay_client_side" ;;
    # TLS where the client's certificate check doesn't pin the server it meant.
    tls-noverify) flag="-D=TLS -D=NOVERIFY"
      lemmas="exec_same welcome_injective_agreement hello_secrecy intended_server
        relay_server_side refusal_authentic live_replaced_authentic stop_no_replay
        window_agreement_client window_agreement_server" ;;
    # A client whose authenticate: accepts only the server it meant, by the
    # name in the server's proven hello (intended/3).
    tcp-check) flag="-D=CHECKSERVER"
      lemmas="exec_same welcome_injective_agreement intended_server
        server_auth_with_compromised_client" ;;
    tls-noverify-check) flag="-D=TLS -D=NOVERIFY -D=CHECKSERVER"
      lemmas="exec_same intended_server server_auth_with_compromised_client" ;;
    # Control: TLS, but T without the binding. The relay lemmas must fail.
    tls-nobind) flag="-D=TLS -D=NOBIND"
      lemmas="relay_server_side relay_client_side app_data_origin" ;;
    # Control: the refusal before the fix (no MAC). Must fail.
    tcp-oldrefusal) flag="-D=OLDREFUSAL"; lemmas="refusal_authentic" ;;
    # Control: the live :replaced before the fix (no MAC). Must fail.
    tcp-oldlive) flag="-D=OLDLIVE"; lemmas="live_replaced_authentic" ;;
    # Control: one label for all five MACs.
    tcp-conflate) flag="-D=CONFLATE"
      lemmas="welcome_injective_agreement proof_injective_agreement
        ready_injective_agreement refusal_authentic live_replaced_authentic" ;;
    # Control: windows beside the MAC'd bytes, not inside. Must fail.
    tcp-windowout) flag="-D=WINDOWOUT"
      lemmas="window_agreement_client window_agreement_server" ;;
    tcp) flag=""; lemmas="$common relay_then_speak_tcp" ;;
    *) echo "unknown mode $mode"; exit 2 ;;
  esac
  echo "== $mode"
  for lemma in $lemmas; do
    start=$(date +%s)
    timeout "$limit" tamarin-prover $flag --derivcheck-timeout=0 --prove="$lemma" \
      handshake.spthy --output="out/$mode-$lemma.spthy" > "out/$mode-$lemma.log" 2>&1
    end=$(date +%s)
    verdict=$(grep -E "^  $lemma \(" "out/$mode-$lemma.log" | sed 's/^ *//')
    [ -z "$verdict" ] && verdict="$lemma: no verdict within ${limit}s"
    if falsified "$mode" "$lemma"; then want="falsified"; else want="verified"; fi
    case "$verdict" in
      *": $want"*) mark="ok" ;;
      *) mark="UNEXPECTED (wanted $want)"; status=1 ;;
    esac
    echo "  $verdict  [$((end - start)) s]  $mark"
  done
done
exit $status
