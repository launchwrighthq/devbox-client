#!/bin/bash
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# shellcheck source=client/libexec/devbox-sync
source "$REPO/client/libexec/devbox-sync"
# shellcheck source=lib/devbox-lib.sh
source "$REPO/lib/devbox-lib.sh"
git -C "$TMP" init -q source
mkdir -p "$TMP/source/.devbox" "$TMP/target"
touch "$TMP/source/.devbox/exclude"
DEVBOX_EXCLUDE=.devbox/exclude
echo one > "$TMP/source/tracked"
echo template > "$TMP/source/.env.staging.example"
git -C "$TMP/source" add .devbox tracked .env.staging.example
git -C "$TMP/source" -c user.name=Test -c user.email=test@example.invalid commit -qm fixture
git -C "$TMP/source" worktree add -qb fixture "$TMP/worktree"
git -C "$TMP/source" worktree add -qb peer "$TMP/peer"
ROOT="$TMP/worktree"
SYNC_DEST="$TMP/target"
# The two remote steps devbox-sync asks its caller for, with only the transport
# removed: real rsync into the target, and the real finish script from
# lib/devbox-lib.sh run by a local bash, the way gate-root runs it in the
# workspace. Source deletion, cache protection and the gitdir pointers execute.
devbox_sync_push() {
  local sub="$1"; shift
  command rsync "$@" "$SYNC_DEST/${sub:+$sub/}"
}
devbox_sync_finish() {
  devbox_sync_finish_script | bash -s -- "$SYNC_DEST" "$1"
}
cd "$ROOT" || exit
echo private > .env.staging
echo private > .devbox.env
echo private > signing.pem
mkdir -p "$(git rev-parse --git-dir)/devbox-runpod" "$SYNC_DEST/node_modules"
mkdir -p "$SYNC_DEST/.git-common/worktrees/peer"
echo stale > "$SYNC_DEST/.git-common/worktrees/peer/index"
echo private > "$(git rev-parse --git-dir)/devbox-runpod/key"
# The Hetzner rental's record holds its server's gate password.
mkdir -p "$(git rev-parse --git-dir)/devbox-hetzner"
echo private > "$(git rev-parse --git-dir)/devbox-hetzner/gate-password"
# The DigitalOcean rental's record holds its droplet's gate password, in the
# worktree's git dir and, for a rental of the main checkout, in the common dir.
# The project's rental state sits in .devbox/rented/, which git ignores.
mkdir -p "$(git rev-parse --git-dir)/devbox-digitalocean" \
  "$(git rev-parse --path-format=absolute --git-common-dir)/devbox-digitalocean" .devbox/rented
echo private > "$(git rev-parse --git-dir)/devbox-digitalocean/gate-password"
echo private > "$(git rev-parse --path-format=absolute --git-common-dir)/devbox-digitalocean/gate-password"
echo '*' > .devbox/rented/.gitignore
echo private > .devbox/rented/do1.json
echo cached > "$SYNC_DEST/node_modules/cache"
# devbox's own records and maps sit in the common dir, and a workspace from an
# older client already holds a copy of them.
mkdir -p "$(git rev-parse --path-format=absolute --git-common-dir)/devbox/records" \
  "$SYNC_DEST/.git-common/devbox/records"
echo log > "$(git rev-parse --path-format=absolute --git-common-dir)/devbox/records/run.log"
echo stale > "$SYNC_DEST/.git-common/devbox/records/old.log"
echo untracked > new-source
mkdir -p src/__pycache__ .idea .playwright-mcp playwright-report test-results .claude/logs .claude/state .claude/worktrees/peer
for f in src/__pycache__/a.cpython-312.pyc .idea/workspace.xml .aider.chat.history.md .playwright-mcp/page.png playwright-report/index.html \
  test-results/run.json .claude/settings.local.json .claude/logs/session.log .claude/state/goal.json .claude/worktrees/peer/file; do
  echo scratch > "$f"
done
echo shared > .claude/settings.json
mkdir -p vendor/pkg/1.0.0 vendor/devbox/client
echo wheel > vendor/pkg/1.0.0/pkg-1.0.0-py3-none-any.whl
echo clone > vendor/devbox/client/marker
assert_ok 'syncs a linked checkout using the shared helper' devbox_sync
assert_eq wheel "$(cat "$SYNC_DEST/vendor/pkg/1.0.0/pkg-1.0.0-py3-none-any.whl")" 'sends a vendored package under vendor/'
assert_fail 'does not send the vendored client clone' test -e "$SYNC_DEST/vendor/devbox"
assert_eq fixture "$(git -C "$SYNC_DEST" branch --show-current)" 'retains the real branch, not a synthetic clone'
assert_eq "$(git rev-parse HEAD)" "$(git -C "$SYNC_DEST" rev-parse HEAD)" 'retains the checkout commit and its shared objects'
assert_fail 'removes a prior copy of an unrelated worktree' test -e "$SYNC_DEST/.git-common/worktrees/peer"
assert_fail 'does not send the records and maps in the common dir' test -e "$SYNC_DEST/.git-common/devbox/records/run.log"
assert_fail 'removes the copy of them an older client sent' test -e "$SYNC_DEST/.git-common/devbox"
assert_eq one "$(cat "$SYNC_DEST/tracked")" 'copies tracked source'
assert_eq untracked "$(cat "$SYNC_DEST/new-source")" 'copies new source'
assert_eq template "$(cat "$SYNC_DEST/.env.staging.example")" 'keeps credential templates'
for file in .env.staging .devbox.env signing.pem .git-common/worktrees/worktree/devbox-runpod/key \
  .git-common/worktrees/worktree/devbox-hetzner/gate-password \
  .git-common/worktrees/worktree/devbox-digitalocean .git-common/devbox-digitalocean .devbox/rented \
  src/__pycache__ .idea .aider.chat.history.md .playwright-mcp playwright-report test-results \
  .claude/settings.local.json .claude/logs .claude/state .claude/worktrees; do
  assert_fail "does not transfer $file" test -e "$SYNC_DEST/$file"
done
assert_eq shared "$(cat "$SYNC_DEST/.claude/settings.json")" 'still transfers the rest of .claude/'
rm tracked new-source
echo two > changed
assert_ok 'repeats sync after local edits' devbox_sync
assert_fail 'removes deleted tracked source' test -e "$SYNC_DEST/tracked"
assert_fail 'removes deleted untracked source' test -e "$SYNC_DEST/new-source"
assert_eq cached "$(cat "$SYNC_DEST/node_modules/cache")" 'retains installed dependency cache'
assert_eq two "$(cat "$SYNC_DEST/changed")" 'copies edited source'
assert_fail 'does not upload an unrelated worktree on repeat sync' test -e "$SYNC_DEST/.git-common/worktrees/peer"
assert_eq 1 "$(grep -cxF .git-common/ "$SYNC_DEST/.git-common/info/exclude")" 'excludes internal history exactly once'
# A `.venv` symlink already in the workspace is protected from `--delete` by the
# exclude rule, so the finish script is the only step that removes it.
ln -s /nonexistent/laptop/venv "$SYNC_DEST/.venv"
assert_ok 'a third sync runs with a stale .venv symlink in the workspace' devbox_sync
assert_fail 'and the finish step removed that symlink' test -L "$SYNC_DEST/.venv"
assert_eq "gitdir: $SYNC_DEST/.git-common/worktrees/worktree" "$(cat "$SYNC_DEST/.git")" \
  'the workspace .git points at the synced common dir, not at the laptop'

# A folder the laptop no longer has leaves the workspace whole. Its protected and
# excluded entries once kept it there: a seeded workspace held two module folders
# of a sibling branch with only ts/node_modules in them, and rsync exited 0.
printf '# a comment\n- dist/\ncoverage/\n' > .devbox/exclude
for d in gone/ts/node_modules/pkg gone/.venv/bin gone/.pytest_cache gone/dist gone/coverage gone/ts/.idea; do
  mkdir -p "$SYNC_DEST/$d"
  echo stale > "$SYNC_DEST/$d/file"
done
mkdir -p live dist coverage "$SYNC_DEST/live/node_modules/pkg"
echo source > live/file
echo built > dist/out
echo report > coverage/index
echo cached > "$SYNC_DEST/live/node_modules/pkg/file"
out="$(devbox_sync 2>&1)"; rc=$?
assert_eq 0 "$rc" 'a sync runs with a folder in the workspace that the laptop no longer has'
case "$out" in *"cannot delete"*) _fail 'and rsync deleted every folder it was asked to' "got: $out" ;;
  *) _pass 'and rsync deleted every folder it was asked to' ;; esac
assert_fail 'that folder is gone with its node_modules, venv, caches and excluded files' test -e "$SYNC_DEST/gone"
assert_eq cached "$(cat "$SYNC_DEST/live/node_modules/pkg/file")" 'a live folder keeps its node_modules'
assert_eq cached "$(cat "$SYNC_DEST/node_modules/cache")" 'the root node_modules stays'
assert_fail 'a "- " line of the exclude file still excludes' test -e "$SYNC_DEST/dist"
assert_fail 'a bare line of the exclude file still excludes' test -e "$SYNC_DEST/coverage"
assert_fail 'a comment line of the exclude file is no pattern' test -e "$SYNC_DEST/# a comment"
mv .devbox/exclude .devbox/exclude.moved
assert_ok 'a checkout with no exclude file syncs with the built-in rules' devbox_sync
assert_eq report "$(cat "$SYNC_DEST/coverage/index")" 'and nothing it would name is excluded'
mv .devbox/exclude.moved .devbox/exclude

# A caller that defines no remote step gets a refusal, never a sync that ran
# half its steps against nothing.
out="$(unset -f devbox_sync_finish; devbox_sync 2>&1)"; rc=$?
assert_eq 1 "$rc" 'a caller without devbox_sync_finish is refused'
case "$out" in *"defines no devbox_sync_finish"*) _pass 'and the refusal names the missing step' ;;
  *) _fail 'and the refusal names the missing step' "got: $out" ;; esac

# The sync's own file list, the dry run the ledger key hashes, names no file of
# the rental state.
manifest="$(devbox_sync_manifest "$TMP/manifest-dest")"; rc=$?
assert_eq 0 "$rc" 'the sync lists the files it sends'
assert_ok 'and the list names the tracked source' grep -q ' changed$' <<<"$manifest"
assert_fail 'and no file of .devbox/rented/' grep -q 'devbox/rented' <<<"$manifest"

# A main checkout sends its .git in the tree, and with it the git dir's rental
# records of an older client. The tree's rules keep every one of them out.
mkdir -p "$TMP/main-target" "$TMP/source/.devbox/rented"
echo private > "$TMP/source/.devbox/rented/hz1.json"
mkdir -p "$TMP/source/.git/devbox-runpod" "$TMP/source/.git/devbox-hetzner"
echo private > "$TMP/source/.git/devbox-runpod/key"
echo private > "$TMP/source/.git/devbox-hetzner/gate-password"
# A submodule's git dir is .git/modules/<sub>/, so an older client's rental of a
# submodule checkout kept its record there, inside an entry the allow list sends.
mkdir -p "$TMP/source/.git/modules/sub/devbox-runpod" "$TMP/source/.git/modules/sub/devbox-digitalocean"
echo private > "$TMP/source/.git/modules/sub/devbox-runpod/key"
echo private > "$TMP/source/.git/modules/sub/devbox-digitalocean/gate-password"
main_list="$(cd "$TMP/source" && ROOT="$TMP/source" && devbox_sync_filters \
  && rsync -a --dry-run --out-format='%n' "${DEVBOX_SYNC_FILTERS[@]}" "$TMP/source/" "$TMP/main-target/")"; rc=$?
assert_eq 0 "$rc" 'a dry run of a main checkout with the tree rules runs'
assert_ok 'and its list holds the git dir' grep -q '^\.git/HEAD$' <<<"$main_list"
assert_fail 'and no file of .git/devbox-digitalocean/' grep -q 'devbox-digitalocean' <<<"$main_list"
assert_fail 'and no file of .git/devbox-hetzner/' grep -q 'devbox-hetzner' <<<"$main_list"
assert_fail 'and no file of .git/devbox-runpod/' grep -q 'devbox-runpod' <<<"$main_list"
assert_fail 'and no file of .devbox/rented/' grep -q 'devbox/rented' <<<"$main_list"
assert_ok 'and the rest of .devbox/ still goes' grep -q '^\.devbox/exclude$' <<<"$main_list"

# Other tools write into the git dir too: an agent tool's land-gate logs, a folder
# no rule names, a hook. The sync sends git's own entries and hides every other one,
# and the next sync removes the copy an older client sent.
COMMON="$TMP/source/.git"
mkdir -p "$COMMON/land-gates" "$COMMON/tool-archive"
echo log > "$COMMON/land-gates/gate.log"
echo kept > "$COMMON/tool-archive/entry"
printf '#!/bin/sh\nexit 0\n' > "$COMMON/hooks/pre-commit"
# Every entry of the allow list exists, so each include rule is exercised: packed
# refs, a split index, and stand-ins for the entries a plain repository lacks.
# git ignores config.worktree and reftable/ without their extensions, and a
# shallow file that names HEAD changes no answer below.
git -C "$TMP/source" pack-refs --all
git -C "$TMP/source" config core.splitIndex true
git -C "$TMP/source" update-index --split-index
git -C "$TMP/source" rev-parse HEAD > "$COMMON/shallow"
printf '[core]\n' > "$COMMON/config.worktree"
mkdir -p "$COMMON/modules/sub/objects/pack" "$COMMON/reftable"
echo sub > "$COMMON/modules/sub/HEAD"
echo pack > "$COMMON/modules/sub/objects/pack/pack-sub.pack"
echo none > "$COMMON/reftable/tables.list"
git -C "$TMP/source" worktree add -qb clean "$TMP/clean"
ROOT="$TMP/clean"
SYNC_DEST="$TMP/clean-target"
mkdir -p "$SYNC_DEST/.git-common/land-gates"
echo stale > "$SYNC_DEST/.git-common/land-gates/old.log"
# An older client sent its rental records to the workspace. The rules that keep a
# record on the laptop must not protect that copy from --delete.
stale_records=".git-common/devbox-digitalocean/gate-password .git-common/worktrees/clean/devbox-runpod/key
  .git-common/modules/sub/devbox-hetzner/gate-password .git-common/objects/ab/cdef .git-common/objects/pack/pack-old.pack
  .git-common/modules/sub/objects/pack/pack-sub.pack"
for f in $stale_records; do
  mkdir -p "$(dirname "$SYNC_DEST/$f")"
  echo private > "$SYNC_DEST/$f"
done
cd "$ROOT" || exit
assert_ok 'a linked worktree syncs with other tools in the common dir' devbox_sync
for f in $stale_records; do
  assert_fail "the linked copy loses the stale $f" test -e "$SYNC_DEST/$f"
done
allowed="$(printf '%s\n' HEAD config config.worktree packed-refs shallow objects refs reftable info modules worktrees | sort)"
assert_eq "$allowed" "$(find "$SYNC_DEST/.git-common" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)" 'the common dir copy holds the allowed entries alone'
assert_eq clean "$(ls -A "$SYNC_DEST/.git-common/worktrees")" 'and the folder of this worktree alone'
for e in land-gates tool-archive hooks devbox logs index; do
  assert_fail "the common dir copy holds no $e" test -e "$SYNC_DEST/.git-common/$e"
done
assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$SYNC_DEST" rev-parse HEAD)" 'git rev-parse HEAD reads the commit in the linked copy'
assert_eq "$(git -C "$ROOT" ls-files)" "$(git -C "$SYNC_DEST" ls-files)" 'git ls-files lists the tracked files in the linked copy'
assert_eq "" "$(find "$SYNC_DEST/.git-common/objects" "$SYNC_DEST/.git-common/modules/sub/objects" -mindepth 1)" \
  'no git object reaches the linked copy, a submodule'"'"'s included, and the older copies are gone'
assert_ok 'and a submodule keeps its empty objects folder' test -d "$SYNC_DEST/.git-common/modules/sub/objects"

# A main checkout sends .git with its index and the same entries, and none of the
# rest: no tool's folder, no devbox/ and no folder of a linked worktree.
ROOT="$TMP/source"
SYNC_DEST="$TMP/main-sync"
mkdir -p "$SYNC_DEST/.git/land-gates" "$SYNC_DEST/.git/logs"
echo stale > "$SYNC_DEST/.git/land-gates/old.log"
echo stale > "$SYNC_DEST/.git/logs/HEAD"
# A project exclude line that names a git-dir entry protects it on the receiver,
# so it must not keep an older client's copy of that entry.
echo 'logs/' >> "$ROOT/.devbox/exclude"
stale_records=".git/devbox-digitalocean/gate-password .git/modules/sub/devbox-runpod/key .git/objects/ab/cdef
  .git/modules/sub/objects/pack/pack-sub.pack"
for f in $stale_records; do
  mkdir -p "$(dirname "$SYNC_DEST/$f")"
  echo private > "$SYNC_DEST/$f"
done
cd "$ROOT" || exit
assert_ok 'a main checkout syncs with other tools in its git dir' devbox_sync
for f in $stale_records; do
  assert_fail "the main checkout copy loses the stale $f" test -e "$SYNC_DEST/$f"
done
assert_fail 'and the laptop record under .git/modules/ is not sent' test -e "$SYNC_DEST/.git/modules/sub/devbox-digitalocean"
for e in HEAD config config.worktree packed-refs shallow index objects refs reftable info modules; do
  assert_ok "the main checkout copy holds .git/$e" test -e "$SYNC_DEST/.git/$e"
done
for e in land-gates tool-archive devbox worktrees hooks logs; do
  assert_fail "the main checkout copy holds no .git/$e" test -e "$SYNC_DEST/.git/$e"
done
assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$SYNC_DEST" rev-parse HEAD)" 'git rev-parse HEAD reads the commit in the main checkout copy'
assert_eq "$(git -C "$ROOT" ls-files)" "$(git -C "$SYNC_DEST" ls-files)" \
  'git ls-files in the main checkout copy reads the split index'
assert_eq "" "$(find "$SYNC_DEST/.git/objects" "$SYNC_DEST/.git/modules/sub/objects" -mindepth 1)" \
  'no git object reaches the main checkout copy, a submodule'"'"'s included, and the older copies are gone'
manifest="$(devbox_sync_manifest "$TMP/main-manifest-dest")"; rc=$?
assert_eq 0 "$rc" 'the sync lists the files of a main checkout'
assert_ok 'and the list names the tracked source' grep -q ' tracked$' <<<"$manifest"
assert_fail 'and no file under .git/' grep -qE '(^| )\.git/' <<<"$manifest"

# DEVBOX_GIT_OBJECTS=head: one pack of the current commit, on both routes, which
# the commands that read the commit's tree need.
packs() { find "$1" -name 'pack-*.pack' -printf '%f\n' | sort; }
DEVBOX_GIT_OBJECTS='head'
ROOT="$TMP/clean"
SYNC_DEST="$TMP/clean-target"
cd "$ROOT" || exit
assert_ok 'a linked worktree syncs with DEVBOX_GIT_OBJECTS=head' devbox_sync
assert_eq 1 "$(packs "$SYNC_DEST/.git-common/objects" | wc -l)" 'the linked copy holds one pack'
assert_eq "" "$(git -C "$SYNC_DEST" status --porcelain --untracked-files=no)" 'git status reads the commit in the linked copy'
assert_eq "$(git -C "$ROOT" rev-parse HEAD:.devbox)" "$(git -C "$SYNC_DEST" rev-parse HEAD:.devbox)" \
  'git rev-parse HEAD:<dir> reads the tree in the linked copy'
cache="$COMMON/devbox/git-objects/wt-clean"
first="$(cat "$cache/id")"
touch -d '2000-01-01' "$cache/id"
assert_ok 'an unchanged HEAD syncs again' devbox_sync
assert_eq 2000-01-01 "$(date -r "$cache/id" +%F)" 'and builds no new pack'
echo more > .devbox/added
git add .devbox/added
git -c user.name=Test -c user.email=test@example.invalid commit -qm second
assert_ok 'a new HEAD syncs' devbox_sync
assert_fail 'and builds a new pack' test "$first" = "$(cat "$cache/id")"
assert_eq "pack-$(cat "$cache/id").pack" "$(packs "$SYNC_DEST/.git-common/objects")" 'which replaces the old one in the linked copy'
assert_eq "$(git -C "$ROOT" rev-parse HEAD:.devbox)" "$(git -C "$SYNC_DEST" rev-parse HEAD:.devbox)" 'and the copy reads the new tree'
ROOT="$TMP/source"
SYNC_DEST="$TMP/main-sync"
cd "$ROOT" || exit
assert_ok 'a main checkout syncs with DEVBOX_GIT_OBJECTS=head' devbox_sync
assert_eq 1 "$(packs "$SYNC_DEST/.git/objects" | wc -l)" 'the main checkout copy holds one pack'
assert_eq " M .devbox/exclude" "$(git -C "$SYNC_DEST" status --porcelain --untracked-files=no)" \
  'git status in the main checkout copy reads the split index and shows only the edit the laptop holds'
assert_ok 'git archive HEAD reads every file of the commit' git -C "$SYNC_DEST" archive -o "$TMP/head.tar" HEAD
DEVBOX_GIT_OBJECTS=none
assert_ok 'with the default again, the main checkout syncs' devbox_sync
assert_eq "" "$(find "$SYNC_DEST/.git/objects" -mindepth 1)" 'and the pack leaves the copy'

# The transfer: every push keeps a part sent, progress waits for a terminal, and
# rsync exit 255 names the lost connection.
pushes="$TMP/pushes"
# devbox_sync calls it, which shellcheck does not follow through the source.
# shellcheck disable=SC2317
devbox_sync_push() { shift; printf '%s\n' "$*" >>"$pushes"; command rsync "$@" "$SYNC_DEST/"; }
: >"$pushes"
assert_ok 'a sync with no terminal' devbox_sync
assert_eq "$(wc -l <"$pushes")" "$(grep -c -- '--partial' "$pushes")" 'every push keeps a partly sent file'
assert_eq 0 "$(grep -c -- '--info=progress2' "$pushes")" 'and none shows progress off a terminal'
devbox_sync_push() { return 255; }
out="$(TARGET=lan1 devbox_sync 2>&1)"; rc=$?
assert_eq 255 "$rc" 'a lost connection ends the sync with rsync'"'"'s code'
assert_ok 'and one line names it' grep -q 'the connection to lan1 was lost during the sync (rsync exit 255)' <<<"$out"
printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
