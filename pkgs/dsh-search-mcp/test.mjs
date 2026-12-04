/**
 * dsh-search-mcp 的端到端测试：假 relay + 真 server 进程，只走公开协议（MCP stdio + HTTP）。
 *
 * 覆盖四件事，任何一件坏了都说明「薄」这条主张不成立：
 *   1. MCP 外壳：initialize / tools/list / tools/call 的形状与版本回落；
 *   2. 上游请求：端点 `/messages`、`x-api-key`、固定模型、`web_search_20250305`；
 *   3. 结果映射：去重、标题/摘要/日期、不透传散文；
 *   4. 失败语义：缺凭据是工具级 isError（点名变量），未知工具是 JSON-RPC -32602。
 */

import { spawn } from 'node:child_process'
import { createServer } from 'node:http'
import { createInterface } from 'node:readline'

const bin = process.argv[2]
if (bin === undefined) {
  console.error('usage: node test.mjs <path-to-dsh-search-mcp>')
  process.exit(2)
}

/** 整体兜底：任何一步挂住都不该让 nix check 悬着。 */
const watchdog = setTimeout(() => {
  console.error('test timed out')
  process.exit(1)
}, 30_000)
watchdog.unref()

const requests = []
const relay = createServer(async (request, response) => {
  let body = ''
  for await (const chunk of request) body += chunk
  requests.push({ url: request.url, headers: request.headers, body: JSON.parse(body) })
  response.writeHead(200, { 'content-type': 'application/json' })
  response.end(
    JSON.stringify({
      content: [
        {
          type: 'web_search_tool_result',
          content: [
            { type: 'web_search_result', url: 'https://example.com/alpha', title: 'Alpha', snippet: 'First **snippet**' },
            // 同一个 URL 再来一条：provider 必须去重。
            { type: 'web_search_result', url: 'https://example.com/alpha', title: 'Alpha again', snippet: 'duplicate url' },
            { type: 'web_search_result', url: 'https://example.com/beta', title: 'Beta', page_age: '2 days ago' },
          ],
        },
        // 服务端模型会同时产出一段散文；工具结果里不该出现它。
        { type: 'text', text: 'prose answer that must not leak into the tool result' },
      ],
    }),
  )
})

await new Promise((resolve) => relay.listen(0, '127.0.0.1', resolve))
const relayUrl = `http://127.0.0.1:${relay.address().port}`

/**
 * 起一个 server 子进程，返回按 id 收响应的 request()。
 * @param env - 子进程环境（显式构造，避免父进程的多余变量混进来）。
 */
function start(env) {
  const child = spawn(bin, [], {
    stdio: ['pipe', 'pipe', 'pipe'],
    env: { PATH: process.env.PATH ?? '', HOME: process.env.HOME ?? '/tmp', ...env },
  })

  const pending = new Map()
  let stderr = ''
  child.stderr.on('data', (chunk) => {
    stderr += chunk
  })

  createInterface({ input: child.stdout }).on('line', (line) => {
    const message = JSON.parse(line)
    const settle = pending.get(message.id)
    if (settle !== undefined) {
      pending.delete(message.id)
      settle(message)
    }
  })

  child.on('exit', (code) => {
    for (const [id, settle] of pending) {
      pending.delete(id)
      settle(new Error(`server exited with ${code} before responding\n${stderr}`))
    }
  })

  let nextId = 1
  const request = (method, params) =>
    new Promise((resolve, reject) => {
      const id = nextId++
      const timer = setTimeout(() => reject(new Error(`timeout waiting for ${method}\n${stderr}`)), 10_000)
      pending.set(id, (message) => {
        clearTimeout(timer)
        if (message instanceof Error) reject(message)
        else resolve(message)
      })
      child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`)
    })

  return {
    request,
    stop: () => {
      child.stdin.end()
      child.kill()
    },
  }
}

const assert = (condition, message) => {
  if (!condition) throw new Error(`assertion failed: ${message}`)
}

/** 一个会话跑完 initialize + tools/list + tools/call，返回三份响应。 */
async function session(env) {
  const client = start(env)
  try {
    const initialize = await client.request('initialize', {
      protocolVersion: '2025-06-18',
      capabilities: {},
      clientInfo: { name: 'dsh-search-test', version: '0.0.0' },
    })
    const list = await client.request('tools/list', {})
    const call = await client.request('tools/call', { name: 'web_search', arguments: { query: 'alpha', limit: 5 } })
    return { client, initialize, list, call }
  } catch (error) {
    client.stop()
    throw error
  }
}

// 端点故意带尾斜杠：server 必须归一，final URL 仍是 `/messages` 而不是 `//messages`。
const configured = await session({ DEEPSEEK_RELAY_BASE_URL: `${relayUrl}/`, RELAY_API_KEY: 'test-key' })
try {
  assert(configured.initialize.result?.serverInfo?.name === 'dsh-search', 'serverInfo.name is dsh-search')
  assert(configured.initialize.result?.protocolVersion === '2025-06-18', 'requested protocol version is echoed')
  assert(configured.initialize.result?.capabilities?.tools !== undefined, 'tools capability is advertised')

  const tools = configured.list.result?.tools ?? []
  assert(tools.length === 1, 'exactly one tool is published')
  assert(tools[0].name === 'web_search', 'the tool is named web_search')
  assert(tools[0].inputSchema?.required?.includes('query'), 'query is required')

  const text = configured.call.result?.content?.[0]?.text ?? ''
  assert(configured.call.result?.isError === undefined, 'a configured call is not an error')
  assert(text.includes('https://example.com/alpha'), 'alpha URL is returned')
  assert(text.includes('https://example.com/beta'), 'beta URL is returned')
  assert(text.includes('Alpha'), 'title is rendered')
  assert(text.includes('First **snippet**'), 'snippet is rendered')
  assert(text.includes('2 days ago'), 'page_age is rendered as publishedAt')
  assert((text.match(/example\.com\/alpha/gu) ?? []).length === 1, 'duplicate URLs are collapsed')
  assert(!text.includes('prose answer'), 'server prose is not passed through')

  const [upstream] = requests
  assert(upstream !== undefined, 'exactly one upstream request was made')
  assert(upstream.url === '/messages', 'endpoint is <baseURL>/messages')
  assert(upstream.headers['x-api-key'] === 'test-key', 'the API key travels in x-api-key')
  assert(upstream.body.model === 'deepseek-flash', 'the model is pinned to deepseek-flash')
  assert(upstream.body.tools?.[0]?.type === 'web_search_20250305', 'the server-side web_search tool is requested')
  assert(Number.isInteger(upstream.body.tools[0].max_uses), 'max_uses is a positive integer')
  assert(
    JSON.stringify(upstream.body.messages).includes('alpha'),
    'the query is forwarded to the server-side search',
  )

  const unknown = await configured.client.request('tools/call', { name: 'nope', arguments: {} })
  assert(unknown.error?.code === -32602, 'an unknown tool is a JSON-RPC invalid-params error')
} finally {
  configured.client.stop()
}

// 缺凭据：不发请求，工具级 isError，文案点名缺哪个变量。
const unconfigured = await session({ DEEPSEEK_RELAY_BASE_URL: relayUrl })
try {
  const text = unconfigured.call.result?.content?.[0]?.text ?? ''
  assert(unconfigured.call.result?.isError === true, 'a missing key is a tool-level error')
  assert(text.includes('RELAY_API_KEY'), 'the error names the missing variable')
  assert(requests.length === 1, 'a missing key never reaches the network')
} finally {
  unconfigured.client.stop()
}

relay.close()
console.log('dsh-search-mcp: all assertions passed')
process.exit(0)
