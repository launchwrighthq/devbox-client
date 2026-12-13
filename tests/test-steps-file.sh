#!/bin/bash
# .devbox/steps is parsed and checked on the laptop, by line number, before any
# target is asked (D2), and an each= line becomes one step per module (D12).
# The attributes dir=, shards= and requires= and the refused select= are
# those of docs/specs/2026-11-14-learned-selection-design.md, section 4.2.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
# shellcheck source=client/libexec/devbox-config
source "$REPO/client/libexec/devbox-config"
# shellcheck source=client/libexec/devbox-steps-file
source "$REPO/client/libexec/devbox-steps-file"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

# A checkout with three modules, a directory that holds no file, a hidden
# directory and a module whose name breaks the step-name rule.
ROOT="$TMP/root"
mkdir -p "$ROOT/.devbox" "$ROOT/apps/api/src" "$ROOT/apps/web/src" "$ROOT/apps/worker" \
  "$ROOT/apps/empty/nested" "$ROOT/apps/.cache" "$ROOT/packages/shared" "$ROOT/mods/Api"
: >"$ROOT/apps/api/src/index.ts"
: >"$ROOT/apps/web/src/main.ts"
: >"$ROOT/apps/worker/main.py"
: >"$ROOT/apps/.cache/blob"
: >"$ROOT/packages/shared/index.ts"
: >"$ROOT/mods/Api/index.ts"
STEPS="$ROOT/.devbox/steps"

# The parser never reaches a host: an ssh on PATH records any call.
mkdir -p "$TMP/bin"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>"%s/ssh.log"\n' "$TMP" >"$TMP/bin/ssh"
chmod +x "$TMP/bin/ssh"
PATH="$TMP/bin:$PATH"

# ── each_dirs ────────────────────────────────────────────────────────────────

assert_eq $'apps/api/\napps/web/\napps/worker/' "$(devbox_steps_each_dirs "$ROOT" 'apps/*/')" \
  "each_dirs lists the modules that hold a file, sorted, with their /"
assert_eq "" "$(devbox_steps_each_dirs "$ROOT" 'apps/empty/')" \
  "each_dirs skips a directory with no file under it"
assert_eq "packages/" "$(devbox_steps_each_dirs "$ROOT" 'packages/')" \
  "each_dirs takes a pattern with no wildcard"

# ── refusals ─────────────────────────────────────────────────────────────────

# refused <desc> <file content> <line> <rule text>: exit 2, one stderr line,
# and that line names the line number and the rule.
refused() {
  local desc="$1" content="$2" line="$3" rule="$4" err rc=0 lines
  printf '%s\n' "$content" >"$STEPS"
  err="$( (devbox_steps_load "$STEPS" "$ROOT") 2>&1 >/dev/null)" || rc=$?
  assert_eq 2 "$rc" "$desc: exit 2"
  assert_ok "$desc: names line $line" contains "devbox verify: .devbox/steps line $line: " "$err"
  assert_ok "$desc: says the rule" contains "$rule" "$err"
  lines="$(printf '%s\n' "$err" | grep -c .)"
  assert_eq 1 "$lines" "$desc: one stderr line"
}

refused "missing --" 'lint npm run lint' 1 'no " -- " between the step and its command'
refused "empty command" $'# lint\nlint --' 2 'the command after " -- " is empty'
refused "no name" '-- npm test' 1 'the line names no step'
refused "attribute without =" 'lint fast -- npm run lint' 1 'attribute "fast" has no "="'
refused "unknown attribute" 'lint timeout=5 -- npm run lint' 1 'unknown attribute "timeout"'
refused "attribute twice" 'lint rerun=always rerun=always -- x' 1 'attribute "rerun" is given twice'
refused "attribute with no value" 'lint after= -- x' 1 'attribute "after" has no value'
refused "empty entry in a list" 'lint inputs=src/,,tests/ -- x' 1 'inputs=src/,,tests/ holds an empty entry'
refused "upper-case name" 'Lint -- x' 1 'step name "Lint" is not [a-z0-9][a-z0-9:_-]*'
refused "name with a dot" 'lint.js -- x' 1 'step name "lint.js" is not'
refused "name with an equals sign" 'a=b -- x' 1 'step name "a=b" is not'
refused "duplicate name" $'lint -- a\n# again\nlint -- b' 3 'step name "lint" is already used on line 1'
refused "each without /" 't:{name} each=apps/* -- x' 1 'each=apps/* must end in "/"'
refused "each matching no directory" 't:{name} each=libs/*/ -- x' 1 'each=libs/*/ matches no directory that holds a file'
refused "each matching only an empty directory" 't:{name} each=apps/empty/ -- x' 1 'matches no directory that holds a file'
refused "each without {name}" 't each=apps/*/ -- x' 1 'a step with each= must hold {name} in its name'
refused "bad name after expansion" 't:{name} each=mods/*/ -- x' 1 'step name "t:Api" is not'
refused "duplicate name after expansion" $'t:api -- a\nt:{name} each=apps/*/ -- b' 2 'step name "t:api" is already used on line 1'
refused "narrow without runner" 't narrow=failed -- npx vitest run' 1 'narrow=failed needs runner=vitest or runner=pytest'
refused "dir without /" 't runner=pytest dir=apps/worker -- uv run pytest' 1 'dir=apps/worker must end in "/"'
refused "absolute dir" 't dir=/apps/worker/ -- x' 1 'dir=/apps/worker/ must be a folder of the checkout, written relative to its root'
refused "dir with .." 't dir=apps/../apps/worker/ -- x' 1 'dir=apps/../apps/worker/ must not hold ".."'
refused "dir with ." 't dir=./apps/ -- x' 1 'dir=./apps/ must not hold "."'
refused "dir that is no folder" 't dir=apps/none/ -- x' 1 'dir=apps/none/ is not a folder of the checkout'
refused "each dir that is no folder" 't:{name} each=apps/*/ dir={dir}src/ -- x' 1 'dir=apps/worker/src/ is not a folder of the checkout'
refused "shards of zero" 't runner=vitest shards=0 -- npx vitest run' 1 'shards must be a whole number from 1, not "0"'
refused "shards that is no number" 't runner=vitest shards=four -- npx vitest run' 1 'shards must be a whole number from 1, not "four"'
refused "shards without runner" 't shards=4 -- npm test' 1 'shards=4 needs runner=vitest or runner=pytest'
refused "requires with a blank entry" 't requires=docker,,psql -- x' 1 'requires=docker,,psql holds an empty entry'
refused "requires with a semicolon" 't requires=a;b -- x' 1 'requires token "a;b" may hold only'
refused "requires starting with a dash" 't requires=-x -- x' 1 'requires token "-x" may hold only'
refused "requires all dots" 't requires=.. -- x' 1 'requires token ".." may hold only'
refused "D4: memory that is not a size" 't memory=lots -- x' 1 'memory must be a whole number with K, M or G, such as 4G, not "lots"'
refused "D4: memory of zero" 't memory=0 -- x' 1 'memory must be a whole number with K, M or G'
refused "workers of zero" 't runner=vitest workers=0 -- npx vitest run' 1 'workers must be a whole number from 1, not "0"'
refused "workers that is no number" 't runner=vitest workers=four -- npx vitest run' 1 'workers must be a whole number from 1, not "four"'
refused "workers without runner" 't workers=4 -- npm test' 1 'workers=4 needs runner=vitest or runner=pytest'
refused "unknown runner" 't runner=jest -- npx jest' 1 'runner must be vitest or pytest, not "jest"'
refused "unknown narrow" 't runner=vitest narrow=all -- npx vitest run' 1 'narrow must be failed, not "all"'
refused "unknown rerun" 't rerun=never -- x' 1 'rerun must be always, not "never"'
refused "after naming no step" $'lint -- a\n\ntest after=lint,ghost -- b' 3 'after names "ghost", which is no step'
refused "after with {name} and no each line" 'report after=test:{name} -- x' 1 'after names "test:{name}", which is no step'
refused "each after naming a missing module step" $'typecheck:api -- a\nt:{name} each=apps/*/ after=typecheck:{name} -- b' 2 'after names "typecheck:web", which is no step'
refused "after cycle" $'a after=b -- x\nb after=a -- y' 2 'after makes a cycle: a -> b -> a'
refused "after cycle of three" $'a after=c -- x\nb after=a -- y\nc after=b -- z' 2 'after makes a cycle: a -> c -> b -> a'
refused "after naming itself" 'a after=a -- x' 1 'after makes a cycle: a -> a'
refused "each line after its own step" 't:{name} each=apps/*/ after=t:{name} -- x' 1 'after makes a cycle: t:api -> t:api'

assert_eq "" "$(cat "$TMP/ssh.log" 2>/dev/null)" "no refusal calls ssh"

# ── select=, refused since release 4.0 ───────────────────────────────────────

# Release 3.4 read select=related and ignored it with a warning, because every
# runner step selects its test files by what they read. Release 4.0 refuses it
# by line, on any step, with the line that says what to do.
refused "select=related on a runner step" $'lint -- x
u runner=pytest select=related -- uv run pytest' 2 \
  'select=related is no longer read, because every runner step selects its test files by what they read; remove it'
refused "select=related on a step with no runner" 't select=related -- npm test' 1 'select=related is no longer read'
refused "any other select" 't runner=vitest select=all -- npx vitest run' 1 'select=all is no longer read'

rc=0; err="$( (devbox_steps_load "$TMP/absent" "$ROOT") 2>&1)" || rc=$?
assert_eq 2 "$rc" "an unreadable file is refused"
assert_ok "and the refusal names the file" contains "cannot read $TMP/absent" "$err"

# ── a 3-module each= fixture (D12) ───────────────────────────────────────────

cat >"$STEPS" <<'EOF'
# .devbox/steps
   # an indented comment

typecheck:{name}  each=apps/*/  inputs={dir},packages/  -- npx tsc -p {dir}tsconfig.json --noEmit
test:{name}  each=apps/*/  after=typecheck:{name},lint  runner=vitest narrow=failed inputs={dir}src/,packages/ -- npx vitest run --project {name}
report  after=test:{name},lint,test:api  -- echo {name} done
lint	inputs=apps/	--	npm run lint -- --max-warnings  0
EOF
rc=0
devbox_steps_load "$STEPS" "$ROOT" || rc=$?
assert_eq 0 "$rc" "the fixture loads"
assert_eq "typecheck:api typecheck:web typecheck:worker test:api test:web test:worker report lint" \
  "${STEP_NAMES[*]}" "an each= line becomes one step per module, in sorted order and file order"
assert_eq $'apps/web/\npackages/' "${STEP_INPUTS[typecheck:web]}" "{dir} is replaced in inputs, one path per line"
assert_eq $'apps/worker/src/\npackages/' "${STEP_INPUTS[test:worker]}" "{dir} is replaced inside a longer input path"
assert_eq "npx tsc -p apps/worker/tsconfig.json --noEmit" "${STEP_CMD[typecheck:worker]}" "{dir} is replaced in the command"
assert_eq "npx vitest run --project web" "${STEP_CMD[test:web]}" "{name} is replaced in the command"
assert_eq "typecheck:api lint" "${STEP_AFTER[test:api]}" "{name} in after on an each line names the same module's step"
assert_eq "typecheck:worker lint" "${STEP_AFTER[test:worker]}" "and each module waits on its own"
assert_eq "test:api test:web test:worker lint" "${STEP_AFTER[report]}" \
  "{name} in after on a line without each waits for every module, and a name given twice counts once"
assert_eq "echo {name} done" "${STEP_CMD[report]}" "a line without each keeps {name} in its command"
assert_eq "" "${STEP_AFTER[lint]}" "a step with no after waits on nothing"
assert_eq "" "${STEP_INPUTS[report]}" "a step with no inputs reads every synced file"
assert_eq "vitest|failed|" \
  "${STEP_RUNNER[test:web]}|${STEP_NARROW[test:web]}|${STEP_RERUN[test:web]}" \
  "the attributes of an each= line reach every module"
assert_eq "||" \
  "${STEP_RUNNER[lint]}|${STEP_NARROW[lint]}|${STEP_RERUN[lint]}" \
  "an attribute that is not given is empty"
assert_eq "npm run lint -- --max-warnings  0" "${STEP_CMD[lint]}" \
  "tabs around -- split, and the command keeps a later -- and its blanks"
assert_eq "test:api after=lint,typecheck:api inputs=apps/api/src/,packages/ narrow=failed runner=vitest -- npx vitest run --project api" \
  "${STEP_SOURCE[test:api]}" "the source is the expanded step with its attributes in a fixed order"
assert_eq "lint inputs=apps/ -- npm run lint -- --max-warnings  0" "${STEP_SOURCE[lint]}" \
  "the source leaves out an attribute that is not given"

# ── the canonical source ─────────────────────────────────────────────────────

source_of() {  # $1 the file content, $2 the step; prints its STEP_SOURCE
  printf '%s\n' "$1" >"$STEPS"
  ( devbox_steps_load "$STEPS" "$ROOT" || exit; printf '%s' "${STEP_SOURCE[$2]}" )
}
a="$(source_of $'lint -- x\ntest runner=vitest narrow=failed inputs=src/,tests/ after=lint -- npx vitest run' test)"
b="$(source_of $'lint -- x\ntest   after=lint  inputs=tests/,src/   narrow=failed runner=vitest -- npx vitest run' test)"
c="$(source_of $'lint -- x\ntest runner=vitest narrow=failed inputs=src/,tests/ after=lint -- npx vitest run --bail' test)"
assert_eq "$a" "$b" "attribute order, list order and blanks do not change the source"
assert_ok "a changed command changes the source" test "$a" != "$c"
d="$(source_of $'t:{name} each=apps/*/ -- x\nr after=t:{name} -- y' r)"
e="$(source_of $'t:{name} each=apps/*/ -- x\nr after=t:worker,t:api,t:web -- y' r)"
assert_eq "$d" "$e" "after=t:{name} and the module names it covers give one source"

# ── dir=, shards= and requires= ──────────────────────────────────────────────

cat >"$STEPS" <<'EOF'
service runner=pytest narrow=failed dir=apps/worker/ shards=3 requires=cmd:psql,docker -- uv run pytest
mod:{name} each=apps/*/ runner=vitest dir={dir} requires=docker -- npx vitest run
plain -- true
EOF
rc=0
devbox_steps_load "$STEPS" "$ROOT" || rc=$?
assert_eq 0 "$rc" "dir=, shards= and requires= load"
assert_eq "apps/worker/|3|cmd:psql docker" \
  "${STEP_DIR[service]}|${STEP_SHARDS[service]}|${STEP_REQUIRES[service]}" "each fills its array, requires space separated"
assert_eq "apps/web/" "${STEP_DIR[mod:web]}" "{dir} is replaced in dir="
assert_eq "|1|" "${STEP_DIR[plain]}|${STEP_SHARDS[plain]}|${STEP_REQUIRES[plain]}" \
  "a step without them runs at the root, in one shard, with no token"
assert_eq "service dir=apps/worker/ narrow=failed requires=cmd:psql,docker runner=pytest -- uv run pytest" \
  "${STEP_SOURCE[service]}" "dir= and requires= are in the source, and shards= is not"
f="$(source_of $'s runner=vitest shards=2 requires=docker,cmd:psql -- npx vitest run' s)"
g="$(source_of $'s runner=vitest shards=6 requires=cmd:psql,docker -- npx vitest run' s)"
assert_ok "the source of a sharded step is computed" contains "s requires=cmd:psql,docker runner=vitest -- " "$f"
assert_eq "$f" "$g" "the shard count and the token order do not change the source"

# memory= (docs/specs/2026-11-16-step-memory-budget-design.md, D4): a byte
# count in STEP_MEMORY, the same for every module of an each= line, and kept
# out of the source, because it decides when a step starts, not what it runs.
cat >"$STEPS" <<'EOF'
lint memory=3G -- npm run lint
mod:{name} each=apps/*/ runner=vitest memory=512M -- npx vitest run
plain -- true
EOF
rc=0
devbox_steps_load "$STEPS" "$ROOT" || rc=$?
assert_eq 0 "$rc" "D4: memory= loads"
assert_eq "3221225472|536870912|536870912|" \
  "${STEP_MEMORY[lint]}|${STEP_MEMORY[mod:api]}|${STEP_MEMORY[mod:web]}|${STEP_MEMORY[plain]}" \
  "D4: memory= is a byte count, given to each module of an each= line, and empty when unset"
assert_eq "$(source_of $'lint -- npm run lint' lint)" "$(source_of $'lint memory=3G -- npm run lint' lint)" \
  "D4: memory= does not change the source, so a step keeps its carried pass"

# workers= is the least number of workers a runner step starts with. It
# decides when the step starts and with how many workers, not what it runs, so
# it stays out of the source as memory= does.
cat >"$STEPS" <<'EOF'
play runner=vitest workers=4 -- npx vitest run
mod:{name} each=apps/*/ runner=pytest workers=2 -- uv run pytest
plain runner=vitest -- npx vitest run
EOF
rc=0
devbox_steps_load "$STEPS" "$ROOT" || rc=$?
assert_eq 0 "$rc" "workers= loads"
assert_eq "4|2|2|" "${STEP_WORKERS[play]}|${STEP_WORKERS[mod:api]}|${STEP_WORKERS[mod:web]}|${STEP_WORKERS[plain]}" \
  "workers= fills STEP_WORKERS, for each module of an each= line, and is empty when unset"
assert_eq "$(source_of $'p runner=vitest -- npx vitest run' p)" "$(source_of $'p runner=vitest workers=4 -- npx vitest run' p)" \
  "workers= does not change the source, so a step keeps its carried pass"

# cgroup=nested runs a step's processes in a cgroup at depth 2 or more. A test
# that reads its own cgroup passes or fails by it, so the value joins the
# source, and a pass taken without it never carries for the step with it.
cat >"$STEPS" <<'EOF'
cgtest cgroup=nested -- npm run test:cgroup
mod:{name} each=apps/*/ cgroup=nested -- true
plain -- true
EOF
rc=0
devbox_steps_load "$STEPS" "$ROOT" || rc=$?
assert_eq 0 "$rc" "cgroup=nested loads"
assert_eq "nested|nested|" "${STEP_CGROUP[cgtest]}|${STEP_CGROUP[mod:web]}|${STEP_CGROUP[plain]}" \
  "cgroup=nested fills STEP_CGROUP, for each module of an each= line, and is empty when unset"
assert_eq "cgtest cgroup=nested -- npm run test:cgroup" "${STEP_SOURCE[cgtest]}" \
  "cgroup=nested is in the source"
assert_ok "so a step that gains it no longer has the key of its earlier pass" \
  test "$(source_of $'s -- true' s)" != "$(source_of $'s cgroup=nested -- true' s)"
refused "cgroup= with another value" 'a cgroup=host -- true' 1 'cgroup must be nested, not "host"'
refused "cgroup= with no value" $'a -- true\nb cgroup= -- true' 2 'attribute "cgroup" has no value'

# ── the caller's scope ───────────────────────────────────────────────────────

printf '%s\n' 'only -- true' >"$STEPS"
load_in_function() { devbox_steps_load "$STEPS" "$ROOT"; }
load_in_function
assert_eq "only" "${STEP_NAMES[*]}" "a load from inside a function fills global variables"
assert_eq "true" "${STEP_CMD[only]}" "and the commands with them"
assert_eq "" "${STEP_CMD[lint]+set}" "a second load clears the steps of the first"

printf '%s\n' 'ok -- true' >"$STEPS"
assert_eq "ok" "$( set -eu; devbox_steps_load "$STEPS"; printf '%s' "${STEP_NAMES[*]}" )" \
  "with no root, the parent of .devbox/ is the root, and set -eu does not stop the load"
printf '%s\n' 'm:{name} each=apps/*/ -- true' >"$STEPS"
assert_eq "m:api m:web m:worker" "$( devbox_steps_load "$STEPS" || exit; printf '%s' "${STEP_NAMES[*]}" )" \
  "with no root, each= matches under the parent of .devbox/"
printf '%s\n' 'bad' >"$STEPS"
rc=0; ( set -e; devbox_steps_load "$STEPS" "$ROOT" ) 2>/dev/null || rc=$?
assert_eq 2 "$rc" "under set -e a refusal still returns 2"

# The one step a DEVBOX_VERIFY gate became before release 4.0, written as its
# line, has the source that gate's step had.
printf '%s\n' 'verify -- npm run verify -- --ci' >"$STEPS"
devbox_steps_load "$STEPS" "$ROOT"
assert_eq "verify" "${STEP_NAMES[*]}" "the moved DEVBOX_VERIFY is one step named verify"
assert_eq "npm run verify -- --ci" "${STEP_CMD[verify]}" "with the command as written"
assert_eq "verify -- npm run verify -- --ci" "${STEP_SOURCE[verify]}" "and the source a DEVBOX_VERIFY gate had"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
