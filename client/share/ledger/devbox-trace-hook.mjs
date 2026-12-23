// The read trace of one vitest worker: docs/specs/2026-11-14-learned-selection-design.md
// sections 5.2, 5.4 and 5.6. The runner loads this file into every node
// process of a traced vitest step with NODE_OPTIONS=--import=<this file>, so it
// reaches each worker of the forks pool (a child process) and of the threads
// pool (a worker thread). It wraps the fs read, stat and directory functions
// and the child_process functions, and writes each repository path a test file
// reads to $DEVBOX_TRACE_DIR/vitest-<pid>[-<thread id>].trace, owned by the
// test file the worker runs at that moment.
//
// The owner is __vitest_worker__.filepath, the test file vitest 2, 3 and 4 set
// in the worker's global state before it imports the file. MEASURED with
// vitest 2, 3 and 4: the hook loaded from NODE_OPTIONS ran in
// every forks child and every threads worker, and that field named the file
// each one ran when a helper it imported read a data file. A call with no test
// file running, which is every call of the main vitest process, of npx and of
// the pool's own startup, records nothing, so such a process writes no file.
//
// vitest fetches every transformed module from the main process over its RPC,
// so a worker never opens the source of a module it imports. The reporter adds
// those from vitest's module graph. What this hook adds is the files a test
// reads at run time: data files, fixtures, directory listings.
//
// A read whose innermost repository frame is a module other than the test file
// (a helper that reads a data file when it loads) also goes to
// vitest-<pid>[-<thread id>].modules as `<kind>\t<module>\t<path>`. With
// isolate: false a second test file gets the helper from the module cache, the
// helper does not run again, and this hook sees no read for that file. The
// reporter gives the module's reads to every test file whose graph holds it,
// unless each test file had a worker of its own.
//
// A worker_threads Worker or a node child that a test starts gets the test file
// and a token in a copy of its environment (spec section 5.7). The hook loads
// there through NODE_OPTIONS, owns every read there by that test file, and
// writes `covered <test file> <token>` at once, which confirms the parent's
// `partial <test file> <reason> <token>` line. The runner drops a confirmed
// pair before it packs the trace, so a file whose Worker the hook reached is
// complete. Anything the hook cannot confirm keeps its file partial. The hook
// does the same in a node child for the Workers and children it starts, so a
// grandchild reports to the same test file.
//
// A node child loads its modules itself, so this hook also records what decides
// their resolution. A child that runs code the hook cannot see, a native addon
// or a module loader of another thread, leaves its test file partial.
//
// With DEVBOX_TRACE_DIR unset this file wraps nothing.

import fs from 'node:fs';
import path from 'node:path';
import childProcess from 'node:child_process';
import workerThreads from 'node:worker_threads';
import nodeModule, { syncBuiltinESMExports } from 'node:module';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { randomBytes } from 'node:crypto';
import { TraceWriter, classifyPath, formatTraceLine, traceFileName, traceRoot, validUnit } from './ledger-core.mjs';

const TRACE_DIR = process.env.DEVBOX_TRACE_DIR;
// The environment of this thread, also after a program puts a proxy at
// process.env. Node starts a Worker with this one, and a child with process.env.
const THREAD_ENV = process.env;
const HERE = path.dirname(fileURLToPath(import.meta.url));
const LOAD_HOOK = `--import="${fileURLToPath(import.meta.url)}"`;

// The names a shell has, as a program and in /proc.
const SHELLS = new Set(['sh', 'bash', 'dash']);

let busy = false;
let trace = null;
let modules = null;
const roots = new Map();

function writers() {
  if (trace === null) {
    trace = new TraceWriter(path.join(TRACE_DIR, traceFileName('vitest', process.pid, workerThreads.threadId)));
    modules = new TraceWriter(path.join(TRACE_DIR, traceFileName('vitest', process.pid, workerThreads.threadId, 'modules')));
  }
  return { trace, modules };
}

// The test file vitest runs in this worker and the repository root, or null.
function vitestOwner() {
  const state = globalThis.__vitest_worker__;
  const file = state?.filepath;
  if (typeof file !== 'string' || file === '') return null;
  const runnerRoot = state.config?.root ?? process.cwd();
  let root = roots.get(runnerRoot);
  if (root === undefined) {
    root = traceRoot(runnerRoot);
    roots.set(runnerRoot, root);
  }
  const owner = classifyPath(root, file);
  if (!owner || owner.kind !== 'read') return null;
  return { root, owner: owner.rel };
}

// A trace line of the handoff, which carries a token as its last field, or
// null when a field holds a tab or a newline.
function tokenLine(kind, owner, ...fields) {
  const parts = [kind, owner, ...fields];
  return parts.every(validUnit) ? `${parts.join('\t')}\n` : null;
}

// Section 5.7, step 3: the test file and token a parent hook handed to this
// Worker or node child, or null. The three variables leave this environment in
// every case, so a child of this process starts without them. A node child
// takes the handoff only when its parent is the process that wrote the token,
// so a grandchild that inherited the variables from a child the hook did not
// reach never confirms in that child's place. A Worker takes it only when the
// token names this process, so a Worker of such a child does not confirm
// either. A handoff with no DEVBOX_TRACE_ROOT is refused: a root guessed from
// the working directory can drop every read as outside the repository, and
// the file would then look complete with its reads missing.
//
// A parent that started node through a shell command writes `<pid>/sh`. bash
// execs the last command, and node's parent is then that process. dash forks,
// and node's parent is a shell whose own parent is that process, which Linux
// tells in /proc. No other process stands between, so the rule above holds.
const TOKEN_FORM = /^[A-Za-z0-9._-]{8,64}$/;

function shellBetween(shell, parent) {
  let stat;
  try {
    stat = fs.readFileSync(`/proc/${shell}/stat`, 'utf8');
  } catch {
    // No /proc, or a shell that ended: the token stays unconfirmed.
    return false;
  }
  const end = stat.lastIndexOf(')');
  return SHELLS.has(stat.slice(stat.indexOf('(') + 1, end)) && stat.slice(end + 2).split(' ')[1] === parent;
}

// The options with which node reads files or runs code before this hook loads,
// or where it does not see them.
const UNSEEN_OPTION = /^(?:-r|--(?:require|env-file|env-file-if-exists|loader|experimental-loader|experimental-config-file|experimental-default-config-file|test|run|watch|watch-path|snapshot-blob|build-snapshot|openssl-config))(?:=|$)/;

function takeHandoff() {
  const { DEVBOX_TRACE_OWNER: owner, DEVBOX_TRACE_TOKEN: token, DEVBOX_TRACE_PARENT: parent, DEVBOX_TRACE_ROOT: root } = process.env;
  delete process.env.DEVBOX_TRACE_OWNER;
  delete process.env.DEVBOX_TRACE_TOKEN;
  delete process.env.DEVBOX_TRACE_PARENT;
  if (!validUnit(owner) || typeof token !== 'string' || !TOKEN_FORM.test(token) || !root) return null;
  const writer = token.split('.')[0];
  const [parentPid, via] = (parent ?? '').split('/');
  const direct = workerThreads.isMainThread
    ? writer === parentPid && (parentPid === String(process.ppid) || (via === 'sh' && shellBetween(process.ppid, parentPid)))
    : parent === undefined && writer === String(process.pid);
  return direct ? { root: path.resolve(root), owner, token } : null;
}

const handed = TRACE_DIR ? takeHandoff() : null;

// Whether this hook sees every read of the process that took the handoff. A
// fork inherits the execArgv of its vitest worker, whose --require names a file
// of vitest that only filters warnings and reads nothing.
function seesAll() {
  if (!workerThreads.isMainThread) return true;
  if (typeof nodeModule.registerHooks !== 'function') return false;
  const given = (process.env.NODE_OPTIONS ?? '').split(/\s+/).filter((w) => w !== '');
  const first = given.find((w) => w.startsWith('--import'));
  return first !== undefined && first.includes('devbox-trace-hook.mjs')
    && ![...process.execArgv, ...given].some((w, i, all) => UNSEEN_OPTION.test(w)
      && !(w === '--require' && /\/node_modules\/vitest\/suppress-warnings\.cjs$/.test(all[i + 1] ?? '')));
}

// The owner of a read here: the test file a parent handed over, else the one
// vitest runs, else null.
function current() {
  return handed ?? vitestOwner();
}

// A path as fs takes it: a string, a file URL or a Buffer. vitest's error
// printer stats the file of every stack frame, `node:fs` included, which names
// no file of the repository.
function toAbs(p) {
  if (typeof p === 'string') return p.startsWith('node:') ? null : path.resolve(p);
  if (p instanceof URL) return p.protocol === 'file:' ? fileURLToPath(p) : null;
  if (Buffer.isBuffer(p)) return path.resolve(p.toString('utf8'));
  return null;
}

// The repository path of the innermost stack frame that is a repository
// module, not under a setup output and not this hook, or null.
function callerModule(root) {
  const prepare = Error.prepareStackTrace;
  const limit = Error.stackTraceLimit;
  let sites;
  try {
    Error.prepareStackTrace = (_, callSites) => callSites;
    Error.stackTraceLimit = 28;
    const holder = {};
    Error.captureStackTrace(holder, callerModule);
    sites = holder.stack;
  } finally {
    Error.prepareStackTrace = prepare;
    Error.stackTraceLimit = limit;
  }
  if (!Array.isArray(sites)) return null;
  for (const site of sites) {
    let f = site.getFileName();
    if (typeof f !== 'string' || f === '') continue;
    if (f.startsWith('file://')) f = fileURLToPath(f.replace(/[?#].*$/, ''));
    if (!path.isAbsolute(f) || path.dirname(f) === HERE) continue;
    const c = classifyPath(root, f.replace(/[?#].*$/, ''));
    if (c && c.kind === 'read') return c.rel;
  }
  return null;
}

// Section 5.4: an interpreter or a build tool reads the working directory
// without naming it, by program base name. devbox_ledger.py holds the same
// list for pytest, and the two share nothing but the spec's text.
const INTERPRETERS = new Set(['node', 'deno', 'bun', 'ruby', 'perl', 'php', 'java', 'sh', 'bash', 'dash', 'zsh',
  'make', 'npm', 'npx', 'pnpm', 'yarn', 'uv', 'poetry', 'cargo', 'go']);

function isInterpreter(word) {
  const name = path.basename(word);
  return name.startsWith('python') || INTERPRETERS.has(name);
}

function isFile(p) {
  try {
    return fs.statSync(p).isFile();
  } catch {
    // A missing or unreadable candidate is no program: the search goes on.
    return false;
  }
}

// The file the child executes, as the kernel finds it: a name with a slash
// against the child's working directory, a bare name through the PATH of the
// child's environment. null when nothing resolves.
function resolveProgram(program, cwd, env) {
  if (program === '') return null;
  if (program.includes('/')) return path.resolve(cwd, program);
  for (const dir of (env.PATH ?? '').split(path.delimiter)) {
    const candidate = path.resolve(cwd, dir, program);
    if (!isFile(candidate)) continue;
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      return candidate;
    } catch {
      // Not executable: execvp skips it too.
    }
  }
  return null;
}

// The program, working directory and words of one child_process call, as node
// builds them. A shell option runs the command line through the shell.
function childCommand(name, args) {
  let [command, rest, options] = args;
  if (name === 'exec' || name === 'execSync') {
    options = typeof rest === 'object' && rest !== null ? rest : {};
    rest = [];
    options = { shell: true, ...options };
  } else if (!Array.isArray(rest)) {
    options = rest;
    rest = [];
  }
  options = typeof options === 'object' && options !== null ? options : {};
  const env = options.env ?? process.env;
  const cwd = options.cwd ? path.resolve(toAbs(options.cwd) ?? String(options.cwd)) : process.cwd();
  let argv = [String(command), ...rest.map(String)];
  let program = argv[0];
  if (name === 'fork') {
    program = options.execPath ?? process.execPath;
    argv = [program, ...argv];
  } else if (options.shell) {
    program = typeof options.shell === 'string' ? options.shell : '/bin/sh';
    argv = [program, '-c', argv.join(' ')];
  }
  const words = argv.flatMap((a) => a.split(/\s+/)).filter((w) => w !== '');
  return { program: resolveProgram(program, cwd, env), cwd, words, argv, env };
}

// 4.0.1 D3: the shell of one plain command runs that command. On real suites
// `execSync("git rev-parse --short HEAD")` reached this hook as `/bin/sh -c
// "git rev-parse ..."`, and sh is an interpreter, so its test file was
// partial, although git run directly is not. Only `sh -c` or `bash -c` with
// one command string unwraps, and only when that string holds plain word
// characters, blanks, and quotes around text with no `$`, backquote, backslash
// or newline. Any other character, a `;`, `&&`, a pipe, `$`, a redirection, a
// glob, a brace or a tilde, is shell syntax: the shell then runs other words
// than the ones split here, and a glob or a variable can name a repository
// file no word names. The words of the inner command, or null.
const PLAIN_WORD = /(?:[A-Za-z0-9_.,:=+@%/-]+|'[^'\n]*'|"[^"$`\\!\n]*")+/y;

function plainShellCommand(program, argv) {
  if (program === null || !SHELLS.has(path.basename(program))) return null;
  if (argv.length !== 3 || argv[1] !== '-c') return null;
  const words = [];
  const text = argv[2].replace(/[ \t]+$/, '');
  for (let at = 0; at < text.length;) {
    const blank = /^[ \t]*/.exec(text.slice(at))[0].length;
    if (blank === 0 && words.length > 0) return null;
    PLAIN_WORD.lastIndex = at + blank;
    const m = PLAIN_WORD.exec(text);
    if (m === null) return null;
    words.push(m[0].replace(/'([^']*)'|"([^"]*)"/g, (_, a, b) => a ?? b));
    at = PLAIN_WORD.lastIndex;
  }
  return words.length > 0 ? words : null;
}

// Section 5.4: a child process reads no repository file when its program
// resolves outside the repository, no word of its command names a path that
// exists inside it, relative to the child's working directory or to the root,
// and no word names an interpreter or a build tool. Every word, the program
// included, is checked against that list, because a launcher such as
// `/usr/bin/env python3` names the interpreter in an argument. On a real
// suite a session fixture whose library ran `git rev-parse HEAD` marked every
// test file partial, and selection then gave that suite nothing.
//
// A program under node_modules/ or .venv/ is inside the repository, so it
// stays partial. esbuild's service binary is the exception: its requests tell
// whether it reads files (esbuildService below).
function childMayRead(root, name, args) {
  let { program, cwd, words, argv, env } = childCommand(name, args);
  const inner = plainShellCommand(program, argv);
  if (inner !== null) {
    program = resolveProgram(inner[0], cwd, env);
    words = inner;
  }
  const inside = (p) => {
    let real = p;
    try {
      real = fs.realpathSync(p);
    } catch {
      // A path that does not resolve is tested as it is written.
    }
    return classifyPath(root, p) !== null || classifyPath(root, real) !== null;
  };
  if (program === null || inside(program) || isInterpreter(program)) return true;
  for (const word of words) {
    if (isInterpreter(word)) return true;
    for (const dir of [cwd, root]) {
      const p = path.resolve(dir, word);
      if (!inside(p)) continue;
      try {
        fs.lstatSync(p);
        return true;
      } catch {
        // The word names no file here.
      }
    }
  }
  return false;
}

// esbuild's service binary takes its requests on stdin. `build` reads entry
// files inside the binary, where this hook sees nothing. The commands below
// carry their text in the request, and tsx, which loads a TypeScript config,
// sends `transform` only. MEASURED on esbuild 0.18, 0.21, 0.25 and 0.28: a
// packet is a length, an id whose low bit marks a response, and an object
// whose first key is `command`. A packet of any other form may read.
const ESBUILD_TEXT_ONLY = new Set(['transform', 'error', 'format-msgs', 'analyze-metafile']);
const ESBUILD_COMMAND = Buffer.from('\x07\0\0\0command\x03');

function esbuildMayRead(bytes) {
  if (!(bytes instanceof Uint8Array)) return true;
  const packet = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (packet.length < 9 || packet.readUInt32LE(0) !== packet.length - 4) return true;
  if ((packet.readUInt32LE(4) & 1) === 1) return false;
  const at = 13 + ESBUILD_COMMAND.length;
  if (packet[8] !== 6 || packet.length < at + 4 || !packet.subarray(13, at).equals(ESBUILD_COMMAND)) return true;
  return !ESBUILD_TEXT_ONLY.has(packet.toString('latin1', at + 4, at + 4 + packet.readUInt32LE(at)));
}

// The service of one child_process call, or null: its program, and the one
// request of a synchronous call.
function esbuildService(name, args) {
  if (name !== 'spawn' && name !== 'execFileSync') return null;
  const { program, argv } = childCommand(name, args);
  if (program === null || path.basename(program) !== 'esbuild' || !argv.some((word) => word.startsWith('--service='))) return null;
  return { program, input: (Array.isArray(args[1]) ? args[2] : args[1])?.input };
}

// The service of esbuild lives as long as its process, so each request counts
// for the test file that runs when it goes out.
function watchEsbuild(child, starter) {
  const stdin = child?.stdin;
  if (typeof stdin?.write !== 'function') return;
  const write = stdin.write;
  stdin.write = function (...args) {
    if (esbuildMayRead(args[0])) quietly(() => writers().trace.write(formatTraceLine('partial', (current() ?? starter).owner, 'child_process')));
    return Reflect.apply(write, this, args);
  };
}

// A child is node when it is a fork, when its program is a node binary or a
// script whose first line names node, such as npm, npx and pnpm, or a shell
// script that only starts node, or when a shell runs one plain command that is
// one of those. The hook in that child reports its reads and judges each
// process it starts by the same rules. A wrong answer here is safe: a program
// that starts no node confirms no token.
function firstLine(file) {
  const head = Buffer.alloc(256);
  let fd = null;
  let n = 0;
  try {
    fd = fs.openSync(file, 'r');
    n = fs.readSync(fd, head, 0, head.length, 0);
  } catch {
    // A program this process cannot read is not taken for node, so its test
    // file keeps the plain partial: the safe direction.
    return '';
  } finally {
    if (fd !== null) fs.closeSync(fd);
  }
  return head.toString('utf8', 0, n).split('\n')[0];
}

// The lines of a shell script whose only work is to exec node: those of the
// .bin shims that pnpm and npm write, and `exec node <words> "$@"` of a script
// written by hand. Each line alone reads no repository file but the script and
// starts only uname, dirname, sed, cygpath or wslpath, so the order of the
// lines does not matter, and one line of another form refuses the script. An
// `exec` of any other program, such as a shim of a bash script, is refused.
const SHIM_WORD = String.raw`(?:[A-Za-z0-9_.,:=+@%/-]+|"\$\(dirname (?:-- )?"\$0"\)/[^"$\x60\\]*"|"\$basedir(?:_win)?/[^"$\x60\\]*")`;
const SHIM_EXEC = new RegExp(String.raw`^(?:exec +"\$basedir/node(?:\.exe|\$exe)?"|exec +node(?:\.exe)?)(?: +${SHIM_WORD})+(?: +"\$@")?$`);
const SHIM_LINES = [
  /^$/, /^#/, /^set -e?u?$/, /^(?:else|fi|esac|;;)$/,
  /^basedir=\$\(dirname "\$\(echo "\$0" \| sed -e 's,\\\\,\/,g'\)"\)$/,
  /^basedir_win="\$basedir"$/, /^exe="(?:\.exe)?"$/, /^msys="(?:true)?"$/,
  /^case `uname(?: -a)?` in$/, /^\*CYGWIN\*\|\*MINGW\*\|\*MSYS\*\)(?: basedir=`cygpath -w "\$basedir"`;;)?$/, /^\*WSL2\*\)$/,
  /^if command -v (?:cygpath|wslpath) > ?\/dev\/null 2>&1; then$/,
  /^basedir(?:_win)?=`cygpath -w "\$basedir"`$/, /^basedir_win="\$\(wslpath -w "\$basedir" 2> \/dev\/null\)"$/,
  /^if \[ \$\? -ne 0 \] \|\| \[ -z "\$basedir_win" \]; then$/,
  /^if \[ -z "\$NODE_PATH" \]; then$/, /^export NODE_PATH="[^"$`\\]*(?::\$NODE_PATH)?"$/,
  /^(?:el)?if (?:\[ -n "\$exe" \] && )?\[ -x "\$basedir\/node(?:\.exe|\$exe)?" \]; then$/,
  /^(?:el)?if (?:\[ -n "\$exe" \] && )?command -v node(?:\.exe)? >\/dev\/null 2>&1; then$/,
];
const SHELL_LINE = /^#!\s*(?:\/usr\/bin\/env\s+)?(?:\/bin\/|\/usr\/bin\/)?(?:sh|bash|dash)(?:\s+-e)?\s*$/;

function startsNodeAlone(file) {
  if (!SHELL_LINE.test(firstLine(file))) return false;
  let lines;
  try {
    lines = fs.readFileSync(file, 'utf8').split('\n').map((l) => l.trim());
  } catch {
    // As in firstLine: an unread script is not taken for node.
    return false;
  }
  let execs = 0;
  for (const line of lines) {
    if (/^exec +(?:node(?:\.exe)?|"\$basedir\/node(?:\.exe|\$exe)?") /.test(line) && SHIM_EXEC.test(line)) execs += 1;
    else if (!SHIM_LINES.some((form) => form.test(line))) return false;
  }
  return execs > 0;
}

// Whether program starts node, and the shell script that does so, whose own
// text the test file then reads.
function nodeProgram(program) {
  if (program === null) return null;
  if (path.basename(program) === 'node') return { script: null };
  let real;
  try {
    real = fs.realpathSync(program);
  } catch {
    // A program that does not resolve starts no node: the plain partial stays.
    return null;
  }
  if (real === fs.realpathSync(process.execPath)) return { script: null };
  const line = firstLine(real);
  if (line.startsWith('#!') && line.slice(2).split(/\s+/).some((word) => path.basename(word) === 'node')) return { script: null };
  return startsNodeAlone(real) ? { script: real } : null;
}

// How the call starts node, or null: `shell` when a shell stands between, and
// the script of nodeProgram. `exec` and variables before the command change
// neither the program nor its reads, except PATH, which finds the program.
function nodeStart(name, args) {
  const { program, cwd, argv, env } = childCommand(name, args);
  if (name === 'fork') return { shell: false, script: null };
  // bash runs BASH_ENV and an exported function in place of the command.
  const altered = env.BASH_ENV || Object.keys(env).some((k) => k.startsWith('BASH_FUNC_'));
  const inner = plainShellCommand(program, argv);
  if (inner === null) {
    const found = nodeProgram(program);
    return found === null || (found.script !== null && altered) ? null : { shell: false, ...found };
  }
  if (altered) return null;
  while (inner.length > 0 && (inner[0] === 'exec' || /^(?!PATH=)[A-Za-z_][A-Za-z0-9_]*=/.test(inner[0]))) inner.shift();
  const found = inner.length > 0 ? nodeProgram(resolveProgram(inner[0], cwd, env)) : null;
  return found === null ? null : { shell: true, ...found };
}

let tokens = 0;

function newToken() {
  tokens += 1;
  return `${process.pid}.${workerThreads.threadId}.${tokens}.${randomBytes(4).toString('hex')}`;
}

// The environment a Worker or child starts with: a copy of the one the call
// names, or of process.env, plus the handoff. process.env itself is never
// written, because every test file of this worker reads it, and two test files
// would then share one owner. A test setup may keep only the variables it
// knows, so the trace folder and the hook go in again when they are gone.
function handoffEnv(base, cur, token, child) {
  const env = { ...(base == null ? process.env : base) };
  env.DEVBOX_TRACE_DIR = TRACE_DIR;
  if (!env.NODE_OPTIONS?.includes('devbox-trace-hook.mjs')) env.NODE_OPTIONS = `${LOAD_HOOK} ${env.NODE_OPTIONS ?? ''}`.trimEnd();
  env.DEVBOX_TRACE_ROOT = cur.root;
  env.DEVBOX_TRACE_OWNER = cur.owner;
  env.DEVBOX_TRACE_TOKEN = token;
  if (child) env.DEVBOX_TRACE_PARENT = child === 'shell' ? `${process.pid}/sh` : String(process.pid);
  else delete env.DEVBOX_TRACE_PARENT;
  return env;
}

function isOptions(o) {
  return typeof o === 'object' && o !== null && !Array.isArray(o);
}

// The arguments of one child_process call with the handoff in its options, placed where node's own parse looks for them: after the argument
// array when there is one, before a callback.
function withHandoff(name, args, cur, token, child) {
  const out = [...args];
  if (name === 'exec' || name === 'execSync') {
    const env = handoffEnv(isOptions(out[1]) ? out[1].env : undefined, cur, token, child);
    if (isOptions(out[1])) out[1] = { ...out[1], env };
    else out.splice(1, out.length > 1 && out[1] == null ? 1 : 0, { env });
    return out;
  }
  let i = Array.isArray(out[1]) || (out.length > 2 && out[1] == null) ? 2 : 1;
  if (isOptions(out[i])) {
    out[i] = { ...out[i], env: handoffEnv(out[i].env, cur, token, child) };
    return out;
  }
  const options = { env: handoffEnv(undefined, cur, token, child) };
  if (i === 1) {
    if (out.length > 1 && out[1] == null) out[1] = [];
    else out.splice(1, 0, []);
    i = 2;
  }
  if (out[i] == null) out[i] = options;
  else out.splice(i, 0, options);
  return out;
}

// The shared Worker guard of section 5.7. Every Worker and every child that
// outlives the call that started it, and that the hook marked partial for a
// test file, stays here until it exits. With isolate: false, a Worker one test
// file started and a later file reused recorded the later file's reads against
// the first file, and the later file looked complete with those reads missing.
// So a test file that runs while another file's Worker or child is alive, or
// posts to such a Worker, is partial.
const live = new Set();
const watched = new WeakSet();

function sharedCheck() {
  if (live.size === 0) return;
  const cur = vitestOwner();
  if (cur === null) return;
  for (const entry of live) {
    if (entry.owner !== cur.owner) {
      writers().trace.write(formatTraceLine('partial', cur.owner, 'shared worker'));
      return;
    }
  }
}

function quietly(fn) {
  if (busy) return fn();
  busy = true;
  try {
    return fn();
  } finally {
    busy = false;
  }
}

// vitest 2 to 5 assign the next test file to `filepath` of one state object, so
// a setter there sees each change of file. A state object vitest replaces, or
// one whose filepath cannot be redefined, is still checked at each traced call
// and at each postMessage to a live Worker.
function watchState() {
  const state = globalThis.__vitest_worker__;
  if (typeof state !== 'object' || state === null || watched.has(state)) return;
  watched.add(state);
  const d = Object.getOwnPropertyDescriptor(state, 'filepath');
  if (d === undefined ? !Object.isExtensible(state) : !d.configurable || !('value' in d)) return;
  let file = d?.value;
  Object.defineProperty(state, 'filepath', {
    configurable: true,
    enumerable: d?.enumerable ?? true,
    get: () => file,
    set: (value) => {
      file = value;
      quietly(sharedCheck);
    },
  });
}

function track(handle, owner, worker) {
  if (!worker && handle?.pid === undefined) return;
  const entry = { owner };
  live.add(entry);
  handle.once('exit', () => live.delete(entry));
  quietly(watchState);
  if (worker) {
    const post = handle.postMessage;
    handle.postMessage = function (...args) {
      quietly(() => {
        watchState();
        sharedCheck();
      });
      return Reflect.apply(post, this, args);
    };
  }
}

// A record of a child or a Worker returns the arguments the call runs with and
// what to do with what it returns; every other record returns undefined.
function record(kind, target) {
  if (live.size > 0) {
    watchState();
    sharedCheck();
  }
  const cur = current();
  if (cur === null) return undefined;
  const w = writers();
  if (kind === 'worker') {
    const [file, given, ...rest] = target;
    const options = isOptions(given) ? given : {};
    const started = (worker) => track(worker, cur.owner, true);
    // An eval Worker does not load the hook, and a SHARE_ENV Worker has no
    // environment of its own to carry the handoff (section 5.7).
    if (options.eval || options.env === workerThreads.SHARE_ENV) {
      w.trace.write(formatTraceLine('partial', cur.owner, 'worker_threads'));
      return { args: target, started };
    }
    const token = newToken();
    w.trace.write(tokenLine('partial', cur.owner, 'worker_threads', token));
    return { args: [file, { ...options, env: handoffEnv(options.env ?? THREAD_ENV, cur, token, false) }, ...rest], started };
  }
  if (kind === 'child') {
    if (!childMayRead(cur.root, target.name, target.args)) return undefined;
    const service = esbuildService(target.name, target.args);
    if (service !== null && (target.name === 'spawn' || !esbuildMayRead(service.input))) {
      note(w, cur, 'read', service.program, null);
      return { args: target.args, started: target.name === 'spawn' ? (child) => watchEsbuild(child, cur) : null };
    }
    const started = target.name.endsWith('Sync') ? null : (child) => track(child, cur.owner, false);
    const node = nodeStart(target.name, target.args);
    if (node !== null) {
      if (node.script !== null) note(w, cur, 'read', node.script, null);
      const token = newToken();
      w.trace.write(tokenLine('partial', cur.owner, 'child_process', token));
      return { args: withHandoff(target.name, target.args, cur, token, node.shell ? 'shell' : 'child'), started };
    }
    w.trace.write(formatTraceLine('partial', cur.owner, 'child_process'));
    return { args: target.args, started };
  }
  if (kind === 'unseen') {
    w.trace.write(formatTraceLine('partial', cur.owner, target));
    return;
  }
  const abs = toAbs(target);
  if (abs === null) return;
  let mod;
  const caller = () => (mod === undefined ? (mod = callerModule(cur.root)) : mod);
  if (kind === 'copy') noteTree(w, cur, abs, caller);
  else note(w, cur, kind, abs, caller);
}

// Every file and folder a recursive copy of abs reads, down to a setup output.
function noteTree(w, cur, abs, caller) {
  note(w, cur, 'read', abs, caller);
  const c = classifyPath(cur.root, abs);
  if (c === null || c.kind !== 'read' || /^\.git(-common)?(\/|$)/.test(c.rel)) return;
  let entries;
  try {
    entries = fs.readdirSync(abs);
  } catch {
    // A file, or a path that is not there: the read above names it.
    return;
  }
  note(w, cur, 'list', abs, caller);
  for (const entry of entries) noteTree(w, cur, path.join(abs, entry), caller);
}

// The trace line of one read or listing of the path abs. caller gives its
// innermost repository module. It takes a stack trace, so a path that names no
// repository file never asks: a type check stats thousands under node_modules.
function note(w, cur, kind, abs, caller) {
  // The module cache of vitest holds the compiled text of repository modules,
  // which the import graph records. Almost every test file reads it, so any
  // edit of pnpm-lock.yaml selected them all. A cache that the config moves to
  // another folder still counts.
  if (/\/node_modules\/\.vitest-cache(\/|$)/.test(abs)) return;
  const c = classifyPath(cur.root, abs);
  if (c === null) return;
  // The git database of a workspace, the `.git` file of a worktree and
  // `.git-common/`, changes with every commit and is no synced input. A test
  // that ran git once recorded reads of `.git-common/refs/`, so a commit
  // selected it (4.0.1 D3b).
  if (c.kind === 'read' && /^\.git(-common)?(\/|$)/.test(c.rel)) return;
  if (c.kind === 'setup') {
    w.trace.write(formatTraceLine('setup', cur.owner, c.root));
    return;
  }
  // vitest 2 and 3 stat the test file itself in the worker. A runner step's
  // inputs hold its test files already (section 5.6), so the line adds nothing.
  if (c.rel === cur.owner) return;
  const line = formatTraceLine(kind, cur.owner, c.rel);
  if (line === null) {
    w.trace.write(formatTraceLine('partial', cur.owner, 'a path holds a tab or a newline'));
    return;
  }
  w.trace.write(line);
  const mod = caller === null ? null : caller();
  if (mod !== null && mod !== cur.owner) {
    const modLine = formatTraceLine(kind, mod, c.rel);
    if (modLine !== null) w.modules.write(modLine);
  }
}

// The trace runs before the wrapped call, so a read of a missing file counts:
// a test that checks for a file depends on that file not being there.
function wrap(obj, name, kind, argOf = (args) => args[0]) {
  const orig = obj[name];
  if (typeof orig !== 'function') return;
  const wrapped = function (...args) {
    let call = args;
    let started = null;
    if (!busy) {
      const target = argOf(args);
      if (target !== undefined) {
        busy = true;
        try {
          const handoff = record(kind, target);
          if (handoff !== undefined) ({ args: call, started } = handoff);
        } finally {
          busy = false;
        }
      }
    }
    const run = () => (new.target ? Reflect.construct(orig, call, new.target) : Reflect.apply(orig, this, call));
    // exec calls the wrapped execFile, which would hand over a second token
    // that only one child can confirm.
    const result = kind === 'child' ? quietly(run) : run();
    if (started !== null) started(result);
    return result;
  };
  Object.defineProperties(wrapped, Object.getOwnPropertyDescriptors(orig));
  obj[name] = wrapped;
}

// What a node child reads to load a module: the file, and each package.json
// that node looks for from its folder up to the first one there, which sets the
// module's type, its exports and its imports. A specifier that does not
// resolve depends on the file it names not being there.
const packageDirs = new Set();

function noteModule(url) {
  const cur = current();
  if (cur === null || typeof url !== 'string' || !url.startsWith('file:')) return;
  const w = writers();
  const file = fileURLToPath(url.replace(/[?#].*$/, ''));
  note(w, cur, 'read', file, null);
  for (let dir = path.dirname(file); !packageDirs.has(dir); dir = path.dirname(dir)) {
    packageDirs.add(dir);
    const manifest = path.join(dir, 'package.json');
    note(w, cur, 'read', manifest, null);
    if (dir === cur.root || dir === path.dirname(dir) || isFile(manifest)) break;
  }
}

function resolveModule(specifier, context, nextResolve) {
  let found;
  try {
    found = nextResolve(specifier, context);
  } catch (err) {
    if (/^(?:\.{0,2}\/|file:)/.test(specifier)) {
      quietly(() => noteModule(new URL(specifier, context.parentURL ?? pathToFileURL(`${process.cwd()}/`)).href));
    }
    throw err;
  }
  quietly(() => noteModule(found.url));
  return found;
}

// A loader of another thread reads files this hook does not see. One whose
// source stands in a data: URL and names no way to reach a module or a global
// that reads only changes what node's own resolution returns.
function loaderMayRead(specifier) {
  const m = /^data:text\/javascript(;charset=utf-8)?,/i.exec(String(specifier));
  if (m === null) return true;
  try {
    return /\b(?:import|require|process|globalThis|global|self|fetch|eval|Function|constructor|WebAssembly)\b|\\u/.test(decodeURIComponent(String(specifier).slice(m[0].length)));
  } catch {
    // A source that does not decode is not known, so its test file is partial.
    return true;
  }
}

// open reads unless its flags only write: `w` and `a` truncate or append, so
// the file's old content is no input of the test.
function openTarget(args) {
  const flags = typeof args[1] === 'function' ? undefined : args[1];
  if (flags === undefined || flags === null) return args[0];
  if (typeof flags === 'string') return flags.startsWith('r') ? args[0] : undefined;
  if (typeof flags === 'number') {
    const { O_WRONLY, O_TRUNC } = fs.constants;
    return (flags & 3) === O_WRONLY || (flags & O_TRUNC) !== 0 ? undefined : args[0];
  }
  return args[0];
}

if (TRACE_DIR) {
  const READS = ['readFile', 'readFileSync', 'createReadStream', 'stat', 'statSync', 'lstat', 'lstatSync',
    'exists', 'existsSync', 'access', 'accessSync', 'readlink', 'readlinkSync'];
  const LISTS = ['readdir', 'readdirSync', 'opendir', 'opendirSync'];
  for (const name of READS) wrap(fs, name, 'read');
  for (const name of LISTS) wrap(fs, name, 'list');
  wrap(fs, 'open', 'read', openTarget);
  wrap(fs, 'openSync', 'read', openTarget);
  for (const name of ['readFile', 'stat', 'lstat', 'access', 'readlink']) wrap(fs.promises, name, 'read');
  for (const name of ['readdir', 'opendir']) wrap(fs.promises, name, 'list');
  wrap(fs.promises, 'open', 'read', openTarget);
  for (const name of ['copyFile', 'copyFileSync', 'openAsBlob']) wrap(fs, name, 'read');
  wrap(fs.promises, 'copyFile', 'read');
  for (const name of ['cp', 'cpSync']) wrap(fs, name, 'copy');
  wrap(fs.promises, 'cp', 'copy');
  wrap(process, 'loadEnvFile', 'read', (args) => args[0] ?? '.env');
  // execve puts another program in the place of this one.
  wrap(process, 'execve', 'unseen', () => 'process.execve');
  // A child process reads files this process cannot see, so the test file
  // that starts one that may read repository files is partial (spec section
  // 5.4). The pool's own workers are started by the main vitest process,
  // where no test file runs.
  for (const name of ['spawn', 'spawnSync', 'exec', 'execSync', 'execFile', 'execFileSync', 'fork']) {
    wrap(childProcess, name, 'child', (args) => ({ name, args }));
  }
  wrap(workerThreads, 'Worker', 'worker', (args) => args);
  // Section 5.7, step 3: confirm at load, never at exit, because a Worker's
  // exit handler does not run on terminate().
  if (handed !== null) {
    if (typeof nodeModule.registerHooks === 'function') nodeModule.registerHooks({ resolve: resolveModule });
    if (workerThreads.isMainThread) {
      wrap(process, 'dlopen', 'unseen', () => 'native addon');
      wrap(nodeModule, 'register', 'unseen', (args) => (loaderMayRead(args[0]) ? 'module loader' : undefined));
    }
    if (seesAll()) writers().trace.write(tokenLine('covered', handed.owner, handed.token));
  }
  // An ESM `import { readFileSync } from 'node:fs'` binds the export as it was
  // when the module loaded. This copies the wrappers into those bindings.
  syncBuiltinESMExports();
}
