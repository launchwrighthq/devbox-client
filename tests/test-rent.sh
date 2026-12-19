#!/bin/bash
# `devbox rent`: the rentals of a project, against a Hetzner API and servers
# that do not exist. tests/test-hetzner.sh and tests/test-digitalocean.sh prove
# one VM of each adapter; this file proves what the command adds over them.
#
# Several VMs made in parallel, one of which fails its boot; each ready VM
# written as a target into the project's .devbox.env and into the file of a
# second project; a target name another file already holds left alone; two
# `up` runs at once picking two names under the project's rental lock; the
# state of a VM outliving the worktree that rented it; `status` and `down`
# removing the lines of a VM from every file that names it; the record an older
# client kept in a worktree's git dir listed and deleted; and the RunPod
# refusals, the pod gate among them.
#
# The fake curl and ssh play the Hetzner API and the servers' gate accounts.
# Addresses are in 203.0.113.0/24 and 192.0.2.0/24, the ranges RFC 5737
# reserves for documentation.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=tests/gate-stub-hold.sh
source ./gate-stub-hold.sh
command -v jq >/dev/null || { echo 'install jq to test devbox rent' >&2; exit 1; }
REPO="$(cd .. && pwd)"
LIB="$REPO/lib/devbox-lib.sh"
# shellcheck source=lib/devbox-lib.sh
source "$LIB"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
# shellcheck disable=SC2119  # no argument: it reads the default machine-id files, as the client does
OWNER="$(printf '%s' "$(devbox_machine_id)" | sha256sum | cut -c1-10)"
LABEL="$(devbox_machine_label)"

TOKEN=fixtureHcloudToken0123456789
API="$TMP/api"
ARGV_LOG="$TMP/argv.log"
export API ARGV_LOG
FAKE_VERSION="$DEVBOX_PROTOCOL_VERSION $(sha256sum <"$LIB" | cut -d' ' -f1)"
export FAKE_VERSION
mkdir -p "$TMP/bin" "$TMP/fakehome" "$TMP/run" "$API"

# ── the client tree ──────────────────────────────────────────────────────────
TREE="$TMP/client-tree"
mkdir -p "$TREE/server/bin"
cp -R "$REPO/client" "$REPO/lib" "$REPO/VERSION" "$TREE/"
cp "$REPO/server/bin/devbox-vm-runtime" "$REPO/server/bin/devbox-rented-idle" "$REPO/server/bin/devbox-runpod-runtime" "$TREE/server/bin/"
printf '0123456789abcdef0123456789abcdef01234567\n' >"$TREE/DEVBOX_COMMIT"
printf 'ghcr.io/launchwrighthq/devbox-workspace@sha256:%s %s 7\n' "$(printf 'a%.0s' {1..64})" "$(printf 'b%.0s' {1..64})" \
  >"$TREE/release.image"

# ── the fake API ─────────────────────────────────────────────────────────────
#
# A server's id starts at 701 and its address is 203.0.113.<id - 700>. A file
# $API/boot-fails-<target> plays a server of that target whose install failed:
# its runtime deleted it at once, so every read after the create is not found.
cat >"$TMP/bin/curl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$ARGV_LOG"
method=GET; out=/dev/stdout; body=""; url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --request) method="$2"; shift 2 ;;
    --output) out="$2"; shift 2 ;;
    --header) shift 2 ;;
    --data-binary) body="$(cat "${2#@}")"; shift 2 ;;
    --write-out|--connect-timeout|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
path="${url#https://api.hetzner.cloud/v1}"
printf '%s %s\n' "$method" "${path%%\?*}" >>"$API/calls"
answer() { printf '%s' "$1" >"$out"; }
if [ "$path" = "$url" ]; then answer '{"error":{"code":"unexpected_call"}}'; printf 500; exit 0; fi
server() {
  jq -nc --argjson id "$1" --arg name "$(cat "$API/name-$1")" --arg ip "203.0.113.$(( $1 - 700 ))" \
    --argjson labels "$(cat "$API/labels-$1")" \
    '{server: {id: $id, name: $name, status: "running", labels: $labels, public_net: {ipv4: {ip: $ip}},
      server_type: {name: "cx43", prices: [{location: "nbg1", price_hourly: {gross: "0.02"}}]}}}'
}
code=200
case "$method $path" in
  "GET /server_types?name="*) answer "{\"server_types\":[{\"name\":\"${path#*name=}\",\"disk\":160}]}" ;;
  "POST /servers")
    exec 7>"$API/id.lock"; flock 7
    id=$(( $(cat "$API/next" 2>/dev/null || echo 700) + 1 )); echo "$id" >"$API/next"
    exec 7>&-
    printf '%s' "$body" >"$API/request-$id.json"
    jq -r .name <<<"$body" >"$API/name-$id"
    jq -c .labels <<<"$body" >"$API/labels-$id"
    for f in "$API"/boot-fails-*; do
      [ -e "$f" ] || continue
      case "$(cat "$API/name-$id")" in *"-${f##*/boot-fails-}-"*) touch "$API/deleted-$id" ;; esac
    done
    code=201; answer "$(server "$id")" ;;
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
    touch "$API/deleted-${path#/servers/}"
    answer '{"action":{"id":1}}' ;;
  *) code=500; answer '{"error":{"code":"unexpected_call"}}' ;;
esac
printf '%s' "$code"
STUB

# ── the fake servers ─────────────────────────────────────────────────────────
# Each login waits FAKE_OPEN_SLEEP seconds, so a run that made its VMs one
# after another takes that long once per VM. A server the API reads deleted
# never set its password, so its login is refused.
{
  printf '#!/bin/bash\n'
  cat <<'PRE'
case " $* " in *" -f -N "*)
  for a in "$@"; do case "$a" in devbox-gate@203.0.113.*) host="${a##*.}" ;; esac; done
  if [ -e "$API/deleted-$((700 + ${host:-0}))" ] || [ -e "$API/refuse-all" ]; then
    echo "devbox-gate@x: Permission denied (password)." >&2; exit 255
  fi
  # $API/one-ready: the first server that logs in is ready, every other one
  # refuses its password, as a server whose install still runs does.
  if [ -e "$API/one-ready" ]; then
    exec 8>>"$API/one-ready.lock"; flock 8
    [ -s "$API/one-ready" ] || echo "${host:-0}" >"$API/one-ready"
    exec 8>&-
    if [ "$(cat "$API/one-ready")" != "${host:-0}" ]; then
      echo "devbox-gate@x: Permission denied (password)." >&2; exit 255
    fi
  fi
  printf '%s\n' "${DEVBOX_GATE_PASSWORD-}" >>"$API/passwords"
  sleep "${FAKE_OPEN_SLEEP:-0}" ;;
esac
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

# ── two projects ─────────────────────────────────────────────────────────────
# A project with one commit, so a linked worktree of it holds its config.
make_project() {
  mkdir -p "$1/.devbox"
  git -C "$1" init -q >/dev/null 2>&1
  printf 'DEVBOX_PROJECT=%s\nDEVBOX_WANT_TOKENS=2\nDEVBOX_MIN_TOKENS=1\nDEVBOX_SETUP=:\n' "$2" >"$1/.devbox/config.env"
  printf 'verify -- echo LOCAL GATE RAN\n' >"$1/.devbox/steps"
  printf '.devbox.env\n' >"$1/.gitignore"
  git -C "$1" add .devbox .gitignore
  git -C "$1" -c user.name=fixture -c user.email=fixture@example.invalid commit -q -m fixture
}
make_project "$TMP/app" App_One
make_project "$TMP/other" other-project
CO="$(git -C "$TMP/app" rev-parse --show-toplevel)"
OTHER="$(git -C "$TMP/other" rev-parse --show-toplevel)"
STATE="$CO/.devbox/rented"
ENVF="$CO/.devbox.env"
OENV="$OTHER/.devbox.env"
printf 'HCLOUD_TOKEN=%s\nRUNPOD_KEY=fixtureRunpodKey0123456789\n' "$TOKEN" >"$ENVF"  # a fake fixture: gitleaks:allow
# `devbox` in $IN, the main checkout when unset, at the umask most shells have:
# the client must make its own files private.
devbox() {
  rc=0
  out="$(cd "${IN:-$CO}" && umask 022 && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
    DEVBOX_HETZNER_POLL_SECONDS=0 DEVBOX_HETZNER_READY_SECONDS=30 bash "$TREE/client/bin/devbox" "$@" 2>&1)" || rc=$?
}
calls() { cat "$API/calls" 2>/dev/null; }
value_in() { sed -n "s/^$2=//p" "$1"; }
id_of() { jq -r .id "$STATE/$1/record.json"; }

# ── three VMs in parallel, one of which fails its boot ───────────────────────
touch "$API/boot-fails-hz2"
start=$SECONDS
FAKE_OPEN_SLEEP=2 devbox rent up hetzner --count 3 --into "$OTHER"
took=$((SECONDS - start))
assert_eq 0 "$rc" "three VMs of which two become ready: the run exits 0"
assert_ok "it names the three targets" contains "==> renting 3 Hetzner servers for App_One: hz1 hz2 hz3" "$out"
assert_ok "and says how many are ready" contains "==> 2 of 3 ready" "$out"
assert_ok "and names the one that failed its boot" contains "hz2: devbox hetzner: Hetzner server" "$out"
assert_ok "with no VM of it left" contains "devbox rent: hz2 did not become ready (exit 3), and no VM of it is left" "$out"
assert_eq 3 "$(grep -c '^POST /servers' "$API/calls")" "three creates were sent"
assert_ok "in parallel: three logins of 2 s each took less than 6 s ($took s)" test "$took" -lt 6
assert_eq "hz1 hz3" "$(find "$STATE" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort | tr '\n' ' ' | sed 's/ $//')" \
  "the state folder holds the two ready VMs"
assert_eq "hz1,hz3" "$(value_in "$ENVF" DEVBOX_TARGETS)" "the project's .devbox.env lists both"
assert_eq "hz1,hz3" "$(value_in "$OENV" DEVBOX_TARGETS)" "and so does the file of the --into project, which it created"
assert_eq "600 600" "$(stat -c %a "$ENVF") $(stat -c %a "$OENV")" "both at mode 0600"
assert_eq "$TOKEN" "$(value_in "$ENVF" HCLOUD_TOKEN)" "the project's file keeps its token"
assert_eq "" "$(value_in "$OENV" HCLOUD_TOKEN)" "and the other project's file receives none"
for t in hz1 hz3; do
  T="${t^^}"
  pw="$(value_in "$ENVF" "DEVBOX_TARGET_${T}_PASSWORD")"
  assert_eq "$pw" "$(value_in "$OENV" "DEVBOX_TARGET_${T}_PASSWORD")" "$t has one password in both files"
  assert_fail "and it never reaches the output" contains "$pw" "$out"
  assert_eq "$(value_in "$ENVF" "DEVBOX_TARGET_$T") $(value_in "$ENVF" "DEVBOX_TARGET_${T}_HOSTKEY")" \
    "$(jq -r '"\(.ip) \(.hostKey)"' "$STATE/$t/record.json")" "$t's address and pin are its record's"
  assert_eq "$ENVF $OENV" "$(jq -r '.envFiles | sort | join(" ")' "$STATE/$t/record.json")" "$t's record names both files"
  assert_fail "and its folder holds no gate password" test -e "$STATE/$t/gate-password"
done
assert_eq "$(sort -u <<<"$(value_in "$ENVF" DEVBOX_TARGET_HZ1_PASSWORD)
$(value_in "$ENVF" DEVBOX_TARGET_HZ3_PASSWORD)" | sort)" "$(grep . "$API/passwords" | sort -u)" \
  "each server took a login with its own password alone"
for f in "$API"/request-*.json; do
  name="$(jq -r .name "$f")"
  assert_ok "$name names the project and its target" test -n "$(grep -E '^devbox-app-one-hz[123]-[0-9a-f]{4}$' <<<"$name")"
  assert_fail "and holds no laptop name" contains "$LABEL" "$name"
  assert_eq "rented app-one $OWNER" "$(jq -r '[.labels.devbox, .labels["devbox-project"], .labels["devbox-owner"]] | join(" ")' "$f")" \
    "and carries the devbox, project and owner labels"
done
assert_eq "" "$(git -C "$CO" status --porcelain --ignored=no)" "git sees no file of the state folder"
assert_ok "because the folder ignores itself" grep -qx '\*' "$STATE/.gitignore"
OSTATE="$OTHER/.devbox/rented"
for t in hz1 hz3; do
  assert_eq "$STATE" "$(cat "$OSTATE/$t/link")" "the other project's state folder links $t to this project's record"
  assert_eq "$OSTATE/$t" "$(jq -r '.links | join(" ")' "$STATE/$t/record.json")" "and $t's record names that link"
done
assert_fail "no link is left for the VM that failed its boot" test -e "$OSTATE/hz2"
assert_eq "" "$(git -C "$OTHER" status --porcelain --ignored=no)" "git in the other project sees no link file"
assert_ok "the project's rental lock exists" test -f "$STATE/lock"
assert_eq "" "$(find "$STATE" "$OSTATE" -type f ! -perm 600)" "every file of both state folders is mode 0600 under umask 022"
assert_eq "16" "$(jq -r '.tokenPrint | length' "$STATE/hz1/record.json")" "the record keeps a 16-hex print of the token that rented it"
assert_fail "and never the token" grep -qF "$TOKEN" "$STATE/hz1/record.json"
rm -f "$API/boot-fails-hz2"

# ── a target name another file holds ────────────────────────────────────────
# The other project lists a deployed host it calls hz2. A VM named hz2 would
# give that file a second set of hz2 lines, so the next name is taken.
sed -i 's/^DEVBOX_TARGETS=.*/&,hz2/' "$OENV"
printf 'DEVBOX_TARGET_HZ2=192.0.2.10\nDEVBOX_TARGET_HZ2_HOSTKEY=%s\nDEVBOX_TARGET_HZ2_PASSWORD=fixture-deployed-password\n' "$GATE_STUB_PIN" >>"$OENV"
devbox rent up hetzner --into "$OTHER"
assert_eq 0 "$rc" "a VM rented for both projects again"
assert_ok "is named hz4: hz1 and hz3 rent, and the other project names hz2" test -d "$STATE/hz4"
assert_eq "hz1,hz3,hz4" "$(value_in "$ENVF" DEVBOX_TARGETS)" "the project lists hz4"
assert_eq "hz1,hz3,hz2,hz4" "$(value_in "$OENV" DEVBOX_TARGETS)" "the other project lists it after its own hz2"
assert_eq "192.0.2.10" "$(value_in "$OENV" DEVBOX_TARGET_HZ2)" "whose lines stay as they were"

# ── two up runs at once ──────────────────────────────────────────────────────
for n in 1 2; do
  (cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
    DEVBOX_HETZNER_POLL_SECONDS=0 DEVBOX_HETZNER_READY_SECONDS=30 bash "$TREE/client/bin/devbox" rent up hetzner \
    >"$TMP/both.$n" 2>&1; echo "$?" >"$TMP/both.$n.rc") &
done
wait
assert_eq "0 0" "$(cat "$TMP/both.1.rc") $(cat "$TMP/both.2.rc")" "two up runs at once both succeed"
assert_eq "hz2 hz5" "$(grep -ho 'ready as target hz[0-9]*' "$TMP/both.1" "$TMP/both.2" | sed 's/.* //' | sort | tr '\n' ' ' | sed 's/ $//')" \
  "and pick two names under the lock"
assert_eq "hz1,hz2,hz3,hz4,hz5" "$(value_in "$ENVF" DEVBOX_TARGETS | tr ',' '\n' | sort | paste -sd,)" \
  "and the project lists all five"

# ── the record outlives the worktree that rented ─────────────────────────────
git -C "$CO" worktree add -q "$TMP/wt" >/dev/null 2>&1
WT="$(git -C "$TMP/wt" rev-parse --show-toplevel)"
IN="$WT" devbox rent up hetzner
assert_eq 0 "$rc" "a linked worktree rents for the project"
assert_ok "into the main checkout's state folder" test -f "$STATE/hz6/record.json"
assert_fail "and nothing into the worktree" test -e "$WT/.devbox/rented"
assert_ok "and the project's .devbox.env lists it" contains hz6 "$(value_in "$ENVF" DEVBOX_TARGETS)"
assert_fail "no rental record goes into a git dir" test -e "$(git -C "$WT" rev-parse --absolute-git-dir)/devbox-hetzner"
git -C "$CO" worktree remove --force "$WT"
devbox rent status
assert_eq 0 "$rc" "with the worktree gone, the main checkout's status answers"
assert_ok "and lists the VM it rented" test -n "$(grep -E '^hz6 +hetzner +running +203\.0\.113\.' <<<"$out")"

# ── status and down remove the lines ─────────────────────────────────────────
touch "$API/deleted-$(id_of hz3)"
devbox rent status
assert_eq 0 "$rc" "status of a VM that deleted itself exits 0"
assert_ok "and says it is gone" contains "==> hz3: hetzner reads its VM" "$out"
assert_fail "its folder is gone" test -e "$STATE/hz3"
assert_fail "and its lines leave the project's file" grep -q 'HZ3' "$ENVF"
assert_fail "and the other project's file" grep -q 'HZ3' "$OENV"
assert_eq "hz1,hz2,hz4" "$(value_in "$OENV" DEVBOX_TARGETS)" "which keeps its other targets"
: >"$API/calls"
id="$(id_of hz1)"
devbox rent down hz1
assert_eq 0 "$rc" "down hz1 exits 0"
assert_eq "GET /servers/$id
DELETE /servers/$id
GET /servers/$id" "$(calls)" "after an ownership read, the delete and a not-found read"
assert_fail "and its lines leave both files" grep -q 'HZ1' "$ENVF" "$OENV"
assert_ok "naming each file" contains "==> hz1 removed from $OENV" "$out"
devbox rent down nosuch
assert_eq 2 "$rc" "a name with no rental is refused"

# ── the two functions devbox-verify calls ────────────────────────────────────
# rented_target_gone reads one VM with one GET, and rented_forget_target drops
# its lines and its record, as a gate does when it finds a VM unreachable.
core() {  # $1 the function, $2 its target
  (cd "$CO" && PATH="$TMP/bin:$PATH" bash -c 'source "$1/lib/devbox-lib.sh"; source "$1/client/libexec/devbox-config"
    source "$1/client/libexec/devbox-rented"; HCLOUD_TOKEN="$2"; "$3" "$4"' _ "$TREE" "$TOKEN" "$1" "$2")
}
core rented_target_gone hz4
assert_eq 1 "$?" "rented_target_gone: a VM the provider reads is not gone (1)"
core rented_target_gone hz9
assert_eq 2 "$?" "a target with no record is no answer (2)"
touch "$API/deleted-$(id_of hz5)"
: >"$API/calls"
core rented_target_gone hz5
assert_eq 0 "$?" "a VM the provider reads not found is gone (0)"
assert_eq "GET /servers/$(id_of hz5)" "$(calls)" "after one GET"
core rented_forget_target hz5 >/dev/null
assert_eq 0 "$?" "rented_forget_target removes it"
assert_fail "with its record" test -e "$STATE/hz5"
assert_fail "and its lines" grep -q 'HZ5' "$ENVF"

# ── a record of an older client ──────────────────────────────────────────────
# An older client kept one record per worktree in its git dir. The server it
# names is never reused, and `down --all` deletes it.
legacy() {  # $1 the folder, $2 the id
  mkdir -p "$1"
  printf 'devbox-hz-old-lapt-%s-0123456789abcdef\n' "$OWNER" >"$API/name-$2"
  printf '{"devbox":"rented"}\n' >"$API/labels-$2"
  jq -n --arg name "$(cat "$API/name-$2")" --argjson id "$2" \
    '{name: $name, id: $id, ip: "203.0.113.\($id - 700)", createdAt: 1, deleted: false}' >"$1/server.json"
}
legacy "$CO/.git/devbox-hetzner" 750
legacy "$CO/.git/worktrees/gone/devbox-hetzner" 751
devbox rent status
assert_eq 0 "$rc" "status with legacy records exits 0"
assert_ok "and lists the main checkout's as legacy" \
  test -n "$(grep -E "^legacy +hetzner +running +203\.0\.113\.50 .*$CO/.git/devbox-hetzner\$" <<<"$out")"
assert_ok "and the worktree's" test -n "$(grep -E "^legacy +hetzner +running +203\.0\.113\.51 " <<<"$out")"
ids="750 751 $(id_of hz2) $(id_of hz4) $(id_of hz6)"
: >"$API/calls"
devbox rent down --all
assert_eq 0 "$rc" "down --all exits 0"
for id in $ids; do
  assert_ok "and deletes server $id" grep -qx "DELETE /servers/$id" "$API/calls"
done
assert_fail "the legacy folders are gone" test -e "$CO/.git/devbox-hetzner" -o -e "$CO/.git/worktrees/gone/devbox-hetzner"
assert_eq "" "$(find "$STATE" -mindepth 1 -maxdepth 1 -type d)" "and so is every rental folder"
assert_eq "" "$(value_in "$ENVF" DEVBOX_TARGETS)" "the project's file lists no target"
assert_eq "hz2" "$(value_in "$OENV" DEVBOX_TARGETS)" "and the other project's file keeps only its own host"
assert_eq "" "$(find "$OSTATE" -mindepth 1 -maxdepth 1 -type d)" "and every link this project wrote there is gone"
devbox rent status
assert_eq "devbox rent: no rental" "$out" "status then lists no rental"

# ── one name in two projects ─────────────────────────────────────────────────
# This project picks hz1 for itself and the other project. While its VM boots,
# the other project's own hz1 takes that name in its own file at another
# address. The first VM's lines are never replaced: the other file is named as
# not wired, this project's file is written, and a down leaves the other VM's
# lines alone even when the record names the other file.
cp "$OENV" "$TMP/oenv.saved"
(cd "$CO" && umask 022 && exec env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" FAKE_OPEN_SLEEP=3 \
  DEVBOX_HETZNER_POLL_SECONDS=0 DEVBOX_HETZNER_READY_SECONDS=30 bash "$TREE/client/bin/devbox" rent up hetzner --into "$OTHER" \
  >"$TMP/race.out" 2>&1) &
race_pid=$!
n=0
while ! grep -q '^==> renting 1 ' "$TMP/race.out" 2>/dev/null && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
t="$(sed -n 's/^==> renting 1 Hetzner server for App_One: //p' "$TMP/race.out")"
assert_eq hz1 "$t" "the run picks hz1, which neither project uses yet"
sed -i 's/^DEVBOX_TARGETS=.*/&,hz1/' "$OENV"
printf 'DEVBOX_TARGET_HZ1=192.0.2.77\nDEVBOX_TARGET_HZ1_HOSTKEY=%s\nDEVBOX_TARGET_HZ1_PASSWORD=fixture-other-vm-password\n' "$GATE_STUB_PIN" >>"$OENV"
wait "$race_pid"
rc=$?
out="$(cat "$TMP/race.out")"
assert_eq 1 "$rc" "a ready VM that is not wired into every file exits 1"
assert_ok "and names the other file as not wired" contains "devbox rent: hz1 is ready, and is not wired into $OENV" "$out"
assert_ok "because it holds hz1 at another address" contains "$OENV already holds the target hz1 at another address" "$out"
assert_eq "192.0.2.77" "$(value_in "$OENV" DEVBOX_TARGET_HZ1)" "the other project's VM keeps its lines"
assert_eq "fixture-other-vm-password" "$(value_in "$OENV" DEVBOX_TARGET_HZ1_PASSWORD)" "and its own password"
assert_eq "$(jq -r .ip "$STATE/hz1/record.json")" "$(value_in "$ENVF" DEVBOX_TARGET_HZ1)" "this project's file names its own VM"
assert_eq "$ENVF" "$(jq -r '.envFiles | join(" ")' "$STATE/hz1/record.json")" "and the record names that file alone"
assert_fail "no link of it is left in the other project" test -e "$OSTATE/hz1"
assert_ok "and the run names the repair" contains "run 'devbox rent down hz1' to delete the VM" "$out"
assert_eq "" "$(find "$STATE/hz1" -type f ! -perm 600)" "the files it keeps for that repair are mode 0600"
jq --arg f "$OENV" '.envFiles += [$f]' "$STATE/hz1/record.json" >"$TMP/rec" && cat "$TMP/rec" >"$STATE/hz1/record.json"
devbox rent down hz1
assert_eq 0 "$rc" "down of a record that names the other file anyway exits 0"
assert_fail "it removes this project's lines" grep -q 'HZ1' "$ENVF"
assert_eq "192.0.2.77" "$(value_in "$OENV" DEVBOX_TARGET_HZ1)" "and leaves the other VM's lines, whose address is not the record's"
assert_ok "with one line that says so" contains "$OENV holds the target hz1 at another address, so its lines stay as they are" "$out"
cp "$TMP/oenv.saved" "$OENV"

# A folder the other project reserved for its own rental is a name in use too.
mkdir -p "$OSTATE/hz1"
devbox rent up hetzner --into "$OTHER"
assert_eq 0 "$rc" "a VM rented while the other project reserves hz1"
assert_ok "is named hz3: the other project names hz2 and reserves hz1" test -d "$STATE/hz3"
assert_eq "$STATE" "$(cat "$OSTATE/hz3/link")" "and linked into the other project"
devbox rent down hz3
assert_fail "down removes the link" test -e "$OSTATE/hz3"
assert_ok "and leaves the other project's own folder" test -d "$OSTATE/hz1"
rmdir "$OSTATE/hz1"

# ── a link of another project ────────────────────────────────────────────────
cp "$ENVF" "$TMP/envf.saved"
devbox rent up hetzner --into "$OTHER"
assert_eq 0 "$rc" "a VM rented for both projects"
IN="$OTHER" devbox rent status
assert_eq 0 "$rc" "the other project's status answers"
assert_ok "and lists the VM as linked, with the project that rented it" \
  test -n "$(grep -E "^hz1 +hetzner +linked +203\.0\.113\.[0-9]+ .*rented by $CO\$" <<<"$out")"
IN="$OTHER" devbox rent down hz1
assert_eq 2 "$rc" "the other project's down of the VM is refused"
assert_ok "and names the project that can delete it" contains "run 'devbox rent down hz1' there" "$out"
assert_ok "and the link stays" test -f "$OSTATE/hz1/link"
rm -rf "${STATE:?}/hz1"
IN="$OTHER" devbox rent status
assert_ok "a link whose record is gone is removed by status" contains "==> hz1: the project that linked it into this one no longer holds its record" "$out"
assert_fail "with its folder" test -e "$OSTATE/hz1"
assert_ok "and no line of the other project's file changed" grep -q '^DEVBOX_TARGET_HZ1=' "$OENV"
cp "$TMP/oenv.saved" "$OENV"
cp "$TMP/envf.saved" "$ENVF"

# ── the token that rented a VM ───────────────────────────────────────────────
# A token of another Hetzner project reads every VM of this one as not found,
# so a 404 counts as gone only under the token that made the record.
devbox rent up hetzner
assert_eq 0 "$rc" "a VM rented with the project's token"
id="$(id_of hz1)"
touch "$API/deleted-$id"
sed -i 's/^HCLOUD_TOKEN=.*/HCLOUD_TOKEN=fixtureOtherHetznerProject0123/' "$ENVF"
devbox rent status
assert_ok "status under another token lists the VM as token changed" test -n "$(grep -E '^hz1 +hetzner +token changed' <<<"$out")"
assert_ok "and says why its lines stay" contains "is not the one that rented it, so its not-found answer proves nothing; its lines stay" "$out"
assert_ok "its record stays" test -f "$STATE/hz1/record.json"
assert_ok "and its lines" grep -q '^DEVBOX_TARGET_HZ1=' "$ENVF"
TOKEN=fixtureOtherHetznerProject0123 core rented_target_gone hz1
assert_eq 2 "$?" "rented_target_gone under another token is no answer (2)"
devbox rent down hz1
assert_eq 1 "$rc" "down under another token fails"
assert_ok "and names the token" contains "is not the one that rented Hetzner server $id" "$out"
assert_ok "and the lines stay" grep -q '^DEVBOX_TARGET_HZ1=' "$ENVF"
assert_eq 600 "$(stat -c %a "$STATE/hz1/delete.lock")" "its delete lock is mode 0600"
sed -i "s/^HCLOUD_TOKEN=.*/HCLOUD_TOKEN=$TOKEN/" "$ENVF"
devbox rent status
assert_ok "under the token that rented it, the VM reads gone" contains "==> hz1: hetzner reads its VM $id gone" "$out"
assert_fail "and its lines leave" grep -q 'HZ1' "$ENVF"
# A record an earlier client of this branch wrote has no print, and any token
# reads it.
devbox rent up hetzner
id="$(id_of hz1)"
jq 'del(.tokenPrint)' "$STATE/hz1/record.json" >"$TMP/rec" && cat "$TMP/rec" >"$STATE/hz1/record.json"
touch "$API/deleted-$id"
sed -i 's/^HCLOUD_TOKEN=.*/HCLOUD_TOKEN=fixtureOtherHetznerProject0123/' "$ENVF"
devbox rent status
assert_ok "a record with no print reads gone under any token" contains "==> hz1: hetzner reads its VM $id gone" "$out"
sed -i "s/^HCLOUD_TOKEN=.*/HCLOUD_TOKEN=$TOKEN/" "$ENVF"

# ── a checkout that would commit its .devbox.env ─────────────────────────────
make_project "$TMP/third" third
THIRD="$(git -C "$TMP/third" rev-parse --show-toplevel)"
: >"$THIRD/.gitignore"
: >"$API/calls"
devbox rent up hetzner --into "$THIRD"
assert_eq 2 "$rc" "an --into checkout whose git does not ignore .devbox.env is refused with 2"
assert_ok "naming the file and the repair" \
  contains "does not ignore $THIRD/.devbox.env, so the gate password would be committed. Add .devbox.env to its .gitignore first." "$out"
assert_fail "before any API call" grep -q . "$API/calls"
assert_fail "and no file is written there" test -e "$THIRD/.devbox.env"

# ── a run stopped before its VM is ready ─────────────────────────────────────
# The VM bills from its create. A TERM to `devbox rent up` reaches the subshell
# of each VM, whose EXIT trap deletes the VM it never saw ready.
touch "$API/refuse-all"
: >"$API/calls"
(cd "$CO" && exec env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
  DEVBOX_HETZNER_POLL_SECONDS=1 DEVBOX_HETZNER_READY_SECONDS=120 bash "$TREE/client/bin/devbox" rent up hetzner \
  >"$TMP/stopped.out" 2>&1) &
up_pid=$!
n=0
while ! grep -q '^GET /servers/' "$API/calls" 2>/dev/null && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
kill -TERM "$up_pid"
wait "$up_pid"
assert_eq 143 "$?" "a TERM ends devbox rent up with 143"
assert_ok "after the VM it created is deleted" grep -q '^DELETE /servers/' "$API/calls"
assert_eq "" "$(find "$STATE" -mindepth 1 -maxdepth 1 -type d)" "and confirmed, so no rental folder is left"
assert_eq "" "$(value_in "$ENVF" DEVBOX_TARGETS)" "and no line names it"
rm -f "$API/refuse-all"

# A stop after one VM became ready while another still boots: the ready one is
# wired as in a run that was not stopped, and only the other one is deleted.
touch "$API/one-ready"
: >"$API/calls"
(cd "$CO" && umask 022 && exec env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
  DEVBOX_HETZNER_POLL_SECONDS=1 DEVBOX_HETZNER_READY_SECONDS=120 bash "$TREE/client/bin/devbox" rent up hetzner --count 2 \
  >"$TMP/half.out" 2>&1) &
up_pid=$!
n=0
while ! grep -q 'ready as target' "$TMP/half.out" 2>/dev/null && [ "$n" -lt 200 ]; do sleep 0.1; n=$((n + 1)); done
kill -TERM "$up_pid"
wait "$up_pid"
assert_eq 143 "$?" "a TERM after one VM is ready ends devbox rent up with 143"
ready="$(grep -o 'ready as target hz[0-9]*' "$TMP/half.out" | sed 's/.* //')"
assert_ok "the ready VM is written into the project's file" grep -q "^DEVBOX_TARGET_${ready^^}=" "$ENVF"
assert_ok "its record stays for status and down" test -f "$STATE/$ready/record.json"
assert_fail "and its gate password leaves the folder" test -e "$STATE/$ready/gate-password"
assert_eq 1 "$(grep -c '^DELETE /servers/' "$API/calls")" "only the VM that never became ready is deleted"
assert_eq "$ready" "$(find "$STATE" -mindepth 1 -maxdepth 1 -type d -printf '%f\n')" "and only the ready VM's folder is left"
assert_eq "" "$(find "$STATE" -type f ! -perm 600)" "every file of the state folder is mode 0600"
rm -f "$API/one-ready" "$API/one-ready.lock"
devbox rent down "$ready"
assert_eq 0 "$rc" "the ready VM is deleted by down"

# ── RunPod ───────────────────────────────────────────────────────────────────
: >"$API/calls"
devbox rent up runpod --count 2
assert_eq 2 "$rc" "a pod is one checkout's: --count 2 is refused"
assert_ok "and says why" contains "takes no --count above 1" "$out"
devbox rent up runpod --into "$OTHER"
assert_eq 2 "$rc" "--into is refused for a pod"
assert_ok "and says why" contains "takes no --into" "$out"
assert_eq "" "$(calls)" "neither refusal reaches an API"
# The pod gate never rents: with no pod it refuses and names the command.
rc=0
out="$(cd "$CO" && env PATH="$TMP/bin:$PATH" HOME="$TMP/fakehome" XDG_RUNTIME_DIR="$TMP/run" \
  bash "$TREE/client/bin/devbox" verify --target runpod 2>&1)" || rc=$?
assert_eq 2 "$rc" "a gate forced to runpod with no pod exits 2"
assert_ok "and names devbox rent up runpod" contains "run 'devbox rent up runpod' to make one; nothing ran" "$out"
assert_eq "" "$(calls)" "and asks no API for a pod"

# ── usage ────────────────────────────────────────────────────────────────────
for args in "rent" "rent up" "rent up aws" "rent up hetzner --count 21" "rent down" "rent sideways"; do
  # The words are split on purpose.
  # shellcheck disable=SC2086
  devbox $args
  assert_eq 2 "$rc" "devbox $args is a usage error"
done
assert_fail "no client file reads a rental record from a git dir" \
  grep -q 'rev-parse --path-format=absolute --git-dir' "$REPO/client/libexec/devbox-rented" "$REPO/client/libexec/devbox-rent" "$REPO/client/libexec/devbox-runpod"
printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
