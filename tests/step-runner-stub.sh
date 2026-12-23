#!/bin/bash
# A stub of the step runner, which test-verify-learn.sh and test-passes.sh copy
# over client/share/steps/devbox-steps. It logs the plan to FAKE_RUNNER_LOG,
# runs the command of each step that does not carry, and sends the trace
# FAKE_TRACES/<step>.trace of each step the plan asks a trace of.
# FAKE_TRACE_GAP=<step>:<n> leaves one chunk out.
set -u
log="$FAKE_RUNNER_LOG"
names=()
declare -A act=() cmd=() tr=()
while IFS=$'\t' read -r kind name a _ runner _ b64 dir trace; do
  case "$kind" in
    step)
      names+=("$name"); act[$name]="$a"; tr[$name]="$trace"
      cmd[$name]="$(printf '%s' "$b64" | base64 -d)"
      printf 'plan %s %s %s %s %s\n' "$name" "$a" "$runner" "$dir" "$trace" >>"$log" ;;
    file|test) printf '%s %s %s\n' "$kind" "$name" "$a" >>"$log" ;;
  esac
done <"$DEVBOX_STEPS_PLAN"
res=() all=0
for n in "${names[@]}"; do
  if [ "${act[$n]}" = carry ]; then res+=("$n carried 0 0"); continue; fi
  bash -c "${cmd[$n]}"; rc=$?
  if [ "$rc" = 0 ]; then res+=("$n pass 1 0"); else res+=("$n fail 1 $rc"); all=1; fi
done
for n in "${names[@]}"; do
  if [ "${tr[$n]}" != 1 ] || [ ! -r "$FAKE_TRACES/$n.trace" ]; then continue; fi
  seq=1
  while IFS= read -r c; do
    [ "$n:$seq" = "${FAKE_TRACE_GAP-}" ] || printf 'devbox-steps: trace %s %s %s\n' "$n" "$seq" "$c"
    seq=$((seq + 1))
  done < <(gzip -c <"$FAKE_TRACES/$n.trace" | base64 | tr -d '\n' | fold -w 24; echo)
done
for r in "${res[@]}"; do printf 'devbox-steps: result %s\n' "$r"; done
exit "$all"
