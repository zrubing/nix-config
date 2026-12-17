/**
 * Regression tests for @local/dsh-web-browseros.
 *
 * Runs with plain node (no dsh process, no real browser, no external network):
 * a tiny in-process fake MCP server speaks Streamable HTTP + SSE like neo's
 * endpoint, and a local HTTP server exercises the anonymous HTTP fetch
 * fallback. The generated `run` scripts are inspected but not executed.
 */
import assert from 'node:assert/strict'
import http from 'node:http'
import { chmod, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import path from 'node:path'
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

  console.log('web-browseros: all assertions passed')
}

main().catch((error) => {
  console.error(error)
  process.exitCode = 1
})
