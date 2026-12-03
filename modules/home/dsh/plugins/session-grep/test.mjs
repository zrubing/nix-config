// 冒烟测试：不启动 DSH，用假 ctx 拿到注册的工具，再按真实形状调用它。
//
// 覆盖三件事：注册形状（output.render 存在）、默认 scope=workspace 的目录解析、
// 以及一次真实 ripgrep 扫描的结果是否可读。需要本机存在会话仓库才有结果。
import { apply } from './index.js'

const registered = []
const ctx = {
  effect(factory) {
    factory()
    return () => {}
  },
  tools: {
    register(definition) {
      registered.push(definition)
      return () => {}
    },
  },
}

apply(ctx, {})
if (registered.length !== 1) throw new Error(`expected one tool, got ${registered.length}`)

const [tool] = registered
for (const key of ['name', 'description', 'parameters', 'output', 'execute']) {
  if (tool[key] === undefined) throw new Error(`tool is missing ${key}`)
}
if (typeof tool.output.render !== 'function') throw new Error('output.render must be a function')
if (tool.parameters.required?.[0] !== 'query') throw new Error('query must be required')

const exec = {
  signal: new AbortController().signal,
  agent: {
    session: {
      id: 'session-00000000-0000-0000-0000-000000000000',
      header: { cwd: '/home/jojo/nix-config' },
    },
  },
}

const started = Date.now()
const text = await tool.execute({ query: 'session_search', max_sessions: 3 }, exec)
const elapsed = Date.now() - started

if (typeof text !== 'string') throw new Error('execute must return a string')
console.log(`--- ${elapsed} ms, ${text.length} chars`)
console.log(text)

// 反例一：不存在的工作区目录必须给出可读提示，而不是 rg 的 IO 错误。
const missing = await tool.execute({ query: 'session_search' }, {
  signal: new AbortController().signal,
  agent: { session: { id: 'x', header: { cwd: '/nonexistent/workspace' } } },
})
if (!missing.includes('没有历史会话')) throw new Error(`unexpected missing-workspace text: ${missing}`)
console.log('--- missing workspace handled')

// 反例二：空 query 必须被拒绝。
let rejected = false
try {
  await tool.execute({ query: '   ' }, exec)
} catch {
  rejected = true
}
if (!rejected) throw new Error('empty query must be rejected')
console.log('--- empty query rejected as expected')
