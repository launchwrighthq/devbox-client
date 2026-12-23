#!/bin/bash
# The plan selects and carries by what each step and test file read
# (docs/specs/2026-11-14-learned-selection-design.md, D2, D2a, D2b, D3, D3a,
# D3b, D4, D4a, D4b, and the shards of D10, plan half).
#
# A step without inputs= hashed every synced file, so a Markdown edit ran the
# whole suite: a docs-only change that a project wrapper answered in seconds
# ran the whole suite, many minutes. Here
# each gate is played by hand: the plan of client/libexec/devbox-plan, a record
# written with devbox_record_write, and a trace per step in the format of
# section 5.6, which devbox_plan_learn merges into the maps as devbox-verify
# does after a complete gate.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh

REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# shellcheck source=lib/devbox-lib.sh
source "$REPO/lib/devbox-lib.sh"
# shellcheck source=client/libexec/devbox-plan
source "$REPO/client/libexec/devbox-plan"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

M="$TMP/manifest"
P="$TMP/plan"
E="$TMP/err"
SEQ=1000
LAST_RUN=""
# D3b, counted by every gate: a select step that reaches the runner with no
# file, and a runner step recorded carried by a selection whose plan did not
# say `no test read a changed file`.
EMPTY_SELECT=0
SILENT_CARRY=0
TRACES="$TMP/traces"

# A fresh repository as the current directory: a pytest suite with a conftest
# and fixture data, a web app with vitest tests, a lock file and docs.
new_repo() {
  local dir="$TMP/$1" f
  mkdir -p "$dir" && cd "$dir" || exit 1
  git init -q -b main .
  for f in src/a.py src/b.py tests/conftest.py tests/test_a.py tests/test_b.py tests/test_c.py \
    data/one.json docs/x.md README.md package-lock.json \
    web/src/w.ts web/src/w.test.ts web/src/v.test.ts api/src/a.ts api/src/a.test.ts; do
    mkdir -p "$(dirname "$f")" && printf '%s v1\n' "$f" >"$f"
  done
  mkdir -p .devbox && printf 'DEVBOX_PROJECT=app\nDEVBOX_SETUP=true\n' >.devbox/config.env
  DEVBOX_CONFIG="$PWD/.devbox/config.env"
  DEVBOX_SHARED_INPUTS="" DEVBOX_FORWARD_ENV="" DEVBOX_SETUP_INPUTS="" DEVBOX_VITEST_MAIN_FILES=""
  rm -rf "$TRACES" && mkdir -p "$TRACES"
  declare -ga STEP_NAMES=()
  declare -gA STEP_AFTER=() STEP_INPUTS=() STEP_RUNNER=() STEP_NARROW=() \
    STEP_RERUN=() STEP_CMD=() STEP_SOURCE=() STEP_DIR=() STEP_MEMORY=() STEP_CGROUP=() STEP_WORKERS=() STEP_RETRY=()
  PLAN_SHARD=""
}

manifest() {
  find . -path ./.git -prune -o -type f -print | sed 's|^\./||' | LC_ALL=C sort \
    | xargs -d '\n' sha256sum -- >"$M"
}

# Add one step: $1 name, then key=value attributes.
add_step() {
  local name="$1" kv
  shift
  STEP_NAMES+=("$name")
  STEP_INPUTS[$name]="" STEP_CMD[$name]="run $name" STEP_DIR[$name]=""
  for kv in "$@"; do
    case "$kv" in
      runner=*) STEP_RUNNER[$name]="${kv#*=}" ;;
      narrow=*) STEP_NARROW[$name]="${kv#*=}" ;;
      inputs=*) STEP_INPUTS[$name]="${kv#*=}" ;;
      dir=*) STEP_DIR[$name]="${kv#*=}" ;;
    esac
  done
  STEP_SOURCE[$name]="$name $* -- ${STEP_CMD[$name]}"
}

plan() {
  local rerun="$1"
  shift
  manifest
  devbox_plan_build "$rerun" "$M" "$@" >"$P" 2>"$E"
}

actions() { awk -F'\t' '$1 == "step" { printf "%s%s=%s", sep, $2, $3; sep = " " }' "$P"; }
files_of() { PLAN_STEP="$1" awk -F'\t' '$1 == "file" && $2 == ENVIRON["PLAN_STEP"] { print $3 }' "$P"; }
reason_of() { printf '%s' "${PLAN_REASON[$1]}"; }
freason_of() { printf '%s' "${PLAN_FREASON[$1$'\t'$2]-}"; }

# trace <step> <line>...: the trace of the step's next run, one line per
# argument, `<kind> <owner> <path or reason>`, the first two blanks for tabs.
trace() {
  local step="$1" l rest
  shift
  : >"$TRACES/$step.trace"
  for l in "$@"; do
    rest="${l#* }"
    printf '%s\t%s\t%s\n' "${l%% *}" "${rest%% *}" "${rest#* }" >>"$TRACES/$step.trace"
  done
}

# Play the gate of the plan in $P over the manifest $M, as devbox-verify does:
# write the record, merge the traces of the steps that ran into their maps,
# write the record again with each passed step's learned key. Each argument
# `<step>=<outcome>:<code>` sets a step's result, and
# `file=<step>:<runner>:<path>:<outcome>` adds a file line. Sets LAST_RUN.
gate() {
  local run kind name action key outcome code mode o v s r p oc
  local -a ran=()
  SEQ=$((SEQ + 1))
  run="0123456789abcdef.$SEQ"
  {
    printf 'run\t%s\nat\t%s\nclient\t3.4.0\nbranch\tmain\ncommit\t-\ntarget\tlan1\n' "$run" "$SEQ"
    printf 'scope\t%s\ncomplete\t1\n' "$([ -n "$PLAN_SHARD" ] && echo partial || echo full)"
    while IFS=$'\t' read -r kind name action key _; do
      [ "$kind" = step ] || continue
      outcome=pass code=0 mode="${PLAN_MODE[$name]}"
      [ "$action" != carry ] || outcome=carried
      [ "$action" = carry ] || ran+=("$name")
      if [ "$action" = select ] && [ "${PLAN_NFILES[$name]}" = 0 ]; then EMPTY_SELECT=$((EMPTY_SELECT + 1)); fi
      if [ "$action" = carry ] && [ "$mode" = selected ] && [ "${PLAN_REASON[$name]}" != "no test read a changed file" ]; then
        SILENT_CARRY=$((SILENT_CARRY + 1))
      fi
      for o in "$@"; do
        case "$o" in "$name="*) v="${o#*=}"; outcome="${v%%:*}"; code="${v#*:}" ;; esac
      done
      printf 'step\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$key" "$outcome" 1 "$code" "$mode"
    done <"$P"
    for o in "$@"; do
      case "$o" in
        file=*) IFS=: read -r s r p oc <<<"${o#file=}"; printf 'file\t%s\t%s\t%s\t%s\t%s\n' "$s" "$r" "$p" "$oc" 3 ;;
      esac
    done
  } >"$TMP/record"
  devbox_record_write "$run" "$TMP/record" "$M" || echo "gate: devbox_record_write failed" >&2
  devbox_plan_learn "$run" "$M" "$TRACES" "$TMP/record" ${ran[@]+"${ran[@]}"} 2>"$TMP/learn.err"
  devbox_record_write "$run" "$TMP/record" "$M" || echo "gate: devbox_record_write failed" >&2
  rm -f "$TRACES"/*.trace
  LAST_RUN="$run"
}

edit() { printf 'changed\n' >>"$1"; }

# The traces of a full run of the pytest step: test_a reads src/a.py and the
# data file and lists data/, test_b reads src/b.py, every test file reads the
# conftest and a file under .venv/, and pytest's own process reads pytest.ini.
pytest_trace() {
  trace test \
    "read tests/test_a.py tests/test_a.py" "read tests/test_a.py src/a.py" "read tests/test_a.py data/one.json" \
    "list tests/test_a.py data" "read tests/test_a.py tests/conftest.py" "read tests/test_a.py .venv/lib/x.py" \
    "read tests/test_b.py tests/test_b.py" "read tests/test_b.py src/b.py" "read tests/test_b.py tests/conftest.py" \
    "read tests/test_c.py tests/test_c.py" "read tests/test_c.py tests/conftest.py" \
    "read - pytest.ini" "list - tests"
}

echo "-- D2: a change selects exactly the test files that read it"
new_repo d2
add_step test runner=pytest narrow=failed
plan changed
assert_eq "test=run" "$(actions)" "the first plan runs the step in full"
assert_eq "no earlier pass; no record of branch main to narrow by" "$(reason_of test)" \
  "because it never passed, and its narrow=failed has no result of this branch"
assert_eq 1 "$(awk -F'\t' '$1 == "step" { print $9 }' "$P")" "and asks for a trace"
assert_eq "tests/test_a.py
tests/test_b.py
tests/test_c.py" "$(awk -F'\t' '$1 == "test" { print $3 }' "$P")" "its test lines are the test files by the name rule, conftest left out"
pytest_trace
gate
first="$LAST_RUN"
plan changed
assert_eq "test=carry" "$(actions)" "an unchanged tree carries, under the key learned in the first run"
assert_eq "carried from run $first" "$(reason_of test)" "from that run"
edit docs/x.md
plan changed
assert_eq "test=carry" "$(actions)" "an edit to a file no test read carries"
edit data/one.json
plan changed
assert_eq "test=select" "$(actions)" "a changed data file selects"
assert_eq "tests/test_a.py" "$(files_of test)" "exactly the test file that read it"
assert_eq "read data/one.json" "$(freason_of test tests/test_a.py)" "with the reason"
assert_eq "test  select 1 files  selected 1 of 3 test files
  tests/test_a.py  read data/one.json" "$(devbox_plan_print)" "--plan prints the selected file and its reason"
assert_eq "tests/test_a.py
tests/test_b.py
tests/test_c.py" "$(awk -F'\t' '$1 == "test" { print $3 }' "$P")" "a selected step still lists every test file"
trace test "read tests/test_a.py tests/test_a.py" "read tests/test_a.py src/a.py" "read tests/test_a.py data/one.json" \
  "list tests/test_a.py data" "read tests/test_a.py tests/conftest.py" "read tests/test_a.py .venv/lib/x.py"
gate
assert_eq "selected" "$(awk -F'\t' '$1 == "step" { print $7 }' "$(devbox_record_dir)/$LAST_RUN.record")" "the record says selected"
plan changed
assert_eq "test=carry" "$(actions)" "a passed selection carries the step"

echo "-- D2a: a config every test reads selects every test file"
edit tests/conftest.py
plan changed
assert_eq "tests/test_a.py
tests/test_b.py
tests/test_c.py" "$(files_of test)" "the conftest selects every file, with no list"
pytest_trace
gate
edit pytest.ini 2>/dev/null || printf 'x\n' >pytest.ini
plan changed
# MEASURED: a project took a folder out of its pytest testpaths, the
# selection passed that folder's test files by path, and pytest loaded their
# conftest anyway and died at load. A change to the runner's configuration
# runs the step in full, so the runner decides what it collects.
assert_eq "test=run" "$(actions)" "a change to pytest.ini runs the step in full, never a selection by path"
assert_ok "and the reason names the file" contains "pytest.ini, a configuration of its runner, changed since its last full run" "$(reason_of test)"
pytest_trace
gate

echo "-- D2b: a file added to a listed directory selects the test that listed it"
printf '{}\n' >data/two.json
plan changed
assert_eq "tests/test_a.py" "$(files_of test)" "data/two.json selects test_a alone"
assert_eq "read data/" "$(freason_of test tests/test_a.py)" "by its listing"
pytest_trace
gate

echo "-- new, changed and failed test files"
printf 'def test_new(): pass\n' >tests/test_new.py
edit tests/test_b.py
plan changed
assert_eq "tests/test_b.py
tests/test_new.py" "$(files_of test)" "a new and a changed test file are selected"
assert_eq "new|changed" "$(freason_of test tests/test_new.py)|$(freason_of test tests/test_b.py)" "each with its reason"
trace test "read tests/test_b.py src/b.py" "read tests/test_new.py tests/test_new.py"
gate test=fail:1 file=test:pytest:tests/test_b.py:fail file=test:pytest:tests/test_new.py:pass
plan changed
assert_eq "tests/test_b.py" "$(files_of test)" "a failed file is selected on an unchanged tree"
assert_eq "failed" "$(freason_of test tests/test_b.py)" "as failed"
trace test "read tests/test_b.py src/b.py"
gate test=fail:2
plan changed
assert_eq "test=run" "$(actions)" "after a crash, code 2, the step runs in full"
assert_ok "and says why" contains "with code 2" "$(reason_of test)"
pytest_trace
gate

echo "-- D3: no read reached means carried, and no map means a full run"
add_step web runner=vitest
add_step api runner=vitest
STEP_CMD[web]="npx vitest run --project web" STEP_CMD[api]="npx vitest run --project api"
plan changed web api
trace web "read web/src/w.test.ts web/src/w.test.ts" "read web/src/w.test.ts web/src/w.ts" \
  "read web/src/v.test.ts web/src/v.test.ts"
trace api "read api/src/a.test.ts api/src/a.test.ts" "read api/src/a.test.ts api/src/a.ts"
gate
edit web/src/v.test.ts
plan changed web api
assert_eq "web=select api=carry" "$(actions)" "a web test file's edit changes api's key, and selects none of its files"
assert_eq "no test read a changed file" "$(reason_of api)" "so api carries with the reason of D3"
assert_eq "" "$(files_of api)" "and has no file line"
trace web "read web/src/v.test.ts web/src/v.test.ts"
gate
assert_eq "carried selected" "$(awk -F'\t' '$1 == "step" && $2 == "api" { print $4, $7 }' "$(devbox_record_dir)/$LAST_RUN.record")" \
  "the record says carried and selected"
printf 'test("n", () => {})\n' >web/src/n.test.ts
plan changed web api
assert_eq "web=select api=carry" "$(actions)" "a new web test file goes to web, whose files share its folder"
assert_eq "web/src/n.test.ts" "$(files_of web)" "alone"
trace web "read web/src/n.test.ts web/src/n.test.ts"
gate
# Gate overload D8: under --step, the plan still reads the map of every step
# of the runner, each under its own context, to tell whose new test file it is.
printf 'test("m", () => {})\n' >api/src/m.test.ts
plan changed web
assert_eq "web=carry" "$(actions)" "a new api test file leaves web, planned alone, with nothing to run"
assert_fail "a new api test file never reaches web, planned alone, because api's map is read" \
  grep -q 'api/src/m.test.ts' "$P"
rm api/src/m.test.ts
rm "$(devbox_map_dir)"/test.*.map
edit src/a.py
plan changed test
assert_eq "test=run" "$(actions)" "a step whose map is gone runs in full"
assert_ok "and says no map" contains "no map" "$(reason_of test)"
pytest_trace
gate
printf 'map\t1\nfile\tbroken\n' >"$(devbox_map_dir)/test.${PLAN_CTX[test]}.map"
edit src/a.py
plan changed test
assert_eq "test=run" "$(actions)" "a map that cannot be read runs the step in full"
assert_eq 1 "$(grep -c 'map of step test could not be read' "$E")" "with one warning line"
pytest_trace
gate

echo "-- D3a: a test file that started a child process is partial"
edit src/b.py
plan changed test
trace test "read tests/test_a.py src/a.py" "read tests/test_b.py src/b.py" \
  "read tests/test_c.py tests/test_c.py" "partial tests/test_c.py subprocess git"
gate
# 4.0.1 D2: one partial file once gave its step every synced file as its key,
# so a docs-only edit selected every partial file of the step.
edit README.md
plan changed test
assert_eq "test=carry" "$(actions)" "4.0.1 D2: an edit no test of the step read carries, partial file and all"
edit src/a.py
plan changed test
assert_eq "test=select" "$(actions)" "4.0.1 D2: an edit a test of the step read reaches the step"
assert_eq "tests/test_a.py
tests/test_c.py" "$(files_of test)" "and selects the file that read it and the partial file"
assert_eq "read src/a.py|partial" "$(freason_of test tests/test_a.py)|$(freason_of test tests/test_c.py)" "each with its reason"
pytest_trace
gate

echo "-- D3b: no pass of a runner step that ran no test"
assert_eq 0 "$EMPTY_SELECT" "no select step of any gate above reached the runner with no file"
assert_eq 0 "$SILENT_CARRY" "every selection carry above had the plan's reason"
bad=0
for r in "$(devbox_record_dir)"/*.record; do
  awk -F'\t' '$1 == "step" && $7 == "related" { exit 1 }' "$r" || bad=1
done
assert_eq 0 "$bad" "no record holds a related step"
assert_fail "no plan line ever says related" grep -q $'\trelated\t' "$P"

echo "-- D4: a step without inputs= learns them, and is traced only when it must be"
new_repo d4
add_step lint
traced() { awk -F'\t' -v s="$1" '$1 == "step" && $2 == s { print $9 }' "$P"; }
plan changed
assert_eq "lint=run" "$(actions)" "the first plan runs it"
assert_eq 1 "$(traced lint)" "and traces it, since its map holds no trace"
trace lint "read - src/a.py" "read - src/b.py" "list - data" "read - .cache/none"
gate
plan changed
assert_eq "lint=carry" "$(actions)" "an unchanged tree carries"
edit docs/x.md
plan changed
assert_eq "lint=carry" "$(actions)" "an edit to a third file carries it"
edit data/one.json
plan changed
assert_eq "lint=carry" "$(actions)" "an edit to a file it only listed carries it: a listing reads names, not content"
edit src/b.py
plan changed
assert_eq "lint=run" "$(actions)" "an edit to a file it read runs it"
assert_ok "and the reason counts the changed inputs" contains "inputs changed: 1 files" "$(reason_of lint)"
assert_eq 0 "$(traced lint)" "untraced, because its trace is still valid"
gate
plan changed
assert_eq "lint=carry" "$(actions)" "its untraced pass carries"
mkdir -p data/sub && printf '{}\n' >data/sub/deep.json
plan changed
assert_eq "lint=run" "$(actions)" "a new folder in a listed directory runs it"
assert_eq 0 "$(traced lint)" "still untraced"
gate
printf '{}\n' >data/sub/more.json
plan changed
assert_eq "lint=carry" "$(actions)" "a new file in a folder it never listed carries: a listing names its own entries alone"
rm data/sub/more.json data/one.json
plan changed
assert_eq "lint=run" "$(actions)" "a file removed from a listed directory runs it"
assert_ok "and the reason counts the listing as one changed input" contains "inputs changed: 1 files" "$(reason_of lint)"
gate
printf 'data/one.json v1\n' >data/one.json
plan changed
gate
STEP_SOURCE[lint]="lint -- run lint --fix"
plan changed
assert_eq 1 "$(traced lint)" "a changed step line traces it again"
STEP_SOURCE[lint]="lint  -- run lint"
plan full
assert_eq 1 "$(traced lint)" "and a full run traces it"

echo "-- D4a: a read under node_modules/ puts the setup key in the key"
trace lint "read - src/a.py"
gate
edit package-lock.json
plan changed
assert_eq "lint=carry" "$(actions)" "without a setup read, a lock file edit carries"
plan full
trace lint "read - src/a.py" "read - node_modules/x/index.js"
gate
plan changed
assert_eq "lint=carry" "$(actions)" "a step that read node_modules/ carries an unchanged tree"
edit package-lock.json
plan changed
assert_eq "lint=run" "$(actions)" "and runs when the lock file changes"
DEVBOX_SETUP_INPUTS="docs/x.md"
plan changed
assert_eq "lint=run" "$(actions)" "DEVBOX_SETUP_INPUTS names the setup's own files instead"
DEVBOX_SETUP_INPUTS=""

echo "-- D4b: a step that cannot be traced keeps its inputs and says why"
plan full
trace lint "partial - strace: not found"
gate
assert_eq "strace: not found" "$(devbox_map_untraced lint "${PLAN_CTX[lint]}")" "its map is marked untraced"
edit src/a.py
plan changed
assert_eq "lint=run" "$(actions)" "an edit to an input it read before runs it"
assert_ok "and --plan names the reason" contains "no trace: strace: not found" "$(devbox_plan_print)"
assert_eq 0 "$(traced lint)" "its earlier trace stays valid, so it is not traced on every run"
rm "$(devbox_map_dir)"/lint.*.map
plan full
trace lint "partial - strace: not found"
gate
edit docs/x.md
plan changed
assert_eq "lint=run" "$(actions)" "with no earlier inputs, every synced file is its input, as in 3.3"
assert_eq 1 "$(traced lint)" "and it asks for a trace again"

echo "-- inputs= turns the trace off"
new_repo inputs
add_step lint "inputs=src/"
plan changed
assert_eq 0 "$(awk -F'\t' '$1 == "step" { print $9 }' "$P")" "a step with inputs= asks for no trace"
gate
edit README.md
plan changed
assert_eq "lint=carry" "$(actions)" "its own list decides"
assert_eq none "$(devbox_map_state lint "${PLAN_CTX[lint]}")" "and it has no map"

echo "-- dir=: a step's test files are those of its folder"
new_repo dir
add_step test runner=pytest dir=tests/
plan changed
assert_eq "tests/" "$(awk -F'\t' '$1 == "step" { print $8 }' "$P")" "the folder reaches the plan"
assert_eq 3 "$(grep -c $'^test\t' "$P")" "and the test lines are the files under it"

echo "-- D4: a step that listed the checkout root still carries"
# A type check that listed ./ keyed every synced file by content, so it never
# carried.
new_repo root
add_step typecheck
plan changed
trace typecheck "read - src/a.py" "list - ." "list - src"
gate
edit README.md
plan changed
assert_eq "typecheck=carry" "$(actions)" "an edit to a root file it only listed carries it"
edit src/b.py
plan changed
assert_eq "typecheck=carry" "$(actions)" "and so does an edit to a file of a listed folder it never read"
printf 'x\n' >NOTES.md
plan changed
assert_eq "typecheck=run" "$(actions)" "a new file in the root runs it"
gate
printf 'x\n' >src/c.py
plan changed
assert_eq "typecheck=run" "$(actions)" "and so does a new file in a listed folder"
gate

echo "-- a runner step plans only the test files of its own folder and runner"
# A record once gave one failed test file to every step of its runner, so a
# step narrowed or selected the failed files of other folders, and the runner
# refused the plan of a dir= step.
new_repo own
add_step web runner=vitest narrow=failed dir=web/
add_step api runner=vitest narrow=failed dir=api/
plan changed
trace web "read web/src/w.test.ts web/src/w.ts" "read web/src/v.test.ts web/src/v.test.ts"
trace api "read api/src/a.test.ts api/src/a.ts"
gate
edit web/src/w.ts
plan changed
assert_eq "web=select api=carry" "$(actions)" "a web edit selects in web"
trace web "read web/src/w.test.ts web/src/w.ts"
gate web=fail:1 file=web:vitest:web/src/w.test.ts:fail file=web:vitest:api/src/a.test.ts:fail \
  file=web:vitest:web/src/w.ts:fail
plan changed
assert_eq "web=select api=carry" "$(actions)" "a step with failed files of other folders in its record selects"
assert_eq "web/src/w.test.ts" "$(files_of web)" "its own failed file alone: neither another folder's test file nor a file the name rule rejects"
assert_eq "failed" "$(freason_of web web/src/w.test.ts)" "as failed"
assert_fail "and no test line of web leaves its folder" grep -q $'^test\tweb\tapi/' "$P"
rm "$(devbox_map_dir)"/web.*.map
plan changed
assert_eq "web=narrow api=carry" "$(actions)" "with no map, the step narrows"
assert_eq "web/src/w.test.ts" "$(files_of web)" "to its own failed file alone"
trace web "read web/src/w.test.ts web/src/w.ts" "read web/src/v.test.ts web/src/v.test.ts"
gate web=fail:1 file=web:vitest:api/src/a.test.ts:fail
plan changed
assert_eq "web=run api=carry" "$(actions)" "a step whose failed files all lie outside its folder runs in full"
trace web "read web/src/w.test.ts web/src/w.ts" "read web/src/v.test.ts web/src/v.test.ts" \
  "read api/src/a.test.ts api/src/a.ts"
gate
edit api/src/a.ts
plan changed
assert_eq "web=carry api=select" "$(actions)" "a test file of web's map outside web/ is never selected in web"
assert_eq "no test read a changed file" "$(reason_of web)" "so web carries with the reason of D3"
assert_eq "api/src/a.test.ts" "$(files_of api)" "and api runs it"

echo "-- D10: the shards of a runner step"
new_repo shard
for f in tests/test_d.py tests/test_e.py tests/test_f.py tests/test_g.py; do printf '%s v1\n' "$f" >"$f"; done
add_step test runner=pytest
union=""
for i in 1 2 3; do
  PLAN_SHARD="test $i 3"
  plan changed test
  assert_eq "test=select" "$(actions)" "shard $i of 3 with no map runs its part"
  union+="$(files_of test)"$'\n'
done
assert_eq "tests/test_a.py
tests/test_b.py
tests/test_c.py
tests/test_d.py
tests/test_e.py
tests/test_f.py
tests/test_g.py" "$(printf '%s' "$union" | LC_ALL=C sort)" "the shards are disjoint and their union is every test file"
PLAN_SHARD="test 1 3"
plan changed test
assert_eq "tests/test_a.py
tests/test_b.py
tests/test_c.py" "$(files_of test)" "with no duration known, shard 1 is the first run of the sorted list"
gate file=test:pytest:tests/test_g.py:pass file=test:pytest:tests/test_a.py:pass
assert_eq "shard" "$(awk -F'\t' '$1 == "step" { print $7 }' "$(devbox_record_dir)/$LAST_RUN.record")" "a shard's record says shard"
SEQ=$((SEQ + 1))
printf 'run\t0123456789abcdef.%s\nat\t%s\ncomplete\t1\nscope\tfull\n' "$SEQ" "$SEQ" >"$TMP/timed"
for f in a:50 b:10 c:10 d:10 e:10 f:10 g:10; do
  printf 'file\ttest\tpytest\ttests/test_%s.py\tpass\t%s\n' "${f%%:*}" "${f#*:}" >>"$TMP/timed"
done
devbox_record_write "0123456789abcdef.$SEQ" "$TMP/timed" ""
union=""
for i in 1 2 3; do
  PLAN_SHARD="test $i 3"
  plan changed test
  union+="$(files_of test)"$'\n'
  [ "$i" != 1 ] || assert_eq "tests/test_a.py" "$(files_of test)" "by duration, the 50 s file fills shard 1 alone"
done
assert_eq 7 "$(printf '%s' "$union" | LC_ALL=C sort -u | grep -c .)" "and the timed shards still cover every file once"
PLAN_SHARD=""
plan changed
assert_fail "a full gate never carries from a shard's pass" test "$(actions)" = "test=carry"
PLAN_SHARD="test 1 3"
plan changed test test; rc=$?
assert_eq 2 "$rc" "--shard with a step named twice is refused"
PLAN_SHARD="lint 1 2"
add_step lint
plan changed lint; rc=$?
assert_eq 2 "$rc" "--shard of a step with no runner is refused"
assert_ok "with a line that says so" grep -q "has no runner=" "$E"
# devbox ci matrix gives such a step the one shard 1/1, and CI passes it as it stands.
PLAN_SHARD="lint 1 1"
plan changed lint; rc=$?
assert_eq 0 "$rc" "--shard 1/1 of a step with no runner is the whole step"
assert_eq "lint" "$(awk -F'\t' '$1 == "step" { print $2 }' "$P")" "and plans that one step"
PLAN_SHARD=""

echo "-- gate overload D8, D8b and D10: one map per context, two lock files in turn"
# MEASURED: worktrees of one checkout on different client versions shared one
# map per step and reset each other's run ids on every gate, so many runs of
# the test steps ran in full. Two lock files in turn are two contexts of a
# runner step.
new_repo d8
add_step test runner=pytest
add_step lint
mkdir -p "$(devbox_map_dir)"
printf 'map\t1\ncontext\t-\t-\nstep\t-\tcomplete\t-\t-\n' >"$(devbox_map_dir)/test.map"
cp "$(devbox_map_dir)/test.map" "$TMP/legacy"
plan changed
assert_eq "test=run lint=run" "$(actions)" "D10: a legacy map is never read, so the first plan runs in full"
pytest_trace
trace lint "read - src/b.py"
gate
ctxa="${PLAN_CTX[test]}" ctxl="${PLAN_CTX[lint]}"
cp "$(devbox_map_dir)/test.$ctxa.map" "$TMP/map-a"
printf 'lock v2\n' >package-lock.json
plan changed
assert_eq "test=run lint=carry" "$(actions)" \
  "D8b: a lock file edit gives the runner step a new map, and the lint, which read nothing under a setup output, carries"
assert_ok "D8b: the runner step's context holds the setup key" test "${PLAN_CTX[test]}" != "$ctxa"
assert_eq "$ctxl" "${PLAN_CTX[lint]}" "D8b: the lint's context does not"
assert_eq "${PLAN_CTX[test]} $ctxa" "${PLAN_CTX[test]} ${PLAN_RCTX[test]}" \
  "D8b: with no map of its own context yet, it reads the map of the lock file before"
assert_ok "D8b: and runs in full, since that lock file's copy holds no package entry the client reads" \
  contains "a lock file change the client cannot map to packages: package-lock.json: it holds no \"packages\" object" "$(reason_of test)"
pytest_trace
gate
ctxb="${PLAN_CTX[test]}"
assert_ok "D8: the other lock file's map is untouched" cmp -s "$TMP/map-a" "$(devbox_map_dir)/test.$ctxa.map"
edit src/a.py
plan changed test
assert_eq "test=select" "$(actions)" "D8: the second gate under the new lock file selects"
assert_eq "tests/test_a.py" "$(files_of test)" "the test file that read the change"
trace test "read tests/test_a.py src/a.py" "read tests/test_a.py .venv/lib/x.py"
gate
cp "$(devbox_map_dir)/test.$ctxb.map" "$TMP/map-b"
printf 'package-lock.json v1\n' >package-lock.json
plan changed test
assert_eq "$ctxa" "${PLAN_CTX[test]}" "D8: the first lock file reads its own map again"
assert_eq "test=select" "$(actions)" "D8: and the second gate under it selects, its passes kept"
assert_eq "tests/test_a.py" "$(files_of test)" "the test file whose read changed since its pass under this lock file"
trace test "read tests/test_a.py src/a.py" "read tests/test_a.py .venv/lib/x.py"
gate
assert_ok "D8: the second lock file's map is untouched in turn" cmp -s "$TMP/map-b" "$(devbox_map_dir)/test.$ctxb.map"
assert_ok "D10: the legacy map is byte-identical after every gate" cmp -s "$TMP/legacy" "$(devbox_map_dir)/test.map"

echo "-- gate overload D11 and D11a: a client version keeps the maps, a trace format does not"
# The map base and the trace base hashed the client VERSION, so every release,
# a patch included, reset the passes of every map and traced each step with no
# runner again under strace.
new_repo d11
add_step test runner=pytest
add_step lint
version_file="$DEVBOX_CLIENT_VERSION_FILE"
DEVBOX_CLIENT_VERSION_FILE="$TMP/VERSION"
printf '9.0.0\n' >"$DEVBOX_CLIENT_VERSION_FILE"
plan changed
pytest_trace
trace lint "read - src/b.py"
gate
ctxt="${PLAN_CTX[test]}" ctxl="${PLAN_CTX[lint]}"
printf '9.0.1\n' >"$DEVBOX_CLIENT_VERSION_FILE"
plan changed
assert_eq "$ctxt $ctxl" "${PLAN_CTX[test]} ${PLAN_CTX[lint]}" "D11: another VERSION reads the same maps"
assert_eq 1 "$(find "$(devbox_map_dir)" -name 'test.*.map' | wc -l)" "D11: and the runner step has one map"
assert_eq "test=carry lint=run" "$(actions)" "D11: the step key keeps the version, so the lint runs once, and the runner step selects"
assert_eq "no test read a changed file" "$(reason_of test)" "D11: on an unchanged tree its selection carries"
assert_eq 0 "$(traced lint)" "D11: the lint is not traced again"
edit src/a.py
plan changed
assert_eq "test=select" "$(actions | cut -d' ' -f1)" "D11: a changed file selects on the kept map"
assert_eq "tests/test_a.py" "$(files_of test)" "the test file that read it"
DEVBOX_TRACE_FORMAT=2
plan changed
assert_ok "D11a: a new trace format starts a new map" test "${PLAN_CTX[test]} ${PLAN_CTX[lint]}" != "$ctxt $ctxl"
assert_eq "test=run lint=run" "$(actions)" "D11a: and runs each step in full"
assert_eq "1 1" "$(traced test) $(traced lint)" "D11a: traced"
DEVBOX_TRACE_FORMAT=1
DEVBOX_CLIENT_VERSION_FILE="$version_file"

echo "-- a devbox client bump in a lock file keeps the map context of a runner step"
# MEASURED: a project pins the devbox client in package.json or pyproject.toml,
# so each client release it adopts rewrites its lock file. The map context held
# the setup key, so every worktree that merged the bump found no map and ran
# every test file of every runner step in full.
#
# write_locks <dir> <client version> <left-pad-fixture version> <client rev>:
# the four lock formats in the shapes their tools write, each naming the
# client and one other package.
write_locks() {
  local d="$1" c="$2" p="$3" r="$4"
  mkdir -p "$d"
  cat >"$d/package-lock.json" <<EOF
{
  "name": "app-fixture",
  "version": "1.0.0",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {
      "name": "app-fixture",
      "version": "1.0.0",
      "devDependencies": {
        "@launchwrighthq/devbox-client": "github:launchwrighthq/devbox-client#v$c",
        "left-pad-fixture": "^1.0.0"
      }
    },
    "node_modules/@launchwrighthq/devbox-client": {
      "version": "$c",
      "resolved": "git+ssh://git@example.invalid/launchwrighthq/devbox-client.git#$r",
      "dev": true,
      "bin": {
        "devbox": "bin/devbox"
      }
    },
    "node_modules/left-pad-fixture": {
      "version": "$p",
      "resolved": "https://example.invalid/left-pad-fixture-$p.tgz",
      "integrity": "sha512-left-pad-fixture-$p",
      "dev": true
    }
  }
}
EOF
  cat >"$d/pnpm-lock.yaml" <<EOF
lockfileVersion: '9.0'

importers:

  .:
    devDependencies:
      '@launchwrighthq/devbox-client':
        specifier: github:launchwrighthq/devbox-client#v$c
        version: https://example.invalid/devbox-client/tar.gz/$r
      left-pad-fixture:
        specifier: ^1.0.0
        version: $p

packages:

  '@launchwrighthq/devbox-client@https://example.invalid/devbox-client/tar.gz/$r':
    resolution: {tarball: https://example.invalid/devbox-client/tar.gz/$r}
    version: $c
    hasBin: true

  left-pad-fixture@$p:
    resolution: {integrity: sha512-left-pad-fixture-$p}

snapshots:

  '@launchwrighthq/devbox-client@https://example.invalid/devbox-client/tar.gz/$r': {}

  left-pad-fixture@$p: {}
EOF
  cat >"$d/yarn.lock" <<EOF
# yarn lockfile v1


"@launchwrighthq/devbox-client@github:launchwrighthq/devbox-client#v$c":
  version "$c"
  resolved "https://example.invalid/devbox-client/tar.gz/$r"

app-tools-fixture@1.0.0:
  version "1.0.0"
  dependencies:
    "@launchwrighthq/devbox-client" "github:launchwrighthq/devbox-client#v$c"
    left-pad-fixture "^1.0.0"

left-pad-fixture@^1.0.0:
  version "$p"
  resolved "https://example.invalid/left-pad-fixture-$p.tgz#$p"
  integrity sha512-left-pad-fixture-$p
EOF
  cat >"$d/uv.lock" <<EOF
version = 1
requires-python = ">=3.11"

[[package]]
name = "app-fixture"
version = "1.0.0"
source = { editable = "." }
dependencies = [
    { name = "left-pad-fixture" },
]

[package.dev-dependencies]
dev = [
    { name = "devbox-client" },
]

[package.metadata]
requires-dist = [{ name = "left-pad-fixture", specifier = ">=1.0.0" }]

[package.metadata.requires-dev]
dev = [{ name = "devbox-client", git = "https://example.invalid/devbox-client?tag=v$c" }]

[[package]]
name = "devbox-client"
version = "$c"
source = { git = "https://example.invalid/devbox-client?tag=v$c#$r" }

[[package]]
name = "left-pad-fixture"
version = "$p"
source = { registry = "https://example.invalid/simple" }
sdist = { url = "https://example.invalid/left-pad-fixture-$p.tar.gz", hash = "sha256:$p" }
EOF
}
new_repo client
add_step test runner=pytest
manifest
lockline="$(grep '  package-lock.json$' "$M")"
assert_eq "$(printf 'setup\n%s\n' "$lockline" | sha256sum | cut -d' ' -f1)" "$(_devbox_plan_setup_key "$M")" \
  "a lock file with no devbox client entry hashes into the setup key as before"
assert_eq "$(_devbox_plan_setup_key "$M")" "$(_devbox_plan_map_setup_key "$M")" \
  "and the map's setup key equals the setup key"
write_locks "$TMP/locks-a" 1.0.0 1.0.0 1111111111111111111111111111111111111111
write_locks "$TMP/locks-b" 1.1.0 1.0.0 2222222222222222222222222222222222222222
write_locks "$TMP/locks-c" 1.0.0 1.0.1 1111111111111111111111111111111111111111
for f in package-lock.json pnpm-lock.yaml yarn.lock uv.lock; do
  cp "$TMP/locks-a/$f" .
  manifest
  s0="$(_devbox_plan_setup_key "$M")" m0="$(_devbox_plan_map_setup_key "$M")"
  assert_ok "$f: a lock file that names the client gives the map a setup key of its own" test "$m0" != "$s0"
  cp "$TMP/locks-b/$f" .
  manifest
  assert_ok "$f: a client bump changes the setup key" test "$(_devbox_plan_setup_key "$M")" != "$s0"
  assert_eq "$m0" "$(_devbox_plan_map_setup_key "$M")" "$f: and keeps the map's setup key"
  cp "$TMP/locks-c/$f" .
  manifest
  assert_ok "$f: a bump of another package changes the map's setup key" test "$(_devbox_plan_map_setup_key "$M")" != "$m0"
  cp "$TMP/locks-a/$f" .
done
for v in 1.0.0 1.0.1; do
  printf '{\n  "packages": {\n    "node_modules/@launchwrighthq/devbox-client-fixture": {\n      "version": "%s"\n    }\n  }\n}\n' "$v" >package-lock.json
  printf '"@launchwrighthq/devbox-client-fixture@^1.0.0":\n  version "%s"\n' "$v" >yarn.lock
  printf '[[package]]\nname = "devbox-client-fixture"\nversion = "%s"\n' "$v" >uv.lock
  manifest
  m0="${m1-}" m1="$(_devbox_plan_map_setup_key "$M")"
done
assert_ok "a package whose name only starts with the client's stays in the map's setup key" test "$m0" != "$m1"
cp "$TMP/locks-a"/* .
plan changed
assert_eq "test=run" "$(actions)" "the first plan of the step runs it in full"
pytest_trace
gate
ctx0="${PLAN_CTX[test]}" setup0="$PLAN_SETUP_KEY"
cp "$TMP/locks-b"/* .
plan changed
assert_eq "$ctx0" "${PLAN_CTX[test]}" "a client bump in all four lock files keeps the runner step's map context"
assert_ok "while the setup key changes" test "$PLAN_SETUP_KEY" != "$setup0"
assert_eq "test=carry" "$(actions)" "so the step selects on its kept map"
assert_eq "no test read a changed file" "$(reason_of test)" "and carries, since no test read the lock files"
cp "$TMP/locks-c/package-lock.json" .
plan changed
assert_ok "a bump of another package starts a new map context" test "${PLAN_CTX[test]}" != "$ctx0"
assert_eq "$ctx0" "${PLAN_RCTX[test]}" "and reads the map of the context before"
assert_eq "test=carry" "$(actions)" "where no test file read under node_modules/, so the step carries"
assert_eq "no test read a changed file" "$(reason_of test)" "with the reason"

echo "-- a devbox client pin in package.json or pyproject.toml selects no test"
# MEASURED: after a client bump every vitest test file read package.json, so
# selection picked every test file with the reason `read package.json`.
# pytest reads pyproject.toml in its own process, which counts for every file.
new_repo pin
add_step test runner=pytest
cat >package.json <<'EOF'
{
  "name": "app-fixture",
  "devDependencies": {
    "@launchwrighthq/devbox-client": "github:launchwrighthq/devbox-client#v1.0.0",
    "@launchwrighthq/devbox-client-fixture": "^1.0.0",
    "left-pad-fixture": "^1.0.0"
  }
}
EOF
cat >pyproject.toml <<'EOF'
[project]
name = "app-fixture"
dependencies = [
    "left-pad-fixture>=1.0.0",
    "devbox-client @ git+https://example.invalid/devbox-client@v1.0.0",
]

[project.optional-dependencies]
devbox = ["devbox-client @ git+https://example.invalid/devbox-client@v1.0.0"]
dev = ["pytest>=8", "devbox-client-fixture>=1.0.0"]
EOF
pin_trace() {
  trace test "read tests/test_a.py tests/test_a.py" "read tests/test_a.py package.json" \
    "read tests/test_b.py tests/test_b.py" "read tests/test_b.py src/b.py" \
    "read tests/test_c.py tests/test_c.py" "read - pyproject.toml"
}
manifest
assert_eq "package.json
pyproject.toml" "$(devbox_map_unpinned "$M" | cut -c67-)" "a package.json and a pyproject.toml that name the client each get an unpinned line"
assert_ok "with another hash than the manifest's" test -z "$(devbox_map_unpinned "$M" | grep -Fxf "$M")"
plan changed
pin_trace
gate
assert_ok "a complete gate keeps the unpinned lines beside its record" test -s "$(devbox_record_dir)/$LAST_RUN.unpinned"
sed -i 's|devbox-client#v1.0.0|devbox-client#v1.1.0|' package.json
plan changed
assert_eq "test=carry" "$(actions)" "a package.json change that only moves the client pin selects no test"
assert_eq "no test read a changed file" "$(reason_of test)" "and the step carries on its map"
gate
sed -i 's|devbox-client@v1.0.0|devbox-client@v1.1.0|g' pyproject.toml
plan changed
assert_eq "test=carry" "$(actions)" "a pyproject.toml change that only moves the client pin selects no test"
assert_eq "no test read a changed file" "$(reason_of test)" "and the step carries on its map"
gate
cp package.json "$TMP/package.json"
sed -i 's|"@launchwrighthq/devbox-client-fixture": "^1.0.0"|"@launchwrighthq/devbox-client-fixture": "^1.0.1"|' package.json
plan changed
assert_eq "test=select" "$(actions)" "a package whose name only starts with the client's is no pin"
assert_eq "tests/test_a.py" "$(files_of test)" "so the test file that read package.json runs"
cp "$TMP/package.json" package.json
sed -i 's|"left-pad-fixture": "^1.0.0"|"left-pad-fixture": "^1.0.1"|' package.json
plan changed
assert_eq "test=select" "$(actions)" "another dependency line of package.json selects"
assert_eq "tests/test_a.py" "$(files_of test)" "exactly the test file that read it"
assert_eq "read package.json" "$(freason_of test tests/test_a.py)" "with the reason"
cp "$TMP/package.json" package.json
sed -i 's|"pytest>=8"|"pytest>=9"|' pyproject.toml
plan changed
assert_eq "test=run" "$(actions)" "another line of pyproject.toml, a configuration of pytest, runs the step in full"
assert_ok "and the reason names it" contains "pyproject.toml, a configuration of its runner, changed" "$(reason_of test)"

echo "-- a map an older client wrote keeps no test file its last full run left out"
# MEASURED: a project took a folder out of its pytest testpaths, and a full run
# passed under a client older than the map drop of a passed full run. The map
# kept the test files of that folder, a resumed gate of the next client ran
# its test lines by path, pytest loaded their conftest anyway, and the step
# died at load with exit 4.
new_repo stale
add_step test runner=pytest narrow=failed
plan changed
pytest_trace
gate file=test:pytest:tests/test_a.py:pass file=test:pytest:tests/test_b.py:pass file=test:pytest:tests/test_c.py:pass
older_run="$LAST_RUN"
plan full
trace test \
  "read tests/test_a.py tests/test_a.py" "read tests/test_a.py src/a.py" "read tests/test_a.py tests/conftest.py" \
  "read tests/test_b.py tests/test_b.py" "read tests/test_b.py src/b.py" "read tests/test_b.py tests/conftest.py" \
  "read - pytest.ini" "list - tests"
gate file=test:pytest:tests/test_a.py:pass file=test:pytest:tests/test_b.py:pass
map="$(devbox_map_dir)/test.${PLAN_CTX[test]}.map"
assert_fail "a full run that passed without tests/test_c.py drops it from the map" grep -q $'^file\ttests/test_c.py\t' "$map"
# The line an older client kept: its last pass is the earlier run, and it read
# the conftest.
conftest_id="$(awk -F'\t' '$1 == "path" && $3 == "tests/conftest.py" { print $2 }' "$map")"
printf 'file\ttests/test_c.py\t%s\tcomplete\t%s\n' "$older_run" "$conftest_id" >>"$map"
assert_eq "tests/test_c.py" "$(devbox_map_uncollected test "${PLAN_CTX[test]}")" \
  "the map reader names the file the last full run neither traced nor recorded"
edit tests/conftest.py
plan changed
assert_eq "test=select" "$(actions)" "a conftest edit selects"
assert_eq "tests/test_a.py
tests/test_b.py" "$(files_of test)" "and the selection leaves out the file the last full run did not collect"
assert_eq "tests/test_a.py
tests/test_b.py" "$(awk -F'\t' '$1 == "test" { print $3 }' "$P")" "and so do the test lines, which a resume runs by path"
rm "$(devbox_record_dir)/$LAST_RUN.record"
assert_eq "" "$(devbox_map_uncollected test "${PLAN_CTX[test]}")" "with the record of that full run pruned, the reader names nothing"

echo "-- a red rerun with no change runs its failed and unfinished files, and no partial file that passed"
# MEASURED: a full gate ended red, and the next devbox verify with no change
# ran partial test files of one step beside its failed file. The partial files
# had passed in the red run, and no input of the step had changed since.
new_repo rerun
add_step test runner=pytest narrow=failed
# The trace of a run of the test files named: test_a.py reads the data file,
# test_b.py starts a child process, so it is partial.
rerun_trace() {
  local t
  local -a lines=("read - pytest.ini")
  for t in "$@"; do
    case "$t" in
      tests/test_a.py) lines+=("read $t src/a.py" "read $t data/one.json" "read $t tests/conftest.py") ;;
      tests/test_b.py) lines+=("read $t src/b.py" "read $t tests/conftest.py" "partial $t child process (subprocess.Popen python)") ;;
      tests/test_c.py) lines+=("read $t tests/conftest.py") ;;
    esac
  done
  trace test "${lines[@]}"
}
plan changed
rerun_trace tests/test_a.py tests/test_b.py tests/test_c.py
gate file=test:pytest:tests/test_a.py:pass file=test:pytest:tests/test_b.py:pass file=test:pytest:tests/test_c.py:pass
edit src/a.py
plan changed
assert_eq "tests/test_a.py
tests/test_b.py" "$(files_of test)" "an edit selects the file that read it, and the partial file, since an input of its step changed"
rerun_trace tests/test_a.py tests/test_b.py
gate test=fail:1 file=test:pytest:tests/test_a.py:fail file=test:pytest:tests/test_b.py:pass
plan changed
assert_eq "test=select" "$(actions)" "a rerun of the red step with no change selects"
assert_eq "tests/test_a.py" "$(files_of test)" "only the failed file: the partial file passed in the red run, and no input changed since"
assert_eq "test  select 1 files  selected 1 of 3 test files
  tests/test_a.py  failed" "$(devbox_plan_print)" "--plan names the failed file and its reason"
edit data/one.json
plan changed
assert_eq "tests/test_a.py
tests/test_b.py" "$(files_of test)" "the same rerun with a changed input of the step runs the partial file too"
assert_eq "failed partial" "$(freason_of test tests/test_a.py) $(freason_of test tests/test_b.py)" "each with its reason"
printf 'data/one.json v1\n' >data/one.json
plan changed
rerun_trace tests/test_a.py
gate test=fail:137 file=test:pytest:tests/test_a.py:open
plan changed
assert_eq "test=select" "$(actions)" "a step a crash stopped with a file still running selects"
assert_eq "tests/test_a.py" "$(files_of test)" "its unfinished file alone, and no partial file that passed"
assert_eq "unfinished" "$(freason_of test tests/test_a.py)" "with the reason unfinished"
gate test=fail:137
plan changed
assert_eq "test=run" "$(actions)" "a crash that names no file runs the step in full"

echo "-- a lock file edit selects the test files that read a changed package"
# MEASURED: a one-entry package-lock.json edit, one dev dependency moved from
# one git tag to another, started a new map for every runner step, so the
# whole suite ran in full again.
new_repo lock
add_step web runner=vitest dir=web/
# lock_json <dep-fixture version> <left-pad-fixture version> [<vite-plugin-fixture
# version> [<@types/node version>]]: app-lib-fixture depends on dep-fixture and
# has @types/node as its peer. The vite plugin is a package that only the
# config, which web/vitest.config.ts holds, loads in the main vitest process.
lock_json() {
  cat >package-lock.json <<EOF
{
  "name": "app-fixture",
  "version": "1.0.0",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {
      "name": "app-fixture",
      "devDependencies": {
        "@types/node": "^22.0.0",
        "app-lib-fixture": "^1.0.0",
        "left-pad-fixture": "^1.0.0",
        "vite-plugin-fixture": "^1.0.0"
      }
    },
    "node_modules/@types/node": {
      "version": "${4:-22.0.0}"
    },
    "node_modules/app-lib-fixture": {
      "version": "1.0.0",
      "dependencies": {
        "dep-fixture": "^1.0.0"
      },
      "peerDependencies": {
        "@types/node": "*"
      }
    },
    "node_modules/vite-plugin-fixture": {
      "version": "${3:-1.0.0}"
    },
    "node_modules/dep-fixture": {
      "version": "$1"
    },
    "node_modules/left-pad-fixture": {
      "version": "$2",
      "resolved": "git+ssh://git@example.invalid/left-pad-fixture.git#v$2"
    }
  }
}
EOF
}
printf "import { defineConfig } from 'vitest/config'\nimport plugin from 'vite-plugin-fixture'\nexport default defineConfig({ plugins: [plugin()] })\n" \
  >web/vitest.config.ts
w_trace() { trace web "read web/src/w.test.ts web/src/w.ts" "setup web/src/w.test.ts node_modules/app-lib-fixture/"; }
lock_json 1.0.0 1.0.0
plan changed
trace web "read web/src/w.test.ts web/src/w.ts" "setup web/src/w.test.ts node_modules/app-lib-fixture/" \
  "read web/src/v.test.ts web/src/w.ts" "setup web/src/v.test.ts node_modules/left-pad-fixture/"
gate
assert_eq 1 "$(find "$(devbox_map_dir)/../locks" -name '*.gz' | wc -l)" "a complete gate keeps a copy of the lock file"
plan changed
assert_eq "web=carry" "$(actions)" "an unchanged lock file carries"
lock_json 1.0.0 1.0.1
plan changed
assert_ok "a lock file edit gives the runner step a new context" test "${PLAN_CTX[web]}" != "${PLAN_RCTX[web]}"
assert_eq "web=select" "$(actions)" "and selects on the map of the context before"
assert_eq "web/src/v.test.ts" "$(files_of web)" "only the test file that read the package whose entry changed"
assert_eq "web  select 1 files  selected 1 of 2 test files
  web/src/v.test.ts  lock left-pad-fixture" "$(devbox_plan_print)" "--plan names the package"
trace web "read web/src/v.test.ts web/src/w.ts" "setup web/src/v.test.ts node_modules/left-pad-fixture/"
gate
plan changed
assert_eq "web=carry" "$(actions)" "the selection passed, so the next plan carries"
lock_json 1.0.1 1.0.1
plan changed
assert_eq "web/src/w.test.ts" "$(files_of web)" "a changed dependency selects the test file that read the package depending on it"
assert_eq "lock app-lib-fixture" "$(freason_of web web/src/w.test.ts)" "with the package it read"
w_trace
gate
printf '{\n  "lockfileVersion": 1,\n  "dependencies": {}\n}\n' >package-lock.json
plan changed
assert_eq "web=run" "$(actions)" "a lock file the client cannot map to packages runs the step in full"
assert_ok "and the plan line says why" \
  contains "a lock file change the client cannot map to packages: package-lock.json: it holds no \"packages\" object" "$(reason_of web)"
lock_json 1.0.1 1.0.1
plan changed
assert_eq "web=carry" "$(actions)" "the lock file of the last pass carries again"
rm -rf "$(devbox_map_dir)/../locks"
lock_json 1.0.1 1.0.2
plan changed
assert_eq "web=run" "$(actions)" "a lock file edit with no copy of the lock file of a pass runs the step in full"
assert_ok "and the plan line says why" contains "no copy of package-lock.json as its last pass read it" "$(reason_of web)"
both_trace() {
  trace web "read web/src/w.test.ts web/src/w.ts" "setup web/src/w.test.ts node_modules/app-lib-fixture/" \
    "read web/src/v.test.ts web/src/w.ts" "setup web/src/v.test.ts node_modules/left-pad-fixture/"
}
both_trace
gate
lock_json 1.0.1 1.0.2 1.0.1
plan changed
assert_eq "web=run" "$(actions)" "a vitest step runs in full for a changed package that its config imports, which the main process loads"
assert_ok "and the plan line names it" contains "a changed package that the vitest main process loads: vite-plugin-fixture" "$(reason_of web)"
both_trace
gate
lock_json 1.0.1 1.0.2 1.0.1 22.0.1
plan changed
assert_eq "web=carry" "$(actions)" "a bump of @types/node, a peer of a package a test read, selects no file, since no test loads type declarations"
assert_eq "no test read a changed file" "$(reason_of web)" "with the reason"

echo "-- a changed package runs a vitest step in full only when its main process can load it"
# MEASURED: a rule that ran a vitest step in full for every changed direct
# dependency that no test of the step read ran a step for a package that only
# another step's tests read, and for a lint plugin that a transitive bump
# reached, so every vitest step of a project ran in full.
new_repo two
add_step web runner=vitest dir=web/
add_step api runner=vitest dir=api/
lock_json 1.0.0 1.0.0
plan changed
both_trace
trace api "read api/src/a.test.ts api/src/a.ts" "setup api/src/a.test.ts node_modules/app-lib-fixture/"
gate
lock_json 1.0.0 1.0.1
plan changed
assert_eq "web=select api=carry" "$(actions)" "a package that only another step's tests read selects nothing in this step"
assert_eq "web/src/v.test.ts" "$(files_of web)" "and the step whose test read it selects that test file"
# lock_lint <dep-fixture version>: app-lib-fixture and eslint-fixture, a lint
# plugin that no vitest process loads, both depend on dep-fixture.
lock_lint() {
  cat >package-lock.json <<EOF
{
  "lockfileVersion": 3,
  "packages": {
    "": {
      "devDependencies": {
        "app-lib-fixture": "^1.0.0",
        "eslint-fixture": "^1.0.0"
      }
    },
    "node_modules/app-lib-fixture": {
      "version": "1.0.0",
      "dependencies": {
        "dep-fixture": "^1.0.0"
      }
    },
    "node_modules/eslint-fixture": {
      "version": "1.0.0",
      "dependencies": {
        "dep-fixture": "^1.0.0"
      }
    },
    "node_modules/dep-fixture": {
      "version": "$1"
    }
  }
}
EOF
}
new_repo lint
add_step web runner=vitest dir=web/
lock_lint 1.0.0
plan changed
trace web "read web/src/w.test.ts web/src/w.ts" "setup web/src/w.test.ts node_modules/app-lib-fixture/" \
  "read web/src/v.test.ts web/src/w.ts"
gate
lock_lint 1.0.1
plan changed
assert_eq "web=select" "$(actions)" "a transitive bump that reaches a lint plugin selects by trace"
assert_eq "web/src/w.test.ts" "$(files_of web)" "only the test file that read a package depending on the bump"

new_repo gsetup
add_step web runner=vitest dir=web/
# The config names a globalSetup file, which imports a local file, which
# imports left-pad-fixture by a subpath. The main vitest process runs it.
cat >web/vitest.config.mts <<'EOF'
import { defineConfig } from 'vitest/config';

export default defineConfig({
  test: {
    globalSetup: [
      './src/global-setup.ts',
    ],
  },
});
EOF
printf "import { pad } from './pad.js';\nexport default function setup() { pad(); }\n" >web/src/global-setup.ts
printf 'import leftPad from "left-pad-fixture/lib/index.js";\nexport const pad = () => leftPad("x", 2);\n' >web/src/pad.ts
lock_json 1.0.0 1.0.0
plan changed
w_trace
gate
lock_json 1.0.0 1.0.1
plan changed
assert_eq "web=run" "$(actions)" "a package that a globalSetup file imports through a local file runs the step in full"
assert_ok "and the plan line names it" contains "a changed package that the vitest main process loads: left-pad-fixture" "$(reason_of web)"
w_trace
gate
lock_json 1.0.1 1.0.1
plan changed
assert_eq "web=select" "$(actions)" "a package that no file of the main process imports still selects by trace"
assert_eq "web/src/w.test.ts" "$(files_of web)" "the test file that read the package depending on it"

new_repo badcfg
add_step web runner=vitest dir=web/
printf "import { shared } from './vitest.shared'\nexport default shared\n" >web/vitest.config.ts
lock_json 1.0.0 1.0.0
plan changed
w_trace
gate
lock_json 1.0.0 1.0.1
plan changed
assert_eq "web=run" "$(actions)" "a config whose local import the client cannot read runs the step in full"
assert_ok "and the plan line says why" \
  contains "the client cannot read what the vitest main process loads: the import ./vitest.shared of web/vitest.config.ts names no file of the checkout" "$(reason_of web)"

# MEASURED: a plugin of the main process wrote the code of a module as a string,
# with an import of a file beside that module. The client took it for an import
# of the plugin, so each lock file edit ran every vitest step in full.
new_repo quoted
add_step web runner=vitest dir=web/
printf "import { code } from './plugin'\nexport default code\n" >web/vitest.config.ts
printf 'import vp from "vite-plugin-quoted";\nexport const code = [vp, "() => import('"'./beside.tsx'"')", "import('"'./real'"')"];\n' >web/plugin.ts
printf 'import "left-pad-fixture";\n' >web/real.ts
lock_json 1.0.0 1.0.0
uvlock() { printf 'version = 1\nrequires-python = ">=3.12"\n\n[[package]]\nname = "one"\nversion = "%s"\nsource = { registry = "https://pypi.org/simple" }\n' "$1" >uv.lock; }
uvlock 1.0
plan changed
w_trace
gate
lock_json 1.0.1 1.0.1
plan changed
assert_eq "web=run" "$(actions)" "an import in a quoted string that names a file of the checkout still counts"
assert_ok "and the plan line names its package" contains "loads: left-pad-fixture" "$(reason_of web)"
rm web/real.ts
plan changed
w_trace
gate
lock_json 1.0.1 1.0.2
plan changed
assert_eq "web=carry" "$(actions)" "an import in a quoted string that names no file does not stop the selection"
printf "import './gone'\n" >>web/plugin.ts
plan changed
w_trace
gate
uvlock 1.1
plan changed
assert_fail "a uv.lock edit never asks what the vitest main process loads" contains "main process" "$(reason_of web)"

# MEASURED: the scan printed a `pkg` line for the package before it found that
# the package exports no file, and that line joined the reason, so --plan
# printed a stray line under the step's line.
new_repo wsdist
add_step web runner=vitest dir=web/
mkdir -p packages/preset
printf '{\n  "name": "@app/preset",\n  "exports": {\n    "./vitest": "./dist/v.js"\n  }\n}\n' >packages/preset/package.json
printf "import { preset } from '@app/preset/vitest'\nexport default preset()\n" >web/vitest.config.ts
lock_json 1.0.0 1.0.0
plan changed
w_trace
gate
lock_json 1.0.0 1.0.1
plan changed
assert_eq "web=run" "$(actions)" "a package of this checkout that exports no file for the import runs the step in full"
assert_ok "with the reason" contains "; the client cannot read what the vitest main process loads: the package @app/preset of this checkout, which web/vitest.config.ts imports, exports no file for ./vitest" \
  "$(reason_of web)"
assert_eq 1 "$(devbox_plan_print | wc -l)" "and --plan prints the step on one line"

echo "-- DEVBOX_VITEST_MAIN_FILES names the files the main vitest process loads by a computed path"
# MEASURED: a preset loads each workspace package's tests/vitest.plugins.mts
# through a path it computes, which no scan of the config can follow, so a
# vite plugin that only that file imports selected by trace.
# main_files_repo <repo> <DEVBOX_VITEST_MAIN_FILES>: a gate in which a test
# read the plugin, then a bump of the plugin.
main_files_repo() {
  new_repo "$1"
  add_step web runner=vitest dir=web/
  [ -z "$2" ] || printf 'DEVBOX_VITEST_MAIN_FILES="%s"\n' "$2" >>.devbox/config.env
  DEVBOX_VITEST_MAIN_FILES="$2"
  printf "import { join } from 'node:path'\nconst plugins = join(import.meta.dirname, 'tests', 'vitest.plugins.mts')\nexport default async () => ({ plugins: (await import(plugins)).default })\n" \
    >web/vitest.config.ts
  mkdir -p web/tests
  printf "import plugin from 'vite-plugin-fixture'\nexport default [plugin()]\n" >web/tests/vitest.plugins.mts
  lock_json 1.0.0 1.0.0
  plan changed
  trace web "read web/src/w.test.ts web/src/w.ts" \
    "read web/src/v.test.ts web/src/w.ts" "setup web/src/v.test.ts node_modules/vite-plugin-fixture/"
  gate
  lock_json 1.0.0 1.0.0 1.0.1
  plan changed
}
main_files_repo mainnone ""
assert_eq "web=select" "$(actions)" "without the key, a plugin that only a computed path loads selects by trace"
assert_eq "web/src/v.test.ts" "$(files_of web)" "the test file that read the plugin"
main_files_repo mainpath web/tests/vitest.plugins.mts
assert_eq "web=run" "$(actions)" "a plugin that a file of DEVBOX_VITEST_MAIN_FILES imports runs the step in full"
assert_ok "and the plan line names it" contains "a changed package that the vitest main process loads: vite-plugin-fixture" "$(reason_of web)"
main_files_repo mainglob "nothing/*.mts **/tests/vitest.plugins.mts"
assert_eq "web=run" "$(actions)" "a ** pattern matches the file in any folder, and a pattern that matches no file is no error"
assert_ok "and the plan line names it" contains "a changed package that the vitest main process loads: vite-plugin-fixture" "$(reason_of web)"
main_files_repo mainmiss "tests/*.mts */vitest.plugins.mts"
assert_eq "web=select" "$(actions)" "a * matches within one folder, so patterns that miss the file select by trace"
printf '%064d  %s\n' 0 tests/vitest.plugins.mts 0 a/b/tests/vitest.plugins.mts 0 a/tests/vitest.plugins.mtsx \
  0 tests/vitestXplugins.mts 0 a/tests/x/vitest.plugins.mts 0 web/a.setup.mts 0 web/a/b.setup.mts >"$TMP/globs"
assert_eq "tests/vitest.plugins.mts
a/b/tests/vitest.plugins.mts
web/a.setup.mts" "$(DEVBOX_VITEST_MAIN_FILES="**/tests/vitest.plugins.mts web/*.setup.mts" _devbox_plan_main_files "$TMP/globs")" \
  "** matches no folder or several, * stays within one folder, . matches only a dot, and a pattern matches the whole path"

echo "-- the lock file copies that a pass names stay"
# MEASURED: the 16 newest copies were kept, so the copies that the passes of
# older maps still named went, and the next lock file edit ran in full.
new_repo copies
add_step web runner=vitest dir=web/
lock_json 1.0.0 1.0.0
plan changed
both_trace
gate
LOCKS="$(devbox_map_dir)/../locks"
first="$(sha256sum <package-lock.json | cut -c1-64).gz"
touch -d '3 hours ago' "$LOCKS/$first"
for i in $(seq 1 20); do
  printf 'old %s\n' "$i" | gzip -c >"$LOCKS/$(printf '%064d' "$i").gz"
  touch -d '2 hours ago' "$LOCKS/$(printf '%064d' "$i").gz"
done
printf 'new\n' | gzip -c >"$LOCKS/$(printf 'f%063d' 1).gz"
lock_json 1.0.0 1.0.1
plan changed
trace web "read web/src/v.test.ts web/src/w.ts" "setup web/src/v.test.ts node_modules/left-pad-fixture/"
gate
assert_ok "the copy that the pass of w.test.ts names stays, though it is the oldest of 23" test -f "$LOCKS/$first"
assert_eq 0 "$(find "$LOCKS" -name '0*.gz' | wc -l)" "an old copy that no pass names is removed"
assert_fail "and so is a new one: the age of a copy decides nothing" test -f "$LOCKS/$(printf 'f%063d' 1).gz"
assert_ok "the copy of this tree stays" test -f "$LOCKS/$(sha256sum <package-lock.json | cut -c1-64).gz"
lock_json 1.0.1 1.0.1
plan changed
assert_eq "web/src/w.test.ts" "$(files_of web)" "so a lock file edit still selects by the copy of the oldest pass"
DEVBOX_LOCK_MAX=1
manifest
devbox_plan_store_locks "$M"
assert_eq "$(sha256sum <package-lock.json | cut -c1-64).gz" "$(cd "$LOCKS" && ls)" \
  "past DEVBOX_LOCK_MAX the oldest copies go, never the copy of this tree"
DEVBOX_LOCK_MAX=64

echo "-- what a lock file edit names, by format"
new_repo formats
cp "$TMP/locks-a"/* .
manifest
devbox_plan_store_locks "$M"
for f in package-lock.json pnpm-lock.yaml yarn.lock uv.lock; do
  sha="$(sha256sum <"$TMP/locks-a/$f" | cut -c1-64)"
  cp "$TMP/locks-b/$f" .
  rc=0; out="$(_devbox_plan_lock_diff "$f" "$sha")" || rc=$?
  assert_eq "0 " "$rc $out" "$f: a devbox client bump names no package"
  cp "$TMP/locks-c/$f" .
  rc=0; out="$(_devbox_plan_lock_diff "$f" "$sha")" || rc=$?
  case "$f" in
    package-lock.json|pnpm-lock.yaml) assert_eq "0 name left-pad-fixture" "$rc $out" "$f: a bump of another package names it" ;;
    uv.lock) assert_eq "0 name py:left-pad-fixture" "$rc $out" "$f: a bump of another package names its distribution" ;;
    yarn.lock) assert_eq "3 yarn.lock changed, and the client reads no package entry of yarn.lock" "$rc $out" \
      "$f: a bump of another package cannot be mapped" ;;
  esac
done
printf 'lockfileVersion: %s\n' "'6.0'" >pnpm-lock.yaml
rc=0; out="$(_devbox_plan_lock_diff pnpm-lock.yaml "$(sha256sum <"$TMP/locks-a/pnpm-lock.yaml" | cut -c1-64)")" || rc=$?
assert_eq "3 pnpm-lock.yaml: a line outside its package entries changed" "$rc $out" "a pnpm-lock.yaml header change cannot be mapped"

# lock_diff <file>: what the lock file in $TMP/lock-old, kept as a pass's
# copy, and <file> in this tree differ by, as `<rc> <lines>`.
lock_diff() {
  local f="$1" sha rc=0 out
  cp "$TMP/lock-old" "$f"
  manifest
  devbox_plan_store_locks "$M"
  sha="$(sha256sum <"$f" | cut -c1-64)"
  cp "$TMP/lock-new" "$f"
  out="$(_devbox_plan_lock_diff "$f" "$sha")" || rc=$?
  printf '%s %s' "$rc" "$(printf '%s\n' "$out" | LC_ALL=C sort | xargs)"
}
# uv_lock <version of core-lib> [<sed expression>...]: app is a package of
# this repository. mid-lib depends on core-lib, pytest-plug on pytest, and
# extra-lib is in the lock file and not in app's own list.
uv_lock() {
  local e
  local -a edits=()
  for e in "${@:2}"; do edits+=(-e "$e"); done
  sed "${edits[@]:--e;}" <<EOF
version = 1
revision = 3
requires-python = ">=3.12"

[manifest]
members = [
    "app",
    "part",
]

[[package]]
name = "app"
version = "0.0.0"
source = { editable = "apps/app" }
dependencies = [
    { name = "mid-lib" },
]

[package.metadata]
requires-dist = [{ name = "mid-lib", specifier = ">=1" }]

[[package]]
name = "core-lib"
version = "$1"
source = { registry = "https://example.invalid/simple" }
sdist = { url = "https://example.invalid/core-lib-$1.tar.gz", hash = "sha256:$1" }

[[package]]
name = "extra-lib"
version = "1.0.0"
source = { registry = "https://example.invalid/simple" }

[[package]]
name = "git-lib"
version = "1.0.0"
source = { git = "https://example.invalid/git-lib?tag=v1#1111" }

[[package]]
name = "mid-lib"
version = "1.0.0"
source = { registry = "https://example.invalid/simple" }
dependencies = [
    { name = "core-lib", marker = "sys_platform == 'linux'" },
]

[package.optional-dependencies]
more = [
    { name = "git-lib" },
]

[[package]]
name = "part"
version = "0.0.0"
source = { editable = "modules/part" }

[package.optional-dependencies]
fast = [
    { name = "extra-lib" },
]

[[package]]
name = "pytest"
version = "9.0.0"
source = { registry = "https://example.invalid/simple" }

[[package]]
name = "pytest-plug"
version = "1.0.0"
source = { registry = "https://example.invalid/simple" }
dependencies = [
    { name = "pytest" },
]
EOF
}
# uv_diff <text>...: what uv_lock 1.0.0 and the edited one differ by.
uv_diff() { uv_lock 1.0.0 >"$TMP/lock-old"; uv_lock "$@" >"$TMP/lock-new"; lock_diff uv.lock; }
add_block() { printf '%s' "\$a [[package]]\\nname = \"$1\"\\nversion = \"1.0.0\"\\nsource = { registry = \"https://example.invalid/simple\" }\\n$2"; }
assert_eq "0 name py:core-lib name py:mid-lib" "$(uv_diff 1.0.1)" "uv.lock: a bump names the distribution and each one that depends on it"
assert_eq "0 name py:git-lib name py:mid-lib" "$(uv_diff 1.0.0 's/v1#1111/v2#2222/')" "uv.lock: a new tag of a git source names it, through an optional dependency too"
assert_eq "0 name py:pytest name py:pytest-plug" "$(uv_diff 1.0.0 '/name = "pytest-plug"/,/^source/s/1.0.0/1.0.1/')" \
  "uv.lock: a change of a distribution that needs pytest is a change of pytest"
assert_eq "0 name py:? name py:new-lib" "$(uv_diff 1.0.0 "$(add_block new-lib '')")" "uv.lock: an added distribution also names the unknown one"
assert_eq "0 name py:? name py:pytest name py:pytest-plug name py:respx" "$(uv_diff 1.0.0 "$(add_block respx '')")" \
  "uv.lock: an added plugin that does not say it needs pytest is a change of pytest"
assert_eq "0 name py:? name py:extra-lib" "$(uv_diff 1.0.0 '/editable = "apps\/app"/,/^]/s/{ name = "mid-lib" },/&\n    { name = "extra-lib" },/')" \
  "uv.lock: a dependency line of a repository package names a distribution whose entry did not change"
assert_eq "0 name py:? name py:extra-lib name py:part" "$(uv_diff 1.0.0 '/editable = "apps\/app"/,/^]/s/{ name = "mid-lib" },/&\n    { name = "part", extra = ["fast"] },/')" \
  "uv.lock: an extra of a repository package names what it installs"
assert_eq "0 " "$(uv_diff 1.0.0 's/specifier = ">=1"/specifier = ">=1.0"/' 's/^    "part",/    "part-two",/')" \
  "uv.lock: the constraints and the names of the repository's packages name nothing"
assert_eq "3 uv.lock: a line outside its package entries changed" "$(uv_diff 1.0.0 's/>=3.12/>=3.13/')" "uv.lock: another Python range cannot be mapped"
assert_eq "3 uv.lock: the source of core-lib changed" "$(uv_diff 1.0.0 '/name = "core-lib"/,/^source/s|invalid/simple|invalid/other|')" "uv.lock: a changed source cannot be mapped"
assert_eq "3 uv.lock: the source of git-lib changed" "$(uv_diff 1.0.0 's|invalid/git-lib|invalid/fork-lib|')" "uv.lock: another repository of a git source cannot be mapped"
assert_eq "3 uv.lock: it names a new package index" "$(uv_diff 1.0.0 "$(add_block new-lib '' | sed 's|invalid/simple|invalid/other|')")" \
  "uv.lock: a new package index cannot be mapped"
printf 'version = 1\n' >"$TMP/lock-new"
assert_eq "3 uv.lock: it holds no [[package]] entry" "$(lock_diff uv.lock)" "uv.lock: a file with no package entry cannot be mapped"

echo "-- a uv.lock edit selects the pytest files that imported a changed distribution"
new_repo uvlock
add_step test runner=pytest
rm package-lock.json
V=.venv/site-packages
uv_lock 1.0.0 >uv.lock
uv_trace() {
  trace test "read tests/test_a.py src/a.py" "setup tests/test_a.py $V/mid-lib/" "setup tests/test_a.py $V/core-lib/" \
    "read tests/test_b.py src/b.py" "setup tests/test_b.py $V/extra-lib/" "setup tests/test_b.py $V/?/" \
    "read tests/test_c.py src/a.py" "setup - $V/pytest/" "setup - $V/pytest-plug/" "read - pytest.ini"
}
plan changed
uv_trace
gate
uv_lock 1.0.1 >uv.lock
plan changed
assert_eq "test=select" "$(actions)" "a uv.lock edit selects"
assert_eq "tests/test_a.py" "$(files_of test)" "only the test file that imported the changed distribution"
assert_eq "lock core-lib" "$(freason_of test tests/test_a.py)" "and names it"
assert_eq "lock core-lib" "$(printf '%s' "${PLAN_FCODE[test$'\t'tests/test_a.py]} ${PLAN_FPATH[test$'\t'tests/test_a.py]}")" "in the record too"
uv_lock 1.0.0 "$(add_block new-lib '')" >uv.lock
plan changed
assert_eq "tests/test_b.py" "$(files_of test)" "an added distribution selects the test file whose import found no module"
assert_eq "lock uv.lock" "$(freason_of test tests/test_b.py)" "with the lock file as the reason"
uv_lock 1.0.0 '/name = "pytest"/,/^source/s/9.0.0/9.0.1/' >uv.lock
plan changed
assert_eq 3 "$(files_of test | wc -l)" "a change of pytest selects every test file"
uv_lock 1.0.0 '/name = "pytest-plug"/,/^source/s/1.0.0/1.0.1/' >uv.lock
plan changed
assert_eq 3 "$(files_of test | wc -l)" "a change of a plugin selects every test file"
uv_lock 1.0.0 's/>=3.12/>=3.13/' >uv.lock
plan changed
assert_eq "test=run lock-unmapped uv.lock" "$(actions) ${PLAN_CODE[test]} ${PLAN_FIRSTDIFF[test]}" "a change that maps to no distribution runs the step in full"
uv_lock 1.0.0 >uv.lock
plan changed
assert_eq "test=carry" "$(actions)" "the lock file of the last pass carries"

echo "-- a map whose tracer named no distribution selects every test file once"
new_repo uvold
add_step test runner=pytest
rm package-lock.json
uv_lock 1.0.0 >uv.lock
plan changed
trace test "read tests/test_a.py src/a.py" "read tests/test_b.py src/b.py" "setup tests/test_b.py .venv/" "read tests/test_c.py src/a.py" \
  "setup - .venv/" "read - pytest.ini"
gate
uv_lock 1.0.1 >uv.lock
plan changed
assert_eq 3 "$(files_of test | wc -l)" "each file runs, because pytest itself read every distribution"
uv_lock 1.0.0 >uv.lock
edit src/b.py
plan changed
assert_eq "tests/test_b.py" "$(files_of test)" "a selection of one file under the new tracer"
trace test "read tests/test_b.py src/b.py" "setup tests/test_b.py $V/extra-lib/" "setup - $V/pytest/" "read - pytest.ini"
gate
uv_lock 1.0.1 >uv.lock
plan changed
assert_eq "tests/test_a.py
tests/test_c.py" "$(files_of test)" "lets that file go, and the files that did not run keep the reads of the older tracer"
trace test "read tests/test_a.py src/a.py" "setup tests/test_a.py $V/core-lib/" "read tests/test_c.py src/a.py" "setup - $V/pytest/" "read - pytest.ini"
gate
uv_lock 1.0.2 >uv.lock
plan changed
assert_eq "tests/test_a.py" "$(files_of test)" "after they ran once, only the importer is selected"

cd "$TMP/formats" || exit 1
manifest
# pnpm_importers <version of foo in modules/a> [<dependenciesMeta line>]
pnpm_importers() {
  cat <<EOF
lockfileVersion: '9.0'

importers:

  .: {}

  modules/a:
    dependencies:
      foo:
        specifier: ^$1
        version: $1
${2-}
  modules/b:
    dependencies:
      foo:
        specifier: ^1.0.0
        version: 1.0.0

packages:

  foo@1.0.0:
    resolution: {integrity: sha512-aaa}

  foo@2.0.0:
    resolution: {integrity: sha512-bbb}

snapshots:

  foo@1.0.0: {}

  foo@2.0.0: {}
EOF
}
pnpm_importers 1.0.0 >"$TMP/lock-old"
pnpm_importers 2.0.0 >"$TMP/lock-new"
assert_eq "0 name foo" "$(lock_diff pnpm-lock.yaml)" \
  "an importer that moves to another version of a package names it, with no packages or snapshots entry changed"
pnpm_importers 1.0.0 $'    dependenciesMeta:\n      foo:\n        injected: true\n' >"$TMP/lock-new"
assert_eq "3 pnpm-lock.yaml: a line outside its package entries changed" "$(lock_diff pnpm-lock.yaml)" \
  "another line of an importer is the header"
# pnpm_v5 <integrity>: lockfileVersion 5.4, whose keys join the peers with `_`.
pnpm_v5() {
  cat <<EOF
lockfileVersion: 5.4

importers:

  .:
    specifiers:
      foo: ^1.0.0
    dependencies:
      foo: 1.0.0_react@18.2.0

packages:

  /foo/1.0.0_react@18.2.0:
    resolution: {integrity: sha512-$1}
    peerDependencies:
      react: ^18
    dev: false
EOF
}
pnpm_v5 aaa >"$TMP/lock-old"
pnpm_v5 bbb >"$TMP/lock-new"
assert_eq "3 pnpm-lock.yaml: its lockfileVersion is 5.4, and the client reads the keys of lockfileVersion 6 and later" \
  "$(lock_diff pnpm-lock.yaml)" "a lockfileVersion 5 file cannot be mapped, since its peer suffix would read as part of a name"
# pnpm_peers <@types/node version> <react version>: vitest has @types/node as
# an optional peer, react-dom has react as its peer.
pnpm_peers() {
  cat <<EOF
lockfileVersion: '9.0'

importers:

  .:
    devDependencies:
      react-dom:
        specifier: ^18.0.0
        version: 18.3.1(react@$2)
      vitest:
        specifier: ^2.1.8
        version: 2.1.8(@types/node@$1)

packages:

  '@types/node@$1':
    resolution: {integrity: sha512-$1}

  react-dom@18.3.1:
    resolution: {integrity: sha512-rd}
    peerDependencies:
      react: ^18.3.1

  react@$2:
    resolution: {integrity: sha512-$2}

  vitest@2.1.8:
    resolution: {integrity: sha512-v}
    peerDependencies:
      '@types/node': ^18.0.0 || >=20.0.0
    peerDependenciesMeta:
      '@types/node':
        optional: true

snapshots:

  '@types/node@$1': {}

  react-dom@18.3.1(react@$2):
    dependencies:
      react: $2

  react@$2: {}

  vitest@2.1.8(@types/node@$1):
    optionalDependencies:
      '@types/node': $1
EOF
}
pnpm_peers 22.10.2 18.3.1 >"$TMP/lock-old"
pnpm_peers 22.10.3 18.3.1 >"$TMP/lock-new"
assert_eq "0 name @types/node" "$(lock_diff pnpm-lock.yaml)" \
  "a bump of a type-only peer names that package alone, and no snapshot whose peer suffix holds it"
pnpm_peers 22.10.2 18.3.2 >"$TMP/lock-new"
assert_eq "0 name react name react-dom" "$(lock_diff pnpm-lock.yaml)" \
  "a bump of a peer that runs names the package that has it as its peer"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
