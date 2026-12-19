#!/bin/bash
# `devbox status` and the rentals (R19 to R22), run as a real
# process against a fake RunPod API, a fake Hetzner API, a fake DigitalOcean
# API, fake pods and the fake gate account of the rented VMs.
#
# A rental costs money while it exists, and the view is the one place that shows
# every pod and VM of the project at once. It reads the project's rental state
# folder, .devbox/rented/ of the main checkout, which `devbox rent` keeps, so a
# linked worktree sees the same rentals. A rented VM is a target of
# DEVBOX_TARGETS, so it has a target line like any target. The cases prove what
# a reader of the view cannot see: no DELETE is ever sent, a record is never
# changed, the API token never reaches an argv, and every cost says `about`.
#
# Hermetic: curl, ssh, ssh-keyscan and date are stubs first on PATH, HOME and
# XDG_RUNTIME_DIR point into one mktemp -d. The VM addresses are in
# 203.0.113.0/24, the range RFC 5737 reserves for documentation.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
command -v jq >/dev/null || { echo 'install jq to test the rental view' >&2; exit 1; }
REPO="$(cd .. && pwd)"
STATUS="$REPO/client/libexec/devbox-status"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

PROTO="$(sed -n 's/^DEVBOX_PROTOCOL_VERSION=\(.*\)$/\1/p' "$REPO/lib/devbox-lib.sh")"
FP="$(sha256sum <"$REPO/lib/devbox-lib.sh" | cut -d' ' -f1)"

# The laptop's clock, fixed, so every `up` and every `so far` is exact. The
# pods' and servers' creation times below are relative to it.
NOW=1800000000
API="$TMP/api"
mkdir -p "$TMP/bin" "$TMP/fakehome" "$TMP/run" "$TMP/replies" "$API"
REAL_DATE="$(command -v date)"
# The stub's own text: its $# and $1 expand when the stub runs, not here.
# shellcheck disable=SC2016
printf '#!/bin/bash\nif [ "$#" = 1 ] && [ "$1" = +%%s ] && [ -n "${FAKE_NOW-}" ]; then echo "$FAKE_NOW"; exit 0; fi\nexec %q "$@"\n' \
  "$REAL_DATE" >"$TMP/bin/date"

# ── the fake APIs ────────────────────────────────────────────────────────────
#
# Every call is logged as `<method> <url>`, every argv as one line, so a test
# can prove that no DELETE was sent and that no key reached an argument.
# $API/runpod-refuse and $API/hetzner-refuse make that provider answer 401.
cat >"$TMP/bin/curl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$API/argv"
method=GET; out=/dev/stdout; url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --request) method="$2"; shift 2 ;;
    --output) out="$2"; shift 2 ;;
    --header) cat "${2#@}" >>"$API/headers"; shift 2 ;;
    --data-binary|--write-out|--connect-timeout|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
printf '%s %s\n' "$method" "$url" >>"$API/calls"
case "$method $url" in
  "GET https://api.runpod.io/v2/pods?limit=1000")
    if [ -e "$API/runpod-refuse" ]; then printf '{"title":"Unauthorized","status":401,"detail":"x"}' >"$out"; printf 401; exit 0; fi
    cat "$API/pods.json" >"$out"; printf 200 ;;
  "GET https://api.hetzner.cloud/v1/servers?label_selector=devbox%3Drented&per_page=50")
    if [ -e "$API/hetzner-refuse" ]; then printf '{"error":{"code":"unauthorized"}}' >"$out"; printf 401; exit 0; fi
    cat "$API/servers.json" >"$out"; printf 200 ;;
  "GET https://api.digitalocean.com/v2/droplets?tag_name=devbox%3Arented&per_page=200")
    if [ -e "$API/digitalocean-refuse" ]; then printf '{"id":"unauthorized","message":"x"}' >"$out"; printf 401; exit 0; fi
    cat "$API/droplets.json" >"$out"; printf 200 ;;
  *) printf '{"error":{"code":"unexpected_call"}}' >"$out"; printf 500 ;;
esac
STUB

# ── the fake pods and the fake gate account ─────────────────────────────────
#
# A pod is reached as `ssh -F <record dir>/ssh_config devbox-runpod <command>`,
# and the record dir says how it answers: fake-answer verbatim, fake-stall
# never, fake-deleting with exit 75, as the runtime answers while it deletes
# its pod. Every pod command is logged. Every other ssh is the gate account of
# the rented VMs, which answer `status` with a reply file. A gate
# call may open with `-F /dev/null` too, so a pod is a -F that names a file.
{
  printf '#!/bin/bash\n'
  cat <<'PRE'
[ -z "${SSH_LOG-}" ] || printf '%s\n' "$*" >>"$SSH_LOG"
if [ "${1-}" = -F ] && [ "${2-}" != /dev/null ]; then
  _dir="$(dirname "$2")"
  printf '%s\n' "${*: -1}" >>"$API/pod-commands"
  [ ! -e "$_dir/fake-stall" ] || exec sleep 60
  [ ! -e "$_dir/fake-deleting" ] || exit 75
  cat "$_dir/fake-answer"
  exit 0
fi
PRE
  gate_stub_prelude
  cat <<'STUB'
case "$GATE_CMD" in
  "status "*) cat "$FAKE_STATUS_DIR/$GATE_HOST.status" 2>/dev/null; exit 0 ;;
esac
echo "fake gate: unexpected verb: $GATE_CMD" >&2
exit 9
STUB
} >"$TMP/bin/ssh"
chmod +x "$TMP/bin/curl" "$TMP/bin/ssh" "$TMP/bin/date"
gate_stub_keyscan "$TMP/bin"

# ── the checkout: a main checkout and a linked worktree ─────────────────────
CO="$TMP/fix-cache"
mkdir -p "$CO/.devbox"
git -C "$CO" init -q >/dev/null 2>&1
printf 'DEVBOX_PROJECT=rental-fixture\nDEVBOX_SETUP=:\n' >"$CO/.devbox/config.env"
printf 'verify -- :\n' >"$CO/.devbox/steps"
git -C "$CO" add .devbox/config.env .devbox/steps >/dev/null 2>&1
git -C "$CO" -c user.email=t@fixture.invalid -c user.name=fixture commit -q -m init >/dev/null 2>&1
git -C "$CO" worktree add -q -b feat "$TMP/feat-login" >/dev/null 2>&1
GD_FEAT="$(git -C "$TMP/feat-login" rev-parse --path-format=absolute --git-dir)"
STATE="$CO/.devbox/rented"

RUNPOD_KEY_VALUE=fixtureRunpodKey0123456789  # a fake fixture: gitleaks:allow
HCLOUD_VALUE=fixtureHcloudToken0123456789
HZ_PW=fixture-hetzner-gate-password
ENV_KEYS="$(printf 'RUNPOD_KEY=%s\nHCLOUD_TOKEN=%s\n' "$RUNPOD_KEY_VALUE" "$HCLOUD_VALUE")"
# hz1 is the VM `devbox rent up hetzner` wrote as a target, with its own password.
ENV_HZ="$(printf 'DEVBOX_TARGETS=hz1\nDEVBOX_TARGET_HZ1=203.0.113.1\nDEVBOX_TARGET_HZ1_HOSTKEY=%s\nDEVBOX_TARGET_HZ1_PASSWORD=%s\n' \
  "$GATE_STUB_PIN" "$HZ_PW")"
ENV_RENT="$ENV_KEYS"$'\n'"$ENV_HZ"
printf '%s\n' "$ENV_KEYS" >"$CO/.devbox.env"

# Rental names in the forms runpod_owner_name and hetzner_owner_name accept.
hex() { printf "%0${2}d" 0 | tr 0 "$1"; }
POD_FEAT="devbox-cpu-lap1-0123456789-$(hex a 32)"
POD_GONE="devbox-cpu-lap1-0123456789-$(hex b 32)"
POD_FREE="devbox-cpu-lap2-abcdef0123-$(hex c 32)"
POD_OLD="devbox-cpu-lap1-0123456789-$(hex d 32)"
HZ_MAIN="devbox-rental-fixture-hz1-aaaa"
HZ_FEAT="devbox-rental-fixture-hz2-bbbb"
HZ_GONE="devbox-rental-fixture-hz9-cccc"
HZ_FREE="devbox-other-hz1-dddd"

# ── the records ──────────────────────────────────────────────────────────────
#
# Each pod is runpod-<slug>, one checkout's; each VM is its target name. The
# view lists every record of the folder, whichever checkout runs it.
write_records() {
  mkdir -p "$STATE/runpod-feat" "$STATE/runpod-main" "$STATE/runpod-old" "$STATE/hz1" "$STATE/hz2" "$STATE/hz9"
  printf '*\n' >"$STATE/.gitignore"
  # runpod-feat: a pod RunPod has, up 1h12m at $0.37/h.
  jq -n --arg name "$POD_FEAT" --argjson c $((NOW - 4320)) \
    '{name:$name,createdAt:$c,cpus:16,idleSeconds:7200,watchdog:"pod",createUncertain:false,id:"podaaa1",hourly:0.37}' \
    >"$STATE/runpod-feat/pod.json"
  printf 'Host devbox-runpod\n  HostName pod1.invalid\n' >"$STATE/runpod-feat/ssh_config"
  idle_answer $((NOW - 240))
  # runpod-main: a record whose pod RunPod no longer has.
  jq -n --arg name "$POD_GONE" --argjson c $((NOW - 9000)) \
    '{name:$name,createdAt:$c,cpus:16,id:"podgone",hourly:0.37,terminated:false}' >"$STATE/runpod-main/pod.json"
  # runpod-old: a pod deleted and confirmed, which shows nowhere.
  jq -n --arg name "$POD_OLD" '{name:$name,createdAt:1,cpus:16,id:"podold",hourly:0.37,terminated:true}' \
    >"$STATE/runpod-old/pod.json"
  # hz1: the ready VM, a target of the file. Its record has no hourly price,
  # as a create answer that named none.
  jq -n --arg name "$HZ_MAIN" --argjson c $((NOW - 600)) --arg pin "$GATE_STUB_PIN" \
    '{provider:"hetzner",target:"hz1",name:$name,createdAt:$c,serverType:"ccx43",location:"hel1",idleSeconds:7200,hostKey:$pin,createUncertain:false,id:701,ip:"203.0.113.1"}' \
    >"$STATE/hz1/record.json"
  # hz2: a VM whose record carries a four-decimal EUR price.
  jq -n --arg name "$HZ_FEAT" --argjson c $((NOW - 7200)) \
    '{provider:"hetzner",target:"hz2",name:$name,createdAt:$c,serverType:"ccx43",id:704,ip:"203.0.113.4",hourly:0.0988,currency:"EUR",createUncertain:false}' \
    >"$STATE/hz2/record.json"
  # hz9: a record whose server Hetzner no longer has.
  jq -n --arg name "$HZ_GONE" '{provider:"hetzner",target:"hz9",name:$name,createdAt:1,serverType:"ccx43",id:799,ip:"203.0.113.99",createUncertain:false}' \
    >"$STATE/hz9/record.json"
  # A record an older client kept in a worktree's git dir: `devbox rent status`
  # lists it as legacy, and this view reads the state folder alone.
  mkdir -p "$GD_FEAT/devbox-hetzner"
  jq -n '{name:"devbox-hz-lap1-0123456789-eeeeeeeeeeeeeeee",createdAt:1,serverType:"ccx43",id:788,ip:"203.0.113.88"}' \
    >"$GD_FEAT/devbox-hetzner/server.json"
}
idle_answer() {  # $1 the pod's idleSince
  jq -n --arg name "$POD_FEAT" --argjson since "$1" '{id:"podaaa1",name:$name,idleSeconds:7200,idleSince:$since,watchdog:true}' |
    { printf '%s\n' "$NOW"; cat; } >"$STATE/runpod-feat/fake-answer"
}
remove_records() { rm -rf "$STATE" "$GD_FEAT/devbox-hetzner"; }
record_sums() {
  find "$STATE" "$GD_FEAT/devbox-hetzner" -type f 2>/dev/null | sort | while IFS= read -r f; do
    printf '%s %s\n' "$f" "$(sha256sum <"$f" | cut -d' ' -f1)"
  done
}

# ── the accounts ─────────────────────────────────────────────────────────────
iso() { "$REAL_DATE" -u -d "@$1" "+%Y-%m-%dT%H:%M:%S+00:00"; }
# RunPod: the recorded pod, a devbox pod of another laptop that no record
# knows, up 3d2h, and a pod devbox did not create, which never shows. The
# unrecorded pod's creation time is in the form `2027-01-12 06:00:00.000 +0000
# UTC`, the other in ISO 8601: the view reads both.
write_accounts() {
  jq -n --arg feat "$POD_FEAT" --arg free "$POD_FREE" \
    --arg cfeat "$(iso $((NOW - 4320)))" \
    --arg cfree "$("$REAL_DATE" -u -d "@$((NOW - 266400))" '+%Y-%m-%d %H:%M:%S.000 +0000 UTC')" \
    '{pods:[{id:"podaaa1",name:$feat,cpu:{id:"cpu5g",vcpuCount:16,memory:64},cost:0.37,status:"RUNNING",createdAt:$cfeat},
      {id:"podx9y8",name:$free,cpu:{id:"cpu5g",vcpuCount:16,memory:64},cost:0.37,status:"RUNNING",createdAt:$cfree},
      {id:"podgone",name:($feat | sub("[0-9a-f]{32}$"; "ffffffffffffffffffffffffffffffff")),cpu:{id:"cpu5g",vcpuCount:16,memory:64},cost:0.37,status:"TERMINATED",createdAt:$cfree},
      {id:"stranger",name:"my-notebook-pod",cpu:{id:"cpu3c",vcpuCount:8,memory:16},cost:0.2,status:"RUNNING",createdAt:$cfree}],
      pagination:{hasNextPage:false,nextCursor:null}}' >"$API/pods.json"
  # Hetzner: the two recorded servers, one of another project, and one that
  # carries the label and no devbox rental name.
  jq -n --arg main "$HZ_MAIN" --arg feat "$HZ_FEAT" --arg free "$HZ_FREE" \
    --arg cmain "$(iso $((NOW - 600)))" --arg cfeat "$(iso $((NOW - 7200)))" --arg cfree "$(iso $((NOW - 3600)))" \
    '{servers: [
      {id:701,name:$main,status:"running",created:$cmain,server_type:{name:"ccx43"},labels:{devbox:"rented"}},
      {id:704,name:$feat,status:"running",created:$cfeat,server_type:{name:"ccx43"},labels:{devbox:"rented"}},
      {id:702,name:$free,status:"running",created:$cfree,server_type:{name:"cx22"},labels:{devbox:"rented"}},
      {id:703,name:"build-box",status:"running",created:$cfree,server_type:{name:"cx22"},labels:{devbox:"rented"}}]}' \
    >"$API/servers.json"
}

# The reply of a rented VM to the `status` verb: an idle host.
GIB=1073741824
E=1700000000
{
  printf '%s %s %s\n' "$PROTO" "$FP" "$E"
  printf 'host ok 5 0 20 0 3 0 0.31 8 %s %s 0 %s\n' "$((30 * GIB))" "$((32 * GIB))" "$((16 * GIB))"
  printf 'end\n'
} >"$TMP/replies/203.0.113.1.status"

# ── running the real program ─────────────────────────────────────────────────
out=""; err=""; rc=0
SSH_LOG="$TMP/ssh.log"
RUN_IN="$CO"
run_status() {
  : >"$SSH_LOG"
  out="$(cd "$RUN_IN" && env LC_ALL=C PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
    SSH_LOG="$SSH_LOG" API="$API" FAKE_NOW="$NOW" FAKE_STATUS_DIR="$TMP/replies" \
    "$@" bash "$STATUS" ${STATUS_ARGS[@]+"${STATUS_ARGS[@]}"} 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  return 0
}
STATUS_ARGS=()

# ═══ no rental ═══════════════════════════════════════════════════════════════
printf '{"pods":[],"pagination":{"hasNextPage":false,"nextCursor":null}}\n' >"$API/pods.json"
printf '{"servers":[]}\n' >"$API/servers.json"
run_status
assert_eq "0" "$rc" "two providers with nothing rented: exit 0"
assert_eq "$(printf 'runpod    no rental\n\nhetzner   no rental')" "$out" "each provider says it has no rental"
assert_eq "" "$err" "and nothing on stderr"
assert_fail "and the view made no rental state folder" test -e "$STATE"

# ═══ R19, R22: the three row kinds and the sum row ═══════════════════════════
write_records
write_accounts
printf '%s\n' "$ENV_RENT" >"$CO/.devbox.env"
before="$(record_sums)"
# The rented Hetzner VM is a target: its line comes with the targets, its
# gates go in the table, and its provider block holds what it costs.
expected_view="$(cat <<EOF
hz1       ok        hints ........ 0/20     cpu #....... 0.3/8    mem #....... 2.0G/32G   jobs 0/3    queued 0

no gate runs or waits

runpod    runpod-feat    pod podaaa1  16 vCPU  \$0.37/h  up 1h12m  about \$0.44 so far
                         idle 4m, deletes itself in 1h56m
          runpod-main    record says pod podgone, RunPod has no such pod: devbox rent status clears the record
          not recorded   pod podx9y8  $POD_FREE  16 vCPU  \$0.37/h  up 3d2h  about \$27.38 so far
          2 pods  \$0.74/h  about \$27.82 so far

hetzner   hz1            server 701  ccx43  price not recorded  up 10m00s
          hz2            server 704  ccx43  EUR 0.0988/h  up 2h00m  about EUR 0.20 so far
          hz9            record says server 799, Hetzner has no such server: devbox rent status removes its lines and its record
          not recorded   server 702  $HZ_FREE  cx22  price not recorded  up 1h00m
          3 servers  EUR 0.0988/h  about EUR 0.20 so far for 1  price not recorded for 2
EOF
)"
: >"$API/calls"
run_status
assert_eq "0" "$rc" "both providers answer: exit 0"
assert_eq "$expected_view" "$out" "the VM's target line, the RunPod rows and the Hetzner rows"
assert_eq "" "$err" "and nothing on stderr"
assert_fail "a pod devbox did not create never shows" contains "stranger" "$out"
assert_fail "a labelled server with no rental name never shows" contains "703" "$out"
assert_fail "a record of an older client in a worktree's git dir is not read" contains "788" "$out"
assert_eq "1" "$(grep -c '^GET https://api.runpod.io/v2/pods?limit=1000$' "$API/calls")" "one GET /pods"
assert_eq "1" "$(grep -c '^GET https://api.hetzner.cloud/v1/servers?' "$API/calls")" "one GET /servers, filtered to the devbox label"
assert_eq "date +%s && bash /opt/devbox/runpod-runtime status" "$(sort -u "$API/pod-commands")" \
  "the pod is asked its runtime status and nothing else"
assert_eq "1" "$(wc -l <"$API/pod-commands" | tr -d ' ')" "and only the pod a record and RunPod agree on"
assert_eq "$before" "$(record_sums)" "no record changed: a gone pod's record is reported, not cleared"
assert_ok "the gate verb went to the VM, a target of the file" grep -q 'devbox-gate@203.0.113.1 status ' "$SSH_LOG"
assert_fail "and no argv held its password" grep -qF "$HZ_PW" "$SSH_LOG"
assert_fail "and the output does not show it" contains "$HZ_PW" "$out"

# A linked worktree reads the same state folder, the project's.
RUN_IN="$TMP/feat-login"
run_status
assert_eq "$expected_view" "$out" "a linked worktree shows the same rentals"
RUN_IN="$CO"

# R20: every cost says `about`.
bad=0
while IFS= read -r line; do
  case "$line" in *"so far"*) { contains "about \$" "$line" || contains "about EUR " "$line"; } || bad=$((bad + 1)) ;; esac
done <<<"$out"
assert_eq "0" "$bad" "every amount so far carries the word about"

# A pod that is working, one that does not answer, one that deletes itself.
idle_answer $((NOW - 10))
run_status
assert_ok "a pod whose idle clock moved in the last minute: busy, or idle under 1m" \
  contains "                         busy, or idle under 1m, deletes itself after 2h00m idle" "$out"
idle_answer $((NOW - 240))
touch "$STATE/runpod-feat/fake-stall"
run_status DEVBOX_STATUS_POD_SECONDS=1
assert_ok "a pod that does not answer: idle state unknown" contains "idle state unknown (no answer in 1s)" "$out"
assert_eq "0" "$rc" "and that is no failure of the view: exit 0"
rm -f "$STATE/runpod-feat/fake-stall"
touch "$STATE/runpod-feat/fake-deleting"
run_status
assert_ok "a pod that is deleting itself says so" contains "deleting itself now" "$out"
rm -f "$STATE/runpod-feat/fake-deleting"

# --target names one provider, or one target.
STATUS_ARGS=(--target runpod)
run_status
assert_eq "0" "$rc" "--target runpod: exit 0"
assert_ok "and shows the RunPod block" contains "runpod    runpod-feat" "$out"
assert_fail "and not the Hetzner one" contains "hetzner" "$out"
assert_fail "and no target line" contains "hz1       ok" "$out"
STATUS_ARGS=(--target hetzner)
run_status
assert_ok "--target hetzner shows the Hetzner block" contains "hetzner   hz1            server 701" "$out"
assert_fail "and not the RunPod one" contains "runpod  " "$out"
STATUS_ARGS=(--target hz1)
run_status
assert_eq "0" "$rc" "--target hz1, the rented VM: exit 0"
assert_ok "shows its target line" contains "hz1       ok" "$out"
assert_fail "and no provider block" contains "hetzner   " "$out"
STATUS_ARGS=()

# A server that is not running: its row says its state.
jq '.servers[0].status = "off"' "$API/servers.json" >"$API/s.tmp" && mv "$API/s.tmp" "$API/servers.json"
run_status
assert_ok "a stopped server is a row with its state" \
  contains "hetzner   hz1            server 701  ccx43  off  price not recorded  up 10m00s" "$out"
write_accounts

# ═══ exit code 1: an API call failed ═════════════════════════════════════════
touch "$API/runpod-refuse"
run_status
assert_eq "1" "$rc" "the RunPod API refuses the key: exit 1"
assert_ok "and the block names the failed call" contains "runpod    the RunPod API call failed: GET /pods: HTTP 401" "$out"
assert_ok "a record is still listed, as not checked" contains "runpod-feat    record says pod podaaa1, not checked" "$out"
assert_ok "the Hetzner block is still there" contains "hetzner   hz1" "$out"
rm -f "$API/runpod-refuse"
touch "$API/hetzner-refuse"
run_status
assert_eq "1" "$rc" "the Hetzner API refuses the token: exit 1"
assert_ok "and the block names the call and the error code" \
  contains "hetzner   the Hetzner API call failed: GET /servers: HTTP 401 (unauthorized)" "$out"
assert_ok "and the VM's target line is still there" contains "hz1       ok" "$out"
rm -f "$API/hetzner-refuse"

# The first non-zero code in target order, then providers: a deployed target
# that does not answer comes first.
printf '%s\nDEVBOX_TARGETS=lan1,hz1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_TARGET_LAN1_HOSTKEY=%s\nDEVBOX_GATE_PASSWORD=fixture-gate-password\n%s\n' \
  "$ENV_KEYS" "$GATE_STUB_PIN" "$(printf '%s\n' "$ENV_HZ" | grep -v '^DEVBOX_TARGETS=')" >"$CO/.devbox.env"
touch "$API/runpod-refuse"
run_status FAKE_UNREACHABLE=lan1.invalid
assert_eq "3" "$rc" "lan1 unreachable, then a refused RunPod key: exit 3, the target's code"
assert_ok "lan1 comes first" test "$(printf '%s\n' "$out" | head -1 | cut -c1-4)" = lan1
rm -f "$API/runpod-refuse"
printf '%s\n' "$ENV_RENT" >"$CO/.devbox.env"

# ═══ R21: a provider with no key ═════════════════════════════════════════════
#
# A provider whose rentals the state folder records is shown even when the
# file sets no key: a rental costs money, and the view never leaves it out.
: >"$API/calls"
printf '%s\n' "$ENV_HZ" >"$CO/.devbox.env"
run_status
assert_eq "0" "$rc" "records of both providers, and no key is set: exit 0"
assert_ok "the RunPod block says it has no key" contains "runpod    no key in .devbox.env, not checked" "$out"
assert_ok "and the Hetzner block too" contains "hetzner   no key in .devbox.env, not checked" "$out"
assert_eq "" "$(cat "$API/calls")" "and no API is called"
printf '%s\n' "$ENV_RENT" >"$CO/.devbox.env"

# A provider the file names only by its key is shown too.
remove_records
printf 'RUNPOD_KEY=%s\n' "$RUNPOD_KEY_VALUE" >"$CO/.devbox.env"
run_status
assert_eq "runpod    not recorded   pod podaaa1  $POD_FEAT  16 vCPU  \$0.37/h  up 1h12m  about \$0.44 so far" \
  "$(printf '%s\n' "$out" | head -1)" "RUNPOD_KEY alone, with no record, shows the RunPod block"
write_records
printf '%s\n' "$ENV_RENT" >"$CO/.devbox.env"

# ═══ the keys and the deletes ════════════════════════════════════════════════
assert_fail "the RunPod key never reaches an argv" grep -q "$RUNPOD_KEY_VALUE" "$API/argv"
assert_fail "the Hetzner token never reaches an argv" grep -q "$HCLOUD_VALUE" "$API/argv"
assert_ok "both reach only the header stream" grep -q "Bearer $RUNPOD_KEY_VALUE" "$API/headers"
assert_fail "no DELETE was sent in any case of this file" grep -q '^DELETE ' "$API/calls"
assert_eq "$before" "$(record_sums)" "and after every case, no record changed"

# ═══ watch mode: the APIs and the pods at most every 30 seconds ══════════════
#
# Four refreshes at --interval 2 ask the rented VM's gate at each refresh, and
# the two APIs and the pod once: the price does not change during a rental,
# and both APIs have a rate limit.
if script --version 2>/dev/null | grep -q util-linux; then
  : >"$API/calls"; : >"$API/pod-commands"; : >"$SSH_LOG"
  cmd="stty cols 200 rows 40 && cd $(printf '%q' "$CO") && env PATH=$(printf '%q' "$TMP/bin:$PATH") HOME=$(printf '%q' "$TMP/fakehome") XDG_RUNTIME_DIR=$(printf '%q' "$TMP/run") SSH_LOG=$(printf '%q' "$SSH_LOG") API=$(printf '%q' "$API") FAKE_NOW=$NOW FAKE_STATUS_DIR=$(printf '%q' "$TMP/replies") TERM=xterm LC_ALL=C.UTF-8 DEVBOX_STATUS_FRAMES=28 bash $(printf '%q' "$STATUS") --watch --interval 2"
  wrc=0
  wout="$(script -qec "$cmd" /dev/null </dev/null 2>&1 | tr -d '\r' | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g')" || wrc=$?
  assert_eq "0" "$wrc" "a watch of seven seconds exits 0"
  assert_ok "and draws the RunPod block" contains "runpod    runpod-feat" "$wout"
  assert_ok "and the VM's target line" contains "hz1       ok" "$wout"
  assert_eq "1" "$(grep -c 'api.runpod.io' "$API/calls")" "one RunPod API call in four refreshes"
  assert_eq "1" "$(grep -c 'api.hetzner.cloud' "$API/calls")" "one Hetzner API call in four refreshes"
  assert_eq "1" "$(wc -l <"$API/pod-commands" | tr -d ' ')" "one pod call in four refreshes"
  hz_calls="$(grep -c 'devbox-gate@203.0.113.1 status ' "$SSH_LOG")"
  assert_ok "the rented VM's gate is asked at each refresh ($hz_calls calls)" test "$hz_calls" -ge 3
else
  echo "  note: no util-linux script on this machine, so the watch case did not run"
fi

remove_records

# ═══ DigitalOcean droplets beside the other providers ════════════════════════
#
# The droplet do1 is ready and a target of the file, so it has its own line;
# do2 carries a USD price; do9 names a droplet DigitalOcean no longer has; and
# a droplet of another project that no record knows is listed. A tagged
# droplet with no rental name never shows.
DO_VALUE=dop_v1_fixtureDigitalOceanToken0123456789
DO_PW=fixture-digitalocean-gate-password
DO_MAIN="devbox-rental-fixture-do1-aaaa"
DO_FEAT="devbox-rental-fixture-do2-bbbb"
DO_GONE="devbox-rental-fixture-do9-cccc"
DO_FREE="devbox-other-do1-dddd"
write_droplets() {
  mkdir -p "$STATE/do1" "$STATE/do2" "$STATE/do9"
  jq -n --arg name "$DO_MAIN" --argjson c $((NOW - 600)) --arg pin "$GATE_STUB_PIN" \
    '{provider:"digitalocean",target:"do1",name:$name,createdAt:$c,serverType:"c-8",location:"lon1",idleSeconds:7200,hostKey:$pin,createUncertain:false,id:3001,ip:"203.0.113.5"}' \
    >"$STATE/do1/record.json"
  jq -n --arg name "$DO_FEAT" --argjson c $((NOW - 7200)) \
    '{provider:"digitalocean",target:"do2",name:$name,createdAt:$c,serverType:"c-16",id:3004,ip:"203.0.113.6",hourly:0.5,currency:"USD",createUncertain:false}' \
    >"$STATE/do2/record.json"
  jq -n --arg name "$DO_GONE" '{provider:"digitalocean",target:"do9",name:$name,createdAt:1,serverType:"c-8",id:3099,ip:"203.0.113.99",createUncertain:false}' \
    >"$STATE/do9/record.json"
}
write_droplets
jq -n --arg main "$DO_MAIN" --arg feat "$DO_FEAT" --arg free "$DO_FREE" \
  --arg cmain "$(iso $((NOW - 600)))" --arg cfeat "$(iso $((NOW - 7200)))" --arg cfree "$(iso $((NOW - 3600)))" \
  '{droplets: [
    {id:3001,name:$main,status:"active",created_at:$cmain,size_slug:"c-8",tags:["devbox:rented"]},
    {id:3004,name:$feat,status:"active",created_at:$cfeat,size_slug:"c-16",tags:["devbox:rented"]},
    {id:3002,name:$free,status:"new",created_at:$cfree,size_slug:"c-8",tags:["devbox:rented"]},
    {id:3003,name:"build-box",status:"active",created_at:$cfree,size_slug:"c-8",tags:["devbox:rented"]}]}' \
  >"$API/droplets.json"
cp "$TMP/replies/203.0.113.1.status" "$TMP/replies/203.0.113.5.status"
ENV_DO="$(printf 'DIGITALOCEAN_TOKEN=%s\nDEVBOX_TARGETS=do1\nDEVBOX_TARGET_DO1=203.0.113.5\nDEVBOX_TARGET_DO1_HOSTKEY=%s\nDEVBOX_TARGET_DO1_PASSWORD=%s\n' \
  "$DO_VALUE" "$GATE_STUB_PIN" "$DO_PW")"
printf '%s\n' "$ENV_DO" >"$CO/.devbox.env"
expected_do="$(cat <<EOF
do1           ok        hints ........ 0/20     cpu #....... 0.3/8    mem #....... 2.0G/32G   jobs 0/3    queued 0

no gate runs or waits

digitalocean  do1           droplet 3001  c-8  price not recorded  up 10m00s
              do2           droplet 3004  c-16  \$0.50/h  up 2h00m  about \$1.00 so far
              do9           record says droplet 3099, DigitalOcean has no such droplet: devbox rent status removes its lines and its record
              not recorded  droplet 3002  $DO_FREE  c-8  new  price not recorded  up 1h00m
              3 droplets  \$0.50/h  about \$1.00 so far for 1  price not recorded for 2
EOF
)"
before_do="$(record_sums)"
: >"$API/calls"; : >"$API/argv"
run_status
assert_eq "0" "$rc" "a DigitalOcean token and records: exit 0"
assert_eq "$expected_do" "$out" "the droplet's target line, then the droplet rows and their sum in USD"
assert_eq "" "$err" "and nothing on stderr"
assert_fail "a tagged droplet with no rental name never shows" contains "3003" "$out"
assert_eq "1" "$(grep -c '^GET https://api.digitalocean.com/v2/droplets?' "$API/calls")" "one GET /droplets, filtered to the devbox tag"
assert_ok "the gate verb went to the droplet, a target of the file" grep -q 'devbox-gate@203.0.113.5 status ' "$SSH_LOG"
assert_fail "the DigitalOcean token never reaches an argv" grep -q "$DO_VALUE" "$API/argv"
assert_ok "it reaches only the header stream" grep -q "Bearer $DO_VALUE" "$API/headers"
assert_fail "no DELETE is sent" grep -q '^DELETE ' "$API/calls"
assert_eq "$before_do" "$(record_sums)" "and no droplet record changed"

# All three providers in one view, in the order runpod, hetzner, digitalocean.
write_records
write_accounts
printf '%s\nDEVBOX_TARGETS=hz1,do1\nDEVBOX_TARGET_HZ1=203.0.113.1\nDEVBOX_TARGET_HZ1_HOSTKEY=%s\nDEVBOX_TARGET_HZ1_PASSWORD=%s\n%s\n' \
  "$ENV_KEYS" "$GATE_STUB_PIN" "$HZ_PW" "$(printf '%s\n' "$ENV_DO" | grep -v '^DEVBOX_TARGETS=')" >"$CO/.devbox.env"
run_status
assert_eq "0" "$rc" "three providers: exit 0"
assert_ok "the DigitalOcean block comes after the Hetzner one" \
  test "$(printf '%s\n' "$out" | grep -nE '^(runpod|hetzner|digitalocean) +(runpod-|hz|do|not recorded)' | cut -d: -f2 | awk '{print $1}' | uniq | tr '\n' ' ')" = "runpod hetzner digitalocean "
assert_ok "and the droplet rows are listed" contains "              do2           droplet 3004  c-16  \$0.50/h  up 2h00m  about \$1.00 so far" "$out"
assert_ok "both rented VMs are targets" \
  test "$(printf '%s\n' "$out" | grep -cE '^(hz1|do1) +ok ')" = 2

touch "$API/digitalocean-refuse"
run_status
assert_eq "1" "$rc" "the DigitalOcean API refuses the token: exit 1"
assert_ok "and the block names the call and the error id" \
  contains "the DigitalOcean API call failed: GET /droplets: HTTP 401 (unauthorized)" "$out"
rm -f "$API/digitalocean-refuse"

remove_records
write_droplets
printf 'DEVBOX_GATE_PASSWORD=fixture-gate-password\n' >"$CO/.devbox.env"
: >"$API/calls"
run_status
assert_eq "$(printf 'digitalocean  no key in .devbox.env, not checked')" "$out" "droplet records with no token say so"
assert_eq "" "$(cat "$API/calls")" "and no API is called"
remove_records
printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
