#!/bin/bash
# .devbox.env is read as data, with the parser .devbox/config.env uses
# and a key list of its own. An older client sourced it, so a gate password that
# held `$`, a quote or a backtick broke the run or ran as code on the laptop.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
# shellcheck source=client/libexec/devbox-config
source "$REPO/client/libexec/devbox-config"
# shellcheck source=lib/devbox-lib.sh
source "$REPO/lib/devbox-lib.sh"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# Each case loads in a subshell, so no value leaks into the next one. Prints the
# deployed targets and the password, joined by a bar.
load() {  # $1 is the file content
  printf '%s\n' "$1" >"$TMP/.devbox.env"
  (
    devbox_env_load "$TMP/.devbox.env" || exit
    printf '%s|%s' "${DEVBOX_DEPLOYED[*]}" "${DEVBOX_GATE_PASSWORD:-}"
  )
}
# The same for a file with a rented VM hz1: the targets, its password and the
# gate password.
own() {
  printf '%s\n' "$1" >"$TMP/.devbox.env"
  ( devbox_env_load "$TMP/.devbox.env" || exit
    printf '%s|%s|%s' "${DEVBOX_DEPLOYED[*]}" "${DEVBOX_TARGET_HZ1_PASSWORD-unset}" "${DEVBOX_GATE_PASSWORD-unset}" )
}
err=""; rc=0
load_err() { rc=0; err="$(load "$1" 2>&1 >/dev/null)" || rc=$?; }

# The pin line of lan1, appended to a file whose case is about another key.
PIN1=$'\nDEVBOX_TARGET_LAN1_HOSTKEY='"$GATE_STUB_PIN"
TWO='DEVBOX_TARGETS=lan1,cloud1
DEVBOX_TARGET_LAN1=lan1.invalid
DEVBOX_TARGET_CLOUD1=cloud1.invalid:2222
DEVBOX_GATE_PASSWORD=pw'"$PIN1"$'\nDEVBOX_TARGET_CLOUD1_HOSTKEY='"$GATE_STUB_OTHER_PIN"

# ── what a file says ─────────────────────────────────────────────────────────
assert_eq "lan1 cloud1|pw" "$(load "$TWO")" "two targets are read in DEVBOX_TARGETS order"
assert_eq "|" "$(load '# nothing here')" "a file with no DEVBOX_TARGETS names no target"
assert_eq "lan1 cloud1|pw" "$(load "$TWO"$'\nDEVBOX_MAX_QUEUE_WAIT=600\nDEVBOX_QUEUE_FULL_ACTION=fail\nDEVBOX_RUNPOD_CPUS=8\nDEVBOX_RUNPOD_IDLE_SECONDS=600\nDEVBOX_RUNPOD_MAX_HOURLY=1\nDEVBOX_RUNPOD_REGIONS=XX-FIXTURE\nDEVBOX_RUNPOD_IMAGE=fixture/image:1\nHCLOUD_TOKEN=t')" \
  "every queue and rental key the client reads is accepted"
assert_eq "|" "$(load $'RUNPOD_KEY=k\nHCLOUD_TOKEN=t\nDIGITALOCEAN_TOKEN=d\nDEVBOX_HETZNER_SERVER_TYPE=ccx33\nDEVBOX_HETZNER_LOCATION=nbg1\nDEVBOX_HETZNER_IDLE_SECONDS=600\nDEVBOX_DIGITALOCEAN_SIZE=c-8\nDEVBOX_DIGITALOCEAN_REGION=lon1\nDEVBOX_DIGITALOCEAN_IDLE_SECONDS=600')" \
  "the provider tokens and settings that devbox rent reads load, and name no target"

# The password is DATA. Each of these characters broke a sourced file or ran.
# shellcheck disable=SC2016  # the dollar and backquote are data under test
pw='a$HOME`id`"q'"'"'z;b'
assert_eq "lan1|$pw" "$(load $'DEVBOX_TARGETS=lan1\nDEVBOX_TARGET_LAN1=lan1.invalid'"$PIN1"$'\nDEVBOX_GATE_PASSWORD='"$pw")" \
  "a password with \$, a backquote, quotes and a semicolon is read verbatim"
assert_eq "lan1|p w" "$(load $'DEVBOX_TARGETS=lan1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_GATE_PASSWORD="p w"'"$PIN1")" \
  "one pair of quotes is stripped, as in config.env"

# Read, never exported: the password reaches ssh through devbox-transport alone.
out="$(printf '%s\n' "$TWO" >"$TMP/.devbox.env"; devbox_env_load "$TMP/.devbox.env"; bash -c 'printf %s "${DEVBOX_GATE_PASSWORD-unset}"')"
assert_eq "unset" "$out" "the gate password is not exported to a child"

# A value an earlier shell exported does not stand in for a missing line.
out="$(export RUNPOD_KEY=from-a-shell DEVBOX_TARGET_OLD=old.invalid; printf '# none\n' >"$TMP/.devbox.env"; devbox_env_load "$TMP/.devbox.env"; printf '%s|%s' "${RUNPOD_KEY-unset}" "${DEVBOX_TARGET_OLD-unset}")"
assert_eq "unset|unset" "$out" "an exported RUNPOD_KEY or DEVBOX_TARGET_<NAME> is cleared before the file is read"

# ── removed keys, refused with their replacement ─────────────────────────────
load_err $'DEVBOX_HOST=cloud1.invalid\nDEVBOX_GATE_PASSWORD=x'
assert_eq "2" "$rc" "DEVBOX_HOST is refused"
assert_ok "and the refusal names DEVBOX_TARGETS and DEVBOX_TARGET_<NAME>" \
  contains "DEVBOX_HOST is no longer read. Name each host in DEVBOX_TARGETS, and give each its address in DEVBOX_TARGET_<NAME>" "$err"
load_err 'DEVBOX_ENABLED=1'
assert_eq "2" "$rc" "DEVBOX_ENABLED is refused"
assert_ok "and the refusal says what switches a file on" contains "A file that sets DEVBOX_TARGETS is on" "$err"
load_err 'DEVBOX_BACKEND=runpod'
assert_eq "2" "$rc" "DEVBOX_BACKEND is refused"
assert_ok "and the refusal names devbox rent up runpod" contains "devbox rent up runpod" "$err"
assert_ok "and --target runpod" contains "--target runpod" "$err"
assert_fail "and names no removed key" contains "DEVBOX_RENT" "$err"
# A gate never rents. A file that still asks it to is refused with the repair,
# never read as a file that rents nothing.
for rent in runpod hetzner digitalocean hetzner,runpod ''; do
  load_err "$TWO"$'\nDEVBOX_RENT='"$rent"$'\nRUNPOD_KEY=k\nHCLOUD_TOKEN=t\nDIGITALOCEAN_TOKEN=d'
  assert_eq "2" "$rc" "DEVBOX_RENT='$rent' is refused"
done
assert_ok "and the refusal names the line and the key" contains ".devbox.env:7: DEVBOX_RENT is no longer read." "$err"
assert_ok "and says to remove it and run devbox rent up" \
  contains "Remove DEVBOX_RENT, and run 'devbox rent up <provider>', which writes the rented targets into this file." "$err"
assert_fail "and prints no value of the file" contains "pw" "$err"
load_err 'DEVBOX_RUNPOD_SECONDS=60'
assert_eq "2" "$rc" "DEVBOX_RUNPOD_SECONDS is refused"
assert_ok "and the refusal names its replacement" contains "Write DEVBOX_RUNPOD_IDLE_SECONDS" "$err"
load_err 'DEVBOX_WHATEVER=1'
assert_ok "an unknown key is refused by name" contains ".devbox.env:1: unknown key DEVBOX_WHATEVER" "$err"
# shellcheck disable=SC2016  # the dollar is data under test
load_err 'export DEVBOX_TARGETS=$X'
assert_ok "a shell statement is refused" contains "is not KEY=value" "$err"

# ── targets and their addresses agree ────────────────────────────────────────
load_err $'DEVBOX_TARGETS=lan1,cloud1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_GATE_PASSWORD=x'"$PIN1"
assert_eq "2" "$rc" "a listed target with no DEVBOX_TARGET_<NAME> is refused"
assert_ok "and the refusal names the missing key" contains "lists cloud1, and the file sets no DEVBOX_TARGET_CLOUD1" "$err"
load_err $'DEVBOX_TARGETS=lan1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_TARGET_SPARE=spare.invalid\nDEVBOX_GATE_PASSWORD=x'"$PIN1"
assert_eq "2" "$rc" "a DEVBOX_TARGET_<NAME> that DEVBOX_TARGETS does not list is refused"
assert_ok "and the refusal names it" contains "sets DEVBOX_TARGET_SPARE, and DEVBOX_TARGETS does not list spare" "$err"
load_err $'DEVBOX_TARGET_LAN1=lan1.invalid'
assert_eq "2" "$rc" "a DEVBOX_TARGET_<NAME> with no DEVBOX_TARGETS at all is refused"
for bad in 'Lan1' 'lan-1' 'lan1, cloud1' 'lan1,,cloud1'; do
  load_err "DEVBOX_TARGETS=$bad"$'\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_GATE_PASSWORD=x'
  assert_eq "2" "$rc" "the target list '$bad' is refused"
done
load_err $'DEVBOX_TARGETS=lan1,lan1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_GATE_PASSWORD=x'"$PIN1"
assert_ok "a target listed twice is refused" contains "names lan1 twice" "$err"
for reserved in runpod hetzner local; do
  load_err "DEVBOX_TARGETS=$reserved"$'\nDEVBOX_TARGET_'"${reserved^^}"$'=lan1.invalid\nDEVBOX_GATE_PASSWORD=x'
  assert_eq "2" "$rc" "a deployed target named $reserved is refused, because --target $reserved means another place"
done
load_err $'DEVBOX_TARGETS=lan1\nDEVBOX_TARGET_LAN1=lan1.invalid'"$PIN1"
assert_eq "2" "$rc" "deployed targets with no DEVBOX_GATE_PASSWORD are refused"
assert_ok "and the refusal names the key" contains "sets no DEVBOX_GATE_PASSWORD" "$err"
out="$(export DEVBOX_GATE_PASSWORD=from-a-shell; load $'DEVBOX_TARGETS=lan1\nDEVBOX_TARGET_LAN1=lan1.invalid'"$PIN1" 2>/dev/null)"; rc=$?
assert_eq "2" "$rc" "an exported gate password does not stand in for the file's"

# ── the host key pin of each target ──────────────────────────────────────────
#
# The client probes every target on its own, often from an unattended agent. The
# first build recorded whatever key answered first, so a man in the middle on
# that one contact received the gate password, which opens every target. Each
# listed target now names its key, and a file that does not is refused before
# anything is sent.
load_err $'DEVBOX_TARGETS=lan1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_GATE_PASSWORD=x'
assert_eq "2" "$rc" "a listed target with no DEVBOX_TARGET_<NAME>_HOSTKEY is refused"
assert_ok "and the refusal names the key" contains "lists lan1, and the file sets no DEVBOX_TARGET_LAN1_HOSTKEY" "$err"
assert_ok "and says to copy the line the deploy prints" contains "Copy the DEVBOX_TARGET_LAN1_HOSTKEY line that the operator's deploy prints for lan1" "$err"
for bad in "${GATE_STUB_PIN#SHA256:}" 'SHA256:short' "MD5:${GATE_STUB_PIN#SHA256:}" "${GATE_STUB_PIN}=" \
           "256 $GATE_STUB_PIN lan1 (ED25519)" "${GATE_STUB_PIN:0:20}-${GATE_STUB_PIN:21}" ''; do
  load_err $'DEVBOX_TARGETS=lan1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_GATE_PASSWORD=x\nDEVBOX_TARGET_LAN1_HOSTKEY='"$bad"
  assert_eq "2" "$rc" "the pin '$bad' is refused"
done
assert_ok "and the refusal says what a pin looks like and where it comes from" \
  contains "DEVBOX_TARGET_LAN1_HOSTKEY is '', and a pin is SHA256:<43 characters>, as ssh-keygen -lf prints it. Copy the DEVBOX_TARGET_LAN1_HOSTKEY line that the operator's deploy prints for lan1." "$err"
assert_eq "lan1|x" "$(load $'DEVBOX_TARGETS=lan1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_GATE_PASSWORD=x\nDEVBOX_TARGET_LAN1_HOSTKEY="'"$GATE_STUB_PIN"'"')" \
  "a quoted pin is read like any quoted value"
load_err $'DEVBOX_TARGETS=lan1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_GATE_PASSWORD=x'"$PIN1"$'\nDEVBOX_TARGET_SPARE_HOSTKEY='"$GATE_STUB_PIN"
assert_eq "2" "$rc" "a pin for a target DEVBOX_TARGETS does not list is refused, like its address"
assert_ok "and the refusal names it" contains "sets DEVBOX_TARGET_SPARE_HOSTKEY, and DEVBOX_TARGETS does not list spare" "$err"
load_err $'DEVBOX_TARGET_LAN1_HOSTKEY='"$GATE_STUB_PIN"
assert_eq "2" "$rc" "a pin with no DEVBOX_TARGETS at all is refused"
load_err $'DEVBOX_TARGETS=lan1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_GATE_PASSWORD=x'"$PIN1$PIN1"
assert_ok "a pin set twice is refused" contains "DEVBOX_TARGET_LAN1_HOSTKEY is set twice" "$err"
out="$(export DEVBOX_TARGET_LAN1_HOSTKEY="$GATE_STUB_PIN"; load $'DEVBOX_TARGETS=lan1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_GATE_PASSWORD=x' 2>/dev/null)"; rc=$?
assert_eq "2" "$rc" "an exported pin does not stand in for the file's"

# ── a target's own password ──────────────────────────────────────────────────
#
# A rented VM has a password of its own, so the fleet's gate password never
# reaches a provider's user data. A target with one needs no
# DEVBOX_GATE_PASSWORD; a target without one still does.
HZ1=$'DEVBOX_TARGET_HZ1=203.0.113.7\nDEVBOX_TARGET_HZ1_HOSTKEY='"$GATE_STUB_OTHER_PIN"$'\nDEVBOX_TARGET_HZ1_PASSWORD=vm-pw'
assert_eq "hz1|vm-pw|unset" "$(own $'DEVBOX_TARGETS=hz1\n'"$HZ1")" \
  "a target with its own password loads with no DEVBOX_GATE_PASSWORD"
assert_eq "lan1 hz1|vm-pw|pw" "$(own $'DEVBOX_TARGETS=lan1,hz1\nDEVBOX_TARGET_LAN1=lan1.invalid\nDEVBOX_GATE_PASSWORD=pw'"$PIN1"$'\n'"$HZ1")" \
  "a deployed target and a rented one load side by side, each with its password"
load_err $'DEVBOX_TARGETS=lan1,hz1\nDEVBOX_TARGET_LAN1=lan1.invalid'"$PIN1"$'\n'"$HZ1"
assert_eq "2" "$rc" "a target with no password of its own still needs DEVBOX_GATE_PASSWORD"
assert_ok "and the refusal names that target and both keys" \
  contains "lists lan1, which sets no DEVBOX_TARGET_LAN1_PASSWORD, and the file sets no DEVBOX_GATE_PASSWORD" "$err"
assert_fail "and prints no password" contains "vm-pw" "$err"
load_err $'DEVBOX_TARGETS=hz1\nDEVBOX_TARGET_HZ1=203.0.113.7\nDEVBOX_TARGET_HZ1_HOSTKEY='"$GATE_STUB_OTHER_PIN"$'\nDEVBOX_TARGET_HZ1_PASSWORD='
assert_eq "2" "$rc" "an empty DEVBOX_TARGET_<NAME>_PASSWORD is no password"
load_err $'DEVBOX_TARGETS=hz1\n'"$HZ1"$'\nDEVBOX_TARGET_SPARE_PASSWORD=x'
assert_eq "2" "$rc" "a password for a target DEVBOX_TARGETS does not list is refused"
assert_ok "and the refusal names its key and target" contains "sets DEVBOX_TARGET_SPARE_PASSWORD, and DEVBOX_TARGETS does not list spare" "$err"
load_err $'DEVBOX_TARGETS=hz1\n'"$HZ1"$'\nDEVBOX_TARGET_HZ1_PASSWORD=again'
assert_ok "a password set twice is refused" contains "DEVBOX_TARGET_HZ1_PASSWORD is set twice" "$err"
assert_eq "DEVBOX_TARGET_HZ1_PASSWORD hz1|DEVBOX_TARGET_HZ1_HOSTKEY hz1|DEVBOX_TARGET_HZ1 hz1|DEVBOX_TARGET_PASSWORD password" \
  "$(for k in DEVBOX_TARGET_HZ1_PASSWORD DEVBOX_TARGET_HZ1_HOSTKEY DEVBOX_TARGET_HZ1 DEVBOX_TARGET_PASSWORD; do
       printf '%s %s|' "$k" "$(devbox_env_target_of "$k")"; done | sed 's/|$//')" \
  "each target key maps to its target, and a target named password keeps its name"
out="$(printf 'DEVBOX_TARGETS=hz1\n%s\n' "$HZ1" >"$TMP/.devbox.env"; devbox_env_load "$TMP/.devbox.env"; bash -c 'printf %s "${DEVBOX_TARGET_HZ1_PASSWORD-unset}"')"
assert_eq "unset" "$out" "a target's own password is not exported to a child"
out="$(export DEVBOX_TARGET_HZ1_PASSWORD=from-a-shell; own $'DEVBOX_TARGETS=hz1\nDEVBOX_TARGET_HZ1=203.0.113.7\nDEVBOX_TARGET_HZ1_HOSTKEY='"$GATE_STUB_OTHER_PIN" 2>/dev/null)"; rc=$?
assert_eq "2" "$rc" "an exported target password does not stand in for the file's"
err="$(DEVBOX_CONFIG=config.env devbox_forward_name DEVBOX_TARGET_HZ1_PASSWORD 2>&1)"; rc=$?
assert_eq "2" "$rc" "DEVBOX_FORWARD_ENV may not name a target's password"
assert_ok "and the refusal says it is a .devbox.env key" contains "it is a .devbox.env key" "$err"

# ── the rental state folder ──────────────────────────────────────────────────
#
# The state of every rental of a project lives in .devbox/rented/ of its main
# checkout, so a worktree's rental outlives the worktree, and every checkout
# finds the same records.
mkdir -p "$TMP/plain"
assert_fail "a folder outside git has no state folder" devbox_rented_state_dir "$TMP/plain"

# ── where the file is found ──────────────────────────────────────────────────
#
# A linked worktree holds no gitignored file, so it borrows the main
# checkout's: worktrees that each ran their gate locally put more test workers
# on one laptop than it had cores.
git -C "$TMP" init -q main >/dev/null 2>&1
printf '.devbox.env\n' >"$TMP/main/.gitignore"
git -C "$TMP/main" add -A >/dev/null 2>&1
git -C "$TMP/main" -c user.email=t@fixture.invalid -c user.name=fixture commit -q -m init >/dev/null 2>&1
git -C "$TMP/main" worktree add -q -b wt "$TMP/wt" >/dev/null 2>&1
printf '%s\n' "$TWO" >"$TMP/main/.devbox.env"
assert_eq "$TMP/main/.devbox.env" "$(devbox_env_find "$TMP/main")" "the main checkout reads its own file"
assert_eq "$TMP/main/.devbox.env" "$(devbox_env_find "$TMP/wt")" "a linked worktree borrows the main checkout's file"
printf '# none\n' >"$TMP/wt/.devbox.env"
assert_eq "$TMP/wt/.devbox.env" "$(devbox_env_find "$TMP/wt")" "a worktree's own file wins"
assert_fail "a directory with no file anywhere finds none" devbox_env_find "$TMP/nowhere"

assert_eq "$TMP/main/.devbox/rented" "$(devbox_rented_state_dir "$TMP/main")" "the main checkout's state folder is its own"
assert_eq "$TMP/main/.devbox/rented" "$(devbox_rented_state_dir "$TMP/wt")" \
  "a linked worktree's state folder is the main checkout's, even with a .devbox.env of its own"
state="$(devbox_rented_state_dir "$TMP/wt")"
assert_ok "the state folder is made" devbox_rented_state_init "$state"
assert_eq "700" "$(stat -c %a "$state")" "at mode 0700"
assert_eq "*" "$(cat "$state/.gitignore")" "with a .gitignore of one line, *"
echo '{}' >"$state/do1.json"
assert_ok "git ignores a record in it, though the project's .gitignore does not name the folder" \
  git -C "$TMP/main" check-ignore -q .devbox/rented/do1.json
assert_eq "" "$(git -C "$TMP/main" status --porcelain --untracked-files=all -- .devbox)" "and git status lists no file of it"
printf '*\n# kept\n' >"$state/.gitignore"
assert_ok "a second init runs" devbox_rented_state_init "$state"
assert_eq $'*\n# kept' "$(cat "$state/.gitignore")" "and leaves a .gitignore that exists as it is"
git -C "$TMP/main" worktree remove --force "$TMP/wt" >/dev/null 2>&1
assert_ok "the record outlives the worktree that found the folder" test -f "$TMP/main/.devbox/rented/do1.json"
ln -s "$TMP/plain" "$TMP/link"
assert_fail "a symlink is no state folder" devbox_rented_state_init "$TMP/link"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
