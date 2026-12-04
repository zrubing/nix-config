/**
 * dsh-search-mcp —— 把 DSH 的「DeepSeek 服务端搜索」包成一个 MCP 工具，供 hermes 这类
 * 别的 harness 直接调用。
 *
 * ## 为什么是独立进程，而不是 DSH 插件
 *
 * DSH 的 `/mcp` 端点只发布会话编排工具（run_prompt / continue_session / …），
 * `web_search` 是模型侧工具，不在那条协议面上；调用方也不该为了搜一次要求 dsh-web 在跑。
 * MCP 是两边都稳定的边界：hermes 本来就会连 MCP。
 *
 * ## 为什么薄：协议细节一行都不重写
 *
 * 一次搜索 = 一次 Anthropic Messages 调用 + `web_search_20250305` 服务端工具，再把
 * `web_search_tool_result` 块解析成 sources。鉴权头、401/503 分类、取消语义、URL 去重
 * 全在 `@deepseek-ai/dsh-web-search-deepseek` 的 `DeepSeekSearchProvider` 里——与 DSH
 * 自己的 web seam 用的是同一个类。本文件只写 MCP 的 JSON-RPC 外壳（stdio、一行一条），
 * 不产生第二份事实源：上游改协议，这里跟着走；上游改名，构建期 import 检查当场失败。
 *
 * ## 凭据
 *
 * 不新增 secret：`DEEPSEEK_RELAY_BASE_URL` + `RELAY_API_KEY` 就是 hermes 模型侧那两只
 * 变量（同一份 sops 模板）。调用方负责把它们放进本进程的环境——hermes 给 stdio MCP 子
 * 进程的是过滤后的环境，所以它的 `mcp_servers.*.env` 里必须显式转发这两个名字。
 *
 * ## 成本
 *
 * 每次搜索是一次 `deepseek-flash` 生成（服务端最多 max_uses 次检索），按 token 计费，
 * 秒级延迟；返回的是来源列表（URL/标题/摘要），不是自然语言总结——总结是调用方模型的活。
 */

import { createInterface } from 'node:readline'
import {
  DEEPSEEK_DEFAULT_API_VERSION,
  DEEPSEEK_DEFAULT_MAX_TOKENS,
  DEEPSEEK_DEFAULT_MAX_USES,
  DeepSeekSearchProvider,
} from '@deepseek-ai/dsh-web-search-deepseek'

/**
 * 固定模型：relay catalog 里的 id，与 DSH 侧 llm-routes 的同名路由同一个端点、同一把 key。
 * 换模型改这一行（不设环境变量开关：一个值就够，多一个开关多一份要验证的组合）。
 */
const MODEL = 'deepseek-flash'

const BASE_URL_ENV = 'DEEPSEEK_RELAY_BASE_URL'
const API_KEY_ENV = 'RELAY_API_KEY'

/** MCP 协议版本：按客户端请求回落到这三个之一，否则给最新。 */
const PROTOCOL_VERSIONS = new Set(['2024-11-05', '2025-03-26', '2025-06-18'])
const LATEST_PROTOCOL_VERSION = '2025-06-18'
const SERVER_INFO = { name: 'dsh-search', version: '0.1.0' }

const TOOL_NAME = 'web_search'
const DEFAULT_LIMIT = 8
const MAX_LIMIT = 20

/** 调用方/部署侧的问题（与上游失败分开报：一个该改参数或环境，一个该看 relay）。 */
class ToolError extends Error {}

/** 一次操作一份 options：endpoint 与 key 永远来自同一份环境快照。 */
function options() {
  return {
    apiKey: process.env[API_KEY_ENV] ?? '',
    apiKeyEnv: API_KEY_ENV,
    // provider 自己拼 `/messages`；端点里带尾斜杠会变成 `//messages`，在这里归一。
    baseURL: (process.env[BASE_URL_ENV] ?? '').replace(/\/+$/u, ''),
    model: MODEL,
    apiVersion: DEEPSEEK_DEFAULT_API_VERSION,
    maxTokens: DEEPSEEK_DEFAULT_MAX_TOKENS,
    maxUses: DEEPSEEK_DEFAULT_MAX_USES,
  }
}

const provider = new DeepSeekSearchProvider(options)

const TOOL = {
  name: TOOL_NAME,
  description:
    'Search the web with the DeepSeek server-side web_search tool. Returns result URLs with titles and snippets, not a written answer. The query is passed through as-is, so operators such as site:, filetype: and -term are forwarded to the search engine.',
  inputSchema: {
    type: 'object',
    properties: {
      query: { type: 'string', description: 'What to search for.' },
      limit: {
        type: 'integer',
        minimum: 1,
        maximum: MAX_LIMIT,
        default: DEFAULT_LIMIT,
        description: 'Maximum number of results to return.',
      },
    },
    required: ['query'],
    additionalProperties: false,
  },
}

/**
 * 跑一次搜索并渲染成给模型看的文本。
 * @param args - MCP tools/call 的 arguments。
 * @returns 编号的来源列表，或 "No results."。
 */
async function search(args) {
  const query = typeof args?.query === 'string' ? args.query.trim() : ''
  if (query.length === 0) throw new ToolError('"query" is required and must be a non-empty string')

  const limit = args?.limit === undefined ? DEFAULT_LIMIT : args.limit
  if (!Number.isInteger(limit) || limit < 1 || limit > MAX_LIMIT) {
    throw new ToolError(`"limit" must be an integer between 1 and ${MAX_LIMIT}`)
  }

  // 缺配置时在这里失败：不发网络请求，错误文案直接点名缺哪个变量。
  if (!provider.available()) {
    throw new ToolError(
      `web search is not configured: set ${BASE_URL_ENV} (endpoint without "/messages") and ${API_KEY_ENV} in this process's environment`,
    )
  }

  const { sources } = await provider.search({ query, maxResults: limit })
  if (sources.length === 0) return 'No results.'

  return sources
    .map((source, index) => {
      const title = source.title ?? source.url
      const published = source.publishedAt === undefined ? '' : ` (${source.publishedAt})`
      const snippet = source.snippet === undefined ? '' : `\n   ${source.snippet.replace(/\s+/gu, ' ')}`
      return `${index + 1}. ${title}${published}\n   ${source.url}${snippet}`
    })
    .join('\n\n')
}

/** 错误 → 一行可读文本；带上游的稳定 code 时保留它。 */
function errorText(error) {
  const message = error instanceof Error ? error.message : String(error)
  const code = error?.code === undefined ? '' : `[${String(error.code)}] `
  return `${code}${message}`
}

function write(message) {
  process.stdout.write(`${JSON.stringify(message)}\n`)
}

// 调用方随时可以关掉管道（进程被回收 / 连接重建）。EPIPE 不是错误，是这次会话结束了；
// 其它写失败再报——但别把栈打给调用方，stderr 是它的日志。
process.stdout.on('error', (error) => {
  if (error?.code === 'EPIPE') process.exit(0)
  console.error(`[dsh-search] stdout failed: ${String(error)}`)
  process.exit(1)
})

/** 通知（无 id）从不回包：JSON-RPC 里回应一个通知本身是协议违规。 */
function isNotification(id) {
  return id === undefined || id === null
}

function result(id, value) {
  if (isNotification(id)) return
  write({ jsonrpc: '2.0', id, result: value })
}

function failure(id, code, message) {
  if (isNotification(id)) return
  write({ jsonrpc: '2.0', id, error: { code, message } })
}

/** 一条 JSON-RPC 消息 → 一条（或零条）响应。 */
async function dispatch(message) {
  if (message === null || typeof message !== 'object' || Array.isArray(message)) {
    failure(null, -32600, 'invalid request: expected a single JSON-RPC object (batches are not supported)')
    return
  }

  const { id, method, params } = message

  switch (method) {
    case 'initialize': {
      const requested = params?.protocolVersion
      const protocolVersion = PROTOCOL_VERSIONS.has(requested) ? requested : LATEST_PROTOCOL_VERSION
      result(id, {
        protocolVersion,
        capabilities: { tools: { listChanged: false } },
        serverInfo: SERVER_INFO,
      })
      return
    }

    // 客户端说「我准备好了」/「取消上一个请求」：协议上不需要响应。
    // 搜索是短请求，取消不做半途中断——进程退出（stdin 关闭）就是取消。
    case 'notifications/initialized':
    case 'notifications/cancelled':
      return

    case 'ping':
      result(id, {})
      return

    case 'tools/list':
      result(id, { tools: [TOOL] })
      return

    case 'tools/call': {
      if (params?.name !== TOOL_NAME) {
        failure(id, -32602, `unknown tool ${JSON.stringify(params?.name)}; available: ${TOOL_NAME}`)
        return
      }
      try {
        const text = await search(params.arguments ?? {})
        result(id, { content: [{ type: 'text', text }] })
      } catch (error) {
        // 工具级失败走 isError，不是 JSON-RPC error：模型应当看见这句话并自行决定下一步。
        result(id, { content: [{ type: 'text', text: errorText(error) }], isError: true })
      }
      return
    }

    default:
      failure(id, -32601, `method not found: ${String(method)}`)
  }
}

/**
 * 顺序处理：搜索是慢操作，但 MCP 的 stdio 会话不需要并发；串行让输出顺序与请求一致，
 * 也让「stdin 关闭后仍在飞的请求」自然跑完再退出。
 */
let queue = Promise.resolve()

const lines = createInterface({ input: process.stdin, crlfDelay: Infinity })

lines.on('line', (line) => {
  const trimmed = line.trim()
  if (trimmed.length === 0) return
  queue = queue.then(async () => {
    let message
    try {
      message = JSON.parse(trimmed)
    } catch {
      failure(null, -32700, 'parse error')
      return
    }
    try {
      await dispatch(message)
    } catch (error) {
      failure(message?.id ?? null, -32603, errorText(error))
    }
  })
})

// 启动日志只报「有没有」，不报端点和 key 的内容（stderr 会进调用方的日志）。
console.error(
  `[dsh-search] model=${MODEL} endpoint=${process.env[BASE_URL_ENV] ? 'set' : 'missing'} key=${process.env[API_KEY_ENV] ? 'set' : 'missing'}`,
)
