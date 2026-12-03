/**
 * dsh-session-grep — 用 ripgrep 现场扫会话仓库的历史检索工具。
 *
 * ## 为什么不用上游 dsh-experimental-session-search
 *
 * 上游那套是 SQLite FTS5 派生索引：把全部会话冷读、抽取语义文档、灌进索引，再排序。
 * 本机语料 1.2 GB / 948 个会话，实测一次全量建库 **10 分钟**、进程内存峰值 **5.5 GB**、
 * 索引落盘 **1.17 GB**；首次读旧格式会话还会迁移重写文件，导致第二轮又全量重读。
 * 它的“稳定观测”规则（两次 listing 必须一致、只重试一次）与多个 DSH 进程同时写
 * `~/.dsh/sessions` 直接冲突——单条畸形旧会话就足以让所有搜索永久报错。
 *
 * 这里换另一种取舍：**没有派生状态**。每次调用现场解压 + grep，语料变化立刻可见，
 * 坏文件只影响它自己。代价是每次全量解压（全库约 5 秒，限定工作区约 1 秒），
 * 换来零预热、零迁移、零索引文件、零后台内存。
 *
 * ## 两遍扫描
 *
 *   1. `rg -c --pre <解压器>`：一个 rg 进程扫完整个目录，只取「文件 → 命中行数」。
 *      rg 是 C 写的多线程匹配器，这一步就是全文成本。
 *   2. 只对计数最高的几个会话再解压一遍，抽头部（cwd / 创建时间）、最后一条
 *      `session/title`、前几条命中行。Node 只解析这几份，不碰全库。
 *
 * ## 零 import
 *
 * 只用 `node:*` 内建模块，不 import `cordis` / `@deepseek-ai/*`，因此可以从仓库工作树
 * 直接以绝对路径挂载，不需要 node_modules 解析。工具定义直接写编译后的形状
 * （`defineTool` 做的就是把你写的简化 schema 编译成这个形状）。
 */

import { spawn } from 'node:child_process'
import { chmodSync, mkdirSync, statSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

/** Cordis plugin name used by Loader diagnostics. */
export const name = 'session-grep'

/** Services this plugin needs: only the tool registry. */
export const inject = ['tools']

/** 默认语料根目录。 */
const DEFAULT_ROOT = join(homedir(), '.dsh', 'sessions')

/** 解压器包装脚本的落点（`rg --pre` 只接受可执行文件，不接受带参数的命令串）。 */
const PRE_DIR = join(homedir(), '.dsh', 'cache', 'session-grep')

/** 单次调用最多返回的会话数上限。 */
const MAX_SESSIONS_CEILING = 20

/** 每个会话最多保留的命中行数。 */
const HITS_PER_SESSION = 3

/** 摘要窗口（字符）。 */
const SNIPPET_BEFORE = 80
const SNIPPET_AFTER = 120

/**
 * 把 cwd 编成会话仓库的目录名。
 * @param {string} cwd - 绝对路径，如 `/home/jojo/nix-config`。
 * @returns {string} 目录名，如 `--home-jojo-nix-config--`。
 */
function encodeWorkspace(cwd) {
  return `--${cwd.replace(/^\//u, '').replaceAll('/', '-')}--`
}

/**
 * 写一个只做 `zstd -dc` 的可执行包装脚本。
 * @param {string} zstdBin - zstd 可执行文件路径。
 * @returns {string} 包装脚本路径。
 */
function ensurePreprocessor(zstdBin) {
  mkdirSync(PRE_DIR, { recursive: true, mode: 0o700 })
  const path = join(PRE_DIR, 'zstdcat')
  writeFileSync(path, `#!/bin/sh\nexec ${zstdBin} -dc -- "$1"\n`)
  chmodSync(path, 0o700)
  return path
}

/**
 * 跑一条命令并收集输出。
 * @param {string} command - 可执行文件。
 * @param {string[]} args - 参数。
 * @param {AbortSignal} signal - 取消信号。
 * @returns {Promise<{ code: number, stdout: string, stderr: string }>}
 */
function run(command, args, signal) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, { stdio: ['ignore', 'pipe', 'pipe'], signal })
    let stdout = ''
    let stderr = ''
    child.stdout.setEncoding('utf8')
    child.stderr.setEncoding('utf8')
    child.stdout.on('data', (chunk) => { stdout += chunk })
    child.stderr.on('data', (chunk) => { stderr += chunk })
    child.on('error', reject)
    child.on('close', code => resolve({ code: code ?? 0, stdout, stderr }))
  })
}

/**
 * 第一遍：整目录计数。
 * @returns {Promise<Array<{ file: string, count: number }>>} 按命中行数降序。
 */
async function countMatches({ rg, pre, root, query, signal }) {
  const args = [
    '--no-config',
    '-uu',
    '-g', '*.zstd',
    '-c',
    '-a',
    '-i',
    '-F',
    '--pre', pre,
    '-e', query,
    root,
  ]
  const { code, stdout, stderr } = await run(rg, args, signal)
  // rg: 0 = 有命中，1 = 无命中，其余为错误。
  if (code !== 0 && code !== 1) throw new Error(`rg failed (${code}): ${stderr.trim() || 'no stderr'}`)
  const counts = []
  for (const line of stdout.split('\n')) {
    if (line === '') continue
    // 路径里可能含冒号，从右侧切最后一个。
    const split = line.lastIndexOf(':')
    if (split <= 0) continue
    const count = Number(line.slice(split + 1))
    if (!Number.isFinite(count)) continue
    counts.push({ file: line.slice(0, split), count })
  }
  counts.sort((a, b) => b.count - a.count)
  return counts
}

/**
 * 从一条事件里抽出人可读的文本。
 * 与上游 `extractSessionEventText` 同一取舍：推理块与结构化事件不贡献文本。
 * @param {string} raw - 原始 JSONL 行。
 * @returns {{ text: string, type?: string, seq?: number }}
 */
function eventText(raw) {
  let event
  try { event = JSON.parse(raw) } catch { return { text: raw } }
  const blocks = content => (Array.isArray(content) ? content : [])
    .filter(block => block?.type === 'text' && typeof block.text === 'string')
    .map(block => block.text)
    .join('\n')
  const type = typeof event.type === 'string' ? event.type : undefined
  const seq = typeof event.seq === 'number' ? event.seq : undefined
  let text = ''
  switch (type) {
    case 'user/message':
      text = blocks(event.data?.content)
      break
    case 'assistant/message':
      text = blocks(event.data?.message?.content)
      break
    case 'tool/call':
      text = [event.data?.name, event.data?.arguments].filter(Boolean).join('\n')
      break
    case 'tool/result': {
      const error = event.data?.error
      text = blocks(event.data?.message?.content)
        || [error?.name, error?.code].filter(Boolean).join(' ')
      break
    }
    case 'todo/write':
      text = (event.data?.todos ?? []).map(todo => `${todo.status} ${todo.content}`).join('\n')
      break
    case 'session/title':
      text = event.data?.title ?? ''
      break
    default:
      text = ''
  }
  return { text, type, seq }
}

/**
 * 第二遍：只读一个会话，取头部、标题与前几条命中。
 * @returns {Promise<{ header: object|null, title: string|null, hits: Array<object> }>}
 */
async function inspectSession({ zstd, file, query, signal }) {
  const needle = query.toLowerCase()
  const child = spawn(zstd, ['-dc', '--', file], { stdio: ['ignore', 'pipe', 'ignore'], signal })
  child.stdout.setEncoding('utf8')

  let header = null
  let title = null
  const hits = []
  let buffer = ''
  let lineNumber = 0

  const consume = (line) => {
    lineNumber += 1
    if (line === '') return
    if (header === null) {
      try {
        const first = JSON.parse(line)
        if (first?.type === 'session') header = first
      } catch { /* 头部不可解析时留空，不影响搜索 */ }
    }
    if (line.includes('"session/title"')) {
      const { text } = eventText(line)
      if (text !== '') title = text
    }
    if (hits.length >= HITS_PER_SESSION) return
    if (!line.toLowerCase().includes(needle)) return
    const { text, type, seq } = eventText(line)
    if (text === '') return
    hits.push({ line: lineNumber, text, type, seq })
  }

  await new Promise((resolve, reject) => {
    child.on('error', reject)
    child.on('close', () => {
      if (buffer !== '') consume(buffer)
      resolve()
    })
    child.stdout.on('data', (chunk) => {
      buffer += chunk
      let index = buffer.indexOf('\n')
      while (index !== -1) {
        consume(buffer.slice(0, index))
        buffer = buffer.slice(index + 1)
        index = buffer.indexOf('\n')
      }
    })
  })

  return { header, title, hits }
}

/**
 * 以第一次命中位置为中心截取一段可读摘要。
 * @param {string} text - 事件文本。
 * @param {string} query - 查询串。
 * @returns {string}
 */
function snippet(text, query) {
  const collapsed = text.replace(/\s+/gu, ' ').trim()
  const limit = SNIPPET_BEFORE + SNIPPET_AFTER
  const at = collapsed.toLowerCase().indexOf(query.toLowerCase())
  if (at === -1) return collapsed.length > limit ? `${collapsed.slice(0, limit)}…` : collapsed
  const start = Math.max(0, at - SNIPPET_BEFORE)
  const end = Math.min(collapsed.length, at + query.length + SNIPPET_AFTER)
  return `${start > 0 ? '…' : ''}${collapsed.slice(start, end)}${end < collapsed.length ? '…' : ''}`
}

/** 毫秒时间戳 → `YYYY-MM-DD HH:mm`（本地时区）。 */
function formatTime(ms) {
  if (typeof ms !== 'number') return '未知'
  const date = new Date(ms)
  const pad = value => String(value).padStart(2, '0')
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${pad(date.getHours())}:${pad(date.getMinutes())}`
}

/** 目录是否存在。 */
function isDirectory(path) {
  try { return statSync(path).isDirectory() } catch { return false }
}

/** 读取修改时间，失败时返回 0。 */
function safeMtime(file) {
  try { return statSync(file).mtimeMs } catch { return 0 }
}

/**
 * 把 `scope` 解析成实际扫描目录。
 * @param {string|undefined} scope - `workspace` / `all` / 绝对 cwd。
 * @param {string} sessionsRoot - 会话仓库根。
 * @param {string|undefined} callerCwd - 调用方工作目录。
 * @returns {{ root: string, label: string }}
 */
function resolveRoot(scope, sessionsRoot, callerCwd) {
  if (scope === undefined || scope === 'workspace') {
    if (callerCwd === undefined) throw new Error('当前会话没有工作目录；请传 scope: "all" 或一个绝对 cwd')
    return { root: join(sessionsRoot, encodeWorkspace(callerCwd)), label: `workspace ${callerCwd}` }
  }
  if (scope === 'all') return { root: sessionsRoot, label: '全部工作区' }
  if (typeof scope !== 'string' || !scope.startsWith('/')) {
    throw new Error('scope 只接受 "workspace"、"all"，或一个绝对 cwd 路径')
  }
  return { root: join(sessionsRoot, encodeWorkspace(scope)), label: `workspace ${scope}` }
}

/**
 * 渲染一条结果。
 * @param {number} index - 从 1 开始的名次。
 * @param {object} hit - 计数、文件、头部、标题、命中行。
 * @param {string} query - 查询串。
 * @returns {string}
 */
function renderHit(index, hit, query) {
  const id = typeof hit.header?.id === 'string'
    ? hit.header.id
    : hit.file.split('/').at(-2) ?? 'unknown'
  const lines = [
    `${index}. ${hit.title ?? '(无标题)'}`,
    `   ${id} · ${hit.count} 行命中 · 更新 ${formatTime(hit.mtime)}`,
  ]
  for (const hitLine of hit.hits) {
    const where = [
      hitLine.seq === undefined ? undefined : `seq ${hitLine.seq}`,
      hitLine.type,
    ].filter(Boolean).join(' · ')
    if (where !== '') lines.push(`   ${where}`)
    lines.push(`   ${snippet(hitLine.text, query)}`)
    lines.push(`   ${hit.file}:${hitLine.line}`)
  }
  return lines.join('\n')
}

/**
 * 构建工具定义。定义直接使用编译后的形状（JSON Schema 参数 + output.render）。
 * @param {object} config - `{ root?, rgBin?, zstdBin? }`。
 * @returns {object} ToolDefinition。
 */
function defineSessionGrep(config) {
  const sessionsRoot = config.root ?? DEFAULT_ROOT
  const rgBin = config.rgBin ?? 'rg'
  const zstdBin = config.zstdBin ?? 'zstd'

  return {
    name: 'session_grep',
    description:
      'Search past session history with ripgrep: literal case-insensitive substring match over the '
      + 'decompressed logs right now, with no index and no warmup. Returns the strongest sessions, '
      + 'each with title, session id, match count and a few readable matching lines plus the exact '
      + 'file:line for follow-up reads. Defaults to the caller workspace; pass scope:"all" to search '
      + 'every workspace, or an absolute cwd path to search one other workspace. '
      + 'The calling session itself is excluded.',
    parameters: {
      type: 'object',
      properties: {
        query: {
          type: 'string',
          description: 'Literal substring. Case-insensitive; regex syntax is not interpreted.',
        },
        scope: {
          type: 'string',
          description: '"workspace" (default: the caller cwd), "all" (every workspace), or an absolute cwd path.',
        },
        max_sessions: {
          type: 'integer',
          description: `How many sessions to return. Default 8, maximum ${MAX_SESSIONS_CEILING}.`,
        },
      },
      required: ['query'],
      additionalProperties: false,
    },
    output: {
      schema: { type: 'string' },
      render: (_args, value) => [{ type: 'text', text: value }],
    },
    isConcurrencySafe: () => true,
    timeoutMs: 120_000,
    async execute(args, exec) {
      const query = typeof args?.query === 'string' ? args.query.trim() : ''
      if (query === '') throw new Error('query must be a non-empty string')
      const callerCwd = exec?.agent?.session?.header?.cwd
      const callerId = exec?.agent?.session?.id
      const { root, label } = resolveRoot(args?.scope, sessionsRoot, callerCwd)
      const requested = Number.isInteger(args?.max_sessions) ? args.max_sessions : 8
      const maxSessions = Math.min(Math.max(requested, 1), MAX_SESSIONS_CEILING)

      if (!isDirectory(root)) {
        return `session_grep "${query}" · ${label} · 没有历史会话（该工作区还没有会话目录）`
          + '\n改用 scope: "all" 搜全部工作区，或传一个存在的绝对 cwd。'
      }

      const pre = ensurePreprocessor(zstdBin)
      const counted = await countMatches({ rg: rgBin, pre, root, query, signal: exec.signal })
      if (counted.length === 0) return `session_grep "${query}" · ${label} · 无命中`

      const candidates = counted
        .map(entry => ({ ...entry, mtime: safeMtime(entry.file) }))
        .sort((a, b) => b.count - a.count || b.mtime - a.mtime)
        .filter(entry => entry.file.split('/').at(-2) !== callerId)
        .slice(0, maxSessions)
      if (candidates.length === 0) return `session_grep "${query}" · ${label} · 只有当前会话命中（已排除）`

      const blocks = [
        `session_grep "${query}" · ${label} · ${counted.length} 个会话命中，显示 ${candidates.length}`,
      ]
      for (const [index, entry] of candidates.entries()) {
        const detail = await inspectSession({ zstd: zstdBin, file: entry.file, query, signal: exec.signal })
        blocks.push(renderHit(index + 1, { ...entry, ...detail }, query))
      }
      blocks.push('', '读上下文：`zstd -dc <file> | sed -n \'<line>,+40p\'`')
      return blocks.join('\n')
    },
  }
}

/**
 * 挂载插件：注册一个只读工具。
 * @param {object} ctx - Cordis context。
 * @param {object} config - `{ root?, rgBin?, zstdBin? }`。
 */
export function apply(ctx, config = {}) {
  const tool = defineSessionGrep(config)
  ctx.effect(() => ctx.tools.register(tool), 'session-grep.register')
}
