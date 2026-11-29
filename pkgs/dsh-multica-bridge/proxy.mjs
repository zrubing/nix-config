#!/usr/bin/env node
/**
 * Multica × DSH 的 stdio 代理：给 worktree 模式的任务一个**稳定 cwd**，从而让
 * 同一段对话在每轮新的工作树里续同一个 DSH session。
 *
 * ## 为什么需要它
 *
 * multica 的 worktree 模式（project_resource local_directory + execution_mode
 * "worktree"）每轮任务都新建一棵工作树，路径里带随机 hash：
 *
 *   <workspaces_root>/<scope>/<agent>-<hash>/worktree
 *
 * 目录变了，daemon 的 `gateResumeToReachableSession` 就判定「prior session 不在本
 * 次的目录里」，把 prior_session_id 清掉（dsh 走 else 分支，要求本次 workdir 与
 * prior_work_dir 是同一个目录）。DSH 侧会话又按 cwd 分目录存
 * （`~/.dsh/sessions/<cwd slug>/<session id>/`），header.cwd 也不可改。
 * 于是「新工作树」必然等于「新会话」：对话记忆每轮清零。
 *
 * ## 做法
 *
 * 在 daemon 与原生 dsh 之间加一层 JSONL 代理，只改 `execute` 帧的两个字段：
 *
 *  1. `cwd` 换成**每段对话固定的符号链接** `<DSH_HOME>/multica/conversations/
 *     <key>/worktree`，每轮把它重新指向当前任务的工作树。DSH 看到的是同一个
 *     路径，会话目录与 header.cwd 都稳定。
 *  2. `resume_session_id` 由代理自己按对话维护（<key>/session.json）。daemon 清掉
 *     的那个 id 在这里补回来；daemon 留下的 id 若属于旧目录则丢弃（DSH 会以 cwd
 *     不符拒绝，不如直接开新会话）。
 *
 * key = hash(仓库 common git dir, 分支名)。worktree 模式下 multica 让同一段对话
 * （issue / chat）共用一条分支（MUL-6881），所以分支名就是天然的对话标识。
 *
 * 只改写 multica daemon 自己造的托管工作树：`<envRoot>/worktree` 且 envRoot 里有
 * execenv 写的 `.managed_env.json`。in_place 的仓库、chat 的托管 workdir 等一律
 * 原样透传。
 *
 * ## 中断
 *
 * 同一段对话的新一轮开始时，若上一轮还活着（`<key>/owner.json` 里的 pid 仍是本
 * 代理进程），先给旧进程发 SIGTERM：它会把 cancel 帧写给自己那个 dsh，等它收尾再
 * 退出。这样「续聊」可以抢占正在跑的 turn，而不是撞上 DSH 的会话写锁。
 */
import { spawn, execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  renameSync,
  rmSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import { createInterface } from 'node:readline';
import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';

const PROTOCOL_VERSION = 1;
/** 抢占等待：够旧 turn 收尾（cancel 3s + kill 2s），又不至于拖过 daemon 的握手窗口。 */
const PREEMPT_WAIT_MS = 6000;
/** SIGTERM 之后给 dsh 的宽限；与 multica daemon 的 cancelGrace 同量级。 */
const CANCEL_GRACE_MS = 3000;

const nativeDsh = process.env.DSH_MULTICA_NATIVE_DSH;
if (nativeDsh === undefined || nativeDsh === '') {
  process.stderr.write('dsh-multica-stdio-proxy: DSH_MULTICA_NATIVE_DSH is not set\n');
  process.exit(1);
}
const sessionRoot =
  process.env.DSH_MULTICA_CONVERSATION_ROOT ??
  join(process.env.DSH_HOME ?? join(homedir(), '.dsh'), 'multica', 'conversations');

const args = process.argv.slice(2);

function diagnostic(message) {
  process.stderr.write(`dsh-multica-stdio-proxy: ${message}\n`);
}

/** 不是 `--stdio` 的调用（理论上被 shim 分流掉了）也要能用：透明执行。 */
if (!args.includes('--stdio')) {
  const passthrough = spawn(nativeDsh, args, { stdio: 'inherit', env: process.env });
  passthrough.on('exit', (code, signal) => process.exit(signal === null ? (code ?? 1) : 1));
} else {
  run();
}

function sleep(ms) {
  return new Promise((done) => setTimeout(done, ms));
}

function readJson(path) {
  try {
    return JSON.parse(readFileSync(path, 'utf8'));
  } catch {
    return undefined;
  }
}

function writeJson(path, value) {
  writeFileSync(path, `${JSON.stringify(value)}\n`, { mode: 0o600 });
}

function gitOutput(cwd, ...argv) {
  try {
    return execFileSync('git', ['-C', cwd, ...argv], {
      encoding: 'utf8',
      timeout: 10_000,
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim();
  } catch {
    return '';
  }
}

/**
 * 这段 cwd 属于哪段对话；不属于 multica 的托管工作树时返回 undefined。
 *
 * 三个条件缺一不可，宁可漏改（退回每轮新会话）也不能误改用户的仓库：
 * 目录名是 worktree、父目录有 execenv 的托管标记、目录里有 git 工作树。
 */
function conversationOf(cwd) {
  if (typeof cwd !== 'string' || basename(cwd) !== 'worktree') return undefined;
  const envRoot = dirname(cwd);
  if (!existsSync(join(envRoot, '.managed_env.json'))) return undefined;
  if (!existsSync(join(cwd, '.git'))) return undefined;
  const branch = gitOutput(cwd, 'rev-parse', '--abbrev-ref', 'HEAD');
  if (branch === '' || branch === 'HEAD') return undefined;
  const commonDir = gitOutput(cwd, 'rev-parse', '--git-common-dir');
  if (commonDir === '') return undefined;
  const key = createHash('sha256')
    .update(`${resolve(cwd, commonDir)}\0${branch}`)
    .digest('hex')
    .slice(0, 16);
  return { key, branch };
}

/** 把 `<root>/worktree` 原子地重新指向本轮的工作树。 */
function pointWorktreeLink(root, target) {
  const link = join(root, 'worktree');
  const staged = join(root, `.worktree.${process.pid}`);
  rmSync(staged, { force: true });
  symlinkSync(target, staged);
  try {
    const existing = lstatSync(link);
    if (existing.isDirectory() && !existing.isSymbolicLink()) rmSync(link, { recursive: true, force: true });
    else unlinkSync(link);
  } catch {
    // 不存在就是第一次：没有要清的。
  }
  renameSync(staged, link);
  return link;
}

function processCommandLine(pid) {
  try {
    return readFileSync(`/proc/${pid}/cmdline`, 'utf8');
  } catch {
    return '';
  }
}

/** pid 还活着，且确实是同款代理（防 pid 复用误杀）。 */
function liveOwner(pid) {
  if (!Number.isInteger(pid) || pid <= 1) return false;
  try {
    process.kill(pid, 0);
  } catch {
    return false;
  }
  return processCommandLine(pid).includes('proxy.mjs');
}

/**
 * 抢占同一段对话里还在跑的上一轮。
 *
 * 旧代理收到 SIGTERM 会先给它的 dsh 发 cancel 帧再收尾（见 installSignalHandlers），
 * 所以这里只等它退出；等不到就 SIGKILL，宁可让上一轮判失败也不让新一轮撞写锁。
 */
async function preempt(root) {
  const owner = readJson(join(root, 'owner.json'));
  if (owner === undefined || owner.pid === process.pid || !liveOwner(owner.pid)) return;
  diagnostic(
    `interrupting in-flight turn pid=${owner.pid} session=${owner.sessionId ?? '-'} branch=${owner.branch ?? '-'}`,
  );
  try {
    process.kill(owner.pid, 'SIGTERM');
  } catch {
    return;
  }
  const deadline = Date.now() + PREEMPT_WAIT_MS;
  while (Date.now() < deadline) {
    if (!liveOwner(owner.pid)) return;
    await sleep(100);
  }
  diagnostic(`pid=${owner.pid} still alive after ${PREEMPT_WAIT_MS}ms; killing`);
  try {
    process.kill(owner.pid, 'SIGKILL');
  } catch {
    // 已经走了。
  }
  await sleep(200);
}

function run() {
  const child = spawn(nativeDsh, args, { stdio: ['pipe', 'pipe', 'inherit'], env: process.env });
  // daemon 提前收尾时管道会先关；EPIPE 是正常竞态，不是错误。
  child.stdin.on('error', () => {});
  const conv = { root: undefined, branch: undefined };
  let requestId;
  let childExited = false;
  let cancelSent = false;

  /** 正在处理的那一帧属于哪段对话（跨 turn 保留，直到进程退出）。 */
  const ownerFile = () => (conv.root === undefined ? undefined : join(conv.root, 'owner.json'));
  const sessionFile = () => (conv.root === undefined ? undefined : join(conv.root, 'session.json'));

  function recordOwner(extra) {
    const path = ownerFile();
    if (path === undefined) return;
    writeJson(path, {
      pid: process.pid,
      requestId,
      branch: conv.branch,
      startedAt: Date.now(),
      ...extra,
    });
  }

  function clearOwner() {
    const path = ownerFile();
    if (path === undefined) return;
    const owner = readJson(path);
    if (owner?.pid === process.pid) rmSync(path, { force: true });
  }

  /** 把 daemon 的 execute 帧改成「同一段对话、同一 cwd」。 */
  async function prepareExecute(frame) {
    requestId = frame.request_id;
    const conversation = conversationOf(frame.cwd);
    if (conversation === undefined) return;

    const nativeCwd = frame.cwd;
    const root = join(sessionRoot, conversation.key);
    mkdirSync(root, { recursive: true });
    await preempt(root);

    const stableCwd = pointWorktreeLink(root, nativeCwd);
    conv.root = root;
    conv.branch = conversation.branch;

    const stored = readJson(join(root, 'session.json'));
    if (stored?.sessionId !== undefined) {
      if (frame.resume_session_id !== stored.sessionId) {
        diagnostic(`continuing ${conversation.branch} (${conversation.key}) in session ${stored.sessionId}`);
      }
      frame.resume_session_id = stored.sessionId;
    } else if (frame.resume_session_id !== undefined) {
      // daemon 给的 id 绑定在旧工作树上，DSH 会以 cwd 不符拒绝它；直接开新会话，
      // 免得白跑一轮。
      diagnostic(`dropping prior session ${frame.resume_session_id}: it belongs to another worktree`);
      delete frame.resume_session_id;
    }
    frame.cwd = stableCwd;
    recordOwner({ sessionId: stored?.sessionId, nativeCwd });
  }

  function noteFrame(frame) {
    if (frame.request_id !== undefined && requestId !== undefined && frame.request_id !== requestId) return;
    if (frame.type === 'session' && conv.root !== undefined && typeof frame.session_id === 'string') {
      writeJson(sessionFile(), {
        sessionId: frame.session_id,
        branch: conv.branch,
        updatedAt: Date.now(),
      });
      recordOwner({ sessionId: frame.session_id });
      if (frame.resumed === true) diagnostic(`resumed session ${frame.session_id}`);
      else diagnostic(`started session ${frame.session_id}`);
    }
    if (frame.type === 'result' && frame.resume_rejected === true) {
      // 让下一轮从干净会话开始；不然会一直撞同一个死 id。
      if (sessionFile() !== undefined) rmSync(sessionFile(), { force: true });
      diagnostic('resume rejected by the runtime; forgetting the stored session');
    }
  }

  const stdout = createInterface({ input: child.stdout, crlfDelay: Infinity });
  stdout.on('line', (line) => {
    process.stdout.write(`${line}\n`);
    try {
      noteFrame(JSON.parse(line));
    } catch {
      // 非 JSON 行照旧透传。
    }
  });

  /** 串行处理 stdin：改写 execute 需要 git + 抢占，不能和后面的 cancel 抢顺序。 */
  let queue = Promise.resolve();
  const stdin = createInterface({ input: process.stdin, crlfDelay: Infinity });
  stdin.on('line', (line) => {
    queue = queue
      .then(async () => {
        const trimmed = line.trim();
        if (trimmed === '') return;
        let frame;
        try {
          frame = JSON.parse(trimmed);
        } catch {
          child.stdin.write(`${line}\n`);
          return;
        }
        if (frame?.type === 'execute') await prepareExecute(frame);
        child.stdin.write(`${JSON.stringify(frame)}\n`);
      })
      .catch((error) => diagnostic(`stdin: ${error instanceof Error ? error.message : String(error)}`));
  });
  stdin.on('close', () => {
    queue.finally(() => child.stdin.end());
  });

  /** SIGTERM/SIGINT：先请 dsh 取消当前 turn，再收尾。 */
  function cancelCurrentTurn() {
    if (cancelSent || childExited) return;
    cancelSent = true;
    try {
      child.stdin.write(`${JSON.stringify({ v: PROTOCOL_VERSION, type: 'cancel', request_id: requestId ?? 'unknown' })}\n`);
    } catch {
      // 管道已关就是已经在收尾。
    }
    const grace = setTimeout(() => {
      try {
        child.kill('SIGTERM');
      } catch {
        // 已经走了。
      }
    }, CANCEL_GRACE_MS);
    grace.unref?.();
  }
  process.on('SIGTERM', cancelCurrentTurn);
  process.on('SIGINT', cancelCurrentTurn);

  child.on('exit', (code, signal) => {
    childExited = true;
    clearOwner();
    process.exit(signal === null ? (code ?? 1) : 1);
  });
  child.on('error', (error) => {
    diagnostic(`cannot spawn ${nativeDsh}: ${error.message}`);
    process.exit(1);
  });
  // 代理自己崩了也要让 dsh 跟着走，别留孤儿占着会话写锁。
  process.on('exit', () => {
    if (!childExited) {
      try {
        child.kill('SIGKILL');
      } catch {
        // 已经走了。
      }
    }
  });
}
