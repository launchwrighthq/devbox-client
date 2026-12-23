#!/bin/bash
# The RunPod pod on the laptop: the rented-target core
# (client/libexec/devbox-rented) over the RunPod adapter
# (client/libexec/devbox-provider-runpod), and the run on the pod
# (client/libexec/devbox-runpod), against a RunPod API and a pod that do not
# exist. The last part drives the real devbox-verify: a fake curl plays the v2
# API from a state directory and a fake ssh plays the pod's sshd, so a run
# creates a pod from the release image, reuses it and deletes it.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
command -v jq >/dev/null || { echo 'install jq to test the RunPod provider' >&2; exit 1; }
REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
# The core and the adapter define functions and run nothing when sourced.
# devbox-runpod runs a rental on its last line, so the cases source the rest.
# shellcheck source=client/libexec/devbox-rented
source "$REPO/client/libexec/devbox-rented"
# shellcheck source=client/libexec/devbox-provider-runpod
source "$REPO/client/libexec/devbox-provider-runpod"
sed '$d' "$REPO/client/libexec/devbox-runpod" > "$TMP/provider.sh"
# shellcheck source=/dev/null
source "$TMP/provider.sh"
assert_eq pod "$(runpod_mode)" 'the RunPod adapter declares pod mode'
devbox_machine_label() { printf 'dev-laptop'; }
devbox_machine_id() {
  # The extracted provider calls this stub before the later failure stub replaces it.
  # shellcheck disable=SC2317
  printf '%s' "$MACHINE_ID"
}
MACHINE_ID=11111111111111111111111111111111
FIRST_NAME=$(runpod_name)
SECOND_NAME=$(runpod_name)
assert_ok 'rental name includes the shortened laptop label' test "${FIRST_NAME:0:20}" = devbox-cpu-dev-lapt-
assert_ok 'new rental names pass the cleanup ownership format' runpod_owner_name "$FIRST_NAME"
assert_ok 'repeat rentals preserve the laptop identifier' test "${FIRST_NAME%-*}" = "${SECOND_NAME%-*}"
assert_fail 'repeat rentals on one laptop have distinct names' test "$FIRST_NAME" = "$SECOND_NAME"
MACHINE_ID=22222222222222222222222222222222
OTHER_NAME=$(runpod_name)
assert_fail 'same hostname on another machine has a distinct identifier' test "${FIRST_NAME%-*}" = "${OTHER_NAME%-*}"
devbox_machine_id() { return 1; }
assert_fail 'missing machine identity refuses a new rental name' runpod_name
assert_fail 'cleanup rejects malformed laptop identifiers' runpod_owner_name devbox-cpu-dev-lapt-invalid-0123456789abcdef0123456789abcdef
# The core's names for this rental, as rented_select and runpod_settings set
# them. Sourcing the core sets them empty, so a case that sources it again
# names them again.
use_test_rental() {
  # shellcheck disable=SC2034  # read by the core's rented_down and the adapter
  RENTED_P=runpod RENTED_WHO="devbox runpod" RENTED_WHAT="RunPod pod" RENTED_POLL=0 RENTED_DELETED_ALIAS=terminated RENTED_DIR="$TMP/state" RENTED_RECORD="$TMP/state/pod.json" RP_STATE="$TMP/state" RENTED_STATE="$TMP/state"
}
use_test_rental
mkdir -p "$RP_STATE"
eval "$(declare -f runpod_api | sed '1s/runpod_api/runpod_http/')"
mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<'CURL'
#!/bin/bash
printf '%s\n' "$@" > "$RP_HTTP_ARGS"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --output) destination=$2; shift 2 ;;
    --header) cat "${2#@}" > "$RP_HTTP_HEADERS"; shift 2 ;;
    *) shift ;;
  esac
done
echo 'private provider detail' > "$destination"
printf 403
CURL
chmod +x "$TMP/bin/curl"
# The extracted HTTP function reads the developer config's canonical key.
# shellcheck disable=SC2034
RUNPOD_KEY=fixture-only-key
export RP_HTTP_ARGS="$TMP/http-args" RP_HTTP_HEADERS="$TMP/http-headers"
rc=0
err=$(PATH="$TMP/bin:$PATH" runpod_http POST /pods 2>&1) || rc=$?
assert_eq 1 "$rc" 'provider HTTP errors fail the request'
assert_eq 'devbox runpod: POST /pods: HTTP 403' "$err" 'API errors omit response bodies and credentials'
assert_fail 'the API key never enters curl arguments' grep -q fixture-only-key "$RP_HTTP_ARGS"
assert_ok 'the API key reaches only the header stream' grep -q 'Bearer fixture-only-key' "$RP_HTTP_HEADERS"
# A create that v2 cannot place answers 400 or 403, and the flavor loop tries
# the next flavor on 3. Hetzner's flag value keeps 400 a failure with its line.
cat > "$TMP/bin/curl" <<'CURL'
#!/bin/bash
while [ "$#" -gt 0 ]; do
  case "$1" in --output) destination=$2; shift 2 ;; *) shift ;; esac
done
printf '{"title":"Bad Request","status":%s,"detail":"x"}' "$RP_HTTP_CODE" > "$destination"
printf '%s' "$RP_HTTP_CODE"
CURL
for case in runpod:400:3 runpod:403:3 runpod:500:1 hetzner:400:1 :400:1; do
  IFS=: read -r flag code want <<<"$case"
  rc=0
  RP_HTTP_CODE=$code RENTED_HTTP_UNAVAILABLE=$flag PATH="$TMP/bin:$PATH" runpod_http POST /pods >/dev/null 2>&1 || rc=$?
  assert_eq "$want" "$rc" "HTTP $code with the unavailable flag '${flag}' returns $want"
done
# The v2 list comes in pages: every page is read, and the pods are one array.
# shellcheck disable=SC2317  # runpod_list_pods calls this stub
rented_http() {
  printf '%s\n' "$3" >> "$TMP/list-urls"
  case "$3" in
    *cursor=c2) jq -n '{pods:[{id:"p3",name:"c"}],pagination:{hasNextPage:false,nextCursor:null}}' ;;
    *) jq -n --arg next "$LIST_NEXT" '{pods:[{id:"p1",name:"a"},{id:"p2",name:"b"}],pagination:{hasNextPage:true,nextCursor:$next}}' ;;
  esac
}
rm -f "$TMP/list-urls"
LIST_NEXT=c2
assert_eq '["p1","p2","p3"]' "$(RENTED_HTTP_WHO=t runpod_list_pods k | jq -c 'map(.id)')" 'the list joins every page'
assert_eq "$RENTED_RUNPOD_API/pods?limit=1000
$RENTED_RUNPOD_API/pods?limit=1000&cursor=c2" "$(cat "$TMP/list-urls")" 'and asks for the next page by its cursor'
LIST_NEXT='c2&x=1'
RENTED_HTTP_WHO=t assert_fail 'a cursor that is not URL-safe is refused' runpod_list_pods k
# shellcheck disable=SC2317  # runpod_list_pods calls this stub
rented_http() { echo null; }
RENTED_HTTP_WHO=t assert_fail 'a 404 for the list is not an empty account' runpod_list_pods k
unset -f rented_http
# shellcheck source=client/libexec/devbox-rented
source "$REPO/client/libexec/devbox-rented"
use_test_rental
OWNER=devbox-cpu-0123456789abcdef0123456789abcdef
SCENARIO=normal
# The v2 list: every pod of the account, the deleted ones with status
# TERMINATED, the name matched by the caller.
runpod_list_pods() {
  printf 'GET /pods\n' >> "$TMP/calls"
  case "$SCENARIO" in
    ambiguous) jq -n --arg name "$OWNER" '[{id:"ours",name:$name,status:"RUNNING"},{id:"other",name:$name,status:"RUNNING"}]' ;;
    uncertain) jq -n '[{id:"stranger",name:"my-notebook-pod",status:"RUNNING"}]' ;;
    *) jq -n --arg name "$OWNER" '[{id:"old",name:$name,status:"TERMINATED"},{id:"ours",name:$name,status:"RUNNING",cpu:{id:"cpu3g",vcpuCount:16}}]' ;;
  esac
}
runpod_api() {
  printf '%s %s\n' "$1" "$2" >> "$TMP/calls"
  if [ "$1" = DELETE ]; then touch "$TMP/deleted"; echo null; return; fi
  if [ -f "$TMP/deleted" ] && [ "$SCENARIO" != unconfirmed ]; then
    # v2 may answer for a deleted pod with its status, or with 404.
    if [ "$SCENARIO" = terminated ]; then jq -n --arg name "$OWNER" '{id:"ours",name:$name,status:"TERMINATED",cpu:{id:"cpu3g",vcpuCount:16}}'; else echo null; fi
    return
  fi
  case "$SCENARIO" in
    wrong) jq -n '{id:"ours",name:"someone-else",status:"RUNNING",cpu:{id:"cpu3g",vcpuCount:16}}' ;;
    gpu) jq -n --arg name "$OWNER" '{id:"ours",name:$name,status:"RUNNING",gpu:{id:"NVIDIA A40",count:1}}' ;;
    *) jq -n --arg name "$OWNER" '{id:"ours",name:$name,status:"RUNNING",cpu:{id:"cpu3g",vcpuCount:16}}' ;;
  esac
}
reset_rental() {
  rm -f "$TMP/calls" "$TMP/deleted"
  jq -n --arg name "$OWNER" '{name:$name,id:"ours",createdAt:4102444800}' > "$RP_STATE/pod.json"
  touch "$RP_STATE/key" "$RP_STATE/key.pub"
}
reset_rental
assert_ok 'deletes an owned CPU and confirms absence' rented_down
assert_eq true "$(jq -r .terminated "$RP_STATE/pod.json")" 'records confirmed deletion'
assert_eq true "$(jq -r .deleted "$RP_STATE/pod.json")" 'in the field the core reads and the one devbox status reads'
assert_fail 'removes the private SSH key after confirmed deletion' test -e "$RP_STATE/key"
assert_eq 'GET /pods/ours
DELETE /pods/ours
GET /pods/ours' "$(cat "$TMP/calls")" 'delete is surrounded by ownership and absence reads'
OWNER="$FIRST_NAME"
reset_rental
assert_ok 'deletes a rental carrying the laptop identifier' rented_down
assert_eq true "$(jq -r .terminated "$RP_STATE/pod.json")" 'records confirmed deletion for laptop-named rentals'
SCENARIO=terminated
reset_rental
assert_ok 'a pod that v2 still lists as TERMINATED counts as deleted' rented_down
assert_eq true "$(jq -r .terminated "$RP_STATE/pod.json")" 'and the deletion is recorded'
SCENARIO=normal
for SCENARIO in wrong gpu unconfirmed; do
  reset_rental
  assert_fail "refuses $SCENARIO cleanup" rented_down
  assert_ok 'retains recovery material when cleanup is unconfirmed' test -f "$RP_STATE/key"
  assert_eq null "$(jq -r .terminated "$RP_STATE/pod.json")" 'does not claim termination'
done
for SCENARIO in normal ambiguous uncertain; do
  reset_rental
  rented_save_record 'del(.id) | .createUncertain=true'
  if [ "$SCENARIO" = normal ]; then
    assert_ok 'recovers a lost create response by exact owner name' rented_down
    assert_eq 'GET /pods
GET /pods/ours
DELETE /pods/ours
GET /pods/ours' "$(cat "$TMP/calls")" 'the recovery skips the TERMINATED pod of the same name'
  else
    assert_fail "refuses $SCENARIO recovery" rented_down
    assert_fail 'does not issue DELETE without one identified pod' grep -q DELETE "$TMP/calls"
  fi
done
printf 'broken JSON\n' > "$RP_STATE/pod.json"
assert_fail 'does not claim cleanup for an unreadable rental record' rented_down
# A record an older client wrote names a deleted pod `.terminated` alone.
jq -n --arg name "$OWNER" '{name:$name,id:"ours",terminated:true}' > "$RP_STATE/pod.json"
rm -f "$TMP/calls"
assert_ok 'a pod an older client deleted needs no second delete' rented_down
assert_fail 'and reaches no API call' test -e "$TMP/calls"
assert_fail 'and the core reads it as deleted' rented_live
# A pod record the core marks deleted carries both names, for devbox status.
reset_rental
assert_ok 'a record with neither field' rented_down
assert_eq 'true true' "$(jq -r '"\(.deleted) \(.terminated)"' "$RP_STATE/pod.json")" 'gets both from the core'
mkdir -p "$TMP/client/client/libexec" "$TMP/client/client/bin" "$TMP/client/lib" "$TMP/checkout/.devbox"
cp "$REPO/client/bin/devbox" "$TMP/client/client/bin/"
cp "$REPO/client/libexec/devbox-verify" "$REPO/client/libexec/devbox-run" "$REPO/client/libexec/devbox-config" \
  "$REPO/client/libexec/devbox-transport" "$REPO/client/libexec/devbox-targets" "$REPO/client/libexec/devbox-askpass" "$REPO/client/libexec/devbox-sync" \
  "$REPO/client/libexec/devbox-steps-file" "$REPO/client/libexec/devbox-plan" "$REPO/client/libexec/devbox-record" "$REPO/client/libexec/devbox-cancel" \
  "$REPO/client/libexec/devbox-services" "$REPO/client/libexec/devbox-map" "$REPO/client/libexec/devbox-digest" "$REPO/client/libexec/devbox-passes" "$REPO/client/libexec/devbox-rented" \
  "$REPO/client/libexec/devbox-env-write" \
  "$TMP/client/client/libexec/"
cp "$REPO/lib/devbox-lib.sh" "$TMP/client/lib/"
# The plan keys every step by the client version, and the step runner crosses
# in the hooks, so the tree needs both.
cp "$REPO/VERSION" "$TMP/client/"
cp -R "$REPO/client/share" "$TMP/client/client/"
cat > "$TMP/client/client/libexec/devbox-runpod" <<'BACKEND'
printf 'target=%s mode=%s\n' "${FORCE_TARGET:-pod}" "$RUN_MODE"
if [ "$RUN_MODE" = 1 ]; then eval "$RUN_SCRIPT"; else exit 17; fi
BACKEND
git -C "$TMP/checkout" init -q
cat > "$TMP/checkout/.devbox/config.env" <<'PROFILE'
DEVBOX_PROJECT=example
DEVBOX_WANT_TOKENS=4
DEVBOX_MIN_TOKENS=2
DEVBOX_SETUP=:
PROFILE
printf 'verify -- touch LOCAL_GATE_RAN\n' > "$TMP/checkout/.devbox/steps"
# A deployed target this file never reaches: --target runpod passes it by.
cat > "$TMP/checkout/.devbox.env" <<CONFIG
DEVBOX_TARGETS=fixture
DEVBOX_TARGET_FIXTURE=unused-fixture-host
DEVBOX_TARGET_FIXTURE_HOSTKEY=$GATE_STUB_PIN
DEVBOX_GATE_PASSWORD=fixture-gate-password
RUNPOD_KEY=fixture-from-config
CONFIG
rc=0
out=$(cd "$TMP/checkout" && bash "$TMP/client/client/bin/devbox" verify --target runpod 2>/dev/null) || rc=$?
assert_eq 17 "$rc" '--target runpod wins over the deployed targets'
assert_eq 'target=runpod mode=0' "$out" 'verify reaches the provider'
assert_fail 'verify never ran the local gate' test -e "$TMP/checkout/LOCAL_GATE_RAN"
# The dollar and semicolon are test data, expanded only by the test's expected printf.
# shellcheck disable=SC2016
out=$(cd "$TMP/checkout" && bash "$TMP/client/client/bin/devbox" run --target runpod -- printf '<%s>' 'two words' '$HOME; false' 2>/dev/null)
# The expected output keeps the command's literal dollar sign.
# shellcheck disable=SC2016
assert_eq 'target=runpod mode=1
<two words><$HOME; false>' "$out" 'run --target runpod preserves command arguments through the same dispatch'
rc=0
err=$(cd "$TMP/checkout" && bash "$TMP/client/client/bin/devbox" verify --runpod 2>&1) || rc=$?
assert_eq 2 "$rc" '--runpod is refused'
assert_ok 'and the refusal names --target runpod' test "${err#*devbox verify --target runpod}" != "$err"
rc=0
err=$(cd "$TMP/checkout" && bash "$TMP/client/client/bin/devbox" verify --target hetzner 2>&1) || rc=$?
assert_eq 2 "$rc" '--target hetzner is refused'
assert_fail '--target hetzner never ran the local gate' test -e "$TMP/checkout/LOCAL_GATE_RAN"
rc=0
err=$(cd "$TMP/checkout" && bash "$TMP/client/client/bin/devbox" verify --target nowhere 2>&1) || rc=$?
assert_eq 2 "$rc" 'a --target that .devbox.env does not list is refused'
assert_ok 'and the refusal names the listed targets' test "${err#*Its DEVBOX_TARGETS are: fixture}" != "$err"
# A gate never rents: a file that still asks for it with DEVBOX_RENT is
# refused, and the refusal names the command that rents.
printf 'DEVBOX_RENT=runpod\nRUNPOD_KEY=fixture-from-config\n' > "$TMP/checkout/.devbox.env"
rc=0
err=$(cd "$TMP/checkout" && bash "$TMP/client/client/bin/devbox" verify 2>&1) || rc=$?
assert_eq 2 "$rc" 'DEVBOX_RENT is refused'
assert_ok 'and the refusal names devbox rent up' test "${err#*devbox rent up <provider>}" != "$err"
assert_fail 'and no gate ran' test -e "$TMP/checkout/LOCAL_GATE_RAN"
printf 'DEVBOX_BACKEND=runpod\nRUNPOD_KEY=fixture\n' > "$TMP/checkout/.devbox.env"
rc=0
err=$(cd "$TMP/checkout" && bash "$TMP/client/client/bin/devbox" verify 2>&1) || rc=$?
assert_eq 2 "$rc" 'an older DEVBOX_BACKEND fails instead of running locally'
assert_ok 'and the refusal names devbox rent up runpod' test "${err#*devbox rent up runpod}" != "$err"
assert_fail 'an older config never ran the local gate' test -e "$TMP/checkout/LOCAL_GATE_RAN"
: > "$TMP/checkout/.devbox.env"
rc=0
err=$(cd "$TMP/checkout" && RUNPOD_KEY=exported-but-not-configured bash "$TMP/client/client/bin/devbox" verify --target runpod 2>&1) || rc=$?
assert_eq 2 "$rc" 'an exported key cannot replace RUNPOD_KEY in the developer config'
assert_ok 'missing-key error names the config key' test "${err#*RUNPOD_KEY is missing}" != "$err"
assert_fail 'the exported secret is absent from the error' test "${err#*exported-but-not-configured}" != "$err"
rm "$TMP/checkout/.devbox.env"
rc=0
err=$(cd "$TMP/checkout" && bash "$TMP/client/client/bin/devbox" verify --target runpod 2>&1) || rc=$?
assert_eq 2 "$rc" 'RunPod selection with no developer config fails before any gate'
assert_fail 'missing config never ran the local gate' test -e "$TMP/checkout/LOCAL_GATE_RAN"

# Use the real provider for config failures; the fake curl records any accidental API call.
cp "$REPO/client/libexec/devbox-runpod" "$REPO/client/libexec/devbox-rented" "$REPO/client/libexec/devbox-provider-runpod" \
  "$REPO/client/libexec/devbox-rent" "$REPO/client/libexec/devbox-env-write" "$TMP/client/client/libexec/"
mkdir -p "$TMP/client/server/bin"
cp "$REPO/server/bin/devbox-runpod-runtime" "$REPO/server/bin/devbox-rented-idle" "$TMP/client/server/bin/"
for bad in DEVBOX_RUNPOD_IDLE_SECONDS=0 DEVBOX_RUNPOD_CPUS=3 DEVBOX_RUNPOD_SECONDS=7200; do
  printf 'RUNPOD_KEY=fixture\n%s\n' "$bad" > "$TMP/checkout/.devbox.env"
  rm -f "$RP_HTTP_ARGS"
  rc=0
  (cd "$TMP/checkout" && PATH="$TMP/bin:$PATH" bash "$TMP/client/client/bin/devbox" runpod up) >/dev/null 2>&1 || rc=$?
  assert_eq 2 "$rc" "invalid $bad fails before allocation"
  assert_fail 'invalid configuration reaches no API call' test -e "$RP_HTTP_ARGS"
done

# Release 4.0 refuses DEVBOX_NEEDS_POSTGRES on the rented path too, before a
# pod is rented: a pod has no pool, and the key no longer declares a database.
printf 'RUNPOD_KEY=fixture\n' > "$TMP/checkout/.devbox.env"
cp "$TMP/checkout/.devbox/config.env" "$TMP/config.keep"
printf 'DEVBOX_NEEDS_POSTGRES=1\n' >> "$TMP/checkout/.devbox/config.env"
rm -f "$RP_HTTP_ARGS"
rc=0
err=$(cd "$TMP/checkout" && PATH="$TMP/bin:$PATH" bash "$TMP/client/client/bin/devbox" runpod up 2>&1) || rc=$?
assert_eq 2 "$rc" 'DEVBOX_NEEDS_POSTGRES=1 is refused before allocation'
assert_ok 'and names its replacement' test "${err#*Write DEVBOX_SERVICES=postgres}" != "$err"
assert_fail 'and reaches no API call' test -e "$RP_HTTP_ARGS"
cp "$TMP/config.keep" "$TMP/checkout/.devbox/config.env"

# The run script exports the pod's URL the way the SSH backend's --env-file does.
src=$(cat "$REPO/client/libexec/devbox-runpod")
# Both are source text to find, not expansions.
# shellcheck disable=SC2016
assert_ok 'provision runs the pod Postgres script when the project needs one' \
  test "${src#*DEVBOX_DSN_FILE=\$dsn_file bash /opt/devbox/client/libexec/devbox-runpod-postgres}" != "$src"
# shellcheck disable=SC2016
assert_ok 'and the gate reads the URL into DEVBOX_DB_URL_VAR before exporting it' \
  test "${src#*printf \'%s=\"\$(cat %s)\"\\nexport %s\\n\'}" != "$src"

# DEVBOX_REQUIRES on the pod. A pod never got the list, so an image without a required tool
# ran the gate, where a deployed target exits 6. runpod_execute runs here with every remote
# step stubbed: ssh logs each pod command, and runs the requirement check on this machine
# with the real devbox-requires-local, after one level of the pod shell's quoting.
mkdir -p "$TMP/podbin" "$TMP/podclient" "$TMP/podstate"
printf 'devbox_sync() { :; }\n' > "$TMP/podclient/devbox-sync"
printf '#!/bin/sh\nexit 0\n' > "$TMP/podbin/rsync"
cat > "$TMP/podbin/ssh" <<'SSH'
#!/bin/bash
cmd="${4#bash /opt/devbox/runpod-runtime activity }"
eval "set -- $cmd"
inner="$3"
printf '%s\n' "$inner" >> "$POD_LOG"
case "$inner" in
  *devbox-requires-local*)
    [ "${POD_SSH_FAILS:-0}" != 1 ] || exit 255
    inner="${inner#runuser -u dev -- }"
    exec bash -c "${inner//\/opt\/devbox\/client\/libexec/$POD_LIBEXEC}" ;;
  *) [ -t 0 ] || cat >/dev/null
     if [ -n "${POD_GATE_SLEEP-}" ] && [ "$inner" = 'runuser -u dev -- bash -se' ]; then
       printf '%s\n' "$$" > "$POD_LOG.gate-pid"
       exec sleep "$POD_GATE_SLEEP"
     fi ;;
esac
SSH
chmod +x "$TMP/podbin/rsync" "$TMP/podbin/ssh"
jq -n '{cpus:4}' > "$TMP/podstate/pod.json"
cat > "$TMP/execute.sh" <<'DRIVER'
set -euo pipefail
source "$REPO/client/libexec/devbox-rented"
source "$TMP/provider.sh"
source "$REPO/client/libexec/devbox-config"
devbox_runfile_phase() { :; }
git() { :; }
RP_STATE="$TMP/podstate" RENTED_RECORD="$TMP/podstate/pod.json" RP_CLIENT="$TMP/podclient" ROOT="$TMP/podroot"
DEVBOX_LIB="$REPO/lib/devbox-lib.sh" DEVBOX_CONFIG="$TMP/checkout/.devbox/config.env"
DEVBOX_PROJECT=example DEVBOX_WANT_TOKENS=2 DEVBOX_MIN_TOKENS=1
DEVBOX_SETUP=: RUN_MODE=0 STRICT=0 OWN_EXIT=0
read -r -a REQUIRES <<<"$POD_REQUIRES"
trap 'printf "%s\n" "$OWN_EXIT" > "$TMP/own-exit"' EXIT
runpod_execute
DRIVER
# The driver reads TMP and REPO from its environment.
export TMP REPO
pod_run() {
  rm -f "$TMP/pod.log" "$TMP/own-exit"
  POD_REQUIRES="$1" POD_SSH_FAILS="${2:-0}" POD_LOG="$TMP/pod.log" POD_LIBEXEC="$REPO/client/libexec" \
    PATH="$TMP/podbin:$PATH" bash "$TMP/execute.sh" >"$TMP/pod.out" 2>"$TMP/pod.err"
}
gate_line() { grep -n -m1 -x 'runuser -u dev -- bash -se' "$TMP/pod.log" | cut -d: -f1; }
check_line() { grep -n -m1 devbox-requires-local "$TMP/pod.log" | cut -d: -f1; }

pod_run 'bash devbox-fixture-absent-tool'
assert_eq 6 "$?" 'a token the pod lacks refuses the gate with exit 6, as on a deployed target'
assert_eq 1 "$(cat "$TMP/own-exit")" 'and marks the 6 as devbox own, so strict mode maps it to 70'
assert_fail 'and the gate never ran' grep -q -x 'runuser -u dev -- bash -se' "$TMP/pod.log"
assert_ok 'the check ran as dev with every token' \
  grep -q -x 'runuser -u dev -- bash /opt/devbox/client/libexec/devbox-requires-local bash devbox-fixture-absent-tool' "$TMP/pod.log"
assert_ok 'the refusal names the unmet token' grep -q 'FAIL devbox-fixture-absent-tool' "$TMP/pod.err"
assert_ok 'and the project whose gate it refused' grep -q "refusing to run example's gate on runpod" "$TMP/pod.err"

pod_run 'bash /bin'
assert_eq 0 "$?" 'tokens the pod carries pass, and the gate runs'
assert_ok 'the check ran' test -n "$(check_line)"
assert_ok 'after the provision and before the gate' test "$(check_line)" -lt "$(gate_line)"

pod_run 'devbox-fixture-absent-tool' 1
assert_eq 255 "$?" 'an ssh that fails during the check keeps its own status'
assert_eq 0 "$(cat "$TMP/own-exit")" 'and is not marked as a refusal'

pod_run ''
assert_eq 0 "$?" 'a project with no DEVBOX_REQUIRES runs its gate'
assert_fail 'and pays no check' grep -q devbox-requires-local "$TMP/pod.log"
assert_ok 'an explicit want caps the 4-CPU pod at 2 tokens' grep -q 'gate (2 tokens)' "$TMP/pod.out"

# No DEVBOX_WANT_TOKENS: devbox-verify sets WANT_AUTO=1 and the want to the
# floor, and the pod, this checkout's alone, gives every CPU but one.
cp "$TMP/execute.sh" "$TMP/execute.sh.explicit"
sed -i 's/^DEVBOX_PROJECT=example DEVBOX_WANT_TOKENS=2 DEVBOX_MIN_TOKENS=1$/& WANT_AUTO=1/' "$TMP/execute.sh"
pod_run ''
assert_eq 0 "$?" 'a project with no DEVBOX_WANT_TOKENS runs its gate on the pod'
assert_ok 'and gets every CPU but one, 3 of 4' grep -q 'gate (3 tokens)' "$TMP/pod.out"
mv "$TMP/execute.sh.explicit" "$TMP/execute.sh"

# A cancel of a verify gate on a pod. The gate ran as a foreground pipeline, and
# bash runs a trap only after a foreground command ends, so a newer gate's TERM
# waited for the whole pod gate, and the gate's real result was then reported as
# cancelled. The stop helper is devbox-verify's own.
cat > "$TMP/execute-steps.sh" <<'DRIVER'
eval "$(sed -n '/^steps_stop_job() {/,/^}/p' "$REPO/client/libexec/devbox-verify")"
STEPS_JOB_PID="" STEPS_ACTIVE=1
steps_display() { tee "$1"; }
steps_gate_finish() { STEPS_GATE_CODE="$2"; }
steps_on_term() { steps_stop_job; exit 143; }
steps_on_int() { steps_stop_job; exit 130; }
trap steps_on_term TERM
DRIVER
sed '/^runpod_execute$/d' "$TMP/execute.sh" > "$TMP/execute-term.sh"
# shellcheck disable=SC2016  # the driver expands $TMP when it runs, not here
printf 'source "$TMP/execute-steps.sh"\nrunpod_execute\n' >> "$TMP/execute-term.sh"
rm -f "$TMP/pod.log" "$TMP/pod.log.gate-pid"
POD_REQUIRES='' POD_GATE_SLEEP=60 POD_LOG="$TMP/pod.log" POD_LIBEXEC="$REPO/client/libexec" \
  PATH="$TMP/podbin:$PATH" bash "$TMP/execute-term.sh" >"$TMP/pod.out" 2>"$TMP/pod.err" &
term_pid=$!
n=0
while ! [ -s "$TMP/pod.log.gate-pid" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
assert_ok 'the pod gate of a verify run started' test -s "$TMP/pod.log.gate-pid"
gate_pid="$(cat "$TMP/pod.log.gate-pid" 2>/dev/null)"
term_at=$SECONDS
kill -TERM "$term_pid"
wait "$term_pid"
assert_eq 143 "$?" 'a TERM ends a verify gate on a pod with 143 from the trap'
assert_ok 'within 5 s, while the 60 s pod gate still had most of its time' test $((SECONDS - term_at)) -le 5
assert_fail 'and the ssh session of the gate is stopped' kill -0 "$gate_pid"

# DEVBOX_STRICT_TREE=1 on a pod. runpod_execute returns the code that
# devbox-verify's own steps_gate_finish and steps_record_finish set, with the
# real record library. POD_TREE_CHANGED=1 stands for a changed file list.
cat > "$TMP/execute-tree.sh" <<'DRIVER'
# The last line read is a test that is false without the key, and the driver runs under set -e.
eval "$(sed -n '/^STRICT_TREE=0$/,/^\[ "\${DEVBOX_STRICT_TREE:-}" = 1 \]/p' "$REPO/client/libexec/devbox-verify")" || true
eval "$(sed -n '/^steps_record_finish() {/,/^}/p;/^steps_gate_finish() {/,/^}/p' "$REPO/client/libexec/devbox-verify")"
source "$REPO/client/libexec/devbox-record"
devbox_record_dir() { printf '%s\n' "$TMP/podrecords"; }
devbox_record_write() { :; }
devbox_record_branch() { printf 'main'; }
STEPS_JOB_PID="" STEPS_ACTIVE=1 STEPS_NO_MANIFEST=0 STEPS_GATE_CODE=0 RUN_ID=pod-run
STEPS_DIR="$TMP/podsteps" _here="$REPO/client/libexec"
mkdir -p "$STEPS_DIR"
printf 'step\tunit\trun\tkey\n' > "$STEPS_DIR/plan"
PLAN_STEPS=(unit) STEPS_ASKED=() FILES_ASKED=()
declare -A PLAN_ACTION=([unit]=run) PLAN_MODE=([unit]=full) STEPS_RESULT=([unit]='pass 1 0')
steps_traces() { return 1; }
steps_display() { tee "$1"; }
steps_results() { :; }
steps_gate_code() { STEPS_GATE_CODE="$2"; }
STEPS_UNSETTLED=0 STEPS_EDITED=0
steps_tree_unchanged() { STEPS_EDITED="$POD_TREE_CHANGED"; [ "$POD_TREE_CHANGED" != 1 ]; }
devbox_plan_reasons() { :; }
devbox_plan_store() { :; }
devbox_plan_store_locks() { :; }
steps_file_lines() { :; }
steps_on_int() { exit 130; }
DRIVER
sed '/^runpod_execute$/d' "$TMP/execute.sh" > "$TMP/execute-strict-tree.sh"
# shellcheck disable=SC2016  # the driver expands $TMP when it runs, not here
printf 'source "$TMP/execute-tree.sh"\nrunpod_execute\n' >> "$TMP/execute-strict-tree.sh"
pod_tree_run() {
  rm -f "$TMP/pod.log"
  DEVBOX_STRICT_TREE="$1" POD_TREE_CHANGED="$2" POD_REQUIRES='' POD_LOG="$TMP/pod.log" POD_LIBEXEC="$REPO/client/libexec" \
    PATH="$TMP/podbin:$PATH" bash "$TMP/execute-strict-tree.sh" >"$TMP/pod.out" 2>"$TMP/pod.err"
}
pod_tree_run 1 1
assert_eq 13 "$?" 'DEVBOX_STRICT_TREE=1: a pod gate whose files changed exits 13'
assert_eq 'devbox: incomplete (run pod-run passed on the files it synced, and 1 of them changed while it ran)' "$(tail -n 1 "$TMP/pod.out")" \
  'and the last line is the incomplete verdict'
assert_ok 'and one stderr line names the key and the code' \
  grep -q -x 'devbox verify: DEVBOX_STRICT_TREE=1, so this gate exits 13: every step passed, and the files are not the ones the gate ran on' "$TMP/pod.err"
pod_tree_run 0 1
assert_eq 0 "$?" 'DEVBOX_STRICT_TREE=0: the same pod gate exits 0'
assert_eq 'devbox: incomplete (run pod-run passed on the files it synced, and 1 of them changed while it ran)' "$(tail -n 1 "$TMP/pod.out")" \
  'with the same last line'
pod_tree_run 1 0
assert_eq 0 "$?" 'DEVBOX_STRICT_TREE=1: a pod gate whose files did not change exits 0'

# ── a whole rental through devbox-verify ────────────────────────────────────
#
# A rental needs DEVBOX_COMMIT and release.image beside the client's VERSION,
# which tools/export-client.sh writes and a devbox checkout does not hold. So
# these cases run a client tree copied as the export lays it out, with fixture
# values in both. The pod's ssh endpoint is in 198.51.100.0/24, the range RFC
# 5737 reserves for documentation.
TREE="$TMP/client-tree"
mkdir -p "$TREE/server/bin"
cp -R "$REPO/client" "$REPO/lib" "$REPO/VERSION" "$TREE/"
cp "$REPO/server/bin/devbox-runpod-runtime" "$REPO/server/bin/devbox-rented-idle" "$TREE/server/bin/"
read -r VER <"$REPO/VERSION"
SHA=0123456789abcdef0123456789abcdef01234567
IMAGE="ghcr.io/launchwrighthq/devbox-workspace@sha256:$(printf 'a%.0s' {1..64})"
IMAGE_KEY="$(printf 'b%.0s' {1..64})"
printf '%s\n' "$SHA" >"$TREE/DEVBOX_COMMIT"
# $1 the size on disk in GB, the optional third field; none leaves it out.
set_image() { printf '%s %s%s\n' "$IMAGE" "$IMAGE_KEY" "${1:+ $1}" >"$TREE/release.image"; }
set_image 7
KEY=fixtureRunpodKey0123456789 # gitleaks:allow
API="$TMP/api"
ARGV_LOG="$TMP/flow-argv.log"
export API ARGV_LOG
mkdir -p "$TMP/flowbin" "$TMP/fakehome" "$TMP/run"

cat >"$TMP/flowbin/curl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$ARGV_LOG"
method=GET; out=/dev/stdout; body=""; url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --request) method="$2"; shift 2 ;;
    --output) out="$2"; shift 2 ;;
    --header) cat "${2#@}" >>"$API/headers"; shift 2 ;;
    --data-binary) body="$(cat "${2#@}")"; shift 2 ;;
    --write-out|--connect-timeout|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
path="${url#https://api.runpod.io/v2}"
printf '%s %s\n' "$method" "${path%%\?*}" >>"$API/calls"
answer() { printf '%s' "$1" >"$out"; }
# $API/exited-<id> plays a pod whose container stopped.
pod() {  # $1 the id
  local status=RUNNING
  [ ! -e "$API/exited-$1" ] || status=EXITED
  jq -nc --arg id "$1" --arg name "$(cat "$API/name-$1")" --arg flavor "$(cat "$API/flavor-$1")" --arg status "$status" \
    '{id: $id, name: $name, status: $status, cost: 0.5, cpu: {id: $flavor, vcpuCount: 16},
      ssh: {direct: {host: "198.51.100.7", port: 22007}}}'
}
code=200
case "$method $path" in
  "GET /pods?"*)
    all='[]'
    for f in "$API"/name-*; do
      [ -e "$f" ] && [ ! -e "$API/deleted-${f##*-}" ] && all="$(jq -c --argjson p "$(pod "${f##*-}")" '. + [$p]' <<<"$all")"
    done
    answer "$(jq -nc --argjson pods "$all" '{pods: $pods, pagination: {hasNextPage: false}}')" ;;
  "POST /pods")
    # A flavor named in $API/unavailable answers as v2 does when it cannot place it.
    flavor="$(jq -r .cpu.id <<<"$body")"
    printf '%s\n' "$flavor" >>"$API/tried"
    if grep -qx "$flavor" "$API/unavailable" 2>/dev/null; then
      answer '{"title":"Bad Request","status":400,"detail":"no capacity"}'; printf 400; exit 0
    fi
    id="pod$(( $(cat "$API/next" 2>/dev/null || echo 0) + 1 ))"; echo "${id#pod}" >"$API/next"
    printf '%s' "$body" >"$API/request-$id.json"
    jq -r .name <<<"$body" >"$API/name-$id"
    printf '%s' "$flavor" >"$API/flavor-$id"
    echo "$id" >"$API/current"
    # $API/boot-fails plays a pod whose start command failed: its runtime
    # deleted it, so every read after the create answer is not found.
    [ ! -e "$API/boot-fails" ] || touch "$API/deleted-$id"
    code=201; answer "$(pod "$id")" ;;
  "GET /pods/"*)
    id="${path#/pods/}"
    if [ -e "$API/deleted-$id" ] || [ ! -e "$API/name-$id" ]; then code=404; answer '{"status":404}'
    else answer "$(pod "$id")"; fi ;;
  "DELETE /pods/"*)
    id="${path#/pods/}"
    touch "$API/deleted-$id"
    code=204; answer '' ;;
  *) code=500; answer '{"title":"unexpected call"}' ;;
esac
printf '%s' "$code"
STUB
# The pod's sshd: every command succeeds, and the runtime's status answers as
# the pod the API created last. $API/deleting-<id> plays a runtime that is
# deleting its pod after its idle time, which answers 75; $API/bad-identity a
# runtime that answers as another pod.
cat >"$TMP/flowbin/ssh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$API/ssh"
case "$*" in
  *"runpod-runtime status"*)
    id="$(cat "$API/current")"
    [ ! -e "$API/deleting-$id" ] || exit 75
    shown="$id"
    [ ! -e "$API/bad-identity" ] || shown=another-pod
    jq -nc --arg id "$shown" --arg name "$(cat "$API/name-$id")" '{id: $id, name: $name, watchdog: true, idleSeconds: 7200, idleSince: 1}' ;;
esac
exit 0
STUB
printf '#!/bin/bash\nexit 0\n' >"$TMP/flowbin/rsync"
chmod +x "$TMP/flowbin/curl" "$TMP/flowbin/ssh" "$TMP/flowbin/rsync"

CO="$TMP/flow-checkout"
mkdir -p "$CO/.devbox"
git -C "$CO" init -q >/dev/null 2>&1
printf 'DEVBOX_PROJECT=runpod-fixture\nDEVBOX_WANT_TOKENS=4\nDEVBOX_MIN_TOKENS=2\nDEVBOX_SETUP=:\n' >"$CO/.devbox/config.env"
printf 'verify -- touch LOCAL_GATE_RAN\n' >"$CO/.devbox/steps"
CO="$(git -C "$CO" rev-parse --show-toplevel)"
# The pod's folder: runpod-<lane-1 slug> in the project's rental state folder.
FLOW_STATE="$CO/.devbox/rented/runpod-$(bash -c 'source "$1"; devbox_slug "$(devbox_machine_label)" "$(devbox_machine_id)" runpod-fixture "$2"' _ "$REPO/lib/devbox-lib.sh" "$CO")"
write_env() { printf '%s\n' "$@" >"$CO/.devbox.env"; }
reset_api() { rm -rf "$API" "$CO/.devbox/rented"; mkdir -p "$API"; : >"$ARGV_LOG"; }
devbox() {
  rc=0
  out="$(cd "$CO" && env PATH="$TMP/flowbin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
    DEVBOX_RUNPOD_POLL_SECONDS=0 bash "$TREE/client/bin/devbox" "$@" 2>&1)" || rc=$?
}
api_calls() { cat "$API/calls" 2>/dev/null; }
write_env "RUNPOD_KEY=$KEY"

# A gate with a broker is refused before any pod is rented.
reset_api
cp "$CO/.devbox/config.env" "$TMP/flow-config.keep"
printf 'DEVBOX_SERVICES=redis rabbitmq\n' >>"$CO/.devbox/config.env"
devbox verify --target runpod
assert_eq 6 "$rc" 'a pod gate whose DEVBOX_SERVICES names rabbitmq exits 6, the code of an unmet requirement'
assert_ok 'and the refusal says no broker exists on a pod' contains 'names rabbitmq, and no broker exists on a RunPod pod' "$out"
assert_eq '' "$(api_calls)" 'and no API call was made, so no pod was created'
assert_fail 'and the gate never ran here' test -e "$CO/LOCAL_GATE_RAN"
devbox runpod up
assert_eq 6 "$rc" 'devbox runpod up refuses the same project, whose gates the pod could not run'
cp "$TMP/flow-config.keep" "$CO/.devbox/config.env"

# A client with no release names no image for a pod.
reset_api
mv "$TREE/DEVBOX_COMMIT" "$TMP/DEVBOX_COMMIT.keep"
devbox runpod up
assert_eq 2 "$rc" 'a client with no DEVBOX_COMMIT refuses a pod with exit 2'
assert_ok 'and names the file and the repair' contains 'install a released client' "$out"
assert_eq '' "$(api_calls)" 'before any API call'
mv "$TMP/DEVBOX_COMMIT.keep" "$TREE/DEVBOX_COMMIT"
mv "$TREE/release.image" "$TMP/release.image.keep"
devbox runpod up
assert_eq 2 "$rc" 'a client with no release.image refuses a pod with exit 2'
assert_ok 'and names release.image' contains 'no release.image' "$out"
assert_eq '' "$(api_calls)" 'before any API call too'
mv "$TMP/release.image.keep" "$TREE/release.image"

# A pod from the release image.
reset_api
devbox runpod up
assert_eq 0 "$rc" 'devbox runpod up creates a pod'
assert_ok 'and names its id, shape and release' contains "==> RunPod pod1: 16 vCPU cpu5g, 27 GB disk, \$0.5/hour, workspace image of devbox v$VER" "$out"
REQ="$API/request-pod1.json"
assert_eq "$IMAGE" "$(jq -r .image "$REQ")" 'the pod starts from the release image by its digest'
assert_eq 27 "$(jq -r .disk "$REQ")" 'with a container disk of the image size on disk plus 20 GB'
assert_eq '' "$(jq -r '[paths | map(tostring) | join(".") | select(test("(?i)registry|auth|credential"))] | join(" ")' "$REQ")" \
  'and the create names no registry credential'
assert_fail 'the API key is in no request body' grep -q "$KEY" "$REQ"
assert_fail 'and in no curl argument' grep -q "$KEY" "$ARGV_LOG"
assert_eq '/bin/bash -c' "$(jq -r '.entrypoint[0:2] | join(" ")' "$REQ")" 'the create overrides the start command'
START="$(jq -r '.entrypoint[2]' "$REQ")"
assert_eq 'exec bash /opt/devbox/runpod-runtime boot' "$(tail -n 1 <<<"$START")" 'which ends in the runtime boot'
assert_ok 'and carries the runtime, which installs openssh-server' \
  contains "apt-get install -y --no-install-recommends openssh-server'" "$START"
assert_ok 'and the idle clock it sources' contains "cat > /opt/devbox/devbox-rented-idle <<'DEVBOX_RENTED_IDLE'" "$START"
assert_eq '[]' "$(jq -c .cmd "$REQ")" 'and the image CMD gives no argument'
assert_ok 'the root key reaches the pod in its environment' \
  test "$(jq -r .env.PUBLIC_KEY "$REQ")" = "$(cat "$FLOW_STATE/key.pub")"
assert_eq "v$VER $SHA $IMAGE" "$(jq -r .release "$FLOW_STATE/pod.json")" 'the record names the release the pod runs'
assert_eq 'pod1 false false pod 0.5 16' \
  "$(jq -r '"\(.id) \(.deleted) \(.terminated) \(.watchdog) \(.hourly) \(.cpus)"' "$FLOW_STATE/pod.json")" \
  'and the id, both deletion fields, the pod watcher, the price and the vCPUs'
assert_fail 'the request file with the start command is gone' test -e "$FLOW_STATE/request.json"
assert_ok 'the health check asked the pod runtime who it is' grep -q 'runpod-runtime status' "$API/ssh"

# The next run reuses the pod.
: >"$API/calls"
devbox runpod up
assert_eq 0 "$rc" 'a second devbox runpod up succeeds'
assert_ok 'and reuses the pod' contains '==> RunPod pod pod1: reused' "$out"
assert_fail 'with no create' grep -q '^POST' "$API/calls"

# A pod of another release, or one an older client made from a project image,
# is replaced, because its tools are not this release's.
jq '.release = "v0.0.1 0000000000000000000000000000000000000000 fixture/image:1"' "$FLOW_STATE/pod.json" >"$TMP/pod.json.new"
mv "$TMP/pod.json.new" "$FLOW_STATE/pod.json"
: >"$API/calls"
devbox runpod up
assert_eq 0 "$rc" 'a pod of another release is replaced'
assert_ok 'with one line that says why' contains "RunPod pod pod1 does not run the workspace image of devbox v$VER" "$out"
assert_ok 'the old pod is deleted' test -e "$API/deleted-pod1"
assert_eq pod2 "$(jq -r .id "$FLOW_STATE/pod.json")" 'and a new one recorded'

# devbox runpod down deletes the pod and confirms it.
: >"$API/calls"
devbox runpod down
assert_eq 0 "$rc" 'devbox runpod down deletes the pod'
assert_eq 'GET /pods/pod2
DELETE /pods/pod2
GET /pods/pod2' "$(api_calls)" 'between an ownership read and a not-found read'
assert_fail 'and removes the pod folder, its record and root key with it' test -e "$FLOW_STATE"

# A flavor RunPod cannot place passes to the next.
reset_api
printf 'cpu5g\n' >"$API/unavailable"
devbox runpod up
assert_eq 0 "$rc" 'a flavor RunPod cannot place does not stop the rental'
assert_eq 'cpu5g
cpu3g' "$(cat "$API/tried")" 'the next flavor is created'
assert_eq cpu3g "$(jq -r .flavor "$FLOW_STATE/pod.json")" 'and recorded'
assert_ok 'by the create loop of the core, which names the next flavor' \
  contains '==> RunPod pod type cpu5g has no capacity in the RunPod secure cloud (HTTP 400 or 403); trying cpu3g' "$out"
devbox runpod down

# The pod and the VMs share one create: devbox-runpod sends no create of its own.
assert_fail 'devbox-runpod calls no adapter create' grep -q 'runpod_create\|runpod_request_body' "$REPO/client/libexec/devbox-runpod"

# Every flavor unplaceable: no pod exists, and the record says so in both fields.
reset_api
printf '%s\n' cpu5g cpu3g cpu5c cpu3c cpu5m cpu3m >"$API/unavailable"
devbox runpod up
assert_eq 1 "$rc" 'no flavor RunPod can place fails the rental with 1, the API answer'
assert_ok 'and names every flavor' \
  contains 'devbox runpod: no type of the CPU flavors could be created in the RunPod secure cloud: cpu5g: no capacity' "$out"
assert_eq 'true true false' "$(jq -r '"\(.deleted) \(.terminated) \(.createUncertain)"' "$FLOW_STATE/pod.json")" \
  'and the record holds no pod and no uncertain create'
assert_fail 'and the root key is gone' test -e "$FLOW_STATE/key"

# A price over DEVBOX_RUNPOD_MAX_HOURLY: the pod bills from its create, so the
# run's EXIT trap deletes it.
reset_api
write_env "RUNPOD_KEY=$KEY" DEVBOX_RUNPOD_MAX_HOURLY=0.25
devbox runpod up
assert_eq 1 "$rc" 'a pod whose price is over the limit fails the rental with 1'
assert_ok 'with the reason' contains 'devbox runpod: hourly price is unknown or exceeds the configured limit' "$out"
assert_ok 'and the pod is deleted' test -e "$API/deleted-pod1"
assert_eq true "$(jq -r .deleted "$FLOW_STATE/pod.json")" 'and the deletion recorded'
write_env "RUNPOD_KEY=$KEY"

# A shape whose container disk cannot hold the image is skipped before any call.
reset_api
set_image 30
write_env "RUNPOD_KEY=$KEY" DEVBOX_RUNPOD_CPUS=4
devbox runpod up
assert_eq 2 "$rc" 'a 4-vCPU pod, 40 GB of disk, cannot hold a 30 GB image and its 20 GB margin: exit 2'
assert_ok 'and the refusal names the size and the repair' \
  contains 'no CPU flavor of 4 vCPUs gives the 50 GB container disk' "$out"
assert_ok 'with the vCPU count that fits' contains 'set DEVBOX_RUNPOD_CPUS to 8 or more' "$out"
assert_eq '' "$(api_calls)" 'and no API call was made'
write_env "RUNPOD_KEY=$KEY" DEVBOX_RUNPOD_CPUS=8
devbox runpod up
assert_eq 0 "$rc" 'an 8-vCPU pod holds it'
assert_eq 50 "$(jq -r .disk "$API/request-pod1.json")" 'and asks for 50 GB'
devbox runpod down
write_env "RUNPOD_KEY=$KEY"
# A release.image with no size on disk: the pod asks for its whole bound.
reset_api
set_image
devbox runpod up
assert_eq 0 "$rc" 'a release.image with no size on disk still rents'
assert_ok 'with one line that says the size is unknown' contains 'release.image names no size on disk' "$out"
assert_eq 160 "$(jq -r .disk "$API/request-pod1.json")" 'and the 16-vCPU pod asks for the whole 160 GB it may'
devbox runpod down
set_image 7

# A pod whose start command failed deletes itself before its ssh answers.
reset_api
touch "$API/boot-fails"
devbox runpod up
assert_eq 3 "$rc" 'a pod gone before its ssh answered exits 3'
assert_ok 'and the message says the start command failed on the pod' contains 'the start command failed on the pod' "$out"
assert_eq true "$(jq -r .deleted "$FLOW_STATE/pod.json")" 'and the record holds the not-found read as the deletion'
rm -f "$API/boot-fails"

# DEVBOX_RUNPOD_IMAGE is deprecated: one line names it, and the pod still runs
# the release image.
reset_api
printf 'DEVBOX_RUNPOD_IMAGE=fixture/image:1\n' >>"$CO/.devbox/config.env"
devbox runpod up
assert_eq 0 "$rc" 'a config that still sets DEVBOX_RUNPOD_IMAGE still rents'
assert_eq 1 "$(grep -c 'sets DEVBOX_RUNPOD_IMAGE, which is deprecated and ignored' <<<"$out")" 'with one line that names the key'
assert_eq "$IMAGE" "$(jq -r .image "$API/request-pod1.json")" 'and the pod runs the release image, never the key'
devbox runpod down
cp "$TMP/flow-config.keep" "$CO/.devbox/config.env"

# The reuse, the status and the down of a pod are the core's, as for a VM. A
# copy of the reuse in devbox-runpod drifted: it read the runtime's 75, a pod
# deleting itself after its idle time, as a failed check, and a gate that
# reused the pod in that window failed.
assert_ok 'devbox-runpod reuses a pod through the core' grep -q 'rented_reuse' "$REPO/client/libexec/devbox-runpod"
assert_fail 'and never creates one: only devbox rent up runpod does' grep -q 'rented_up\|rented_ready' "$REPO/client/libexec/devbox-runpod"
# The quoted text is the source line to find.
# shellcheck disable=SC2016
assert_ok 'and hands up, status and down to devbox rent' grep -q '/devbox-rent" "${1:-status}" runpod' "$REPO/client/libexec/devbox-runpod"
assert_fail 'and deletes no pod by itself' grep -q 'rented_down\|runpod_delete' "$REPO/client/libexec/devbox-runpod"

# A reused pod whose runtime answers 75 is waited out and replaced.
reset_api
devbox runpod up
touch "$API/deleting-pod1"
: >"$API/calls"
devbox runpod up
assert_eq 0 "$rc" 'a reused pod that is deleting itself after its idle time does not fail the run'
assert_ok 'the run says so' contains '==> RunPod pod pod1 is deleting itself after its idle time' "$out"
assert_eq 'GET /pods/pod1
GET /pods/pod1
GET /pods/pod1
DELETE /pods/pod1
GET /pods/pod1
GET /pods
POST /pods
GET /pods/pod2' "$(api_calls)" 'the pod is read gone before one create of the next'
assert_eq pod2 "$(jq -r .id "$FLOW_STATE/pod.json")" 'and the new pod is recorded'
assert_ok 'and announced ready' contains '==> RunPod pod pod2: ready' "$out"

# devbox runpod status: devbox rent status of the RunPod rentals, the pod's
# state and ssh endpoint from one list call.
: >"$API/calls"
devbox runpod status
assert_eq 0 "$rc" 'devbox runpod status answers'
assert_ok 'with the folder, the state and the endpoint of the pod' \
  test -n "$(grep -E "^${FLOW_STATE##*/} +runpod +running +198\.51\.100\.7:22007 " <<<"$out")"
assert_eq 'GET /pods' "$(api_calls)" 'from one list call'
touch "$API/deleted-pod2"
devbox runpod status
assert_eq 0 "$rc" 'devbox runpod status of a pod gone by itself answers'
assert_ok 'and says it is gone' test -n "$(grep -E "^${FLOW_STATE##*/} +runpod +gone " <<<"$out")"
assert_fail 'and removes its folder' test -e "$FLOW_STATE"
devbox runpod status
assert_eq 'devbox rent: no rental' "$out" 'devbox runpod status with no rental says so'

# A pod this run created that never answers as this rental is deleted by the
# run's EXIT trap, through the core's cleanup.
reset_api
touch "$API/bad-identity"
devbox runpod up
assert_eq 1 "$rc" 'a pod whose runtime answers as another pod fails the rental with 1'
assert_ok 'with the reason' contains 'devbox runpod: pod identity or idle watchdog check failed' "$out"
assert_ok 'and the pod is deleted' test -e "$API/deleted-pod1"
assert_eq 'DELETE /pods/pod1
GET /pods/pod1' "$(api_calls | tail -n 2)" 'and its deletion confirmed by a not-found read'
assert_eq 'true true' "$(jq -r '"\(.deleted) \(.terminated)"' "$FLOW_STATE/pod.json")" 'and recorded in both fields'
assert_fail 'and the root key of the pod is gone' test -e "$FLOW_STATE/key"
rm -f "$API/bad-identity"

# ── a gate never rents; this checkout's ready pod is rule 4 ─────────────────
#
# Only `devbox rent up runpod` makes a pod. A gate that names the pod with none
# exits 2 and names that command, a gate with no target and no pod runs here,
# and a gate with a ready pod and no target runs on it. No gate sends a create.
# --full keeps a step from carrying, so each gate asks for a target.
reset_api
devbox verify --full --target runpod
assert_eq 2 "$rc" '--target runpod with no pod exits 2'
assert_ok 'and the refusal names devbox rent up runpod' contains "run 'devbox rent up runpod' to make one" "$out"
assert_eq '' "$(api_calls)" 'and no API call was made, so no pod was created'
devbox verify --full
assert_eq 0 "$rc" 'a gate with no target and no pod passes'
assert_ok 'on this laptop' test -e "$CO/LOCAL_GATE_RAN"
assert_eq '' "$(api_calls)" 'and makes no API call'
rm -f "$CO/LOCAL_GATE_RAN"
devbox rent up runpod
assert_eq 0 "$rc" 'devbox rent up runpod makes the pod'
: >"$API/calls"
devbox verify --full
assert_ok 'a gate with a ready pod and no target runs on the pod (rule 4)' \
  contains "==> devbox: running on this checkout's RunPod pod: no target can take this gate" "$out"
assert_fail 'and sends no create' grep -q '^POST' "$API/calls"
assert_fail 'and never runs here' test -e "$CO/LOCAL_GATE_RAN"
# A pod that stopped still bills, so its record stays; the gate reads it once
# and goes on as for a checkout with no pod.
id="$(jq -r .id "$FLOW_STATE/pod.json")"
touch "$API/exited-$id"
: >"$API/calls"
devbox verify --full
assert_eq 0 "$rc" 'a gate whose pod stopped passes'
assert_ok 'on this laptop' test -e "$CO/LOCAL_GATE_RAN"
assert_ok 'with one line that names the stopped pod and the repair' \
  contains "RunPod pod $id has stopped, so this gate goes on as for a checkout with no pod; 'devbox rent up runpod' replaces it" "$out"
assert_ok 'and the record stays' test -f "$FLOW_STATE/pod.json"
assert_eq "GET /pods/$id" "$(api_calls)" 'after one provider read'
rm -f "$CO/LOCAL_GATE_RAN" "$API/exited-$id"
# A pod that deleted itself when idle: its record still names it. One GET reads
# it gone, the record goes, and the gate runs as for a checkout with no pod.
touch "$API/deleted-$id"
: >"$API/calls"
devbox verify --full
assert_eq 0 "$rc" 'a gate whose pod deleted itself passes'
assert_ok 'on this laptop' test -e "$CO/LOCAL_GATE_RAN"
assert_ok 'with one line that names the gone pod' \
  contains "this checkout's RunPod pod $id is gone, so its record was removed and this gate goes on as for a checkout with no pod" "$out"
assert_fail 'and the pod folder is removed' test -e "$FLOW_STATE"
assert_fail 'and no create is sent' grep -q '^POST' "$API/calls"
rm -f "$CO/LOCAL_GATE_RAN"
devbox verify --full
assert_eq 0 "$rc" 'the next gate runs here with no API call'
assert_eq '' "$(api_calls | grep -v '^GET /pods/'"$id"'$')" 'beyond the reads above'
rm -f "$CO/LOCAL_GATE_RAN"
# A gate forced to the pod is never moved: a gone pod exits 2 and names the
# command that rents one.
devbox rent up runpod
assert_eq 0 "$rc" 'devbox rent up runpod makes a new pod'
id="$(jq -r .id "$FLOW_STATE/pod.json")"
touch "$API/deleted-$id"
devbox verify --full --target runpod
assert_eq 2 "$rc" '--target runpod with a gone pod exits 2'
assert_ok 'and names devbox rent up runpod' contains "run 'devbox rent up runpod'" "$out"
assert_fail 'and never runs here' test -e "$CO/LOCAL_GATE_RAN"
devbox rent down runpod
assert_eq 0 "$rc" 'devbox rent down runpod deletes it'
: >"$API/calls"
devbox verify --full --target runpod
assert_eq 2 "$rc" 'once the pod is deleted, --target runpod exits 2 again'
assert_fail 'and sends no create' grep -q '^POST' "$API/calls"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
