#!/bin/bash
# The rented Hetzner target on the laptop: the rented-target core
# (client/libexec/devbox-rented) over the Hetzner adapter
# (client/libexec/devbox-provider-hetzner), reached through the real
# devbox-verify, against a Hetzner API and a server that do not exist.
#
# A fake curl plays the API from a state directory, and a fake ssh plays the
# server's gate account, so a whole run creates a server, waits for it, runs the
# gate there and deletes the server on `devbox hetzner down`. The test proves the
# properties a person cannot see: HCLOUD_TOKEN never reaches an argv, the gate
# password of the deployed targets never reaches the user data, the user data
# names the release this client was built from and no registry credential, a
# deletion is confirmed by a later not-found read, and every refusal keeps its
# strict code.
#
# A rental needs DEVBOX_COMMIT and release.image beside the client's VERSION, which
# tools/export-client.sh writes and a devbox checkout does not hold. So the cases
# run a client tree copied as the export lays it out, with fixture values in both.
# The server addresses are in 203.0.113.0/24, the range RFC 5737 reserves for
# documentation.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# devbox verify holds its join lines until a grant or DEVBOX_JOIN_QUIET_SECONDS,
# and drops them at a grant within that time. These cases read the join line
# of a run granted at once, so 0 shows each line as its target is joined.
# tests/test-late-binding.sh proves the hold.
export DEVBOX_JOIN_QUIET_SECONDS=0
# shellcheck source=tests/gate-stub-hold.sh
source ./gate-stub-hold.sh
command -v jq >/dev/null || { echo 'install jq to test the Hetzner provider' >&2; exit 1; }
REPO="$(cd .. && pwd)"
LIB="$REPO/lib/devbox-lib.sh"
# shellcheck source=lib/devbox-lib.sh
source "$LIB"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
PROTO="$DEVBOX_PROTOCOL_VERSION"
FP="$(sha256sum <"$LIB" | cut -d' ' -f1)"

TOKEN=fixtureHcloudToken0123456789
FLEET_PW=fixture-fleet-password-never-in-user-data
API="$TMP/api"
ARGV_LOG="$TMP/argv.log"
SSH_LOG="$TMP/ssh.log"
export API ARGV_LOG SSH_LOG
export FAKE_VERSION="$PROTO $FP"
mkdir -p "$TMP/bin" "$TMP/fakehome" "$TMP/run" "$TMP/lanes"
export FAKE_LANES="$TMP/lanes"

# ── the client tree ──────────────────────────────────────────────────────────
TREE="$TMP/client-tree"
mkdir -p "$TREE/server/bin"
cp -R "$REPO/client" "$REPO/lib" "$REPO/VERSION" "$TREE/"
cp "$REPO/server/bin/devbox-vm-runtime" "$REPO/server/bin/devbox-rented-idle" "$TREE/server/bin/"
read -r VER <"$REPO/VERSION"
SHA=0123456789abcdef0123456789abcdef01234567
IMAGE="ghcr.io/launchwrighthq/devbox-workspace@sha256:$(printf 'a%.0s' {1..64})"
IMAGE_KEY="$(printf 'b%.0s' {1..64})"
RELEASE_LINE="v$VER $SHA $IMAGE"
printf '%s\n' "$SHA" >"$TREE/DEVBOX_COMMIT"
# $1 the size on disk in GB, the optional third field; none leaves it out.
set_image() { printf '%s %s%s\n' "$IMAGE" "$IMAGE_KEY" "${1:+ $1}" >"$TREE/release.image"; }
set_image 7

# ── the fake API ─────────────────────────────────────────────────────────────
cat >"$TMP/bin/curl" <<'STUB'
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
path="${url#https://api.hetzner.cloud/v1}"
printf '%s %s\n' "$method" "${path%%\?*}" >>"$API/calls"
answer() { printf '%s' "$1" >"$out"; }
if [ -e "$API/refuse-token" ]; then answer '{"error":{"code":"unauthorized","message":"secret detail"}}'; printf 401; exit 0; fi
# The three types of the default list, each with its disk in GB and a gross nbg1
# price of its own, so a test can tell which type a record's price came from.
type_disk() { case "$1" in cx43) echo 160 ;; ccx33) echo 240 ;; ccx43) echo 360 ;; esac; }
type_gross() { case "$1" in cx43) echo 0.0200000000 ;; ccx33) echo 0.0600000000 ;; *) echo 0.0988000000 ;; esac; }
server() {  # $1 the id
  local ip="203.0.113.$(( $1 - 700 ))" type
  type="$(cat "$API/type-$1" 2>/dev/null || echo ccx43)"
  jq -nc --argjson id "$1" --arg name "$(cat "$API/name-$1")" --arg ip "$ip" --arg status "${2:-running}" \
    --arg type "$type" --arg gross "$(type_gross "$type")" \
    '{server: {id: $id, name: $name, status: $status, labels: {devbox: "rented"}, public_net: {ipv4: {ip: $ip}},
      server_type: {name: $type, prices: [{location: "hel1", price_hourly: {net: "0.1000000000", gross: "0.1190000000"}},
        {location: "nbg1", price_hourly: {net: "0.0830000000", gross: $gross}}]}}}'
}
code=200
case "$method $path" in
  "GET /server_types?name="*)
    name="${path#*name=}"
    answer "$(jq -nc --arg name "$name" --arg disk "$(type_disk "$name")" \
      '{server_types: (if $disk == "" then [] else [{name: $name, disk: ($disk | tonumber)}] end)}')" ;;
  "POST /servers")
    # A type named in $API/unavailable answers as Hetzner does when it has no
    # capacity for that type in the location.
    type="$(jq -r .server_type <<<"$body")"
    printf '%s\n' "$type" >>"$API/tried"
    if grep -qx "$type" "$API/unavailable" 2>/dev/null; then
      answer '{"error":{"code":"resource_unavailable","message":"server type unavailable"}}'; printf 412; exit 0
    fi
    if [ -e "$API/refuse-create" ]; then answer '{"error":{"code":"invalid_input","message":"secret detail"}}'; printf 422; exit 0; fi
    id=$(( $(cat "$API/next" 2>/dev/null || echo 700) + 1 )); echo "$id" >"$API/next"
    printf '%s' "$body" >"$API/request-$id.json"
    jq -r .name <<<"$body" >"$API/name-$id"
    printf '%s' "$type" >"$API/type-$id"
    # $API/boot-fails plays a server whose install failed: its runtime deleted
    # it at once, so every read after the create answer is not found.
    [ ! -e "$API/boot-fails" ] || touch "$API/deleted-$id"
    code=201; answer "$(server "$id" initializing)" ;;
  "GET /servers?name="*)
    name="${path#*name=}"; found='[]'
    for f in "$API"/name-*; do
      [ -e "$f" ] && [ "$(cat "$f")" = "$name" ] && [ ! -e "$API/deleted-${f##*-}" ] && found="[$(server "${f##*-}" | jq -c .server)]"
    done
    answer "{\"servers\":$found}" ;;
  "GET /servers/"*)
    id="${path#/servers/}"
    if [ -e "$API/deleted-$id" ] || [ ! -e "$API/name-$id" ]; then code=404; answer '{"error":{"code":"not_found"}}'
    else answer "$(server "$id")"; fi ;;
  "DELETE /servers/"*)
    id="${path#/servers/}"
    [ -e "$API/stuck" ] || touch "$API/deleted-$id"
    answer '{"action":{"id":1}}' ;;
  *) code=500; answer '{"error":{"code":"unexpected_call"}}' ;;
esac
printf '%s' "$code"
STUB

# ── the fake server: the gate account of a deployed devbox ───────────────────
#
# A probe that finds $API/selfdelete answers as gate-root does on a server whose
# runtime started its own deletion, and the server is then gone from the API.
{
  printf '#!/bin/bash\n'
  cat <<'PRE'
[ -z "${SSH_LOG-}" ] || printf '%s\n' "$*" >>"$SSH_LOG"
case " $* " in *" -f -N "*) printf '%s\n' "${DEVBOX_GATE_PASSWORD-}" >>"$API/passwords" ;; esac
if [ -e "$API/selfdelete" ] && [[ " $* " == *" probe "* ]]; then
  rm -f "$API/selfdelete"; touch "$API/deleted-$(cat "$API/next")"
  echo "devbox: this rented Hetzner server is being deleted; retry the command to rent another" >&2
  exit 75
fi
PRE
  gate_stub_prelude
  gate_stub_hold
  cat <<'STUB'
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
chmod +x "$TMP/bin/curl" "$TMP/bin/ssh" "$TMP/bin/rsync"
gate_stub_keyscan "$TMP/bin"
# A server that never takes its gate password: the install still runs, or it
# failed and the password was never set.
mkdir -p "$TMP/refused"
printf '#!/bin/bash\ncase " $* " in *" -f -N "*) echo "devbox-gate@x: Permission denied (password)." >&2; exit 255 ;; esac\nexec %q "$@"\n' \
  "$TMP/bin/ssh" >"$TMP/refused/ssh"
chmod +x "$TMP/refused/ssh"

CO="$TMP/checkout"
mkdir -p "$CO/.devbox"
git -C "$CO" init -q >/dev/null 2>&1
: >"$CO/.devbox/exclude"
printf 'DEVBOX_PROJECT=hetzner-fixture\nDEVBOX_WANT_TOKENS=2\nDEVBOX_MIN_TOKENS=1\nDEVBOX_SETUP=:\n' \
  >"$CO/.devbox/config.env"
printf 'verify -- echo LOCAL GATE RAN\n' >"$CO/.devbox/steps"
STATE="$CO/.git/devbox-hetzner"
write_env() { printf '%s\n' "$@" >"$CO/.devbox.env"; }
reset_api() { rm -rf "$API" "$STATE"; mkdir -p "$API"; : >"$ARGV_LOG"; : >"$SSH_LOG"; }
devbox() {
  rc=0
  out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" DEVBOX_LOCK_WAIT=5 \
    DEVBOX_HETZNER_POLL_SECONDS=0 DEVBOX_HETZNER_READY_SECONDS="${READY:-30}" bash "$TREE/client/bin/devbox" "$@" 2>&1)" || rc=$?
}
# A run against a server whose ssh refuses the gate password.
devbox_refused() {
  rc=0
  out="$(cd "$CO" && env PATH="$TMP/refused:$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
    DEVBOX_HETZNER_POLL_SECONDS=0 DEVBOX_HETZNER_READY_SECONDS="${READY:-0}" bash "$TREE/client/bin/devbox" "$@" 2>&1)" || rc=$?
}
calls() { cat "$API/calls" 2>/dev/null; }
record() { jq -r "$1" "$STATE/server.json" 2>/dev/null; }
TYPE_READS="GET /server_types
GET /server_types
GET /server_types"

# ── names and defaults ───────────────────────────────────────────────────────
(
  # Not followed: the core's own locals (rc among them) would read as this
  # file's variables changed in a subshell, and the subshell is here to keep them apart.
  # shellcheck source=/dev/null
  source "$TREE/client/libexec/devbox-rented"
  # shellcheck source=/dev/null
  source "$TREE/client/libexec/devbox-provider-hetzner"
  # shellcheck disable=SC2317  # called by rented_name in the sourced core, which the linter does not follow here
  devbox_machine_label() { printf 'dev-laptop'; }
  # shellcheck disable=SC2317  # called by rented_name in the sourced core, which the linter does not follow here
  devbox_machine_id() { printf '11111111111111111111111111111111'; }
  name="$(hetzner_name)"
  assert_ok "a server name carries the laptop label" test "${name:0:19}" = devbox-hz-dev-lapt-
  assert_ok "and passes the ownership check" hetzner_owner_name "$name"
  assert_ok "and fits a 63-character hostname label" test "${#name}" -le 63
  assert_fail "another provider's name is not owned" hetzner_owner_name devbox-cpu-dev-lapt-0123456789-0123456789abcdef
  assert_eq vm "$(hetzner_mode)" "the Hetzner adapter declares the vm mode"
  unset DEVBOX_HETZNER_READY_SECONDS
  # shellcheck disable=SC2034  # read by hetzner_settings in the sourced adapter, which the linter does not follow here
  HCLOUD_TOKEN="$TOKEN"
  hetzner_settings
  assert_eq 1200 "$RENTED_READY" "the ready wait is 1200 s when DEVBOX_HETZNER_READY_SECONDS is unset"
  assert_eq 32768 "$(hetzner_user_data_max)" "Hetzner's user-data limit is 32 KiB"
  printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED" >"$TMP/sub.counts"
)
read -r sub_run sub_failed <"$TMP/sub.counts"
TESTS_RUN=$((TESTS_RUN + sub_run)); TESTS_FAILED=$((TESTS_FAILED + sub_failed))
assert_fail "no client file names a devbox=workspace snapshot" grep -rqE 'devbox(=|%3D)workspace' "$REPO/client"

# ── rule 4: DEVBOX_RENT=hetzner creates a server and runs the gate there ──────
reset_api
write_env DEVBOX_RENT=hetzner "HCLOUD_TOKEN=$TOKEN" "DEVBOX_GATE_PASSWORD=$FLEET_PW" DEVBOX_HETZNER_IDLE_SECONDS=900
devbox verify
assert_eq 0 "$rc" "DEVBOX_RENT=hetzner runs the gate on a new server"
assert_ok "the rental is named" contains "==> devbox: renting hetzner: no deployed target can take this gate" "$out"
assert_ok "the gate ran on the server's address" contains "GATE RAN ON 203.0.113.1" "$out"
assert_ok "through the gate transport, as devbox-gate" grep -q 'devbox-gate@203.0.113.1 run ' "$SSH_LOG"
assert_eq "$TYPE_READS
POST /servers" "$(calls)" "the API is asked for each type's disk, then for one server"
assert_fail "and never for a snapshot" grep -q '/images' "$API/calls"
REQ="$API/request-701.json"
assert_eq "debian-13 cx43 nbg1 rented" "$(jq -r '[.image, .server_type, .location, .labels.devbox] | join(" ")' "$REQ")" \
  "from Hetzner's debian-13 image, with the first type of the default list and the default location"
assert_eq "cx43" "$(record .serverType)" "the record names the type that was created"
assert_eq "$RELEASE_LINE" "$(record .release)" "and the release the server installs"
assert_eq "0.02 EUR" "$(record '"\(.hourly) \(.currency)"')" \
  "the record keeps the gross hourly price of its own location from the create answer, in EUR"
assert_ok "the run names the release it installs" contains "==> Hetzner server 701: cx43 in nbg1, installing devbox v$VER, EUR 0.02/hour" "$out"
UD="$(jq -r .user_data "$REQ")"
assert_ok "the user data is a cloud-config" test "${UD%%$'\n'*}" = "#cloud-config"
assert_ok "and fits the 32 KiB Hetzner accepts" test "$(printf '%s\n' "$UD" | wc -c)" -le 32768
CONFIG_JSON="$(sed 1d <<<"$UD")"
wf() { jq -r --arg path "$1" '.write_files[] | select(.path == $path) | '"${2:-.content}" <<<"$CONFIG_JSON"; }
assert_eq "/bin/bash /usr/local/libexec/devbox/devbox-vm-runtime boot" "$(jq -r '.runcmd[0] | join(" ")' <<<"$CONFIG_JSON")" \
  "cloud-init runs the VM runtime once"
assert_eq "hetzner" "$(wf /etc/devbox/rented/provider)" "the provider word is hetzner"
assert_eq "$RELEASE_LINE" "$(wf /etc/devbox/rented/release-line)" \
  "the release line is the tag of VERSION, DEVBOX_COMMIT and the digest of release.image"
assert_eq "0644" "$(wf /etc/devbox/rented/release-line .permissions)" "and is world-readable"
assert_eq "0600 root:root $TOKEN" "$(wf /etc/devbox/rented/token '.permissions + " " + .owner + " " + .content')" \
  "the token lands in a root-only file"
pw_line="$(wf /etc/devbox/rented/gate-password)"
assert_eq "devbox-gate:$(cat "$STATE/gate-password")" "$pw_line" "chpasswd gets the server's own gate password"
assert_eq "0600" "$(wf /etc/devbox/rented/gate-password .permissions)" "in a root-only file"
assert_fail "the deployed targets' gate password is not in the user data" grep -qF "$FLEET_PW" "$REQ"
assert_eq "900" "$(wf /etc/devbox/rented/idle-seconds)" "the idle time comes from DEVBOX_HETZNER_IDLE_SECONDS"
assert_ok "the owner file names the rental" test "$(wf /etc/devbox/rented/owner)" = "$(record .name)"
assert_eq "gz+b64 0755" "$(wf /usr/local/libexec/devbox/devbox-vm-runtime '.encoding + " " + .permissions')" \
  "the runtime ships gzipped in the user data"
wf /usr/local/libexec/devbox/devbox-vm-runtime | base64 -d | gunzip >"$TMP/ud-runtime"
assert_ok "and is this client's devbox-vm-runtime" cmp -s "$TMP/ud-runtime" "$TREE/server/bin/devbox-vm-runtime"
wf /usr/local/libexec/devbox/devbox-rented-idle | base64 -d | gunzip >"$TMP/ud-idle"
assert_ok "beside its devbox-rented-idle" cmp -s "$TMP/ud-idle" "$TREE/server/bin/devbox-rented-idle"
assert_eq "/etc/devbox/rented/gate-password /etc/devbox/rented/idle-seconds /etc/devbox/rented/owner /etc/devbox/rented/provider /etc/devbox/rented/release-line /etc/devbox/rented/token /usr/local/libexec/devbox/devbox-rented-idle /usr/local/libexec/devbox/devbox-vm-runtime" \
  "$(jq -r '[.write_files[].path] | sort | join(" ")' <<<"$CONFIG_JSON")" "and the user data writes no other file"
# GHCR serves the public release image with no login, so nothing in the request
# may carry one: a credential in the user data would be readable on the VM.
assert_fail "no registry credential travels in the request" grep -qiE 'docker login|"auths"|ghp_|github_token|registry' "$REQ"
assert_eq "$IMAGE" "$(wf /etc/devbox/rented/release-line | cut -d' ' -f3)" "the VM pulls the image by its digest"
assert_eq "$(cut -d' ' -f1,2 "$STATE/hostkey.pub")" "$(jq -r '.ssh_keys.ed25519_public' <<<"$CONFIG_JSON" | cut -d' ' -f1,2)" \
  "the host key the client made is the server's"
assert_eq "203.0.113.1 $(cut -d' ' -f1,2 "$STATE/hostkey.pub")" "$(cat "$STATE/known_hosts")" "and the only key ssh accepts there"
assert_ok "ssh refuses any other key, even at the first contact" grep -q "StrictHostKeyChecking=yes" "$SSH_LOG"
assert_ok "with the rental's own known_hosts" grep -qF "UserKnownHostsFile=$STATE/known_hosts" "$SSH_LOG"
assert_fail "the private host key does not stay on the laptop" test -e "$STATE/hostkey"
# The pin of a rental is the fingerprint of the key the client made and sent,
# so the server is held to it like a deployed target to its HOSTKEY line, and
# no first contact over the network decides it.
(umask 077; jq -r '.ssh_keys.ed25519_private' <<<"$CONFIG_JSON" >"$TMP/ud-hostkey")
assert_eq "$(cut -d' ' -f1,2 "$STATE/hostkey.pub")" "$(ssh-keygen -y -f "$TMP/ud-hostkey" | cut -d' ' -f1,2)" \
  "the user data carries the private half of that key"
assert_eq "true []" "$(jq -c '[.ssh_deletekeys, .ssh_genkeytypes] | .[]' <<<"$CONFIG_JSON" | tr '\n' ' ' | sed 's/ $//')" \
  "and cloud-init deletes the image's keys and makes no other, so no other host key answers"
PIN_HZ="$(ssh-keygen -lf "$STATE/hostkey.pub" | cut -d' ' -f2)"
assert_eq "$PIN_HZ" "$(record '.hostKey')" "the record's pin is the fingerprint of that key"
assert_eq "$PIN_HZ" "$(ssh-keygen -lf "$TMP/ud-hostkey" | cut -d' ' -f2)" "  which is the key the server received"
UD_KEY_LINE="$(sed -n 2p "$TMP/ud-hostkey")"
rm -f "$TMP/ud-hostkey"
assert_fail "the private host key never reaches a curl argv" grep -qF "$UD_KEY_LINE" "$ARGV_LOG"
assert_fail "or an ssh argv" grep -qF "$UD_KEY_LINE" "$SSH_LOG"
assert_fail "neither does the request" test -e "$STATE/request.json"
assert_fail "and the user data does not stay on the laptop" test -e "$STATE/user-data"
assert_eq "$(cat "$STATE/gate-password")" "$(sort -u "$API/passwords")" "ssh logs in with the server's password, never the fleet's"
assert_fail "HCLOUD_TOKEN never reaches a curl argv" grep -qF "$TOKEN" "$ARGV_LOG"
assert_fail "or an ssh argv" grep -qF "$TOKEN" "$SSH_LOG"
assert_ok "it reaches curl in a header file" grep -qF "Bearer $TOKEN" "$API/headers"
assert_eq "600" "$(stat -c %a "$STATE/gate-password")" "the rental's password is mode 0600"
assert_fail "a rented target is never recorded for affinity" test -e "$CO/.git/devbox/last-target"
assert_eq "701 203.0.113.1 false" "$(record '[.id, .ip, .deleted // false] | map(tostring) | join(" ")')" "the record names the server"

# ── reuse ────────────────────────────────────────────────────────────────────
# A record whose pin is not the fingerprint of its key is refused before any
# ssh: the known_hosts line is written from the key, and the pin is the check.
cp "$STATE/server.json" "$TMP/record.keep"
jq --arg pin "$GATE_STUB_OTHER_PIN" '.hostKey = $pin' "$TMP/record.keep" >"$STATE/server.json"
: >"$SSH_LOG"
devbox verify
assert_eq 2 "$rc" "a record whose pin is not its host key's fingerprint is refused"
assert_ok "and the refusal says to delete the rental" contains "is not the fingerprint of $STATE/hostkey.pub; run devbox hetzner down" "$out"
assert_fail "and no ssh reached the server" grep -q 'devbox-gate@' "$SSH_LOG"
cp "$TMP/record.keep" "$STATE/server.json"
: >"$API/calls"
devbox verify
assert_eq 0 "$rc" "the next run reuses the server"
assert_eq "GET /servers/701" "$(calls)" "with one read and no create"
assert_ok "and says so" contains "Hetzner server 701 at 203.0.113.1: reused" "$out"

# ── a server that deleted itself ─────────────────────────────────────────────
touch "$API/deleted-701"
: >"$API/calls"
devbox verify
assert_eq 0 "$rc" "a run after the idle deletion creates a new server"
assert_eq "GET /servers/701
GET /servers/701
$TYPE_READS
POST /servers" "$(calls)" "after a not-found read confirms the old one is gone"
assert_ok "and says so" contains "Hetzner server 701 deleted itself after its idle time; creating another" "$out"
assert_ok "the gate ran on the new one" contains "GATE RAN ON 203.0.113.2" "$out"

# A server that answers that it is deleting itself is waited out, then replaced.
touch "$API/selfdelete"
: >"$API/calls"
devbox verify
assert_eq 0 "$rc" "a server that is deleting itself is replaced"
assert_ok "and the run says so" contains "is deleting itself after its idle time; creating another" "$out"
assert_ok "the gate ran on the next one" contains "GATE RAN ON 203.0.113.3" "$out"

# ── devbox hetzner status, down, up ──────────────────────────────────────────
devbox hetzner status
assert_eq 0 "$rc" "devbox hetzner status exits 0"
assert_ok "and names the server and its state" contains "Hetzner server 703 is running at 203.0.113.3" "$out"
: >"$API/calls"
devbox hetzner down
assert_eq 0 "$rc" "devbox hetzner down exits 0"
assert_eq "GET /servers/703
DELETE /servers/703
GET /servers/703" "$(calls)" "an ownership read, the delete, then a not-found read"
assert_eq true "$(record .deleted)" "the record says deleted only after that read"
assert_ok "and the run names the deletion" contains "==> Hetzner server deleted: 703" "$out"
assert_fail "and the server's gate password is gone from the laptop" test -e "$STATE/gate-password"
devbox hetzner down
assert_eq 0 "$rc" "a second down has nothing to do"

: >"$API/calls"; : >"$SSH_LOG"
devbox hetzner up
assert_eq 0 "$rc" "devbox hetzner up creates a server"
assert_ok "and runs no gate" contains "no gate ran" "$out"
assert_fail "no gate verb was sent" grep -q ' run ' "$SSH_LOG"

devbox hetzner sideways
assert_eq 2 "$rc" "an unknown action is refused"

touch "$API/stuck"
: >"$API/calls"
devbox hetzner down
assert_eq 1 "$rc" "a delete that the API never confirms fails"
assert_ok "and says so" contains "deletion not yet confirmed" "$out"
assert_eq false "$(record '.deleted // false')" "and the record is not marked deleted"
rm -f "$API/stuck"
devbox hetzner down
assert_eq 0 "$rc" "a later down confirms it"

# ── --target hetzner beside deployed targets ─────────────────────────────────
write_env DEVBOX_TARGETS=lan1 DEVBOX_TARGET_LAN1=lan1.invalid "DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN" "DEVBOX_GATE_PASSWORD=$FLEET_PW" "HCLOUD_TOKEN=$TOKEN"
: >"$SSH_LOG"
devbox verify --target hetzner
assert_eq 0 "$rc" "--target hetzner runs on a rented server"
assert_fail "and never opens a connection to the deployed target" grep -qE -- "-f -N .*devbox-gate@lan1.invalid|devbox-gate@lan1.invalid (probe|run) " "$SSH_LOG"
assert_ok "and names why" contains "the rented Hetzner server of this checkout" "$out"
devbox hetzner down

# ── the release of this client's tree ────────────────────────────────────────
# A tree with no DEVBOX_COMMIT names no release for a server to install: a
# devbox checkout run as a client is the common case. It is refused before any
# API call, so nothing bills.
write_env DEVBOX_RENT=hetzner "HCLOUD_TOKEN=$TOKEN"
reset_api
mv "$TREE/DEVBOX_COMMIT" "$TMP/DEVBOX_COMMIT.keep"
devbox verify
assert_eq 2 "$rc" "a client tree with no DEVBOX_COMMIT refuses the rental"
assert_ok "and names the file" contains "devbox hetzner: this client has no DEVBOX_COMMIT in $TREE" "$out"
assert_ok "and the repair" contains "install a released client" "$out"
assert_eq "" "$(calls)" "before any API call"
assert_fail "and writes no record" test -e "$STATE/server.json"
DEVBOX_STRICT=1 devbox verify
assert_eq 66 "$rc" "strict mode: a client with no DEVBOX_COMMIT is a refused configuration (66)"
devbox hetzner up
assert_eq 2 "$rc" "devbox hetzner up refuses it too"
assert_eq "" "$(calls)" "with no API call"
printf 'not-a-sha\n' >"$TREE/DEVBOX_COMMIT"
devbox verify
assert_eq 2 "$rc" "a DEVBOX_COMMIT that is not a 40-hex sha is refused"
mv "$TMP/DEVBOX_COMMIT.keep" "$TREE/DEVBOX_COMMIT"
mv "$TREE/release.image" "$TMP/release.image.keep"
devbox verify
assert_eq 2 "$rc" "a client tree with no release.image refuses the rental"
assert_ok "and names the file" contains "this client has no release.image in $TREE" "$out"
assert_eq "" "$(calls)" "before any API call"
printf 'ghcr.io/launchwrighthq/devbox-workspace:latest %s\n' "$IMAGE_KEY" >"$TREE/release.image"
devbox verify
assert_eq 2 "$rc" "an image named by a tag, not a digest, is refused"
mv "$TMP/release.image.keep" "$TREE/release.image"

# ── a rental gone before it became ready ─────────────────────────────────────
# A failed boot step deletes the server at once, and its gate password was never
# set. The wait reads the API as well as the gate, so the run ends on the
# not-found read rather than at the end of the ready time.
reset_api
touch "$API/boot-fails"
READY=30 devbox_refused verify
assert_eq 3 "$rc" "a server gone before it became ready fails the run with 3"
assert_ok "and says the install failed on the server" \
  contains "devbox hetzner: Hetzner server 701 was deleted before it became ready: the install of devbox v$VER failed on the server" "$out"
assert_ok "and names the reproduction" contains "'./deploy <target>' of v$VER on a VM reproduces the failure" "$out"
assert_fail "without waiting out the ready time" contains "did not become ready" "$out"
assert_eq true "$(record .deleted)" "the not-found read is recorded as the deletion"
assert_fail "and no delete is sent for a server that is gone" grep -q '^DELETE' "$API/calls"
assert_fail "its gate password is gone from the laptop" test -e "$STATE/gate-password"
reset_api
touch "$API/boot-fails"
READY=30 DEVBOX_STRICT=1 devbox_refused verify
assert_eq 67 "$rc" "strict mode: a server gone before ready is an unreachable target (67)"

# ── refusals, plain and strict ───────────────────────────────────────────────
reset_api
touch "$API/refuse-token"
devbox verify
assert_eq 1 "$rc" "a token the API refuses fails the run"
assert_ok "and names the HTTP status and the error code" contains "devbox hetzner: GET /server_types: HTTP 401 (unauthorized)" "$out"
assert_fail "and never the response body" contains "secret detail" "$out"
assert_eq "GET /server_types" "$(calls)" "before any create"
assert_fail "and leaves no record of an uncertain create" test -e "$STATE/server.json"
DEVBOX_STRICT=1 devbox verify
assert_eq 65 "$rc" "strict mode: an API failure is devbox's own failure (65)"

reset_api
: >"$API/passwords"
devbox_refused verify
assert_eq 3 "$rc" "a server that never takes its gate password fails the run with 3"
assert_ok "and names the wait" contains "did not become ready in 0s" "$out"
assert_ok "the server this run created is deleted" grep -q 'DELETE /servers/701' "$API/calls"
assert_eq true "$(record .deleted)" "and that delete is confirmed"
DEVBOX_STRICT=1 devbox_refused verify
assert_eq 67 "$rc" "strict mode: a server that never answers is an unreachable target (67)"

# A server whose sshd takes the password and whose gate then stalls is not
# ready. The wait set its probe limit in front of the function call, so the
# test of timeout's own status read the global empty limit, a killed probe was
# taken as an answer, and the server was announced ready.
reset_api
write_env DEVBOX_RENT=hetzner "HCLOUD_TOKEN=$TOKEN"
rc=0
out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
  FAKE_STALL=203.0.113.1 FAKE_STALL_VERB=probe DEVBOX_PROBE_ANSWER_SECONDS=1 \
  DEVBOX_HETZNER_POLL_SECONDS=0 DEVBOX_HETZNER_READY_SECONDS=2 bash "$TREE/client/bin/devbox" verify 2>&1)" || rc=$?
assert_eq 3 "$rc" "a server whose probe stalls after the login fails the run with 3"
assert_ok "and names the wait and the probe" contains "did not become ready in 2s: its probe gave no answer" "$out"
assert_fail "it is never announced ready" contains ": ready" "$out"
assert_ok "and the server this run created is deleted" grep -q 'DELETE /servers/701' "$API/calls"

reset_api
write_env DEVBOX_TARGETS=lan1 DEVBOX_TARGET_LAN1=lan1.invalid "DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN" "DEVBOX_GATE_PASSWORD=$FLEET_PW"
devbox verify --target hetzner
assert_eq 2 "$rc" "--target hetzner with no HCLOUD_TOKEN is refused"
assert_ok "and the refusal names the key" contains "HCLOUD_TOKEN is missing" "$out"
assert_eq "" "$(calls)" "with no API call"
write_env DEVBOX_RENT=hetzner "HCLOUD_TOKEN=$TOKEN" DEVBOX_HETZNER_IDLE_SECONDS=28801
devbox verify
assert_eq 2 "$rc" "an idle time over 8 hours is refused"
DEVBOX_STRICT=1 devbox verify
assert_eq 66 "$rc" "strict mode: 66"
write_env DEVBOX_RENT=hetzner "HCLOUD_TOKEN=$TOKEN" "DEVBOX_HETZNER_SERVER_TYPE=ccx43;id"
devbox verify
assert_eq 2 "$rc" "a server type that is not a name is refused"
assert_eq "" "$(calls)" "and reaches no API call"
write_env DEVBOX_RENT=hetzner "HCLOUD_TOKEN=$TOKEN" "DEVBOX_HETZNER_SERVER_TYPE=cx43,,ccx43"
devbox verify
assert_eq 2 "$rc" "a list with an empty element is refused"
write_env DEVBOX_RENT=hetzner "HCLOUD_TOKEN=$TOKEN" "DEVBOX_HETZNER_SERVER_TYPE=cx43,ccx43;id"
devbox verify
assert_eq 2 "$rc" "every element of the list is checked, the last one too"
assert_ok "and the refusal names the list form" contains "is not a comma-separated list of Hetzner server types" "$out"
assert_eq "" "$(calls)" "and reaches no API call"

# ── the server type list ─────────────────────────────────────────────────────
# Hetzner answers a create with HTTP 412 resource_unavailable when a type has no
# capacity in the location. The client then tries the next type of the list.
reset_api
write_env DEVBOX_RENT=hetzner "HCLOUD_TOKEN=$TOKEN"
printf 'cx43\n' >"$API/unavailable"
devbox verify
assert_eq 0 "$rc" "a type with no capacity passes the rental to the next type"
assert_eq "cx43
ccx33" "$(cat "$API/tried")" "the default list is tried in its order"
assert_ok "the move is said in one line" \
  contains "==> Hetzner server type cx43 has no capacity in nbg1 (HTTP 412 resource_unavailable); trying ccx33" "$out"
assert_fail "with no error line from the API call" contains "HTTP 412 (resource_unavailable)" "$out"
assert_eq "ccx33 ccx33 0.06" "$(jq -r .server_type "$API/request-701.json") $(record '"\(.serverType) \(.hourly)"')" \
  "the server, the record and its price are the type that was created"
assert_ok "the run names that type" contains "==> Hetzner server 701: ccx33 in nbg1" "$out"
assert_ok "the gate ran on it" contains "GATE RAN ON 203.0.113.1" "$out"
devbox hetzner down

# A type whose disk cannot hold the release image and a 40 GB margin is skipped
# before any create is sent for it: the server would fail its pull after it
# billed for the boot.
reset_api
set_image 150
devbox verify
assert_eq 0 "$rc" "a type whose disk is smaller than the image and its margin is skipped"
assert_eq "ccx33" "$(cat "$API/tried")" "and no create is sent for it"
assert_ok "the skip is said in one line" \
  contains "==> Hetzner server type cx43 skipped: its 160 GB disk is smaller than the 190 GB the release image and a workspace need" "$out"
assert_eq "ccx33" "$(record .serverType)" "the next type that holds the image is created"
devbox hetzner down

# A release.image with no size on disk checks the margin alone, and says so.
reset_api
set_image
devbox verify
assert_eq 0 "$rc" "a release.image with no size on disk still rents"
assert_ok "and says the disk check covers the margin alone" \
  contains "==> release.image names no size on disk for the workspace image; each type's disk is checked against the 40 GB margin alone" "$out"
assert_eq "cx43" "$(record .serverType)" "the first type is created"
devbox hetzner down

# Every type refused: no server exists, the record says so, and the message
# names each type and its reason.
reset_api
set_image 250
printf 'ccx43\n' >"$API/unavailable"
devbox verify
assert_eq 1 "$rc" "a list whose every type is refused fails the run"
assert_ok "and names each type and its reason" \
  contains "devbox hetzner: no type of DEVBOX_HETZNER_SERVER_TYPE could be created in nbg1: cx43: a 160 GB disk, smaller than the 290 GB the release image needs; ccx33: a 240 GB disk, smaller than the 290 GB the release image needs; ccx43: no capacity in nbg1" "$out"
assert_fail "the last type's line promises no next type" contains "nbg1 (HTTP 412 resource_unavailable); trying" "$out"
assert_eq "ccx43" "$(cat "$API/tried")" "one create was sent, for the one type that holds the image"
assert_eq "true false" "$(record '"\(.deleted) \(.createUncertain)"')" "the record says no server exists"
assert_fail "and the unused gate password is gone" test -e "$STATE/gate-password"
assert_fail "no delete is sent for a server that was never created" grep -q '^DELETE' "$API/calls"
DEVBOX_STRICT=1 devbox verify
assert_eq 65 "$rc" "strict mode: no capacity on every type is the API's answer (65)"
: >"$API/unavailable"
devbox verify
assert_eq 0 "$rc" "the next run is not held by the refused one, and creates a server"
devbox hetzner down

reset_api
set_image 400
devbox verify
assert_eq 2 "$rc" "a list with no type that holds the release image is a setting, refused with 2"
assert_ok "and names the key" contains "devbox hetzner: no type of DEVBOX_HETZNER_SERVER_TYPE can hold the release image" "$out"
assert_eq "" "$(cat "$API/tried" 2>/dev/null)" "and no create is sent"
assert_eq "$TYPE_READS" "$(calls)" "after one disk read per type"
DEVBOX_STRICT=1 devbox verify
assert_eq 66 "$rc" "strict mode: 66"
set_image 7

reset_api
write_env DEVBOX_RENT=hetzner "HCLOUD_TOKEN=$TOKEN" "DEVBOX_HETZNER_SERVER_TYPE=cx99,ccx43"
devbox verify
assert_eq 0 "$rc" "a type Hetzner does not list is skipped"
assert_ok "with a line that names it" contains "==> Hetzner server type cx99 skipped: Hetzner lists no such type" "$out"
assert_eq "ccx43" "$(record .serverType)" "and the next type is created"
devbox hetzner down

# Any other refusal of a create stops the rental, as with one type.
reset_api
write_env DEVBOX_RENT=hetzner "HCLOUD_TOKEN=$TOKEN"
printf 'cx43\n' >"$API/unavailable"
touch "$API/refuse-create"
devbox verify
assert_eq 1 "$rc" "a create refused for another reason stops the rental"
assert_ok "and names the API's answer" contains "devbox hetzner: POST /servers: HTTP 422 (invalid_input)" "$out"
assert_eq "cx43
ccx33" "$(cat "$API/tried")" "and tries no type after it"
assert_fail "and the user data does not stay on the laptop" test -e "$STATE/user-data"

# Two runs of one checkout must not both create a server: the second waits on
# up.lock, and gives up after DEVBOX_HETZNER_LOCK_SECONDS (900 by default).
reset_api
write_env DEVBOX_RENT=hetzner "HCLOUD_TOKEN=$TOKEN"
mkdir -p "$STATE"
exec 9>"$STATE/up.lock"
flock -x 9
DEVBOX_HETZNER_LOCK_SECONDS=1 devbox verify
assert_eq 4 "$rc" "a creation that another run of this checkout holds fails the run with 4"
assert_ok "and names the wait" contains "another run of this checkout held the creation for 1s; nothing ran" "$out"
assert_eq "" "$(calls)" "and makes no API call, so no second server is created"
DEVBOX_STRICT=1 DEVBOX_HETZNER_LOCK_SECONDS=0 devbox verify
assert_eq 68 "$rc" "strict mode: a held creation is devbox's own lock (68)"
exec 9>&-
DEVBOX_HETZNER_LOCK_SECONDS=1 devbox verify
assert_eq 0 "$rc" "once the other run lets go, the run creates the server"
assert_ok "with one create" test "$(grep -c 'POST /servers' "$API/calls")" = 1
devbox hetzner down
printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
