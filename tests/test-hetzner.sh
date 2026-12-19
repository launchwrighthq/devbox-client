#!/bin/bash
# The rented Hetzner server on the laptop: the rented-target core
# (client/libexec/devbox-rented) over the Hetzner adapter
# (client/libexec/devbox-provider-hetzner), reached through the real
# `devbox rent`, against a Hetzner API and a server that do not exist.
#
# A fake curl plays the API from a state directory, and a fake ssh plays the
# server's gate account, so a whole run creates a server, waits for it, writes
# it as a target into .devbox.env and deletes it on `devbox rent down`. The test
# proves the properties a person cannot see: HCLOUD_TOKEN never reaches an argv,
# the gate password of the deployed targets never reaches the user data, the
# user data names the release this client was built from and no registry
# credential, the server's name and labels carry the project and never the
# laptop, and a deletion is confirmed by a later not-found read.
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
# The owner hash the client tags a server with: the first 10 hex of the sha256
# of this machine's id, computed here and never written into a fixture.
# shellcheck disable=SC2119  # no argument: it reads the default machine-id files, as the client does
OWNER="$(printf '%s' "$(devbox_machine_id)" | sha256sum | cut -c1-10)"
LABEL="$(devbox_machine_label)"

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
  local ip="203.0.113.$(( $1 - 700 ))" type labels
  type="$(cat "$API/type-$1" 2>/dev/null || echo ccx43)"
  labels="$(cat "$API/labels-$1" 2>/dev/null || echo '{"devbox":"rented"}')"
  jq -nc --argjson id "$1" --arg name "$(cat "$API/name-$1")" --arg ip "$ip" --arg status "${2:-running}" \
    --arg type "$type" --arg gross "$(type_gross "$type")" --argjson labels "$labels" \
    '{server: {id: $id, name: $name, status: $status, labels: $labels, public_net: {ipv4: {ip: $ip}},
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
    # Parallel creates share the id counter.
    exec 7>"$API/id.lock"; flock 7
    id=$(( $(cat "$API/next" 2>/dev/null || echo 700) + 1 )); echo "$id" >"$API/next"
    exec 7>&-
    printf '%s' "$body" >"$API/request-$id.json"
    jq -r .name <<<"$body" >"$API/name-$id"
    jq -c .labels <<<"$body" >"$API/labels-$id"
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
  "GET /servers?label_selector="*)
    found='[]'
    for f in "$API"/name-*; do
      [ -e "$f" ] && [ ! -e "$API/deleted-${f##*-}" ] || continue
      found="$(jq -c --argjson s "$(server "${f##*-}" | jq -c .server)" '. + [$s]' <<<"$found")"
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
  cat <<'STUB'
case "$GATE_CMD" in
  version) printf '%s\n' "$FAKE_VERSION" ;;
  "queue-estimate "*) printf 'now 0 3 0/20 0/4 0\n' ;;
esac
exit 0
STUB
} >"$TMP/bin/ssh"
chmod +x "$TMP/bin/curl" "$TMP/bin/ssh"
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
CO="$(git -C "$CO" rev-parse --show-toplevel)"
: >"$CO/.devbox/exclude"
# The client refuses to write a gate password into a file git would commit.
printf '.devbox.env\n' >"$CO/.gitignore"
printf 'DEVBOX_PROJECT=Hetzner_Fixture\nDEVBOX_WANT_TOKENS=2\nDEVBOX_MIN_TOKENS=1\nDEVBOX_SETUP=:\n' \
  >"$CO/.devbox/config.env"
printf 'verify -- echo LOCAL GATE RAN\n' >"$CO/.devbox/steps"
STATE="$CO/.devbox/rented"
ENVF="$CO/.devbox.env"
write_env() { printf '%s\n' "$@" >"$ENVF"; }
reset_api() { rm -rf "$API" "$STATE"; mkdir -p "$API"; : >"$ARGV_LOG"; : >"$SSH_LOG"; }
devbox() {
  rc=0
  out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
    DEVBOX_HETZNER_POLL_SECONDS=0 DEVBOX_HETZNER_READY_SECONDS="${READY:-30}" bash "$TREE/client/bin/devbox" "$@" 2>&1)" || rc=$?
}
# A run against a server whose ssh refuses the gate password.
devbox_refused() {
  rc=0
  out="$(cd "$CO" && env PATH="$TMP/refused:$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
    DEVBOX_HETZNER_POLL_SECONDS=0 DEVBOX_HETZNER_READY_SECONDS="${READY:-0}" bash "$TREE/client/bin/devbox" "$@" 2>&1)" || rc=$?
}
calls() { cat "$API/calls" 2>/dev/null; }
record() { jq -r "$1" "$STATE/hz1/record.json" 2>/dev/null; }
# The value of KEY in the fixture .devbox.env.
env_value() { sed -n "s/^$1=//p" "$ENVF"; }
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
  # shellcheck disable=SC2034  # read by rented_vm_name in the sourced core
  RENTED_PROJECT="$(rented_project_word 'My_App.v2')" RENTED_TARGET=hz1
  assert_eq my-app-v2 "$RENTED_PROJECT" "the project word is lowercase, with a dash for every other character"
  name="$(hetzner_name)"
  assert_ok "a server name is devbox-<project>-<target>-<4 hex>" test "${name%-*}" = devbox-my-app-v2-hz1
  assert_ok "and passes the ownership check" hetzner_owner_name "$name"
  assert_eq hz "$(hetzner_short)" "the target word of a Hetzner server is hz"
  # shellcheck disable=SC2034  # read by rented_vm_name in the sourced core
  RENTED_PROJECT="$(printf 'p%.0s' {1..80})"
  name="$(hetzner_name)"
  assert_ok "a long project is cut so the name fits a 63-character hostname label" test "${#name}" -eq 63
  assert_ok "and the cut name passes the ownership check" hetzner_owner_name "$name"
  assert_ok "a server an older client named after the laptop is still a name of ours" \
    hetzner_owner_name devbox-hz-dev-lapt-0123456789-0123456789abcdef
  assert_fail "another provider's name is not owned" hetzner_owner_name devbox-cpu-dev-lapt-0123456789-0123456789abcdef
  assert_eq "my-app" "$(hetzner_label_value -my-app-)" "a label value starts and ends with a letter or a digit"
  assert_eq vm "$(hetzner_mode)" "the Hetzner adapter declares the vm mode"
  unset DEVBOX_HETZNER_READY_SECONDS
  # shellcheck disable=SC2034  # read by hetzner_settings in the sourced adapter, which the linter does not follow here
  HCLOUD_TOKEN="$TOKEN"
  hetzner_settings
  assert_eq 660 "$RENTED_READY" "the ready wait is 660 s when DEVBOX_HETZNER_READY_SECONDS is unset"
  assert_eq 32768 "$(hetzner_user_data_max)" "Hetzner's user-data limit is 32 KiB"
  assert_ok "a server with this laptop's owner label is ours" \
    hetzner_owned "{\"server\":{\"name\":\"x\",\"labels\":{\"devbox\":\"rented\",\"devbox-owner\":\"$OWNER\"}}}" devbox-p-hz1-abcd
  assert_fail "a server with another owner label is not" \
    hetzner_owned '{"server":{"name":"devbox-p-hz1-abcd","labels":{"devbox":"rented","devbox-owner":"0000000000"}}}' devbox-p-hz1-abcd
  printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED" >"$TMP/sub.counts"
)
read -r sub_run sub_failed <"$TMP/sub.counts"
TESTS_RUN=$((TESTS_RUN + sub_run)); TESTS_FAILED=$((TESTS_FAILED + sub_failed))
assert_fail "no client file names a devbox=workspace snapshot" grep -rqE 'devbox(=|%3D)workspace' "$REPO/client"

# ── devbox rent up hetzner ───────────────────────────────────────────────────
reset_api
write_env "HCLOUD_TOKEN=$TOKEN" "DEVBOX_GATE_PASSWORD=$FLEET_PW" DEVBOX_HETZNER_IDLE_SECONDS=900
devbox rent up hetzner
assert_eq 0 "$rc" "devbox rent up hetzner makes one ready server"
assert_ok "and names it as target hz1" contains "hz1: ==> Hetzner server 701 at 203.0.113.1: ready as target hz1" "$out"
assert_eq "$TYPE_READS
POST /servers" "$(calls | grep -v '^GET /servers/')" "the API is asked for each type's disk, then for one server"
assert_fail "and never for a snapshot" grep -q '/images' "$API/calls"
REQ="$API/request-701.json"
assert_eq "debian-13 cx43 nbg1 rented" "$(jq -r '[.image, .server_type, .location, .labels.devbox] | join(" ")' "$REQ")" \
  "from Hetzner's debian-13 image, with the first type of the default list and the default location"
assert_eq "hetzner-fixture $OWNER" "$(jq -r '.labels["devbox-project"] + " " + .labels["devbox-owner"]' "$REQ")" \
  "the labels name the project and the owner hash"
NAME="$(jq -r .name "$REQ")"
assert_ok "the name is devbox-<project>-<target>-<4 hex>" test "${NAME%-*}" = devbox-hetzner-fixture-hz1
assert_fail "and holds no laptop name" contains "$LABEL" "$NAME"
assert_eq "cx43" "$(record .serverType)" "the record names the type that was created"
assert_eq "$RELEASE_LINE" "$(record .release)" "and the release the server installs"
assert_eq "hetzner hz1 $OWNER hetzner-fixture null" "$(record '"\(.provider) \(.target) \(.owner) \(.project) \(.maxUntil)"')" \
  "and the provider, the target, the owner, the project and no lifetime"
assert_eq "$ENVF" "$(record '.envFiles | join(" ")')" "and the .devbox.env that names it"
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
PW="$(env_value DEVBOX_TARGET_HZ1_PASSWORD)"
assert_ok "the server's password is at least 32 characters" test "${#PW}" -ge 32
assert_eq "devbox-gate:$PW" "$(wf /etc/devbox/rented/gate-password)" "chpasswd gets the password of the .devbox.env line"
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
  "$(jq -r '[.write_files[].path] | sort | join(" ")' <<<"$CONFIG_JSON")" "and the user data writes no other file, no max-until with no --hours"
# GHCR serves the public release image with no login, so nothing in the request
# may carry one: a credential in the user data would be readable on the VM.
assert_fail "no registry credential travels in the request" grep -qiE 'docker login|"auths"|ghp_|github_token|registry' "$REQ"
assert_eq "$IMAGE" "$(wf /etc/devbox/rented/release-line | cut -d' ' -f3)" "the VM pulls the image by its digest"
(umask 077; jq -r '.ssh_keys.ed25519_private' <<<"$CONFIG_JSON" >"$TMP/ud-hostkey")
PIN_HZ="$(ssh-keygen -lf "$TMP/ud-hostkey" | cut -d' ' -f2)"
assert_eq "$PIN_HZ" "$(record '.hostKey')" "the record's pin is the fingerprint of the key the server received"
assert_eq "$PIN_HZ" "$(env_value DEVBOX_TARGET_HZ1_HOSTKEY)" "and so is the pin of its .devbox.env line"
assert_eq "true []" "$(jq -c '[.ssh_deletekeys, .ssh_genkeytypes] | .[]' <<<"$CONFIG_JSON" | tr '\n' ' ' | sed 's/ $//')" \
  "and cloud-init deletes the image's keys and makes no other, so no other host key answers"
UD_KEY_LINE="$(sed -n 2p "$TMP/ud-hostkey")"
rm -f "$TMP/ud-hostkey"
assert_fail "the private host key never reaches a curl argv" grep -qF "$UD_KEY_LINE" "$ARGV_LOG"
assert_fail "or an ssh argv" grep -qF "$UD_KEY_LINE" "$SSH_LOG"
assert_ok "ssh refuses any other key, even at the first contact" grep -q "StrictHostKeyChecking=yes" "$SSH_LOG"
assert_ok "with the rental's own known_hosts" grep -qF "UserKnownHostsFile=$STATE/hz1/known_hosts" "$SSH_LOG"
assert_eq "$PW" "$(sort -u "$API/passwords")" "ssh logs in with the server's password, never the fleet's"
assert_fail "HCLOUD_TOKEN never reaches a curl argv" grep -qF "$TOKEN" "$ARGV_LOG"
assert_fail "or an ssh argv" grep -qF "$TOKEN" "$SSH_LOG"
assert_ok "it reaches curl in a header file" grep -qF "Bearer $TOKEN" "$API/headers"
assert_fail "no password reaches the output" contains "$PW" "$out"
assert_eq "hz1 203.0.113.1" "$(env_value DEVBOX_TARGETS) $(env_value DEVBOX_TARGET_HZ1)" ".devbox.env lists hz1 at the server's address"
assert_eq "$TOKEN" "$(env_value HCLOUD_TOKEN)" "and keeps its other lines"
assert_eq "600" "$(stat -c %a "$ENVF")" "at mode 0600"
assert_eq "record.json" "$(find "$STATE/hz1" -type f ! -name '*.lock' -printf '%f\n' | sort | tr '\n' ' ' | sed 's/ $//')" \
  "the rental's folder keeps its record alone: no password, no key and no request stays"
assert_eq "*" "$(cat "$STATE/.gitignore")" "git ignores the state folder"
assert_eq "700" "$(stat -c %a "$STATE")" "which is mode 0700"
assert_eq "701 203.0.113.1 false" "$(record '[.id, .ip, .deleted // false] | map(tostring) | join(" ")')" "the record names the server"

# ── status and down ──────────────────────────────────────────────────────────
devbox rent status
assert_eq 0 "$rc" "devbox rent status exits 0"
assert_ok "and names the target, the provider, the state and the address" \
  test -n "$(grep -E '^hz1 +hetzner +running +203\.0\.113\.1 +0h00m$' <<<"$out")"
: >"$API/calls"
devbox rent down hz1
assert_eq 0 "$rc" "devbox rent down hz1 exits 0"
assert_eq "GET /servers/701
DELETE /servers/701
GET /servers/701" "$(calls)" "an ownership read, the delete, then a not-found read"
assert_ok "and the run names the deletion" contains "==> Hetzner server deleted: 701" "$out"
assert_fail "the record is gone" test -e "$STATE/hz1"
assert_fail "and so are the lines of hz1" grep -q 'HZ1\|^DEVBOX_TARGETS=' "$ENVF"
assert_eq "$TOKEN" "$(env_value HCLOUD_TOKEN)" "while the token stays"
devbox rent down hz1
assert_eq 2 "$rc" "a second down names no rental"
assert_ok "and says how to list them" contains "no rental of this project is named 'hz1'" "$out"

devbox rent up hetzner
touch "$API/stuck"
: >"$API/calls"
devbox rent down hz1
assert_eq 1 "$rc" "a delete that the API never confirms fails"
assert_ok "and says so" contains "deletion not yet confirmed; retry devbox rent down hz1" "$out"
assert_eq false "$(record '.deleted // false')" "and the record is not marked deleted"
assert_eq hz1 "$(env_value DEVBOX_TARGETS)" "and the lines stay"
rm -f "$API/stuck"
devbox rent down hz1
assert_eq 0 "$rc" "a later down confirms it"
assert_fail "and removes the record" test -e "$STATE/hz1"

# A server that deleted itself: status reads it gone and removes its lines.
devbox rent up hetzner
gone_id="$(cat "$API/next")"
touch "$API/deleted-$gone_id"
devbox rent status
assert_eq 0 "$rc" "status of a server that deleted itself exits 0"
assert_ok "and says it is gone" contains "==> hz1: hetzner reads its VM $gone_id gone; removing its lines and its record" "$out"
assert_fail "its folder is gone" test -e "$STATE/hz1"
assert_eq "" "$(env_value DEVBOX_TARGETS)" "and so are its lines"

# ── the lifetime ─────────────────────────────────────────────────────────────
reset_api
now="$(date +%s)"
devbox rent up hetzner --hours 2
assert_eq 0 "$rc" "--hours 2 rents a server"
UNTIL="$(jq -r '.user_data' "$API/request-701.json" | sed 1d | jq -r '.write_files[] | select(.path == "/etc/devbox/rented/max-until") | .content')"
assert_ok "whose user data names max-until two hours from now" test "$UNTIL" -ge $((now + 7200)) -a "$UNTIL" -le $((now + 7260))
assert_eq "$UNTIL" "$(record .maxUntil)" "and the record keeps it"
devbox rent down hz1
devbox rent up hetzner --hours 0
assert_eq 2 "$rc" "--hours 0 is refused"
assert_eq "" "$(calls | grep POST | sed -n 2p)" "with no create"

# ── the release of this client's tree ────────────────────────────────────────
# A tree with no DEVBOX_COMMIT names no release for a server to install: a
# devbox checkout run as a client is the common case. It is refused before any
# API call, so nothing bills.
reset_api
mv "$TREE/DEVBOX_COMMIT" "$TMP/DEVBOX_COMMIT.keep"
devbox rent up hetzner
assert_eq 2 "$rc" "a client tree with no DEVBOX_COMMIT refuses the rental"
assert_ok "and names the file" contains "devbox hetzner: this client has no DEVBOX_COMMIT in $TREE" "$out"
assert_ok "and the repair" contains "install a released client" "$out"
assert_eq "" "$(calls)" "before any API call"
assert_eq "" "$(find "$STATE" -mindepth 1 -type d 2>/dev/null)" "and writes no rental folder"
printf 'not-a-sha\n' >"$TREE/DEVBOX_COMMIT"
devbox rent up hetzner
assert_eq 2 "$rc" "a DEVBOX_COMMIT that is not a 40-hex sha is refused"
mv "$TMP/DEVBOX_COMMIT.keep" "$TREE/DEVBOX_COMMIT"
mv "$TREE/release.image" "$TMP/release.image.keep"
devbox rent up hetzner
assert_eq 2 "$rc" "a client tree with no release.image refuses the rental"
assert_ok "and names the file" contains "this client has no release.image in $TREE" "$out"
assert_eq "" "$(calls)" "before any API call"
printf 'ghcr.io/launchwrighthq/devbox-workspace:latest %s\n' "$IMAGE_KEY" >"$TREE/release.image"
devbox rent up hetzner
assert_eq 2 "$rc" "an image named by a tag, not a digest, is refused"
mv "$TMP/release.image.keep" "$TREE/release.image"

# ── a rental gone before it became ready ─────────────────────────────────────
# A failed boot step deletes the server at once, and its gate password was never
# set. The wait reads the API as well as the gate, so the run ends on the
# not-found read rather than at the end of the ready time.
reset_api
touch "$API/boot-fails"
READY=30 devbox_refused rent up hetzner
assert_eq 3 "$rc" "a server gone before it became ready fails the run with 3"
assert_ok "and says the install failed on the server" \
  contains "devbox hetzner: Hetzner server 701 was deleted before it became ready: the install of devbox v$VER failed on the server" "$out"
assert_ok "and names the reproduction" contains "'./deploy <target>' of v$VER on a VM reproduces the failure" "$out"
assert_fail "without waiting out the ready time" contains "did not become ready in" "$out"
assert_fail "and no delete is sent for a server that is gone" grep -q '^DELETE' "$API/calls"
assert_fail "its folder is gone" test -e "$STATE/hz1"
assert_eq "" "$(env_value DEVBOX_TARGETS)" "and no line names it"

# ── refusals ─────────────────────────────────────────────────────────────────
reset_api
touch "$API/refuse-token"
devbox rent up hetzner
assert_eq 1 "$rc" "a token the API refuses fails the run"
assert_ok "and names the HTTP status and the error code" contains "devbox hetzner: GET /server_types: HTTP 401 (unauthorized)" "$out"
assert_fail "and never the response body" contains "secret detail" "$out"
assert_eq "GET /server_types" "$(calls)" "before any create"
assert_fail "and leaves no record of an uncertain create" test -e "$STATE/hz1"

reset_api
: >"$API/passwords"
devbox_refused rent up hetzner
assert_eq 3 "$rc" "a server that never takes its gate password fails the run with 3"
assert_ok "and names the wait" contains "did not become ready in 0s" "$out"
assert_ok "the server this run created is deleted" grep -q 'DELETE /servers/701' "$API/calls"
assert_fail "and that delete is confirmed, so its folder is gone" test -e "$STATE/hz1"

# A server whose sshd takes the password and whose gate then stalls is not
# ready. The wait set its probe limit in front of the function call, so the
# test of timeout's own status read the global empty limit, a killed probe was
# taken as an answer, and the server was announced ready.
reset_api
rc=0
out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
  FAKE_STALL=203.0.113.1 FAKE_STALL_VERB=probe DEVBOX_PROBE_ANSWER_SECONDS=1 \
  DEVBOX_HETZNER_POLL_SECONDS=0 DEVBOX_HETZNER_READY_SECONDS=2 bash "$TREE/client/bin/devbox" rent up hetzner 2>&1)" || rc=$?
assert_eq 3 "$rc" "a server whose probe stalls after the login fails the run with 3"
assert_ok "and names the wait and the probe" contains "did not become ready in 2s: its probe gave no answer" "$out"
assert_fail "it is never announced ready" contains ": ready" "$out"
assert_ok "and the server this run created is deleted" grep -q 'DELETE /servers/701' "$API/calls"

reset_api
write_env DEVBOX_TARGETS=lan1 DEVBOX_TARGET_LAN1=lan1.invalid "DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN" "DEVBOX_GATE_PASSWORD=$FLEET_PW"
devbox rent up hetzner
assert_eq 2 "$rc" "devbox rent up hetzner with no HCLOUD_TOKEN is refused"
assert_ok "and the refusal names the key" contains "set HCLOUD_TOKEN in $ENVF" "$out"
assert_eq "" "$(calls)" "with no API call"
write_env "HCLOUD_TOKEN=$TOKEN" DEVBOX_HETZNER_IDLE_SECONDS=28801
devbox rent up hetzner
assert_eq 2 "$rc" "an idle time over 8 hours is refused"
write_env "HCLOUD_TOKEN=$TOKEN" "DEVBOX_HETZNER_SERVER_TYPE=ccx43;id"
devbox rent up hetzner
assert_eq 2 "$rc" "a server type that is not a name is refused"
assert_eq "" "$(calls)" "and reaches no API call"
write_env "HCLOUD_TOKEN=$TOKEN" "DEVBOX_HETZNER_SERVER_TYPE=cx43,,ccx43"
devbox rent up hetzner
assert_eq 2 "$rc" "a list with an empty element is refused"
write_env "HCLOUD_TOKEN=$TOKEN" "DEVBOX_HETZNER_SERVER_TYPE=cx43,ccx43;id"
devbox rent up hetzner
assert_eq 2 "$rc" "every element of the list is checked, the last one too"
assert_ok "and the refusal names the list form" contains "is not a comma-separated list of Hetzner server types" "$out"
assert_eq "" "$(calls)" "and reaches no API call"

# ── the server type list ─────────────────────────────────────────────────────
# Hetzner answers a create with HTTP 412 resource_unavailable when a type has no
# capacity in the location. The client then tries the next type of the list.
reset_api
write_env "HCLOUD_TOKEN=$TOKEN"
printf 'cx43\n' >"$API/unavailable"
devbox rent up hetzner
assert_eq 0 "$rc" "a type with no capacity passes the rental to the next type"
assert_eq "cx43
ccx33" "$(cat "$API/tried")" "the default list is tried in its order"
assert_ok "the move is said in one line" \
  contains "==> Hetzner server type cx43 has no capacity in nbg1 (HTTP 412 resource_unavailable); trying ccx33" "$out"
assert_fail "with no error line from the API call" contains "HTTP 412 (resource_unavailable)" "$out"
assert_eq "ccx33 ccx33 0.06" "$(jq -r .server_type "$API/request-701.json") $(record '"\(.serverType) \(.hourly)"')" \
  "the server, the record and its price are the type that was created"
devbox rent down hz1

# A type whose disk cannot hold the release image and a 40 GB margin is skipped
# before any create is sent for it: the server would fail its pull after it
# billed for the boot.
reset_api
set_image 150
devbox rent up hetzner
assert_eq 0 "$rc" "a type whose disk is smaller than the image and its margin is skipped"
assert_eq "ccx33" "$(cat "$API/tried")" "and no create is sent for it"
assert_ok "the skip is said in one line" \
  contains "==> Hetzner server type cx43 skipped: its 160 GB disk is smaller than the 190 GB the release image and a workspace need" "$out"
devbox rent down hz1

# A release.image with no size on disk checks the margin alone, and says so.
reset_api
set_image
devbox rent up hetzner
assert_eq 0 "$rc" "a release.image with no size on disk still rents"
assert_ok "and says the disk check covers the margin alone" \
  contains "==> release.image names no size on disk for the workspace image; each type's disk is checked against the 40 GB margin alone" "$out"
devbox rent down hz1

# Every type refused: no server exists, and the message names each type and its reason.
reset_api
set_image 250
printf 'ccx43\n' >"$API/unavailable"
devbox rent up hetzner
assert_eq 1 "$rc" "a list whose every type is refused fails the run"
assert_ok "and names each type and its reason" \
  contains "devbox hetzner: no type of DEVBOX_HETZNER_SERVER_TYPE could be created in nbg1: cx43: a 160 GB disk, smaller than the 290 GB the release image needs; ccx33: a 240 GB disk, smaller than the 290 GB the release image needs; ccx43: no capacity in nbg1" "$out"
assert_eq "ccx43" "$(cat "$API/tried")" "one create was sent, for the one type that holds the image"
assert_fail "no delete is sent for a server that was never created" grep -q '^DELETE' "$API/calls"
assert_fail "and no folder is left" test -e "$STATE/hz1"

reset_api
set_image 400
devbox rent up hetzner
assert_eq 2 "$rc" "a list with no type that holds the release image is a setting, refused with 2"
assert_ok "and names the key" contains "devbox hetzner: no type of DEVBOX_HETZNER_SERVER_TYPE can hold the release image" "$out"
assert_eq "" "$(cat "$API/tried" 2>/dev/null)" "and no create is sent"
set_image 7

reset_api
write_env "HCLOUD_TOKEN=$TOKEN" "DEVBOX_HETZNER_SERVER_TYPE=cx99,ccx43"
devbox rent up hetzner
assert_eq 0 "$rc" "a type Hetzner does not list is skipped"
assert_ok "with a line that names it" contains "==> Hetzner server type cx99 skipped: Hetzner lists no such type" "$out"
assert_eq "ccx43" "$(record .serverType)" "and the next type is created"
devbox rent down hz1

# Any other refusal of a create stops the rental, as with one type.
reset_api
write_env "HCLOUD_TOKEN=$TOKEN"
printf 'cx43\n' >"$API/unavailable"
touch "$API/refuse-create"
devbox rent up hetzner
assert_eq 1 "$rc" "a create refused for another reason stops the rental"
assert_ok "and names the API's answer" contains "devbox hetzner: POST /servers: HTTP 422 (invalid_input)" "$out"
assert_eq "cx43
ccx33" "$(cat "$API/tried")" "and tries no type after it"

# ── the project's rental lock ────────────────────────────────────────────────
# Two runs of `devbox rent up` must not pick one name: the second waits on the
# lock, and gives up after DEVBOX_HETZNER_LOCK_SECONDS (900 by default).
reset_api
mkdir -p "$STATE"
exec 9>>"$STATE/lock"
flock -x 9
DEVBOX_HETZNER_LOCK_SECONDS=1 devbox rent up hetzner
assert_eq 4 "$rc" "a lock that another run holds fails the run with 4"
assert_ok "and names the wait" contains "held $STATE/lock for 1s; nothing changed" "$out"
assert_eq "" "$(calls)" "and makes no API call"
exec 9>&-
devbox rent up hetzner
assert_eq 0 "$rc" "once the other run lets go, the run creates the server"
devbox rent down hz1

# ── the removed command ──────────────────────────────────────────────────────
devbox hetzner up
assert_eq 2 "$rc" "devbox hetzner is no command"
assert_ok "and the refusal names devbox rent" contains "Run 'devbox rent up hetzner'" "$out"
assert_fail "and no file of the client is devbox-hetzner" test -e "$REPO/client/libexec/devbox-hetzner"
printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
