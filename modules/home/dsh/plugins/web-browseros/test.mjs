/**
 * Regression tests for @local/dsh-web-browseros.
 *
 * Runs with plain node (no dsh process, no real browser, no external network):
 * a tiny in-process fake MCP server speaks Streamable HTTP + SSE like neo's
 * endpoint, and a local HTTP server exercises the anonymous HTTP fetch
 * fallback. Review tests run the generated scripts against isolated pages.
 */
import assert from 'node:assert/strict'
import http from 'node:http'
import { chmod, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { apply as mountTools, Config as ToolConfig } from '@deepseek-ai/dsh-tool-web'
import {
  AUTH_REQUIRED_CODE,
  apply,
  Config,
  PROVIDER_ID,
  buildFetchScript,
  buildSearchScript,
  detectAuthWall,
  searchUrl,
} from './lib/index.js'

function jsonRpcResult(result) {
  return {
    content: [{ type: 'text', text: 'ok' }],
    structuredContent: { logs: [], ok: true, value: result },
  }
}

function jsonRpcError(error) {
  return {
    isError: true,
    content: [{ type: 'text', text: `error: ${error}` }],
    structuredContent: { logs: [], ok: false, error },
  }
}

function sseResponse(response, extraHeaders = {}) {
  return {
    statusCode: 200,
    headers: { 'content-type': 'text/event-stream', ...extraHeaders },
    body: `data: \nid: 0\nretry: 3000\n\ndata: ${JSON.stringify(response)}\n\n`,
  }
}

async function startFakeMcp(handler = {}) {
  const state = { initializes: 0, notifications: 0, sessions: new Set(), toolCalls: [] }
  const server = http.createServer(async (req, res) => {
    if (req.method !== 'POST') {
      res.writeHead(405)
      res.end()
      return
    }
    const chunks = []
    for await (const chunk of req) chunks.push(chunk)
    const body = JSON.parse(Buffer.concat(chunks).toString('utf8'))
    if (body.method === 'initialize') {
      state.initializes++
      const outcome = await handler.initialize?.({ state, attempt: state.initializes })
      if (outcome?.httpStatus) {
        res.writeHead(outcome.httpStatus, { 'content-type': 'text/plain' })
        res.end(outcome.body ?? 'unavailable')
        return
      }
      const sid = `sid-${state.initializes}-${Math.random().toString(36).slice(2, 8)}`
      state.sessions.add(sid)
      const response = sseResponse({
        jsonrpc: '2.0',
        id: body.id,
        result: {
          protocolVersion: '2025-06-18',
          capabilities: { tools: {} },
          serverInfo: { name: 'fake-neo', version: '0' },
        },
      }, { 'mcp-session-id': sid })
      res.writeHead(response.statusCode, response.headers)
      res.end(response.body)
      return
    }
    const sid = req.headers['mcp-session-id']
    if (body.method === 'notifications/initialized') {
      state.notifications++
      res.writeHead(202)
      res.end()
      return
    }
    if (!state.sessions.has(sid)) {
      const outcome = await handler.invalidSession?.({ state, body, sid })
      if (outcome?.httpStatus) {
        res.writeHead(outcome.httpStatus, { 'content-type': 'text/plain' })
        res.end(outcome.body ?? '')
        return
      }
      res.writeHead(404, { 'content-type': 'text/plain' })
      res.end('Session not found')
      return
    }
    if (body.method === 'tools/call') {
      const { name, arguments: args } = body.params
      state.toolCalls.push({ name, args })
      const outcome = await handler.toolsCall?.({ name, args, state, sid, index: state.toolCalls.length - 1 })
      if (outcome?.deleteSession === true) state.sessions.delete(sid)
      if (outcome?.httpStatus) {
        res.writeHead(outcome.httpStatus, { 'content-type': 'text/plain' })
        res.end(outcome.body ?? '')
        return
      }
      if (outcome?.delayMs) await new Promise(resolve => setTimeout(resolve, outcome.delayMs))
      if (res.destroyed || res.writableEnded) return
      const response = sseResponse({ jsonrpc: '2.0', id: body.id, result: outcome?.result ?? outcome })
      res.writeHead(response.statusCode, response.headers)
      res.end(response.body)
      return
    }
    res.writeHead(400)
    res.end('unsupported')
  })
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
  const port = server.address().port
  return {
    url: `http://127.0.0.1:${port}/mcp`,
    state,
    async close() {
      server.closeAllConnections?.()
      await new Promise(resolve => server.close(resolve))
    },
  }
}

function fakeContext() {
  const registered = { search: [], fetch: [] }
  const ctx = {
    on() {}, effect(fn) { fn() },
    systemPrompt: { section() {}, getSectionOrder() { return 0 } },
    web: {
      registerSearchProvider(provider) {
        registered.search.push(provider)
        return () => {}
      },
      registerFetchProvider(provider) {
        registered.fetch.push(provider)
        return () => {}
      },
    },
  }
  return { ctx, registered }
}

async function testReview() {
  const pages = new Map()
  const opened = [], reviews = [], cards = [], injected = [], handoffs = []
  const AsyncFunction = Object.getPrototypeOf(async () => {}).constructor
  let response = 'skip', answer = 0, pageNumber = 0, reads = 0
  let verifiedUrl = url => url
  const mcp = await startFakeMcp({
    async toolsCall({ args, sid }) {
      const browser = {
        pages: { list: async () => [...pages.values()].map(p => ({ pageId: p.id, url: p.url, ownership: p.sid === sid ? 'mine' : 'other-agent' })) },
        page(id) { return pages.get(id) },
        async open() {
          const id = ++pageNumber
          const p = {
            id, sid, verified: false,
            async goto(url) {
              opened.push(url)
              this.url = url
              this.search = url.includes('google.com') || url.includes('duckduckgo.com')
              this.wall = url.includes('locked.test') || url.includes('q=blocked') || (url.includes('google.com') && url.includes('q=alternate'))
              return { status: url.endsWith('/denied') ? 401 : this.wall ? 403 : 200 }
            },
            async info() {
              return { url: this.url, title: this.wall && !this.verified ? 'Just a moment...' : 'Page' }
            },
            async waitForSelector() {},
            async evaluateInPage(fn) {
              if (String(fn).includes('responseStatus')) return { value: this.url.endsWith('/denied') ? 401 : this.verified ? 200 : 403 }
              if (!this.search) return { value: {} }
              return { value: this.wall && !this.verified ? [] : [{ url: 'https://open.test/article', title: 'Guide', snippet: 'public information' }] }
            },
            async read() {
              if (this.verified) reads++
              return this.wall ? this.verified ? 'confirmed content' : 'Verify you are human. PRIVATE WALL' : 'public article'
            },
            async close() { pages.delete(id) },
          }
          pages.set(id, p)
          return p
        },
      }
      return jsonRpcResult(await new AsyncFunction('browser', args.code)(browser))
    },
  })
  const { ctx, registered } = fakeContext()
  const hooks = {}, registries = []
  const agent = { session: { id: 'test', header: {}, requestHeader: () => ({ config: { model: 'current', provider: 'route' } }),
    requestContext: () => ({ provider: 'route' }) }, model: { current: () => ({ provider: 'route' }) }, inject: m => injected.push(m) }
  ctx.tools = { include(registry) { registries.push(registry) } }
  ctx.agents = { list: () => [] }
  ctx.logger = { warn() {} }
  ctx.on = (name, fn) => { (hooks[name] ??= []).push(fn) }
  ctx.llm = { async *stream(options) {
    const batch = JSON.parse(options.messages[0].content[0].text)
    reviews.push({ ...batch, options })
    if (response === 'timeout') await new Promise(resolve => options.signal.addEventListener('abort', resolve, { once: true }))
    const decisions = batch.blocked.map(({ id }) => ({ id, decision: response, reason: 'test',
      evidence: response === 'skip' ? [batch.evidence[0]?.id ?? 'missing'] : [] }))
    yield { type: 'text-delta', index: 0, text: response === 'invalid' ? '{}' : JSON.stringify({ decisions }) }
    yield { type: 'finish', reason: { kind: 'stop' } }
  } }
  ctx.userQuestions = { async ask({ questions, signal }) {
    cards.push(questions)
    handoffs.push({ signal, card: signal[Symbol.for('dsh.browseros.handoff')] })
    if (answer === -2) return new Promise((_, reject) => signal.addEventListener('abort', () => reject(signal.reason)))
    if (answer === 0) for (const p of pages.values()) {
      p.verified = true
      p.url = verifiedUrl(p.url)
    }
    return { answers: [{ id: questions[0].id, selected: answer === -1 ? [] : [questions[0].options[answer].label] }] }
  } }
  apply(ctx, Config({ endpoint: mcp.url, concurrency: 1, fetchFallbackHttp: false, takeoverCommand: '', reviewTimeoutMs: 1000, handoffTimeoutMs: 1000 }))
  for (const name of ['search', 'fetch']) {
    ctx.web[name] = (...args) => registered[name][0][name](...args)
    ctx.web[`${name}Ready`] = async () => true
  }
  mountTools(ctx, ToolConfig({}))
  await Promise.all(hooks['agent/created'].map(fn => fn({ agent })))
  const signal = new AbortController().signal
  let serial = 0
  async function call(name, args) {
    const def = registries.map(r => r.get(name, agent)).find(Boolean)
    assert.ok(def, name)
    const exec = { name, agent, callId: `call${++serial}`, signal, arguments: args }
    const result = await hooks['tools/execute'][0](exec, async () => {
      try { return { isError: false, value: await def.execute(args, exec) } }
      catch (error) { return { isError: true, error } }
    })
    hooks['tools/result'][0](exec, result)
    return result
  }
  async function step(input) {
    const messages = input ? [{ source: { kind: 'user' }, content: [{ type: 'text', text: input }] }] : []
    const decision = await hooks['agent/pre-step'][0]({ agent, messages, signal }, async () => ({ kind: 'enter', messages, startsRequestSeries: true }))
    assert.equal(decision.startsRequestSeries, true)
    return decision.messages.at(-1)?.content[0].text
  }
  const fetch = url => call('web_fetch', { url })
  const search = (...queries) => call('web_search', { queries })
  const reset = () => hooks['agent/status'][0]({ agent, status: 'idle' })
  try {
    await step('Find the public guide. Optional: https://locked.test/secondary')
    assert.ok((await fetch('https://open.test/')).value.body.content)
    assert.equal(await step(), undefined)
    assert.equal(reviews.length, 0)
    assert.equal(pages.size, 0)
    const [a, b] = await Promise.all([search('blocked', 'alternate'), fetch('https://locked.test/secondary?secret=hidden')])
    assert.equal(a.value.sources.length, 1)
    assert.match(a.value.content, /pending review/)
    assert.equal(b.error.code, AUTH_REQUIRED_CODE)
    assert.doesNotMatch(b.error.message, /hidden|takeover|已登录/)
    assert.match(await step(), /skipped/)
    assert.equal(reviews.length, 1)
    assert.equal(reviews[0].blocked.length, 4)
    assert.equal(reviews[0].options.model, 'current')
    assert.equal(reviews[0].options.sessionId, agent.session.id)
    assert.equal(reviews[0].evidence.length, 2)
    assert.doesNotMatch(JSON.stringify(reviews[0]), /hidden|PRIVATE WALL/)
    assert.equal(cards.length, 0)
    assert.equal(pages.size, 0)
    console.log('web_search + web_fetch: fallback and multi-query evidence, one review, zero questions')

    await step('You must read https://locked.test/important. Optional: https://locked.test/secondary')
    await fetch('https://locked.test/important')
    assert.equal(pages.size, 1)
    assert.match(await step('Please be brief'), /confirmed content/)
    assert.equal(cards.length, 1)
    assert.match(cards[0][0].question, /locked\.test/)
    assert.equal(reads, 1)
    assert.equal(pages.size, 0)
    console.log('web_fetch: required source overrides skip, one question, resumed original page')
    await step('必须使用 Google 搜索')
    await search('alternate again')
    assert.match(await step(), /resumed/)
    assert.equal(cards.length, 2)
    reset()
    await step('必须使用 DuckDuckGo 搜索')
    await fetch('https://open.test/')
    await search('blocked')
    assert.match(await step(), /duckduckgo\.com\) resumed/)
    assert.equal(reviews.at(-1).blocked.length, 2)
    assert.match(cards.at(-1)[0].question, /duckduckgo\.com/)
    assert.doesNotMatch(cards.at(-1)[0].question, /google\.com/)
    assert.equal(pages.size, 0)

    reset()
    await step('Find missing facts')
    response = 'defer'
    await search('blocked')
    assert.match(await step(), /deferred/)
    const count = opened.length
    await search('blocked')
    assert.equal(opened.length, count)
    await hooks['agent/turn-stopping'][0]({ agent, signal })
    assert.match(injected[0].content[0].text, /public information/)
    assert.equal(reviews.at(-1).blocked[0].canDefer, false)
    assert.equal(pages.size, 0)
    response = 'handoff'
    verifiedUrl = () => 'https://other.test/'
    await fetch('https://locked.test/redirect')
    const failed = await step()
    assert.match(failed, /页面地址或搜索条件已改变/)
    assert.doesNotMatch(failed, /confirmed content/)
    assert.equal(handoffs.at(-1).card.read, 0)
    assert.match(handoffs.at(-1).card.failures[0], /页面地址或搜索条件已改变/)
    assert.equal(pages.size, 1)
    pages.clear()
    verifiedUrl = url => url
    await fetch('https://locked.test/denied')
    assert.match(await step(), /HTTP 401/)
    assert.equal(pages.size, 1)
    pages.clear()

    reset()
    await step('Find reports')
    const beforeCards = cards.length
    const queries = ['alternate 1', 'alternate 2', 'alternate 3', 'alternate 中 文', 'alternate 5']
    await search(...queries)
    assert.equal(pages.size, 5)
    verifiedUrl = url => url + (url.endsWith('5') ? '&sei=test' : '&sei=test&google_abuse=fixture')
    const resumed = await step()
    assert.equal(cards.length, beforeCards + 1)
    assert.equal(resumed.match(/resumed\./g)?.length, 5)
    assert.doesNotMatch(resumed, /google_abuse|sei=test/)
    const { card } = handoffs.at(-1)
    assert.equal(card.status, 'checked')
    assert.equal(card.count, 5)
    assert.equal(card.read, 5)
    assert.doesNotMatch(JSON.stringify(card), /alternate|google_abuse|sei=test|takeover/)
    assert.equal(pages.size, 0)

    verifiedUrl = url => url.replace('?', '?sei=test&').replace(/%20/g, '+').replace(/'/g, '%27')
    await search("alternate reader's guide C++")
    assert.match(await step(), /resumed\./)
    assert.equal(pages.size, 0)
    verifiedUrl = () => 'https://www.google.com/sorry/index?continue=fixture'
    await search('alternate still blocked')
    assert.match(await step(), /仍停留在验证地址/)
    assert.equal(pages.size, 1)
    pages.clear()
    verifiedUrl = url => url + '&sei=test'
    await fetch('https://locked.test/strict')
    assert.match(await step(), /页面地址或搜索条件已改变/)
    assert.equal(pages.size, 1)
    pages.clear()
    for (const changed of [url => url.replace('www.google.com', 'other.test'), url => url.replace('q=alternate', 'q=another'),
      url => url + '&q=second', url => url + '&sei=test#other', url => url + '&tbm=isch',
      url => url.replace('hl=en', 'hl=de'), url => url + '%invalid']) {
      reset()
      await step('Find reports')
      verifiedUrl = changed
      await search('alternate article')
      assert.match(await step(), /页面地址或搜索条件已改变/)
      assert.equal(pages.size, 1)
      pages.clear()
    }
    verifiedUrl = url => url
    console.log('web_search: five Google results resumed, unrelated changes and modified fetch URLs rejected')

    for (const mode of ['skip', 'invalid', 'timeout']) {
      reset()
      await step('Find sole source')
      response = mode
      answer = -1
      const before = reads
      await fetch('https://locked.test/only')
      assert.match(await step(), /skipped by user/)
      assert.equal(handoffs.at(-1).card.status, 'skipped')
      assert.equal(reads, before)
      assert.equal(pages.size, 0)
    }
    reset()
    response = 'handoff'
    answer = -2
    await step('Find report')
    await fetch('https://locked.test/timeout')
    assert.match(await step(), /未收到确认/)
    assert.equal(handoffs.at(-1).card.status, 'expired')
    assert.equal(pages.size, 0)
    assert.ok(handoffs.every(({ signal, card }) => signal.aborted && card.id))
    assert.equal(new Set(handoffs.map(h => h.card.id)).size, handoffs.length)
    console.log('web review: bounded defer, terminal review, wrong tab, missing evidence, invalid response, timeout and skip passed')
  } finally {
    reset()
    await mcp.close()
  }
}

async function applyWithEndpoint(endpoint, overrides = {}) {
  const { ctx, registered } = fakeContext()
  apply(ctx, Config({ endpoint, concurrency: 1, ...overrides }))
  assert.equal(registered.search.length, 1, 'apply() must register one search provider')
  assert.equal(registered.fetch.length, 1, 'apply() must register one fetch provider')
  return { search: registered.search[0], fetch: registered.fetch[0] }
}

function expectRejected(promise, code) {
  return assert.rejects(promise, error => {
    assert.equal(error.code, code)
    return true
  })
}

async function main() {
  // 1. Registration surface and URL/script generation.
  {
    const { search, fetch } = await applyWithEndpoint('http://127.0.0.1:9010/mcp')
    assert.equal(search.id, PROVIDER_ID)
    assert.equal(fetch.id, PROVIDER_ID)
    assert.equal(search.title, 'BrowserOS neo')
    assert.equal(fetch.available(), true)
    assert.ok(search.description.zh.includes('BrowserOS neo'))
    assert.equal(searchUrl('google', 'a b', 5), 'https://www.google.com/search?hl=en&num=10&q=a%20b')
    assert.equal(searchUrl('duckduckgo', 'a b', 5), 'https://html.duckduckgo.com/html/?q=a%20b')
    const script = buildSearchScript({ engine: 'google', url: searchUrl('google', 'q', 10), limit: 15, snippetChars: 300 })
    assert.ok(script.includes("p.goto(URL_TO_OPEN)"), 'search script navigates the requested URL')
    assert.ok(script.includes('p.close()'), 'search script closes its tab')
    assert.ok(script.includes("waitForSelector"))
    const fetchScript = buildFetchScript({ url: 'https://example.test/', maxChars: 40000 })
    assert.ok(fetchScript.includes('p.read()'), 'fetch script reads the page')
    assert.ok(fetchScript.includes('evaluateInPage'), 'fetch script probes for login/captcha forms')
    assert.ok(fetchScript.includes('hasPasswordField'))
    assert.ok(fetchScript.includes('hasCaptcha'))
    assert.ok(fetchScript.includes('hasOtpField'))
    assert.ok(fetchScript.includes('[UNTRUSTED_PAGE_CONTENT'))
    assert.ok(fetchScript.includes('p.close()'), 'fetch script closes its tab')

    const { ctx, registered } = fakeContext()
    apply(ctx, Config({ endpoint: 'not a url' }))
    assert.equal(registered.search[0].available(), false)
    await expectRejected(registered.search[0].search({ query: 'x' }), 'WEB_BROWSEROS_UNAVAILABLE')
  }

  // 1b. Auth-wall detector: login/verification walls only, no nav-link false positives.
  {
    assert.equal(detectAuthWall({
      requestedUrl: 'https://example.test/article',
      finalUrl: 'https://example.test/article',
      status: 200,
      title: 'Example article',
      content: `A long public article. ${'Body text. '.repeat(500)} Sign in`,
      probe: { hasPasswordField: false, hasCaptcha: false },
    }), null, 'a normal long page with a Sign in link is not a wall')
    assert.deepEqual(detectAuthWall({
      requestedUrl: 'https://site.test/dashboard',
      finalUrl: 'https://site.test/login?next=/dashboard',
      status: 200,
      title: 'Sign in - Site',
      content: 'Sign in to continue',
      probe: { hasPasswordField: true },
    })?.kind, 'login', 'login redirect with password form is a login wall')
    assert.deepEqual(detectAuthWall({
      requestedUrl: 'https://api.test/private',
      finalUrl: 'https://api.test/private',
      status: 401,
      title: 'Unauthorized',
      content: '{"error":"unauthorized"}',
    })?.kind, 'login', 'HTTP 401 is a login wall')
    assert.deepEqual(detectAuthWall({
      requestedUrl: 'https://site.test/page',
      finalUrl: 'https://site.test/page',
      status: 200,
      title: 'Just a moment...',
      content: 'Checking your browser',
      probe: { hasCaptcha: true },
    })?.kind, 'verification', 'Cloudflare challenge is a verification wall')
    assert.deepEqual(detectAuthWall({
      requestedUrl: 'https://site.test/page',
      finalUrl: 'https://site.test/page',
      status: 200,
      title: 'Confirm your identity',
      content: 'Enter the verification code we sent you.',
      probe: { hasOtpField: true },
    })?.kind, 'verification', '2FA page is a verification wall')
    assert.equal(detectAuthWall({
      requestedUrl: 'https://blog.test/note',
      finalUrl: 'https://blog.test/note',
      status: 200,
      title: 'A short note',
      content: 'A short public article. Sign in to comment.',
      probe: { hasPasswordField: false, hasCaptcha: false, hasOtpField: false },
    }), null, 'a short article with a Sign in to comment snippet is not a wall')
    assert.equal(detectAuthWall({
      requestedUrl: 'https://docs.test/2fa',
      finalUrl: 'https://docs.test/2fa',
      status: 200,
      title: 'How to enable 2FA',
      content: 'Go to settings and enter the verification code from your app.',
      probe: { hasPasswordField: false, hasCaptcha: false, hasOtpField: false },
    }), null, 'a short 2FA how-to page is not a verification wall')
  }

  // 2. Search: Google success, normalization, snippet cap and result cap.
  {
    const mcp = await startFakeMcp({
      toolsCall: ({ name, args, index }) => {
        assert.equal(name, 'run')
        assert.ok(args.code.includes('https://www.google.com/search'))
        if (index === 0) assert.ok(args.code.includes('q=browseros%20neo'))
        assert.ok(args.maxChars >= 30000)
        assert.ok(args.timeout <= 59000)
        return {
          result: jsonRpcResult({
            ok: true,
            engine: 'google',
            status: 200,
            url: 'https://www.google.com/search?q=browseros+neo',
            title: 'browseros neo - Google Search',
            results: [
              { url: 'https://a.test/1', title: 'A', snippet: 'first snippet' },
              { url: 'https://a.test/1', title: 'duplicate', snippet: 'dup' },
              { url: 'javascript:alert(1)', title: 'bad', snippet: '' },
              { url: 'https://b.test/2', title: 'B', snippet: 'x'.repeat(500) },
              { url: 'https://c.test/3', title: 'C', snippet: 'third' },
            ],
          }),
        }
      },
    })
    try {
      const { search } = await applyWithEndpoint(mcp.url, { snippetChars: 100 })
      const result = await search.search({ query: 'browseros neo', maxResults: 2 })
      assert.equal(result.truncated, false)
      assert.equal(result.sources.length, 2)
      assert.deepEqual(result.sources[0], {
        url: 'https://a.test/1', title: 'A', snippet: 'first snippet',
      })
      assert.equal(result.sources[1].url, 'https://b.test/2')
      assert.equal(result.sources[1].snippet.length, 100, 'provider caps the snippet length')
      // Second request reuses the same MCP session on the same worker.
      await search.search({ query: 'second', maxResults: 1 })
      assert.equal(mcp.state.initializes, 1)
      assert.equal(mcp.state.notifications, 1)
    } finally {
      await mcp.close()
    }
  }

  // 3. Search falls back from empty Google to DuckDuckGo HTML.
  {
    const mcp = await startFakeMcp({
      toolsCall: ({ args }) => {
        const google = args.code.includes('https://www.google.com/search')
        return {
          result: jsonRpcResult(google
            ? { ok: true, engine: 'google', results: [] }
            : {
                ok: true,
                engine: 'duckduckgo',
                results: [{ url: 'https://duck.test/r', title: 'DDG result', snippet: 'snippet' }],
              }),
        }
      },
    })
    try {
      const { search } = await applyWithEndpoint(mcp.url)
      const result = await search.search({ query: 'fallback query', maxResults: 5 })
      assert.equal(mcp.state.toolCalls.length, 2)
      assert.ok(mcp.state.toolCalls[1].args.code.includes('https://html.duckduckgo.com/html/'))
      assert.deepEqual(result.sources, [{ url: 'https://duck.test/r', title: 'DDG result', snippet: 'snippet' }])
    } finally {
      await mcp.close()
    }
  }

  // 4. Search: run errors and no-results across all engines are WebError failures.
  {
    const mcp = await startFakeMcp({
      toolsCall: () => ({ result: jsonRpcResult({ ok: false, error: 'navigation failed', results: [] }) }),
    })
    try {
      const { search } = await applyWithEndpoint(mcp.url)
      await expectRejected(search.search({ query: 'fail' }), 'WEB_BROWSEROS_SEARCH_FAILED')
      assert.equal(mcp.state.toolCalls.length, 2)
    } finally {
      await mcp.close()
    }
  }
  {
    const mcp = await startFakeMcp({
      toolsCall: () => ({ result: jsonRpcResult({ ok: true, results: [] }) }),
    })
    try {
      const { search } = await applyWithEndpoint(mcp.url)
      await expectRejected(search.search({ query: 'empty' }), 'WEB_BROWSEROS_SEARCH_EMPTY')
    } finally {
      await mcp.close()
    }
  }

  // 5. Aborted signal never reaches the server.
  {
    const mcp = await startFakeMcp()
    try {
      const { search, fetch } = await applyWithEndpoint(mcp.url)
      const controller = new AbortController()
      controller.abort()
      await expectRejected(search.search({ query: 'aborted' }, controller.signal), 'WEB_ABORTED')
      await expectRejected(fetch.fetch({ url: 'https://example.test/' }, controller.signal), 'WEB_ABORTED')
      assert.equal(mcp.state.toolCalls.length, 0)
    } finally {
      await mcp.close()
    }
  }

  // 6. Session expiry: a 404 forces re-initialize and one retry.
  {
    let expired = false
    const mcp = await startFakeMcp({
      toolsCall: () => {
        if (!expired) {
          expired = true
          return { httpStatus: 404, deleteSession: true, body: 'Session not found' }
        }
        return {
          result: jsonRpcResult({
            ok: true,
            results: [{ url: 'https://retry.test', title: 'After retry', snippet: 'ok' }],
          }),
        }
      },
    })
    try {
      const { search } = await applyWithEndpoint(mcp.url)
      const result = await search.search({ query: 'retry' })
      assert.equal(result.sources[0].url, 'https://retry.test/')
      assert.equal(mcp.state.initializes, 2)
    } finally {
      await mcp.close()
    }
  }

  // 7. Startup 503 during initialize is retried, then succeeds.
  {
    const mcp = await startFakeMcp({
      initialize: ({ attempt }) => (attempt === 1 ? { httpStatus: 503, body: 'starting' } : undefined),
      toolsCall: () => ({
        result: jsonRpcResult({
          ok: true,
          results: [{ url: 'https://started.test', title: 'Started', snippet: 'ok' }],
        }),
      }),
    })
    try {
      const { search } = await applyWithEndpoint(mcp.url)
      const result = await search.search({ query: 'startup' })
      assert.equal(result.sources[0].url, 'https://started.test/')
      assert.equal(mcp.state.initializes, 2)
    } finally {
      await mcp.close()
    }
  }

  // 8. Spilled run output is recovered through read_output chunks.
  {
    const envelope = JSON.stringify({
      isError: false,
      structuredContent: {
        logs: [],
        ok: true,
        value: {
          ok: true,
          engine: 'google',
          results: [{ url: 'https://spilled.test', title: 'Spilled', snippet: 'from output file' }],
        },
      },
    })
    const mcp = await startFakeMcp({
      toolsCall: ({ name, args }) => {
        if (name === 'run') {
          return {
            result: {
              content: [{ type: 'text', text: 'preview' }],
              structuredContent: {
                ok: true,
                contentLength: envelope.length,
                writtenToFile: true,
                output: {
                  id: 'out-1',
                  expiresAt: 0,
                  parts: [{ name: 'result.json', mimeType: 'application/json', bytes: envelope.length }],
                },
              },
            },
          }
        }
        assert.equal(name, 'read_output')
        assert.equal(args.outputId, 'out-1')
        assert.equal(args.part, 'result.json')
        assert.equal(args.offset, 0)
        return {
          result: {
            content: [{ type: 'text', text: 'Output chunk' }],
            structuredContent: {
              outputId: 'out-1',
              part: 'result.json',
              offset: 0,
              nextOffset: envelope.length,
              bytes: envelope.length,
              eof: true,
              mimeType: 'application/json',
              text: envelope,
            },
          },
        }
      },
    })
    try {
      const { search } = await applyWithEndpoint(mcp.url)
      const result = await search.search({ query: 'spilled' })
      assert.deepEqual(result.sources, [{
        url: 'https://spilled.test/', title: 'Spilled', snippet: 'from output file',
      }])
      assert.equal(mcp.state.toolCalls.map(call => call.name).join(','), 'run,read_output')
    } finally {
      await mcp.close()
    }
  }

  // 9. Fetch: browser result, truncation flag, URL validation.
  {
    const mcp = await startFakeMcp({
      toolsCall: ({ args }) => ({
        result: jsonRpcResult({
          ok: true,
          status: 200,
          url: 'https://example.test/final',
          title: 'Example',
          content: 'Hello **world**',
          truncated: true,
          fullLength: 999,
        }),
      }),
    })
    try {
      const { fetch: fetchProvider } = await applyWithEndpoint(mcp.url)
      const result = await fetchProvider.fetch({ url: 'https://example.test/start' })
      assert.equal(result.url, 'https://example.test/final')
      assert.equal(result.statusCode, 200)
      assert.deepEqual(result.body, { kind: 'text', content: 'Hello **world**' })
      assert.equal(result.truncated, true)
      assert.ok(mcp.state.toolCalls[0].args.code.includes('p.read()'))
      assert.ok(mcp.state.toolCalls[0].args.code.includes('https://example.test/start'))

      const before = mcp.state.toolCalls.length
      await expectRejected(fetchProvider.fetch({ url: 'file:///etc/passwd' }), 'WEB_INVALID_URL')
      await expectRejected(fetchProvider.fetch({ url: 'https://user:pass@example.test/' }), 'WEB_INVALID_URL')
      await expectRejected(fetchProvider.fetch({ url: 'not a url' }), 'WEB_INVALID_URL')
      assert.equal(mcp.state.toolCalls.length, before, 'invalid URLs never reach the browser')
    } finally {
      await mcp.close()
    }
  }

  // 10. Fetch fallback to the anonymous HTTP provider when navigation fails.
  {
    const webServer = http.createServer((req, res) => {
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' })
      res.end('fallback body')
    })
    await new Promise(resolve => webServer.listen(0, '127.0.0.1', resolve))
    const webUrl = `http://127.0.0.1:${webServer.address().port}/page`
    const mcp = await startFakeMcp({
      toolsCall: ({ name }) => {
        assert.equal(name, 'run')
        return { result: jsonRpcResult({ ok: false, error: 'net::ERR_NAME_NOT_RESOLVED' }) }
      },
    })
    try {
      const { fetch: fetchProvider } = await applyWithEndpoint(mcp.url, { fetchFallbackHttp: true })
      const result = await fetchProvider.fetch({ url: webUrl })
      assert.equal(result.statusCode, 200)
      assert.equal(result.body.kind, 'text')
      assert.ok(result.body.content.includes('fallback body'))

      const { fetch: noFallback } = await applyWithEndpoint(mcp.url, { fetchFallbackHttp: false })
      await expectRejected(noFallback.fetch({ url: webUrl }), 'WEB_BROWSEROS_FETCH_FAILED')
    } finally {
      await mcp.close()
      webServer.closeAllConnections?.()
      await new Promise(resolve => webServer.close(resolve))
    }
  }

  // 10b. Login wall fails with AUTH_REQUIRED, carries the takeover link, and skips the HTTP fallback.
  {
    let fallbackHits = 0
    const webServer = http.createServer((req, res) => {
      fallbackHits++
      res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' })
      res.end('public fallback')
    })
    await new Promise(resolve => webServer.listen(0, '127.0.0.1', resolve))
    const webUrl = `http://127.0.0.1:${webServer.address().port}/dashboard`
    const dir = await mkdtemp(path.join(tmpdir(), 'web-browseros-'))
    const takeoverCommand = path.join(dir, 'fake-takeover')
    await writeFile(takeoverCommand, `#!${process.execPath}\nprocess.stdout.write('http://takeover.test/vnc?autoconnect=1\\n')\n`)
    await chmod(takeoverCommand, 0o755)
    const mcp = await startFakeMcp({
      toolsCall: () => ({
        result: jsonRpcResult({
          ok: true,
          status: 200,
          url: 'https://site.test/login?token=SECRET-TOKEN',
          title: 'Sign in SECRET-TITLE',
          content: 'Sign in to continue',
          probe: { hasPasswordField: true, hasCaptcha: false, hasOtpField: false },
        }),
      }),
    })
    try {
      const { fetch: fetchProvider } = await applyWithEndpoint(mcp.url, {
        fetchFallbackHttp: true,
        takeoverCommand,
      })
      await assert.rejects(fetchProvider.fetch({ url: webUrl }), (error) => {
        assert.equal(error.code, AUTH_REQUIRED_CODE)
        assert.ok(error.message.startsWith('Login required:'))
        assert.ok(error.message.includes('login wall'))
        assert.ok(error.message.includes('https://site.test/login'))
        assert.ok(!error.message.includes('SECRET-TOKEN'), 'redirect query values stay out of the error')
        assert.ok(!error.message.includes('SECRET-TITLE'), 'page title text stays out of the error')
        assert.ok(error.message.includes('http://takeover.test/vnc?autoconnect=1'))
        assert.ok(error.message.includes('已登录'))
        return true
      })
      assert.equal(fallbackHits, 0, 'login wall must not fall back to anonymous HTTP')

      const { fetch: noTakeover } = await applyWithEndpoint(mcp.url, {
        fetchFallbackHttp: true,
        takeoverCommand: path.join(dir, 'missing-takeover'),
      })
      await assert.rejects(noTakeover.fetch({ url: webUrl }), (error) => {
        assert.equal(error.code, AUTH_REQUIRED_CODE)
        assert.ok(error.message.includes('neo-takeover-url'))
        return true
      })
      assert.equal(fallbackHits, 0)
    } finally {
      await mcp.close()
      webServer.closeAllConnections?.()
      await new Promise(resolve => webServer.close(resolve))
      await rm(dir, { recursive: true, force: true })
    }
  }

  // 11. Provider timeout is reported as a WebError, not a hung request.
  {
    const mcp = await startFakeMcp({
      toolsCall: () => ({ delayMs: 1500, result: jsonRpcResult({ ok: true, results: [] }) }),
    })
    try {
      const { fetch: fetchProvider } = await applyWithEndpoint(mcp.url, { fetchTimeoutMs: 1000, fetchFallbackHttp: false })
      await expectRejected(fetchProvider.fetch({ url: 'https://slow.test/' }), 'WEB_BROWSEROS_TIMEOUT')
    } finally {
      await mcp.close()
    }
  }

  await testReview()
  console.log('web-browseros: all assertions passed')
}

main().catch((error) => {
  console.error(error)
  process.exitCode = 1
})
