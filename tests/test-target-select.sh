#!/bin/bash
# Target selection: every selection rule, every example of one, the skip lines,
# the unreachable cache and affinity.
#
# devbox_select is a pure function of the probe answers, so the rules are driven
# with probe lines and no host. The end-to-end cases at the bottom run the real
# devbox-verify against a fake ssh that plays two targets, which is what proves
# the probe, the cache and the affinity record are wired to the rules.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# devbox verify holds its join lines until a grant or DEVBOX_JOIN_QUIET_SECONDS,
# and drops them at a grant within that time. These cases read the join lines
# of runs granted at once, so 0 shows each line as its target is joined.
# tests/test-late-binding.sh proves the hold.
export DEVBOX_JOIN_QUIET_SECONDS=0
# shellcheck source=tests/gate-stub-hold.sh
source ./gate-stub-hold.sh
REPO="$(cd .. && pwd)"
LIB="$REPO/lib/devbox-lib.sh"
# shellcheck source=lib/devbox-lib.sh
source "$LIB"
# shellcheck source=client/libexec/devbox-targets
source "$REPO/client/libexec/devbox-targets"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains()     { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
not_contains() { case "$2" in *"$1"*) return 1 ;; esac; return 0; }

PROTO="$DEVBOX_PROTOCOL_VERSION"
FP="$(sha256sum <"$LIB" | cut -d' ' -f1)"

# One probe fact. $1 name, $2 verdict, $3 seconds; HEALTH, AGE and REASON
# default to a healthy target, and P and F to this client's own handshake.
fact() {
  local reason="${REASON-}"
  printf '%s probe %s %s %s %s %s %s 4/20 1/4 0%s\n' "$1" "${P-$PROTO}" "${F-$FP}" \
    "${HEALTH-ok}" "${AGE-5}" "$2" "$3" "${reason:+ $reason}"
}

# The defaults every case starts from, one worked example: two deployed
# targets in this order, no pod, the fail action.
reset_select() {
  SELECT_TARGETS=(lan1 cloud1)
  SELECT_AFFINITY=""
  SELECT_GRACE=0
  SELECT_POD=0
  SELECT_ACTION=fail
  SELECT_LIB="$LIB"
  SELECT_MIN=4
}
out=""
run_select() { out="$(printf '%s\n' "$@" | devbox_select)"; }
decision() { printf '%s\n' "$out" | tail -n1; }
skips() { printf '%s\n' "$out" | grep -c '^skip ' || true; }
# The targets the run joins, in order, on one line.
joins() { printf '%s\n' "$out" | awk '$1 == "join" { printf "%s%s", sep, $2; sep = " " }'; }

# ── rule 1: the affinity target, when it can take the gate now ───────────────
reset_select
SELECT_AFFINITY=cloud1
run_select "$(fact lan1 now 0)" "$(fact cloud1 now 0)"
assert_eq "pick cloud1 1 now 0 4/20 1/4 0" "$(decision)" \
  "example 1: at home, both free, the last target wins (rule 1)"
assert_eq "0" "$(skips)" "and a target that only lost to affinity is not skipped"
assert_eq "lan1 cloud1" "$(joins)" "the run joins both, in list order: the first grant wins"
assert_ok "each join line carries what the probe answered" contains "join lan1 now 0 4/20 1/4 0" "$out"

# ── rule 2: the first target in list order that fits now ─────────────────────
reset_select
SELECT_AFFINITY=cloud1
run_select "$(fact lan1 now 0)" "$(fact cloud1 wait 240)"
assert_eq "pick lan1 2 now 0 4/20 1/4 0" "$(decision)" \
  "example 2: the last target has a 4-minute queue, the free one wins (rule 2)"
assert_ok "and the busy last target is still joined, with its wait" \
  contains "join cloud1 wait 240 4/20 1/4 0" "$out"
assert_eq "0" "$(skips)" "a busy target is never skipped: its queue may free first"

reset_select
run_select "$(fact lan1 now 0)" "$(fact cloud1 now 0)"
assert_eq "pick lan1 2 now 0 4/20 1/4 0" "$(decision)" "with no affinity, list order decides"

reset_select
SELECT_TARGETS=(cloud1 lan1)
run_select "$(fact lan1 now 0)" "$(fact cloud1 now 0)"
assert_ok "and the order is DEVBOX_TARGETS', not the order of the answers" \
  contains "pick cloud1 2" "$(decision)"

reset_select
SELECT_AFFINITY=gone
run_select "$(fact lan1 now 0)" "$(fact cloud1 now 0)"
assert_ok "an affinity record naming a target no longer listed is passed over" \
  contains "pick lan1 2" "$(decision)"

# ── rule 3: the smallest wait under the ceiling ──────────────────────────────
reset_select
SELECT_AFFINITY=cloud1
run_select "lan1 unreachable no answer in 3s" "$(fact cloud1 wait 120)"
assert_eq "pick cloud1 3 wait 120 4/20 1/4 0" "$(decision)" \
  "example 3: in a cafe, the LAN target does not answer and the busy one is under the ceiling (rule 3)"
assert_ok "and the unreachable target is named with its reason" \
  contains "skip lan1 unreachable unreachable (no answer in 3s)" "$out"

reset_select
run_select "$(fact lan1 wait 300)" "$(fact cloud1 wait 100)"
assert_ok "the smallest wait wins, whatever the list order" contains "pick cloud1 3 wait 100" "$(decision)"
assert_ok "and the longer queue is joined too" contains "join lan1 wait 300 4/20 1/4 0" "$out"

reset_select
SELECT_AFFINITY=cloud1
run_select "$(fact lan1 wait 100)" "$(fact cloud1 wait 100)"
assert_ok "on a tie the affinity target wins" contains "pick cloud1 3" "$(decision)"

reset_select
run_select "$(fact lan1 unknown -)" "$(fact cloud1 wait 500)"
assert_ok "a wait the pool could not estimate ranks after every number" contains "pick cloud1 3" "$(decision)"
reset_select
run_select "$(fact lan1 unknown -)" "cloud1 unreachable no answer in 3s"
assert_ok "and is still taken when it is the only one left" contains "pick lan1 3 unknown -" "$(decision)"

reset_select
run_select "$(fact lan1 wait 5000)" "$(fact cloud1 wait 9000)"
assert_ok "a wait over the ceiling still ranks by rule 3" contains "pick lan1 3 wait 5000" "$(decision)"

# ── the affinity grace: rule 1 within DEVBOX_AFFINITY_GRACE ─────────────────
#
# A warm workspace syncs only the changed files and skips most of the setup, so
# the affinity target is preferred while its estimate is within the grace.
reset_select
SELECT_AFFINITY=cloud1
SELECT_GRACE=60
run_select "$(fact lan1 now 0)" "$(fact cloud1 wait 60)"
assert_eq "pick cloud1 1 wait 60 4/20 1/4 0" "$(decision)" \
  "an affinity target that estimates the grace or less is rule 1, over a target free now"
assert_eq "lan1 cloud1" "$(joins)" "and the other target is still joined, after the grace"
run_select "$(fact lan1 now 0)" "$(fact cloud1 wait 61)"
assert_eq "pick lan1 2 now 0 4/20 1/4 0" "$(decision)" "one second over the grace is not rule 1"
run_select "$(fact lan1 now 0)" "$(fact cloud1 unknown -)"
assert_ok "an estimate the pool could not make is not within any grace" contains "pick lan1 2" "$(decision)"
SELECT_GRACE=0
run_select "$(fact lan1 now 0)" "$(fact cloud1 wait 10)"
assert_ok "a grace of 0 keeps rule 1 to a target that fits now" contains "pick lan1 2" "$(decision)"
unset SELECT_GRACE
run_select "$(fact lan1 now 0)" "$(fact cloud1 wait 10)"
assert_ok "and an unset grace is 0" contains "pick lan1 2" "$(decision)"

# ── a target over the ceiling is joined ──────────────────────────────────────
#
# The estimate is an upper bound, so a target over the ceiling may still grant
# first. Only the client's ceiling ends the wait (spec D1).
reset_select
run_select "$(fact lan1 wait 900)" "$(fact cloud1 wait 30)"
assert_eq "lan1 cloud1" "$(joins)" "a target that estimates more than the ceiling is joined too"
assert_eq "0" "$(skips)" "and it is not skipped"
assert_ok "the smaller wait is still the pick" contains "pick cloud1 3 wait 30" "$(decision)"
reset_select
run_select "$(fact lan1 wait 900)" "$(fact cloud1 wait 700)"
assert_eq "pick cloud1 3 wait 700 4/20 1/4 0" "$(decision)" \
  "every target over the ceiling: the run joins them all, and the ceiling ends the wait"
assert_eq "lan1 cloud1" "$(joins)" "both are joined"

# ── rule 4: this checkout's ready RunPod pod ─────────────────────────────────
reset_select
SELECT_POD=1
HEALTH=down REASON="docker" run_select "lan1 unreachable no answer in 3s" "$(HEALTH=down REASON=docker fact cloud1 now 0)"
assert_eq "pod runpod" "$(decision)" "example 4: in a cafe, the public target is down and the checkout's pod takes the gate (rule 4)"
assert_ok "the down target is named with the watchdog's reason" \
  contains "skip cloud1 unhealthy skipped: down (docker)" "$out"
assert_ok "and the unreachable one too" contains "skip lan1 unreachable" "$out"

reset_select
SELECT_POD=1
SELECT_ACTION=local
HEALTH=degraded REASON="disk 93%" run_select "$(HEALTH=degraded REASON="disk 93%" fact lan1 now 0)" "cloud1 unreachable no answer in 3s"
assert_eq "pod runpod" "$(decision)" "the pod comes before the laptop"

reset_select
SELECT_POD=1
run_select "$(fact lan1 wait 900)" "cloud1 unreachable no answer in 3s"
assert_ok "an eligible target comes before the pod, even one over the ceiling" contains "pick lan1 3" "$(decision)"

reset_select
run_select "$(HEALTH=degraded REASON="disk 93%" fact lan1 now 0)" "cloud1 unreachable no answer in 3s"
assert_eq "fail 8 none" "$(decision)" "with no pod, nothing takes the gate: a gate never rents"

# ── rule 5: the laptop, with DEVBOX_QUEUE_FULL_ACTION=local ──────────────────
reset_select
SELECT_ACTION=local
run_select "$(fact lan1 wait 900)" "$(fact cloud1 wait 700)"
assert_ok "targets over the ceiling are joined before the laptop is considered" \
  contains "pick cloud1 3" "$(decision)"
reset_select
SELECT_ACTION=local
run_select "lan1 unreachable no answer in 3s" "cloud1 unreachable no answer in 3s"
assert_eq "local" "$(decision)" "with no eligible target, the laptop"

# ── rule 6: no target can take this gate ─────────────────────────────────────
reset_select
run_select "lan1 unreachable no answer in 3s" "$(HEALTH=degraded REASON="disk 93%" fact cloud1 now 0)"
assert_eq "fail 8 none" "$(decision)" "an unreachable target and a degraded one exit 8"
assert_eq "2" "$(skips)" "with one line per target"
assert_ok "the degraded one names the watchdog's reason" \
  contains "skip cloud1 unhealthy skipped: degraded (disk 93%)" "$out"
reset_select
run_select "lan1 unreachable no answer in 3s" "cloud1 unreachable no answer in 3s"
assert_eq "fail 3 unreachable" "$(decision)" \
  "every target unreachable, and nothing to rent or fall back to, keeps the unreachable code 3"
reset_select
run_select "lan1 unreachable no answer in 3s" "$(fact cloud1 wait 900)"
assert_ok "an unreachable target and a busy one over the ceiling: the busy one is joined" \
  contains "pick cloud1 3 wait 900" "$(decision)"

# ── a failure on EVERY target keeps its old code ─────────────────────────────
reset_select
SELECT_POD=1
run_select "$(P=99 fact lan1 now 0)" "$(P=99 fact cloud1 now 0)"
assert_eq "fail 5 handshake" "$(decision)" \
  "a handshake mismatch on every target exits 5, before the pod, so the operator learns a deploy is due"
assert_ok "and each target names the two protocol integers" \
  contains "skip lan1 handshake skipped: the protocol integers differ: this client speaks $PROTO, the server speaks 99" "$out"
reset_select
run_select "$(P=99 fact lan1 now 0)" "$(fact cloud1 now 0)"
assert_ok "a handshake mismatch on ONE target skips it" contains "pick cloud1 2" "$(decision)"
assert_ok "with its own line" contains "skip lan1 handshake" "$out"
reset_select
run_select "$(F=0000 fact lan1 now 0)" "$(fact cloud1 wait 10)"
assert_ok "another library under one protocol is no handshake failure: lan1 is free now and is picked" \
  contains "pick lan1" "$(decision)"
reset_select
run_select "lan1 probe " "cloud1 probe "
assert_eq "fail 5 handshake" "$(decision)" \
  "a host whose devbox-gate predates the probe verb answers no probe line, which is a handshake failure on every target"
assert_ok "named as a server that reported no version" contains "did not report a protocol version" "$out"
reset_select
run_select "$(fact lan1 now 0)" "lan1 requires 1" "$(fact cloud1 now 0)" "cloud1 requires 1"
assert_eq "fail 6 requires" "$(decision)" "an image that lacks a DEVBOX_REQUIRES token on every target exits 6"
reset_select
run_select "$(fact lan1 now 0)" "lan1 requires 1" "$(fact cloud1 wait 30)"
assert_ok "an image short on ONE target skips it" contains "pick cloud1 3" "$(decision)"
assert_ok "with its own line" \
  contains "skip lan1 requires skipped: its workspace image does not satisfy DEVBOX_REQUIRES" "$out"
reset_select
SELECT_POD=1
run_select "lan1 refused Permission denied (password)." "cloud1 refused Permission denied (password)."
assert_eq "fail 3 auth" "$(decision)" \
  "a refused gate password on every target exits 3, never a silent skip and never the pod"
reset_select
run_select "lan1 hostkey the host key of lan1 differs" "$(fact cloud1 now 0)"
assert_ok "a changed host key on one target skips it" contains "pick cloud1 2" "$(decision)"
assert_ok "and names it" contains "skip lan1 auth skipped: the host key of lan1 differs" "$out"
reset_select
SELECT_ACTION=local
SELECT_MIN=32
run_select "$(fact lan1 never -)" "$(fact cloud1 never -)"
assert_eq "fail 8 never" "$(decision)" \
  "a pool too small on every target exits 8, even with the local action"
assert_ok "and each line names the total and DEVBOX_MIN_TOKENS" \
  contains "skip lan1 never skipped: its pool holds 20 token(s) in all, and can never grant DEVBOX_MIN_TOKENS=32" "$out"
reset_select
SELECT_POD=1
run_select "$(P=99 fact lan1 now 0)" "$(fact cloud1 now 0)" "cloud1 requires 1"
assert_eq "pod runpod" "$(decision)" \
  "two DIFFERENT failures are not the same failure on every target, so the pod still applies"
( unset DEVBOX_PROTOCOL_VERSION
  reset_select
  run_select "$(fact lan1 now 0)" "$(fact cloud1 now 0)"
  assert_eq "fail 5 handshake" "$(decision)" "a client library with no protocol version is a handshake failure everywhere"
  assert_ok "classed as this client's own" contains "skip lan1 client" "$out"
  printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED" >"$TMP/sub.counts"
)
read -r TESTS_RUN TESTS_FAILED <"$TMP/sub.counts"

# ── health ───────────────────────────────────────────────────────────────────
reset_select
run_select "$(HEALTH=missing AGE=-1 fact lan1 now 0)" "$(fact cloud1 wait 10)"
assert_ok "a target with no health record is skipped" \
  contains "skip lan1 unhealthy skipped: it has no health record, so its watchdog is not running" "$out"
reset_select
run_select "$(AGE=91 fact lan1 now 0)" "$(fact cloud1 wait 10)"
assert_ok "an ok record 91s old means the watchdog stopped" \
  contains "skip lan1 unhealthy skipped: its health record is 91s old, so its watchdog is not running" "$out"
reset_select
run_select "$(AGE=90 fact lan1 now 0)" "$(fact cloud1 wait 10)"
assert_ok "and one 90s old is still fresh" contains "pick lan1 2" "$(decision)"
reset_select
run_select "$(HEALTH=invalid AGE=-1 fact lan1 now 0)" "$(fact cloud1 wait 10)"
assert_ok "a record that does not parse is not trusted" contains "skip lan1 unhealthy" "$out"

# A target with no fact at all is a probe that died, and never a silent pass.
reset_select
run_select "$(fact cloud1 now 0)"
assert_ok "a target that gave no answer is named" contains "skip lan1 unreachable unreachable (it gave no answer)" "$out"

# ── the probe line, built on the host and read on the laptop ─────────────────
line="$(devbox_probe_line "$PROTO $FP" $'wait 120 4 20/20 4/4 2\n       detail' "1000 degraded disk 93%" 1030)"
assert_eq "$PROTO $FP degraded 30 wait 120 20/20 4/4 2 disk 93%" "$line" \
  "the probe line carries the handshake, the health with its age and reason, and the queue"
devbox_probe_parse "$line"
assert_eq "degraded|30|wait|120|20/20|4/4|2|disk 93%" \
  "$PROBE_HEALTH|$PROBE_HEALTH_AGE|$PROBE_VERDICT|$PROBE_SECS|$PROBE_TOKENS|$PROBE_JOBS|$PROBE_QUEUED|$PROBE_REASON" \
  "and the parser reads every field back"
assert_eq "- - missing -1 unknown - - - -" "$(devbox_probe_line "" "" "" 1030)" \
  "a host with no runner, no pool and no watchdog answers every field as unknown, and health as missing"
assert_eq "$PROTO $FP invalid -1 now 0 0/20 0/4 0" "$(devbox_probe_line "$PROTO $FP" "now 0 3 0/20 0/4 0" "garbage" 1030)" \
  "a health file that does not parse is invalid, not ok"
assert_eq "$PROTO $FP ok 0 now 0 0/20 0/4 0" "$(devbox_probe_line "$PROTO $FP" "now 0 3 0/20 0/4 0" "2000 ok" 1030)" \
  "a health line from the future is age 0, a clock that moved and not a stale watchdog"
assert_eq "usage: devbox-runner ok 0 unknown - - - -" \
  "$(devbox_probe_line "usage: devbox-runner {gc|version}" "nonsense" "1030 ok" 1030)" \
  "an old runner's usage line still crosses as two words, so the handshake calls it not a version"
assert_fail "a line with a word missing does not parse" devbox_probe_parse "$PROTO $FP ok 5 now 0 0/20 0/4"
assert_fail "a wait with no number does not parse" devbox_probe_parse "$PROTO $FP ok 5 wait - 0/20 0/4 0"
assert_fail "an unknown health word does not parse" devbox_probe_parse "$PROTO $FP fine 5 now 0 0/20 0/4 0"
# A host writes the reason text, and verify, doctor and the Hetzner wait print it.
# A review on 2026-11-12 found the reason reached the terminal unfiltered, so a
# host could send escape sequences to every developer whose verify skipped it.
devbox_probe_parse "$PROTO $FP degraded 5 now 0 0/20 0/4 0 disk "$'\e]0;owned\a\e[2J'"93%"
assert_eq "disk ]0;owned[2J93%" "$PROBE_REASON" "a reason carrying ESC and BEL is parsed with every non-printable character removed"

# ── no job limit and the admission record, read by every 3.x client ─────────
#
# A pool that admits on pressure applies no job limit, writes `-` for it, and
# the probe verb sends the admission record as a second line. Neither may
# change what a 3.x client reads, or the protocol moves. The parse below is
# the code of devbox_probe_parse as every release from 3.0.0 to 3.4.1 ships
# it, without its comments and under another name, and probe_cut_3x is the cut devbox_probe_one and
# devbox-doctor apply to the verb's answer in those releases. Frozen here, so a
# later change to the live parser cannot make this proof pass by itself.
# shellcheck disable=SC2034  # every PROBE_ variable is read by the assertions
probe_parse_3x() {
  local line="${1-}"
  line="${line%%$'\n'*}"
  line="${line//[^[:print:]]/}"
  PROBE_PROTOCOL=""; PROBE_LIB=""; PROBE_HEALTH=""; PROBE_HEALTH_AGE=""; PROBE_VERDICT=""
  PROBE_SECS=""; PROBE_TOKENS=""; PROBE_JOBS=""; PROBE_QUEUED=""; PROBE_REASON=""
  read -r PROBE_PROTOCOL PROBE_LIB PROBE_HEALTH PROBE_HEALTH_AGE PROBE_VERDICT PROBE_SECS \
    PROBE_TOKENS PROBE_JOBS PROBE_QUEUED PROBE_REASON <<<"$line" || true
  [ "$PROBE_PROTOCOL" != - ] || PROBE_PROTOCOL=""
  [ "$PROBE_LIB" != - ] || PROBE_LIB=""
  case "$PROBE_HEALTH" in ok|degraded|down|missing|invalid) ;; *) return 1 ;; esac
  [[ "$PROBE_HEALTH_AGE" =~ ^(-1|[0-9]+)$ ]] || return 1
  case "$PROBE_VERDICT" in now|wait|never|unknown) ;; *) return 1 ;; esac
  [[ "$PROBE_SECS" =~ ^([0-9]+|-)$ ]] || return 1
  [[ "$PROBE_TOKENS" =~ ^([0-9]+/[0-9]+|-)$ ]] || return 1
  [[ "$PROBE_JOBS" =~ ^([0-9]+/[0-9]+|-)$ ]] || return 1
  [[ "$PROBE_QUEUED" =~ ^([0-9]+|-)$ ]] || return 1
  if [ "$PROBE_VERDICT" = wait ] && [ "$PROBE_SECS" = - ]; then return 1; fi
  return 0
}
probe_cut_3x() { local line="$1"; printf '%s' "${line%%$'\n'*}"; }

line="$(devbox_probe_line "$PROTO $FP" $'now 0 3 8/16 1/- 0\nadmission pressure 1 61.20 25 0.00 5 0.00 10 0 fits' "1000 ok" 1005)"
assert_eq "$PROTO $FP ok 5 now 0 8/16 - 0" "$line" \
  "a pool with no job limit gives the probe line a jobs field of -, the word every 3.x parse takes there"
answer="$line"$'\n'"admission pressure 1 61.20 25 0.00 5 0.00 10 0 fits"
assert_ok "a 3.x client parses the two-line answer" probe_parse_3x "$(probe_cut_3x "$answer")"
assert_eq "ok|5|now|0|8/16|-|0|" \
  "$PROBE_HEALTH|$PROBE_HEALTH_AGE|$PROBE_VERDICT|$PROBE_SECS|$PROBE_TOKENS|$PROBE_JOBS|$PROBE_QUEUED|$PROBE_REASON" \
  "  and reads the probe line it always read, with no reason taken from the record"
assert_ok "and so does the 3.x parse handed the whole answer, as devbox-doctor hands it" probe_parse_3x "$answer"
assert_eq "|now|-" "$PROBE_REASON|$PROBE_VERDICT|$PROBE_JOBS" "  with the record left out of every field"
assert_eq "$PROTO $FP ok 5 wait 30 8/16 1/6 0" \
  "$(devbox_probe_line "$PROTO $FP" $'wait 30 3 8/16 1/6 0\nadmission tokens 1 - - - - - - - -' "1000 ok" 1005)" \
  "a pool on tokens keeps its job limit in the probe line"

# The record itself: built on the host, read on the laptop, one shape list.
assert_eq "admission pressure 2 18.40 25 0.00 5 1.20 10 12 fits" \
  "$(devbox_admission_line pressure 2 18.40 25 0.00 5 1.20 10 12 fits)" "the record carries ten words"
assert_eq "admission tokens 3 - - - - - - - -" "$(devbox_admission_line tokens 3 "" "" "" "" "" "" "" "")" \
  "an empty word is -"
assert_fail "a word out of its shape is refused, never sent" devbox_admission_line pressure 2 'x;y' 25 0.00 5 0.00 10 0 fits
assert_fail "and so is a word count that does not fit" devbox_admission_line pressure 2
devbox_admission_parse "admission pressure 2 18.40 25 6.00 5 1.20 10 12 short"
assert_eq "pressure|2|18.40|25|6.00|5|1.20|10|12|short" \
  "$ADMISSION_RULE|$ADMISSION_JOBS|$ADMISSION_CPU_IDLE|$ADMISSION_CPU_IDLE_MIN|$ADMISSION_MEMORY|$ADMISSION_MEMORY_MAX|$ADMISSION_IO|$ADMISSION_IO_MAX|$ADMISSION_SETTLE_LEFT|$ADMISSION_HEADROOM" \
  "the parser reads every field back"
assert_fail "a probe line is not a record" devbox_admission_parse "$PROTO $FP ok 5 now 0 8/16 - 0"
assert_eq "" "$ADMISSION_RULE" "  and a refused line leaves every field empty"
assert_fail "a record with a word missing is refused" devbox_admission_parse "admission pressure 2 18.40 25 0.00 5 0.00 10 0"
assert_fail "a record with a control byte is refused" devbox_admission_parse "admission pressure 2 18.40 25 0.00 5 0.00 10 0 fits"$'\e[2J'

# The status reply's host record takes `-` for the job limit in the parse every
# 3.x client ships, which this suite's runner-status cases pin.
devbox_status_parse "$(printf '%s\n' "$PROTO $FP 1000" "$(devbox_status_line host ok 5 8 16 1 - 0 3.5 16 33554432 67108864 0 0)" end)"
assert_eq "1|-" "$STATUS_JOBS|$STATUS_MAX_JOBS" "a host record with no job limit parses, with the limit read as -"

# ── the unreachable cache ────────────────────────────────────────────────────
mkdir -p "$TMP/priv"
devbox_unreachable_set "$TMP/priv" lan1 lan1.invalid 1000
assert_eq "30" "$(devbox_unreachable_age "$TMP/priv" lan1 lan1.invalid 1030)" "a fresh record gives its age"
assert_fail "a record 60s old has expired" devbox_unreachable_age "$TMP/priv" lan1 lan1.invalid 1060
assert_fail "a record for another address does not apply" devbox_unreachable_age "$TMP/priv" lan1 lan2.invalid 1030
devbox_unreachable_clear "$TMP/priv" lan1
assert_fail "and a target that answers clears it" devbox_unreachable_age "$TMP/priv" lan1 lan1.invalid 1030

# ── affinity ─────────────────────────────────────────────────────────────────
git -C "$TMP" init -q aff >/dev/null 2>&1
git -C "$TMP/aff" -c user.email=t@fixture.invalid -c user.name=fixture commit -q --allow-empty -m init >/dev/null 2>&1
git -C "$TMP/aff" worktree add -q -b wt "$TMP/aff-wt" >/dev/null 2>&1
assert_eq "" "$(cd "$TMP/aff" && devbox_affinity_read)" "a worktree that never ran has no affinity"
(cd "$TMP/aff" && devbox_affinity_write cloud1)
assert_eq "cloud1" "$(cd "$TMP/aff" && devbox_affinity_read)" "the last target is read back"
assert_ok "from the worktree's own git dir" test -f "$TMP/aff/.git/devbox/last-target"
assert_eq "" "$(cd "$TMP/aff-wt" && devbox_affinity_read)" "a linked worktree keeps its own record"
printf 'not a name!\n' >"$TMP/aff/.git/devbox/last-target"
assert_eq "" "$(cd "$TMP/aff" && devbox_affinity_read)" "a record that is not a target name is ignored"

# ═══ the real devbox-verify, against a fake ssh that plays two targets ═══════
#
# lan1 sits at lan-fixture and cloud1 at cloud-fixture. FAKE_UNREACHABLE
# makes one of them time out at the master open, and FAKE_PROBE_DIR holds a
# probe line per address when a case needs one target busy. Since protocol 3 a
# run joins every eligible target and runs on the first that grants, so a case
# that needs one winner makes the other wait with FAKE_GRANT.
mkdir -p "$TMP/bin" "$TMP/fakehome" "$TMP/run" "$TMP/probes" "$TMP/lanes"
export FAKE_LANES="$TMP/lanes"
{ gate_stub_head; gate_stub_hold; cat <<'STUB'
case "$GATE_CMD" in
  version) printf '%s\n' "$FAKE_VERSION" ;;
  "queue-estimate "*) printf 'now 0 3 0/20 0/4 0\n' ;;
  "ensure-workspace "*) printf 'postgresql://fixture:fixture@fixture/fixture\n' ;;
  "lock "*) _hold_lock ;;
  "run "*) _hold_run; cat >/dev/null; printf 'GATE RAN ON %s\n' "$GATE_HOST" ;;
esac
exit 0
STUB
} >"$TMP/bin/ssh"
printf '#!/bin/bash\nexit 0\n' >"$TMP/bin/rsync"
chmod +x "$TMP/bin/ssh" "$TMP/bin/rsync"
gate_stub_keyscan "$TMP/bin"
export FAKE_VERSION="$PROTO $FP"

CO="$TMP/checkout"
mkdir -p "$CO/.devbox"
git -C "$CO" init -q >/dev/null 2>&1
: >"$CO/.devbox/exclude"
printf 'DEVBOX_PROJECT=select-fixture\nDEVBOX_WANT_TOKENS=2\nDEVBOX_MIN_TOKENS=1\nDEVBOX_SETUP=:\n' \
  >"$CO/.devbox/config.env"
printf 'verify -- echo LOCAL GATE RAN\n' >"$CO/.devbox/steps"
printf 'DEVBOX_TARGETS=lan1,cloud1\nDEVBOX_TARGET_LAN1=lan-fixture\nDEVBOX_TARGET_LAN1_HOSTKEY=%s\nDEVBOX_TARGET_CLOUD1=cloud-fixture\nDEVBOX_TARGET_CLOUD1_HOSTKEY=%s\nDEVBOX_GATE_PASSWORD=fixture-gate-password\nDEVBOX_MAX_QUEUE_WAIT=600\n' "$GATE_STUB_PIN" "$GATE_STUB_PIN" \
  >"$CO/.devbox.env"
SSH_LOG="$TMP/ssh.log"
export SSH_LOG
rc=0
verify() {
  : >"$SSH_LOG"
  rc=0
  out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" DEVBOX_LOCK_WAIT=5 \
    bash "$REPO/client/libexec/devbox-verify" "$@" 2>&1)" || rc=$?
}
last_target() { cat "$CO/.git/devbox/last-target" 2>/dev/null || true; }
opened() { grep -F -- "-f -N" "$SSH_LOG" | grep -cF "devbox-gate@$1" || true; }

FAKE_GRANT="cloud-fixture:3" verify
assert_eq "0" "$rc" "two healthy targets: the gate runs"
assert_ok "the run joins the first in DEVBOX_TARGETS" \
  contains "==> devbox: queuing on lan1: 0/20 tokens, 0/4 jobs, 0 waiting: this ask fits now" "$out"
assert_ok "and the second" contains "==> devbox: queuing on cloud1: " "$out"
assert_ok "and runs on the one that granted first" \
  contains "==> devbox: granted 2 tokens on lan1 lane 1 after " "$out"
assert_ok "and the gate really ran there" contains "GATE RAN ON lan-fixture" "$out"
assert_fail "and only there" contains "GATE RAN ON cloud-fixture" "$out"
assert_eq "lan1" "$(last_target)" "the run records lan1 as this worktree's last target"
assert_eq "1" "$(opened lan-fixture)" "every target was probed: lan1"
assert_eq "1" "$(opened cloud-fixture)" "and cloud1"
assert_ok "with a 3-second connect timeout" grep -qF "ConnectTimeout=3" "$SSH_LOG"
# A connection whose far end went away with no reset held a verify run for
# over an hour, and the host had no grant for it. The keepalive is on the run
# verb too, which takes its own connection with no master.
assert_ok "the run verb's ssh sends a keepalive every 15 seconds" \
  grep -qE -- "ControlPath=none .*-o ServerAliveInterval=15 -o ServerAliveCountMax=4 .*devbox-gate@lan-fixture run " "$SSH_LOG"

# Affinity: the next run prefers the target that ran this worktree last.
printf 'cloud1\n' >"$CO/.git/devbox/last-target"
verify
assert_ok "a worktree that last ran on cloud1 waits on cloud1 alone first, by rule 1" \
  contains "==> devbox: waiting up to 60s on cloud1 alone, where this worktree's workspace is warm, before joining lan1" "$out"
assert_ok "naming why" contains "==> devbox: queuing on cloud1 (the last run of this worktree was here): " "$out"
assert_fail "and lan1 was never joined, because cloud1 granted within the grace" \
  contains "queuing on lan1" "$out"
assert_ok "and the gate ran there" contains "GATE RAN ON cloud-fixture" "$out"

# Example 2 end to end: the last target is busy, the other is free.
printf '%s\n' "$(devbox_probe_line "$PROTO $FP" "wait 240 4 20/20 4/4 2" "$(date +%s) ok" "$(date +%s)")" \
  >"$TMP/probes/cloud-fixture.probe"
export FAKE_PROBE_DIR="$TMP/probes"
FAKE_GRANT="cloud-fixture:never" verify
assert_ok "the busy last target, over the grace, is joined at once with its wait" \
  contains "==> devbox: queuing on cloud1 (the last run of this worktree was here): 20/20 tokens, 4/4 jobs, 2 waiting: about 240s of queuing" "$out"
assert_fail "with no head start" contains "alone, where" "$out"
assert_ok "and the gate runs on the free one" contains "GATE RAN ON lan-fixture" "$out"
assert_eq "lan1" "$(last_target)" "which is now this worktree's last target"
rm -f "$TMP/probes/cloud-fixture.probe"

# A host that admits on pressure sends its admission record, and the queue line
# names the rule and what it judged in place of the token figures. A line once
# read `12/8 tokens, 3/6 jobs, 0 waiting: this ask fits now` for such a host.
{
  devbox_probe_line "$PROTO $FP" "wait 2 3 12/8 3/- 0" "$(date +%s) ok" "$(date +%s)"
  echo "admission pressure 3 18.40 25 0.00 5 11.00 10 12 short"
} >"$TMP/probes/cloud-fixture.probe"
rm -f "$CO/.git/devbox/last-target"
FAKE_GRANT="cloud-fixture:never" verify
assert_ok "a pressure host's line names the rule, the jobs, the idle share and each reading that holds the ask" \
  contains "==> devbox: queuing on cloud1: admits on pressure, 3 jobs running, cpu idle 18.40% (at least 25%), io pressure 11.00% (limit 10%), the newest grant settles in 12s, too little free memory for the headroom, 0 waiting: about 2s of queuing" "$out"
assert_fail "  and no token figure" contains "12/8 tokens" "$out"
{
  devbox_probe_line "$PROTO $FP" "now 0 3 8/16 1/- 0" "$(date +%s) ok" "$(date +%s)"
  echo "admission pressure 1 61.20 25 0.00 5 0.00 10 0 fits"
} >"$TMP/probes/cloud-fixture.probe"
rm -f "$CO/.git/devbox/last-target"
FAKE_GRANT="cloud-fixture:never" verify
assert_ok "a pressure host that admits says the host admits this ask now" \
  contains "==> devbox: queuing on cloud1: admits on pressure, 1 job running, cpu idle 61.20% (at least 25%), 0 waiting: the host admits this ask now" "$out"
{
  devbox_probe_line "$PROTO $FP" "now 0 0 0/16 0/- 0" "$(date +%s) ok" "$(date +%s)"
  echo "admission pressure 0 - 25 0.00 5 0.00 10 0 fits"
} >"$TMP/probes/cloud-fixture.probe"
rm -f "$CO/.git/devbox/last-target"
FAKE_GRANT="cloud-fixture:never" verify
assert_ok "an empty pressure host says no job runs" \
  contains "==> devbox: queuing on cloud1: admits on pressure, no job running, 0 waiting: the host admits this ask now" "$out"
{
  devbox_probe_line "$PROTO $FP" "wait 30 3 8/16 1/6 0" "$(date +%s) ok" "$(date +%s)"
  echo "admission tokens 1 - - - - - - - -"
} >"$TMP/probes/cloud-fixture.probe"
rm -f "$CO/.git/devbox/last-target"
FAKE_GRANT="cloud-fixture:never" verify
assert_ok "a tokens host keeps the token line" \
  contains "==> devbox: queuing on cloud1: 8/16 tokens, 1/6 jobs, 0 waiting: about 30s of queuing" "$out"
rm -f "$TMP/probes/cloud-fixture.probe"

# Example 3 end to end: lan1 does not answer, so the run says so and goes on.
export FAKE_UNREACHABLE=lan-fixture
verify
assert_eq "0" "$rc" "an unreachable target does not stop the run"
assert_ok "it is named, never skipped in silence" \
  contains "==> devbox: lan1 unreachable (no answer in 3s)" "$out"
assert_ok "and the gate runs on cloud1" contains "GATE RAN ON cloud-fixture" "$out"
assert_ok "the cache records it in the private dir" test -f "$TMP/run/devbox/unreachable-lan1"

# The cache: back-to-back runs do not each wait for lan1 again.
verify
# A here-string, never `printf | grep -q`: grep -q exits at its first match, the
# printf still writing dies of SIGPIPE, and pipefail reads that as no match.
matches() { grep -qE "$1" <<<"$2"; }
assert_ok "the next run reads the cache, and names the cached answer with its age" \
  matches '^==> devbox: lan1 unreachable \(no answer [0-9]+s ago, kept for 60s\)$' "$out"
assert_ok "and still runs on cloud1" contains "GATE RAN ON cloud-fixture" "$out"
assert_eq "0" "$(opened lan-fixture)" "and opens no connection to lan1 at all"

# A forced target ignores the cache: a person who names it wants it asked.
unset FAKE_UNREACHABLE
verify --target lan1
assert_eq "0" "$rc" "--target lan1 runs while the cache still holds it"
assert_ok "on lan1" contains "GATE RAN ON lan-fixture" "$out"
assert_ok "naming why" contains "==> devbox: queuing on lan1 (--target lan1): " "$out"
assert_eq "0" "$(opened cloud-fixture)" "and cloud1 is not even probed"
assert_fail "and a target that answered clears its cache record" test -f "$TMP/run/devbox/unreachable-lan1"

# The hint of a forced target that queues. MEASURED: agents ran `devbox run
# --target <host>` by habit while that host was saturated, with runs queued
# for minutes, and another host of the list stood nearly idle. --target skips
# every other host, so the affinity grace and the late joins never happen.
# When the forced target's estimate is not `now`, the other deployed targets
# get one probe, and one line on stderr names a host that would start the run
# now. The run still goes where --target sent it.
busy_probe() {
  devbox_probe_line "$PROTO $FP" "wait 300 4 20/20 4/4 2" "$(date +%s) ok" "$(date +%s)" >"$TMP/probes/$1.probe"
}
HINT="devbox: --target lan1 queues (estimate wait 300s); cloud1 would start now. Drop --target to let devbox choose."
busy_probe lan-fixture
FAKE_GRANT="lan-fixture:2" verify --target lan1
assert_eq "0" "$rc" "H1: --target lan1 with a 300 s estimate completes"
assert_ok "H1: one line names lan1's estimate and cloud1, which would start now" contains "$HINT" "$out"
assert_eq "1" "$(grep -cF 'Drop --target' <<<"$out")" "H1: once"
assert_ok "H1: the gate still ran on lan1" contains "GATE RAN ON lan-fixture" "$out"
assert_fail "H1: and cloud1 was not joined" contains "queuing on cloud1" "$out"
assert_eq "1" "$(opened cloud-fixture)" "H1: cloud1 got one probe"

busy_probe cloud-fixture
FAKE_GRANT="lan-fixture:2" verify --target lan1
assert_eq "0" "$rc" "H2: with cloud1 busy too the run completes"
assert_fail "H2: and prints no hint" contains "Drop --target" "$out"
rm -f "$TMP/probes/cloud-fixture.probe"

# An unreachable or a stalled other target ends the hint, silently: the run
# asked for lan1 alone. The probe enters each in the unreachable cache, which
# the cases after these must not read.
FAKE_GRANT="lan-fixture:2" FAKE_UNREACHABLE=cloud-fixture verify --target lan1
assert_eq "0" "$rc" "H3: with cloud1 unreachable the run completes on lan1"
assert_ok "H3: there" contains "GATE RAN ON lan-fixture" "$out"
assert_fail "H3: with no hint and no line about cloud1" matches 'Drop --target|cloud1 unreachable' "$out"
rm -f "$TMP/run/devbox/unreachable-cloud1"
t0="$(date +%s)"
FAKE_GRANT="lan-fixture:2" FAKE_STALL=cloud-fixture DEVBOX_PROBE_ANSWER_SECONDS=1 verify --target lan1
assert_eq "0" "$rc" "H4: with cloud1 stalled the run completes on lan1"
assert_fail "H4: with no hint" contains "Drop --target" "$out"
assert_ok "H4: one answer limit later ($(( $(date +%s) - t0 ))s)" test "$(( $(date +%s) - t0 ))" -lt 10
rm -f "$TMP/run/devbox/unreachable-cloud1" "$TMP/probes/lan-fixture.probe"

# A stalled target. ConnectTimeout bounds only the connect, so a
# host that accepted TCP and then never answered held the probe's `wait`, and
# with it the whole run, with no skip line. Each ssh of the probe now has a
# limit; the stub stalls for 60 seconds and the limit here is 1.
elapsed_ok() { [ "$1" -lt 20 ]; }
t0="$(date +%s)"
FAKE_STALL=lan-fixture DEVBOX_PROBE_ANSWER_SECONDS=1 verify
assert_eq "0" "$rc" "a target that never answers its probe does not stop the run"
assert_ok "and does not hold it for the stub's 60 seconds" elapsed_ok "$(($(date +%s) - t0))"
assert_ok "it is named with the verb and the limit" \
  contains "==> devbox: lan1 unreachable (no answer to probe in 1s)" "$out"
assert_ok "and the gate runs on the other target" contains "GATE RAN ON cloud-fixture" "$out"
assert_ok "the cache records it, so the next run does not wait on it again" \
  test -f "$TMP/run/devbox/unreachable-lan1"
rm -f "$TMP/run/devbox/unreachable-"*

t0="$(date +%s)"
FAKE_STALL_OPEN=lan-fixture DEVBOX_PROBE_OPEN_SECONDS=1 verify
assert_eq "0" "$rc" "a target that accepts the connection and stalls in authentication does not stop the run"
assert_ok "and does not hold it either" elapsed_ok "$(($(date +%s) - t0))"
assert_ok "it is named with the limit" contains "==> devbox: lan1 unreachable (no answer in 1s)" "$out"
assert_ok "and the gate runs on the other target" contains "GATE RAN ON cloud-fixture" "$out"
rm -f "$TMP/run/devbox/unreachable-"*

cp "$CO/.devbox/config.env" "$TMP/config.keep"
printf 'DEVBOX_REQUIRES=node\n' >>"$CO/.devbox/config.env"
FAKE_STALL=lan-fixture FAKE_STALL_VERB=check-requires DEVBOX_PROBE_ANSWER_SECONDS=1 verify
cp "$TMP/config.keep" "$CO/.devbox/config.env"
assert_eq "0" "$rc" "a target whose check-requires never answers does not stop the run"
assert_ok "it is named with that verb" \
  contains "==> devbox: lan1 unreachable (no answer to check-requires in 1s)" "$out"
assert_ok "and the gate runs on the other target" contains "GATE RAN ON cloud-fixture" "$out"
rm -f "$TMP/run/devbox/unreachable-"*

# ssh's own failure on a verb after the master opened (exit 255: the master
# died, or the connection reset) is no answer from the host. Read as one, the
# empty probe line was a handshake failure and a failed check-requires was an
# image that lacks a token, so on every target the run exited 5 or 6 and named
# a deploy for a network fault.
FAKE_DROP=lan-fixture verify
assert_eq "0" "$rc" "a connection that fails during the probe does not stop the run"
assert_ok "the target is unreachable, named with the verb" \
  contains "==> devbox: lan1 unreachable (the connection failed during probe)" "$out"
assert_fail "and is never read as a handshake failure" contains "protocol" "$out"
assert_ok "and the gate runs on the other target" contains "GATE RAN ON cloud-fixture" "$out"
assert_ok "the cache records it" test -f "$TMP/run/devbox/unreachable-lan1"
rm -f "$TMP/run/devbox/unreachable-"*
FAKE_DROP="lan-fixture cloud-fixture" verify
assert_eq "3" "$rc" "a connection that fails during the probe of every target exits 3, never 5"
rm -f "$TMP/run/devbox/unreachable-"*

printf 'DEVBOX_REQUIRES=node\n' >>"$CO/.devbox/config.env"
FAKE_DROP=lan-fixture FAKE_DROP_VERB=check-requires verify
assert_eq "0" "$rc" "a connection that fails during check-requires does not stop the run"
assert_ok "the target is unreachable, named with that verb" \
  contains "==> devbox: lan1 unreachable (the connection failed during check-requires)" "$out"
assert_fail "and is never read as an image that lacks a token" contains "does not satisfy DEVBOX_REQUIRES" "$out"
assert_ok "and the gate runs on the other target" contains "GATE RAN ON cloud-fixture" "$out"
rm -f "$TMP/run/devbox/unreachable-"*
FAKE_DROP="lan-fixture cloud-fixture" FAKE_DROP_VERB=check-requires verify
cp "$TMP/config.keep" "$CO/.devbox/config.env"
assert_eq "3" "$rc" "a connection that fails during check-requires on every target exits 3, never 6"
rm -f "$TMP/run/devbox/unreachable-"*

# GNU timeout bounds every ssh of the probe. A laptop without it (stock macOS)
# saw every master open exit 127: each target read as unreachable and entered
# the cache, and an older client rented a paid server on every run. The missing
# tool is a refused setup, exit 2, before anything is cached or rented.
mkdir -p "$TMP/notimeout"
IFS=: read -ra _path_dirs <<<"$TMP/bin:$PATH"
for _d in "${_path_dirs[@]}"; do
  for _f in "$_d"/*; do
    _n="${_f##*/}"
    if [ "$_n" != timeout ] && [ -x "$_f" ] && [ ! -e "$TMP/notimeout/$_n" ]; then ln -s "$_f" "$TMP/notimeout/$_n"; fi
  done
done
cp "$CO/.devbox.env" "$TMP/env.keep"
printf 'RUNPOD_KEY=fixture-runpod-key\n' >>"$CO/.devbox.env"
: >"$SSH_LOG"
rc=0
out="$(cd "$CO" && env PATH="$TMP/notimeout" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" DEVBOX_LOCK_WAIT=5 \
  bash "$REPO/client/libexec/devbox-verify" 2>&1)" || rc=$?
cp "$TMP/env.keep" "$CO/.devbox.env"
assert_eq "2" "$rc" "a laptop with no timeout command is refused with exit 2"
assert_ok "and the refusal names the tool and the fix" contains "brew install coreutils" "$out"
assert_fail "nothing is rented" contains "renting" "$out"
assert_fail "and no target enters the unreachable cache" test -e "$TMP/run/devbox/unreachable-lan1"
assert_fail "and no connection was opened, and no verb sent" grep -qE -- "-f -N| probe " "$SSH_LOG"

# DEVBOX_FORWARD_ENV is committed, so any contributor edits it. The loader keeps
# the gate password as an unexported shell variable, and the old test of a
# forwarded name, `${!name+x}`, matched it anyway, so the password crossed into
# the env file of every target's gate.
printf 'DEVBOX_FORWARD_ENV=FIXTURE_SWITCH DEVBOX_GATE_PASSWORD\n' >>"$CO/.devbox/config.env"
FIXTURE_SWITCH=on FAKE_HEADER_FILE="$TMP/run.stdin" verify
cp "$TMP/config.keep" "$CO/.devbox/config.env"
assert_eq "2" "$rc" "DEVBOX_FORWARD_ENV naming the gate password is refused"
assert_ok "by name" \
  contains "refusing DEVBOX_GATE_PASSWORD in DEVBOX_FORWARD_ENV from $CO/.devbox/config.env: it is a .devbox.env key" "$out"
assert_fail "and no gate ran" contains "GATE RAN" "$out"
assert_fail "so no env header carried the password" grep -qF fixture-gate-password "$TMP/run.stdin"
assert_fail "and no target was joined" grep -qE " lock | run " "$SSH_LOG"
assert_fail "and the output never shows it" contains fixture-gate-password "$out"
printf 'DEVBOX_FORWARD_ENV=FIXTURE_SWITCH\n' >>"$CO/.devbox/config.env"
FIXTURE_SWITCH=on FAKE_HEADER_FILE="$TMP/run.stdin" verify
cp "$TMP/config.keep" "$CO/.devbox/config.env"
assert_eq "0" "$rc" "an exported switch named in DEVBOX_FORWARD_ENV still runs"
assert_ok "and crosses in the env header after go" grep -qxF "FIXTURE_SWITCH=on" "$TMP/run.stdin"
assert_fail "with no password beside it" grep -qF fixture-gate-password "$TMP/run.stdin"
rm -f "$TMP/run.stdin"

DEVBOX_PROBE_ANSWER_SECONDS=soon verify
assert_eq "2" "$rc" "a probe limit that is not a number is refused"
assert_ok "by name" contains "DEVBOX_PROBE_ANSWER_SECONDS is 'soon' in the environment" "$out"
assert_eq "0" "$(opened lan-fixture)" "before any target is asked"

# Rule 6 end to end: both over the ceiling, neither grants within it, no
# rental, the fail action. Both are joined, and the ceiling ends the wait.
printf '%s\n' "$(devbox_probe_line "$PROTO $FP" "wait 900 4 20/20 4/4 2" "$(date +%s) ok" "$(date +%s)")" \
  | tee "$TMP/probes/lan-fixture.probe" >"$TMP/probes/cloud-fixture.probe"
cp "$CO/.devbox.env" "$TMP/env.keep"
sed -i 's/^DEVBOX_MAX_QUEUE_WAIT=600$/DEVBOX_MAX_QUEUE_WAIT=2/' "$CO/.devbox.env"
FAKE_GRANT="lan-fixture:never cloud-fixture:never" verify
cp "$TMP/env.keep" "$CO/.devbox.env"
assert_eq "8" "$rc" "no target grants within the ceiling: exit 8"
assert_ok "both targets over the ceiling were joined" \
  contains "==> devbox: queuing on lan1: 20/20 tokens, 4/4 jobs, 2 waiting: about 900s of queuing" "$out"
assert_ok "the second target too" contains "==> devbox: queuing on cloud1 " "$out"
assert_ok "with the sentence that names the ceiling and both queues" \
  contains "gave up waiting for tokens on lan1 cloud1 after 2s. The gate did not run, here or there." "$out"
assert_fail "and nothing ran, here or there" contains "GATE RAN" "$out"
assert_fail "not even locally" contains "LOCAL GATE RAN" "$out"
rm -f "$TMP/probes/"*.probe
unset FAKE_PROBE_DIR

# A handshake failure on every target exits 5, naming each one.
FAKE_VERSION="99 $FP" verify
assert_eq "5" "$rc" "a protocol mismatch on every target exits 5"
assert_ok "naming the first target and its repair" contains "devbox verify: lan1: the protocol integers differ" "$out"
assert_ok "and the second" contains "devbox verify: cloud1: the protocol integers differ" "$out"

# Every target unreachable, nothing to rent, the fail action: exit 3, the code
# an unreachable host had when a client knew one, with one line per target.
export FAKE_UNREACHABLE="lan-fixture cloud-fixture"
verify
unset FAKE_UNREACHABLE
assert_eq "3" "$rc" "no target answered: exit 3"
assert_ok "with one line per target" contains "  lan1 unreachable (no answer in 3s)" "$out"
assert_ok "the second too" contains "  cloud1 unreachable (no answer in 3s)" "$out"
assert_ok "and the way to run here" contains "devbox verify --local" "$out"

# The local action with nothing to wait on: the laptop cannot run this gate
# (it needs a database only a target provisions), so the run exits 8 and does
# not promise a wait that will not happen. The cache from the case above still
# holds both targets, so neither is asked again.
cp "$CO/.devbox.env" "$TMP/env.keep"
cp "$CO/.devbox/config.env" "$TMP/config.keep"
printf 'DEVBOX_QUEUE_FULL_ACTION=local\n' >>"$CO/.devbox.env"
printf 'DEVBOX_SERVICES=postgres\nDEVBOX_SERVICE_ENV=postgres=SELECT_DB_URL\n' >>"$CO/.devbox/config.env"
verify
assert_eq "8" "$rc" "the local action refused, with no target to wait on, exits 8"
assert_ok "the refusal says the gate runs nowhere" \
  contains "so the gate does not run here, and no target can take it either." "$out"
assert_fail "and never says it keeps waiting" contains "keeps waiting on" "$out"
assert_fail "and the local gate did not run" contains "LOCAL GATE RAN" "$out"
assert_eq "0" "$(opened lan-fixture)" "the cached targets were not asked again"
cp "$TMP/env.keep" "$CO/.devbox.env"
cp "$TMP/config.keep" "$CO/.devbox/config.env"

# A forced target that is not listed is refused before anything is sent.
verify --target nowhere
assert_eq "2" "$rc" "an unlisted --target is refused"
assert_ok "and no ssh started" test ! -s "$SSH_LOG"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
