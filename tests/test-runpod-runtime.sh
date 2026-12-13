#!/bin/bash
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
# shellcheck source=server/bin/devbox-runpod-runtime
source ../server/bin/devbox-runpod-runtime
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
RPR_STATE="$TMP/state"
# The idle clock is devbox-rented-idle's, which the runtime sourced.
RENTED_STATE="$RPR_STATE"
mkdir -p "$RPR_STATE"
printf 'ours\n' > "$RPR_STATE/pod-id"
printf 'devbox-cpu-fixture\n' > "$RPR_STATE/owner"
printf 'Authorization: Bearer pod-scoped-fixture\n' > "$RPR_STATE/headers"
printf '60\n' > "$RPR_STATE/idle-seconds"
NOW=100
date() { printf '%s\n' "$NOW"; }
SCENARIO=normal
curl() {
  printf '%s\n' "$@" > "$TMP/args"
  local destination method url
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --output) destination=$2; shift 2 ;;
      --request) method=$2; shift 2 ;;
      --header|--connect-timeout|--max-time|--write-out) shift 2 ;;
      -*) shift ;;
      *) url=$1; shift ;;
    esac
  done
  printf '%s %s\n' "$method" "$url" >> "$TMP/calls"
  if [ "$SCENARIO" = api-error ]; then
    printf '{"title":"Internal Server Error","status":500,"detail":"private provider detail"}' > "$destination"
    printf 500; return
  elif [ "$method" = DELETE ]; then
    : > "$destination"
    touch "$TMP/deleted"
    printf 204; return
  elif [ "$SCENARIO" = wrong ]; then
    printf '{"id":"another-pod","name":"someone-else","status":"RUNNING"}' > "$destination"
  else
    printf '{"id":"ours","name":"devbox-cpu-fixture","status":"RUNNING"}' > "$destination"
  fi
  printf 200
}

printf '50\n' > "$RPR_STATE/idle-since"
assert_ok 'keeps a pod below its idle timeout' rented_idle_check
assert_fail 'no API call is made before the timeout' test -e "$TMP/calls"
printf '0\n' > "$RPR_STATE/idle-since"
(
  exec 8>"$RPR_STATE/activity.lock"
  flock -s 8
  rented_idle_check
)
assert_fail 'an active test is never deleted even after the idle duration' test -e "$TMP/deleted"
assert_eq 100 "$(cat "$RPR_STATE/idle-since")" 'an active test refreshes the idle clock'
NOW=159
assert_ok 'the idle interval starts after activity, not creation' rented_idle_check
assert_fail 'the full idle interval is respected after activity' test -e "$TMP/deleted"
NOW=160
assert_ok 'an expired idle pod requests its own termination' rented_idle_check
assert_eq 'GET https://api.runpod.io/v2/pods/ours
DELETE https://api.runpod.io/v2/pods/ours' "$(cat "$TMP/calls")" 'termination reads its own pod, then deletes it, on RunPod v2'
assert_fail 'and nothing reaches the GraphQL API RunPod deprecated' grep -q graphql "$TMP/args"
assert_fail 'the scoped key never appears in curl argv' grep -q pod-scoped-fixture "$TMP/args"
assert_fail 'new work is refused once deletion started' rented_activity true

rm -f "$TMP/deleted" "$RPR_STATE/deleting" "$TMP/calls"
SCENARIO=wrong
assert_fail 'wrong pod identity refuses self-deletion' rented_idle_check
assert_fail 'wrong pod identity never sends a DELETE' grep -q '^DELETE' "$TMP/calls"
SCENARIO=api-error
assert_fail 'provider errors leave cleanup unconfirmed' rented_idle_check
assert_fail 'provider errors never mark the pod deleted' test -e "$TMP/deleted"
SCENARIO=normal
assert_ok 'a later watcher tick retries cleanup after an API error' rented_idle_check
assert_ok 'the retry reaches self-termination' test -e "$TMP/deleted"

rm -f "$RPR_STATE/deleting"
NOW=200
assert_fail 'a failed command preserves its exit status' rented_activity bash -c 'exit 7'
assert_eq 200 "$(cat "$RPR_STATE/idle-since")" 'failed commands also reset the idle clock on exit'
NOW=250
assert_ok 'successful activity completes normally' rented_activity true
assert_eq 250 "$(cat "$RPR_STATE/idle-since")" 'successful commands reset the idle clock on exit'

# The pod runs the release's workspace image, which holds rsync, curl, jq, procps
# and the dev user, and removes openssh-server on purpose.
boot="$(declare -f rpr_boot)"
assert_eq 'apt-get update && apt-get install -y --no-install-recommends openssh-server' \
  "$(grep -o "apt-get update && apt-get install[^']*" <<<"$boot")" 'the boot installs openssh-server and nothing the image holds'
assert_fail 'and creates no dev user' grep -q useradd <<<"$boot"
printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
