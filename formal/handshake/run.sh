#!/bin/sh
# Checks the handshake model with Tamarin, over plain TCP and over TLS.
# Each lemma runs on its own, with a time limit, so one slow lemma can't
# hide the others. Logs and attack traces go to out/. Exits 1 if any
# verdict differs from the expected one below (or none came in time), if
# Tamarin reports a wellformedness warning, or if a lemma in the theory is
# run by no mode (see excluded=).
# Usage: formal/handshake/run.sh [seconds-per-lemma, default 300]
#          [tcp|tls|tls-noverify|tcp-check|tls-noverify-check|tls-nobind|
#           tcp-oldrefusal|tcp-oldlive|tcp-conflate|tcp-windowout|tls-nohere|
#           tcp-oldpeer|tcp-revout|tcp-versout|tcp-revisions|tls-revisions|
#           tcp-revlistout|tcp-frameout|tcp-rotate|tls-rotate|tls-identity|
#           tls-identity-noclientcert|tls-identity-norole|tls-identity-nopin ...]
set -u
cd "$(dirname "$0")"
limit=${1:-300}
shift 2>/dev/null || true
all_modes="tcp tls tls-noverify tcp-check tls-noverify-check tls-nobind tls-nohere tcp-oldrefusal tcp-oldlive tcp-conflate tcp-windowout
  tcp-oldpeer tcp-revout tcp-versout tcp-revisions tls-revisions tcp-revlistout tcp-frameout
  tcp-rotate tls-rotate tls-identity tls-identity-noclientcert tls-identity-norole
  tls-identity-nopin"
modes=${*:-$all_modes}
mkdir -p out
tamarin_version=$(tamarin-prover --version 2>&1 | sed -n 's/.*tamarin-prover \([0-9][0-9.]*\),.*/\1/p' | head -1)
echo "tamarin-prover ${tamarin_version:-unknown}"
# CI pins the release: TAMARIN_EXPECT=1.12.0 fails the run on any other.
if [ -n "${TAMARIN_EXPECT:-}" ] && [ "$tamarin_version" != "$TAMARIN_EXPECT" ]; then
  echo "!! expected tamarin-prover $TAMARIN_EXPECT, found ${tamarin_version:-none}"; exit 2
fi

common="exec_newest exec_older welcome_injective_agreement proof_injective_agreement
  ready_injective_agreement no_downgrade no_downgrade_server
  no_revision_downgrade no_revision_downgrade_server frame_agreement_client frame_agreement_server
  window_agreement_client window_agreement_server hello_secrecy instance_secrecy app_data_origin
  server_auth_with_compromised_client intended_server refusal_authentic
  live_replaced_authentic stop_no_replay here_before_register"
rotation="rotation_exec rotation_welcome_agreement rotation_proof_agreement
  rotation_old_secret_harmless rotation_old_secret_cannot_stop"
identity="identity_exec identity_pinned_server identity_welcome_agreement identity_proof_agreement
  identity_ready_agreement identity_no_downgrade identity_window_agreement identity_hello_secrecy
  identity_refusal_authentic identity_live_replaced_authentic identity_here_before_register
  identity_app_data_origin"

# Lemmas expected to be falsified (an attack). Everything else must be
# verified (for exists-trace lemmas, verified means the trace exists).
falsified() {
  case "$1:$2" in
    tcp:hello_secrecy|tcp:instance_secrecy|tcp:app_data_origin) return 0 ;;
    tcp:server_auth_with_compromised_client|tcp:intended_server) return 0 ;;
    # :here carries no proof: over plain TCP the attacker can say it.
    tcp:here_before_register) return 0 ;;
    tls-nohere:*) return 0 ;;
    tls:server_auth_with_compromised_client) return 0 ;;
    tls-noverify:server_auth_with_compromised_client) return 0 ;;
    tls-noverify:intended_server) return 0 ;;
    tcp-check:server_auth_with_compromised_client) return 0 ;;
    tls-noverify-check:server_auth_with_compromised_client) return 0 ;;
    tls-nobind:*|tcp-oldrefusal:*|tcp-oldlive:*|tcp-windowout:*) return 0 ;;
    tcp-revout:*|tcp-versout:*|tcp-revlistout:*|tcp-frameout:*) return 0 ;;
    tls-identity-noclientcert:*|tls-identity-norole:*|tls-identity-nopin:*) return 0 ;;
    # A leaked secret that no server uses any more, still in a client's
    # list, lets its holder pass as the server to that client and stop it.
    tcp-rotate:rotation_old_secret_*|tls-rotate:rotation_old_secret_*) return 0 ;;
    # One label for all MACs: a welcome MAC passes for ready, refused or
    # replaced. The welcome and proof agreements still hold.
    tcp-conflate:ready_injective_agreement|tcp-conflate:refusal_authentic) return 0 ;;
    tcp-conflate:live_replaced_authentic) return 0 ;;
  esac
  return 1
}

# Sets flag and lemmas for a mode; returns 1 for an unknown mode.
setup_mode() {
  mode=$1
case "$mode" in
  # exec_here runs where here_before_register is proved, to show it is
  # not proved of nothing. (Over TCP that lemma fails, and its trace is a
  # server that registers.)
  tls) flag="-D=TLS"; lemmas="$common exec_here relay_server_side relay_client_side" ;;
  # TLS where the client's certificate check doesn't pin the server it meant.
  tls-noverify) flag="-D=TLS -D=NOVERIFY"
    # The default deployment. Every lemma that applies to TLS runs here
    # (all but the TCP-only relay_then_speak_tcp), so none is skipped.
    lemmas="$common exec_here relay_server_side relay_client_side" ;;
  # A client whose authenticate: accepts only the server it meant, by the
  # name in the server's proven hello (intended/3).
  tcp-check) flag="-D=CHECKSERVER"
    lemmas="exec_newest welcome_injective_agreement intended_server
      server_auth_with_compromised_client" ;;
  tls-noverify-check) flag="-D=TLS -D=NOVERIFY -D=CHECKSERVER"
    lemmas="exec_newest intended_server server_auth_with_compromised_client" ;;
  # Control: TLS, but T without the binding. The relay lemmas must fail.
  tls-nobind) flag="-D=TLS -D=NOBIND"
    lemmas="relay_server_side relay_client_side app_data_origin" ;;
  # Control: the server registers at ready, without waiting for :here, as
  # revision 3 did. A handshake its client gave up on registers. Must fail.
  tls-nohere) flag="-D=TLS -D=NOHERE"; lemmas="here_before_register" ;;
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
  # A server on another revision with the same secret beside revision 5
  # ones: the revision in T keeps its welcome from a revision 5 client.
  tcp-oldpeer) flag="-D=OLDPEER"; lemmas="exec_newest revision_agreement" ;;
  # Control: T without the revision, as revision 2 had it. Must fail.
  tcp-revout) flag="-D=OLDPEER -D=REVOUT"; lemmas="revision_agreement" ;;
  # Control: T without the versions each side said and the one picked.
  # Someone in the middle takes the newest version out. Must fail.
  tcp-versout) flag="-D=VERSOUT"; lemmas="no_downgrade no_downgrade_server" ;;
  # A second revision, '6', that a side may speak or not: honest runs end
  # on each, and neither side ends on a lower one than the two lists give.
  tcp-revisions) flag="-D=REVS"
    lemmas="exec_revision_newest exec_revision_older no_revision_downgrade
      no_revision_downgrade_server welcome_injective_agreement proof_injective_agreement
      ready_injective_agreement" ;;
  tls-revisions) flag="-D=TLS -D=REVS"
    lemmas="exec_revision_newest exec_revision_older no_revision_downgrade
      no_revision_downgrade_server" ;;
  # Control: T with the revision picked and without the lists it was
  # picked from. Someone in the middle takes the newest out. Must fail.
  tcp-revlistout) flag="-D=REVS -D=REVLISTOUT"
    lemmas="no_revision_downgrade no_revision_downgrade_server" ;;
  # Control: T without the largest frame each side reads. Must fail.
  tcp-frameout) flag="-D=FRAMEOUT"; lemmas="frame_agreement_client frame_agreement_server" ;;
  # secret: [a, b] on clients; a server uses its first.
  tcp-rotate) flag="-D=ROTATE"; lemmas="$rotation" ;;
  tls-rotate) flag="-D=TLS -D=ROTATE"; lemmas="$rotation" ;;
  # identity: on both ends and no secret: mutual TLS is what holds.
  tls-identity) flag="-D=TLS -D=IDENTITY"; lemmas="$identity" ;;
  # Controls: the listener not demanding a client certificate, and a
  # client taking a certificate issued for either role. Must fail.
  tls-identity-noclientcert) flag="-D=TLS -D=IDENTITY -D=NOCLIENTCERT"
    lemmas="identity_proof_agreement identity_app_data_origin" ;;
  tls-identity-norole) flag="-D=TLS -D=IDENTITY -D=NOROLE"
    lemmas="identity_welcome_agreement identity_hello_secrecy" ;;
  # Control: a client that takes a server certificate issued to any name
  # (server: :any). Another server, or any server's leaked key, answers
  # for the one it means. Must fail.
  tls-identity-nopin) flag="-D=TLS -D=IDENTITY -D=NOPIN"
    lemmas="identity_pinned_server identity_welcome_agreement identity_hello_secrecy" ;;
  tcp) flag=""; lemmas="$common relay_then_speak_tcp" ;;
  *) return 1 ;;
esac
  return 0
}


# Every lemma in the theory must run in some mode, or be excluded here
# with a reason. Lemmas are parsed from handshake.spthy.
excluded=""   # none. Format: space-separated names, each with a comment why.
theory_lemmas=$(sed -n 's/^lemma \([A-Za-z0-9_]*\).*/\1/p' handshake.spthy)
[ -n "$theory_lemmas" ] || { echo "no lemmas found in handshake.spthy"; exit 2; }
ran=""
for m in $all_modes; do
  setup_mode "$m" || { echo "internal: mode $m has no setup"; exit 2; }
  ran="$ran $(echo $lemmas)"
done
status=0
for l in $theory_lemmas; do
  case " $ran $excluded " in
    *" $l "*) ;;
    *) echo "!! lemma $l is in handshake.spthy but no mode runs it (add it to a mode or to excluded=)"; status=1 ;;
  esac
done
[ $status = 0 ] || exit 1

for mode in $modes; do
  setup_mode "$mode" || { echo "unknown mode $mode"; exit 2; }
  echo "== $mode"
  for lemma in $lemmas; do
    start=$(date +%s)
    timeout "$limit" tamarin-prover $flag --derivcheck-timeout=0 --prove="$lemma" \
      handshake.spthy --output="out/$mode-$lemma.spthy" > "out/$mode-$lemma.log" 2>&1
    end=$(date +%s)
    if grep -qiE 'wellformedness checks? failed|^WARNING|wellformedness.*(warning|error)' "out/$mode-$lemma.log" "out/$mode-$lemma.spthy"; then
      echo "  $lemma: Tamarin wellformedness warning, see out/$mode-$lemma.log  UNEXPECTED"; status=1
    fi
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
