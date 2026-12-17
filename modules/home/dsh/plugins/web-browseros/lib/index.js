/**
 * BrowserOS neo web providers for DSH.
 *
 * Registers one search provider and one fetch provider under the shared id
 * `browseros`. Both call the local BrowserOS neo MCP endpoint (`tools/call`
 * `run`) through a small stdio-free Streamable HTTP client. Each provider
 * operation runs in a fresh browser tab inside the `run` script and closes
 * that tab in `finally`, so workers keep only their MCP session, never a
 * pinned page that could go stale. A small worker pool runs independent MCP
 * sessions in parallel (DSH fans multi-query search out concurrently).
 *
 * Search uses Google HTML first and DuckDuckGo HTML as fallback; fetch reads
 * the settled page as markdown via `page.read()`, strips neo's untrusted-page
 * wrapper, and caps the body. For fetch, the anonymous HTTP provider remains
 * an optional fallback when the browser cannot read the URL.
 *
 * Fetch results that are login or human-verification walls are not returned as
 * page text: the provider fails with `WEB_BROWSEROS_AUTH_REQUIRED` and includes
 * the host's `neo-takeover-url` handoff link so the model can ask the user to
 * sign in in BrowserOS neo and retry.
 */
import { execFile } from 'node:child_process'
import z from '@deepseek-ai/schemastery'
import { WebError } from '@deepseek-ai/dsh-web'
import { deadline, timeoutOf } from '@deepseek-ai/dsh-timeout'
import { HttpFetchProvider } from '@deepseek-ai/dsh-web-fetch-http'

export const name = 'web-browseros'
export const inject = ['web']
export const PROVIDER_ID = 'browseros'
export const AUTH_REQUIRED_CODE = 'WEB_BROWSEROS_AUTH_REQUIRED'
export const DEFAULT_ENDPOINT = 'http://127.0.0.1:9010/mcp'
/** Default search provider used when the Web UI switch is off. */
export const LEGACY_SEARCH_PROVIDER_ID = 'deepseek-route'
/** Default fetch provider used when the Web UI switch is off. */
export const LEGACY_FETCH_PROVIDER_ID = 'http'

const MCP_PROTOCOL_VERSION = '2025-06-18'
const RUN_INLINE_MAX_CHARS = 150000
const SEARCH_ENGINES = ['google', 'duckduckgo']
const MAX_SEARCH_RESULTS = 25
const MAX_TITLE_CHARS = 300
const DEFAULT_SNIPPET_CHARS = 320
const MAX_SEARCH_ENGINE_TIMEOUT_MS = 12000
const HTTP_FALLBACK_MAX_RESPONSE_BYTES = 5 * 1024 * 1024
const HTTP_FALLBACK_MAX_REDIRECTS = 5
const HTTP_FALLBACK_USER_AGENT = 'dsh-web-browseros/0.1.0'
const TAKEOVER_COMMAND_TIMEOUT_MS = 2000
const TAKEOVER_COMMAND_MAX_BUFFER = 16 * 1024
const AUTH_WALL_MAX_PAGE_CHARS = 4000

/** Plugin configuration. All fields are plain composition config (not volatile). */
export const Config = z.object({
  /** BrowserOS neo Streamable HTTP MCP endpoint. */
  endpoint: z.string().default(DEFAULT_ENDPOINT),
  /** Number of independent MCP sessions (and thus concurrent provider operations). */
  concurrency: z.number().step(1).min(1).default(2),
  /** Wall-clock budget for one whole search call (all engines). */
  searchTimeoutMs: z.number().step(1).min(1000).default(25000),
  /** Wall-clock budget for one browser fetch call. */
  fetchTimeoutMs: z.number().step(1).min(1000).default(25000),
  /** Maximum decoded page characters kept in a fetch result (40k ~= token-friendly). */
  maxBodyChars: z.number().step(1).min(1000).default(40000),
  /** Maximum characters kept per search snippet. */
  snippetChars: z.number().step(1).min(80).default(DEFAULT_SNIPPET_CHARS),
  /** Fall back to the anonymous HTTP fetcher when the browser cannot read a URL. */
  fetchFallbackHttp: z.boolean().default(true),
  /** Command that prints the host's BrowserOS neo human takeover URL. */
  takeoverCommand: z.string().default('neo-takeover-url'),
})

/** JSON literal that is safe to embed inside a generated run script. */
function jsLiteral(value) {
  return JSON.stringify(value).replace(/\u2028/g, '\\u2028').replace(/\u2029/g, '\\u2029')
}

/** Human-readable error text. */
function errorMessage(error) {
  return error instanceof Error ? error.message : String(error)
}

/** Whether a configured endpoint is an absolute HTTP(S) URL. */
function isValidEndpoint(value) {
  try {
    const url = new URL(value)
    return url.protocol === 'http:' || url.protocol === 'https:'
  } catch {
    return false
  }
}

/** Minimal node-style sleep that honors an abort signal. */
function sleep(ms, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(signal.reason ?? new Error('aborted'))
      return
    }
    const timer = setTimeout(() => {
      signal?.removeEventListener('abort', onAbort)
      resolve()
    }, ms)
    const onAbort = () => {
      clearTimeout(timer)
      reject(signal.reason ?? new Error('aborted'))
    }
    signal?.addEventListener('abort', onAbort, { once: true })
  })
}

/** Parse one JSON-RPC response from JSON or SSE text, selecting `expectedId`. */
export function parseMcpMessage(text, contentType, expectedId) {
  const trimmed = String(text ?? '').trimStart()
  const looksLikeSse = (contentType ?? '').includes('text/event-stream')
    || trimmed.startsWith('event:')
    || trimmed.startsWith('data:')
  if (looksLikeSse) {
    let last
    for (const block of String(text ?? '').split(/\r?\n\r?\n/)) {
      const data = block
        .split(/\r?\n/)
        .filter(line => line.startsWith('data:'))
        .map(line => line.slice(5).replace(/^ /, ''))
        .join('\n')
      if (data.trim().length === 0) continue
      let parsed
      try {
        parsed = JSON.parse(data)
      } catch {
        continue
      }
      const messages = Array.isArray(parsed) ? parsed : [parsed]
      for (const message of messages) {
        if (expectedId === undefined || message.id === expectedId) return message
        if (message.error !== undefined && (message.id === null || message.id === undefined)) return message
        last = message
      }
    }
    return expectedId === undefined ? last : undefined
  }
  try {
    const parsed = JSON.parse(String(text ?? ''))
    if (Array.isArray(parsed)) {
      if (expectedId === undefined) return parsed[parsed.length - 1]
      return parsed.find(message => message.id === expectedId)
    }
    return parsed
  } catch {
    return undefined
  }
}

/** Streamable HTTP MCP client for one BrowserOS neo session. */
export class NeoMcpClient {
  constructor(endpoint) {
    this.endpoint = endpoint
    this.sessionId = undefined
    this.nextId = 1
  }

  /**
   * Call one MCP tool and return its raw `result` object.
   * @param {string} toolName - MCP tool name.
   * @param {Record<string, unknown>} args - tool arguments.
   * @param {{ signal?: AbortSignal, timeoutMs?: number }} options - cancellation and deadline.
   */
  async callTool(toolName, args, options = {}) {
    const { signal, timeoutMs = 25000 } = options
    if (signal?.aborted) throw new WebError('web operation aborted', 'WEB_ABORTED')
    using d = deadline(signal, timeoutMs, 'WEB_BROWSEROS_TIMEOUT')
    try {
      return await this.#callToolInner(toolName, args, d.signal)
    } catch (error) {
      if (signal?.aborted) throw new WebError('web operation aborted', 'WEB_ABORTED', { cause: error })
      if (timeoutOf(d.signal) !== undefined) {
        throw new WebError(`BrowserOS neo ${toolName} timed out after ${timeoutMs} ms`, 'WEB_BROWSEROS_TIMEOUT', { cause: error })
      }
      if (error instanceof WebError) throw error
      throw new WebError(`BrowserOS neo ${toolName} failed: ${errorMessage(error)}`, 'WEB_BROWSEROS_MCP_ERROR', { cause: error })
    }
  }

  async #callToolInner(toolName, args, signal) {
    let retriedSession = false
    for (;;) {
      try {
        await this.#ensureSession(signal)
        const id = this.nextId++
        const message = await this.#rpc({
          jsonrpc: '2.0',
          id,
          method: 'tools/call',
          params: { name: toolName, arguments: args },
        }, signal)
        if (message?.error) {
          throw new WebError(
            `MCP error ${message.error.code ?? ''}: ${message.error.message ?? 'unknown error'}`.replace(/\s+/g, ' ').trim(),
            'WEB_BROWSEROS_MCP_ERROR',
          )
        }
        const result = message?.result
        if (!result) throw new Error('MCP tools/call returned no result')
        if (result.isError) {
          const text = Array.isArray(result.content)
            ? result.content.filter(c => c && c.type === 'text' && typeof c.text === 'string').map(c => c.text).join('\n')
            : ''
          const detail = text || (result.structuredContent && typeof result.structuredContent.error === 'string'
            ? result.structuredContent.error
            : '')
          throw new WebError(
            `BrowserOS neo ${toolName} failed: ${detail || 'unknown error'}`,
            'WEB_BROWSEROS_TOOL_ERROR',
          )
        }
        return result
      } catch (error) {
        if (error && error.sessionExpired === true && !retriedSession) {
          retriedSession = true
          this.sessionId = undefined
          continue
        }
        throw error
      }
    }
  }

  async #ensureSession(signal) {
    if (this.sessionId !== undefined) return
    const pending = (async () => {
      const id = this.nextId++
      const message = await this.#rpc({
        jsonrpc: '2.0',
        id,
        method: 'initialize',
        params: {
          protocolVersion: MCP_PROTOCOL_VERSION,
          capabilities: {},
          clientInfo: { name: 'dsh-web-browseros', version: '0.1.0' },
        },
      }, signal, { initialize: true })
      if (message?.error) throw new Error(`MCP initialize failed: ${message.error.message ?? 'unknown error'}`)
      if (this.sessionId === undefined) throw new Error('MCP initialize returned no session id')
      await this.#rpc({ jsonrpc: '2.0', method: 'notifications/initialized' }, signal, { notification: true })
    })()
    try {
      await pending
    } catch (error) {
      this.sessionId = undefined
      throw error
    }
  }

  async #rpc(body, signal, options = {}) {
    const headers = {
      'content-type': 'application/json',
      accept: 'application/json, text/event-stream',
      'mcp-protocol-version': MCP_PROTOCOL_VERSION,
    }
    if (this.sessionId !== undefined && options.initialize !== true) headers['mcp-session-id'] = this.sessionId
    let attempt = 0
    for (;;) {
      let response
      try {
        response = await fetch(this.endpoint, {
          method: 'POST',
          headers,
          body: JSON.stringify(body),
          signal,
        })
      } catch (error) {
        // Only session startup retries transport errors; a retried tool call
        // could duplicate side effects.
        if (options.initialize === true && attempt < 2 && !signal?.aborted) {
          attempt++
          await sleep(300 * attempt, signal)
          continue
        }
        throw error
      }
      if (response.status === 404 && this.sessionId !== undefined && options.initialize !== true) {
        await response.text().catch(() => '')
        this.sessionId = undefined
        const error = new Error('BrowserOS neo MCP session expired')
        error.sessionExpired = true
        throw error
      }
      if ((response.status === 502 || response.status === 503 || response.status === 504)
        && options.initialize === true && attempt < 2) {
        await response.text().catch(() => '')
        attempt++
        await sleep(400 * attempt, signal)
        continue
      }
      if (!response.ok) {
        const text = await response.text().catch(() => '')
        throw new Error(`BrowserOS neo MCP HTTP ${response.status}: ${text.slice(0, 300)}`)
      }
      const newSession = response.headers.get('mcp-session-id')
      if (newSession) this.sessionId = newSession
      if (options.notification === true) {
        await response.text().catch(() => '')
        return undefined
      }
      const text = await response.text()
      const message = parseMcpMessage(text, response.headers.get('content-type') ?? '', body.id)
      if (message === undefined) throw new Error('BrowserOS neo MCP returned an unreadable response')
      return message
    }
  }
}

/** Small bounded pool of independent MCP session clients. */
class WorkerPool {
  constructor(size, endpoint) {
    this.idle = Array.from({ length: size }, () => new NeoMcpClient(endpoint))
    this.waiters = []
  }

  /** Wait for one idle client, honoring cancellation while queued. */
  async acquire(signal) {
    if (signal?.aborted) throw new WebError('web operation aborted', 'WEB_ABORTED')
    if (this.idle.length > 0) return this.idle.shift()
    return await new Promise((resolve, reject) => {
      const waiter = { resolve, reject, signal, onAbort: undefined }
      if (signal) {
        waiter.onAbort = () => {
          const index = this.waiters.indexOf(waiter)
          if (index >= 0) this.waiters.splice(index, 1)
          reject(new WebError('web operation aborted', 'WEB_ABORTED'))
        }
        signal.addEventListener('abort', waiter.onAbort, { once: true })
      }
      this.waiters.push(waiter)
    })
  }

  /** Hand a client to the next live waiter, or return it to the idle list. */
  release(client) {
    for (;;) {
      const waiter = this.waiters.shift()
      if (!waiter) {
        this.idle.push(client)
        return
      }
      if (waiter.signal?.aborted) continue
      if (waiter.signal && waiter.onAbort) waiter.signal.removeEventListener('abort', waiter.onAbort)
      waiter.resolve(client)
      return
    }
  }

  /** Run `fn(client)` while holding one client exclusively. */
  async use(signal, fn) {
    const client = await this.acquire(signal)
    try {
      return await fn(client)
    } finally {
      this.release(client)
    }
  }
}

/** Read a spilled `run` result (JSON `result.json`) through MCP `read_output`. */
async function readSpilledRunValue(client, output, options) {
  const part = Array.isArray(output?.parts) && output.parts.some(item => item?.name === 'result.json')
    ? 'result.json'
    : Array.isArray(output?.parts) ? output.parts[0]?.name : undefined
  if (typeof output?.id !== 'string' || typeof part !== 'string') {
    throw new WebError('BrowserOS neo run result spilled without a readable output part', 'WEB_BROWSEROS_RUN_ERROR')
  }
  const chunks = []
  let offset = 0
  for (let index = 0; index < 128; index++) {
    const result = await client.callTool('read_output', {
      outputId: output.id,
      part,
      offset,
      limit: 65536,
      encoding: 'text',
    }, options)
    const sc = result?.structuredContent
    if (!sc || typeof sc.text !== 'string') {
      throw new WebError('BrowserOS neo read_output returned no text chunk', 'WEB_BROWSEROS_RUN_ERROR')
    }
    chunks.push(sc.text)
    if (sc.eof === true || typeof sc.nextOffset !== 'number' || sc.nextOffset <= offset) break
    offset = sc.nextOffset
  }
  let envelope
  try {
    envelope = JSON.parse(chunks.join(''))
  } catch (error) {
    throw new WebError(`BrowserOS neo spilled run result is not valid JSON: ${errorMessage(error)}`, 'WEB_BROWSEROS_RUN_ERROR', { cause: error })
  }
  const sc = envelope?.structuredContent
  if (sc && sc.ok === false) {
    throw new WebError(`BrowserOS neo run failed: ${sc.error || 'unknown error'}`, 'WEB_BROWSEROS_RUN_ERROR')
  }
  if (sc && Object.prototype.hasOwnProperty.call(sc, 'value')) return sc.value
  throw new WebError('BrowserOS neo spilled run result carries no value', 'WEB_BROWSEROS_RUN_ERROR')
}

/** Execute one JS body through neo's `run` tool and unwrap its structured value. */
async function callRun(client, code, options) {
  const { signal, timeoutMs } = options
  const runTimeout = Math.max(1000, Math.min(59000, Math.floor(timeoutMs - 1000)))
  const result = await client.callTool('run', {
    code,
    timeout: runTimeout,
    maxChars: RUN_INLINE_MAX_CHARS,
  }, { signal, timeoutMs })
  const sc = result?.structuredContent
  if (sc && sc.ok === false) {
    throw new WebError(`BrowserOS neo run failed: ${sc.error || 'unknown error'}`, 'WEB_BROWSEROS_RUN_ERROR')
  }
  if (sc && Object.prototype.hasOwnProperty.call(sc, 'value')) return sc.value
  if (sc && sc.output && typeof sc.output.id === 'string') {
    return await readSpilledRunValue(client, sc.output, { signal, timeoutMs })
  }
  throw new WebError('BrowserOS neo run returned no structured value', 'WEB_BROWSEROS_RUN_ERROR')
}

/** Build the search engine URL for one query. */
export function searchUrl(engine, query, maxResults) {
  if (engine === 'google') {
    const count = Math.max(10, Math.min(20, maxResults + 2))
    return `https://www.google.com/search?hl=en&num=${count}&q=${encodeURIComponent(query)}`
  }
  if (engine === 'duckduckgo') {
    return `https://html.duckduckgo.com/html/?q=${encodeURIComponent(query)}`
  }
  throw new Error(`unknown search engine: ${engine}`)
}

/** Generate the `run` script for one search engine. */
export function buildSearchScript({ engine, url, limit, snippetChars }) {
  return `
const ENGINE = ${jsLiteral(engine)};
const URL_TO_OPEN = ${jsLiteral(url)};
const LIMIT = ${Number(limit)};
const SNIPPET_CHARS = ${Number(snippetChars)};
let p;
try {
  p = await browser.open('about:blank');
  const nav = await p.goto(URL_TO_OPEN);
  const info = await p.info();
  try { await p.waitForSelector(ENGINE === 'google' ? 'a h3' : '.result', { timeout: 2000 }); } catch (_) {}
  const ext = await p.evaluateInPage((opts) => {
    const clamp = (value, max) => {
      const text = String(value || '').replace(/\\s+/g, ' ').trim();
      return text.length > max ? text.slice(0, max) + '…' : text;
    };
    const cleanUrl = (raw, engineName) => {
      if (!raw) return '';
      let value = String(raw).trim();
      if (value.startsWith('//')) value = 'https:' + value;
      try {
        const u = new URL(value, location.href);
        if (engineName === 'google' && /(^|\\.)google\\.[^/]+$/i.test(u.hostname) && (u.pathname === '/url' || u.pathname.startsWith('/url/'))) {
          const target = u.searchParams.get('q') || u.searchParams.get('url');
          if (target) value = target;
        }
        if (engineName === 'duckduckgo' && /(^|\\.)duckduckgo\\.com$/i.test(u.hostname) && u.pathname.startsWith('/l/')) {
          const target = u.searchParams.get('uddg');
          if (target) value = decodeURIComponent(target);
        }
      } catch (_) {}
      return /^https?:\\/\\//i.test(value) ? value : '';
    };
    const items = [];
    const seen = new Set();
    const push = (item) => {
      if (!item.url || !item.title || seen.has(item.url)) return;
      seen.add(item.url);
      items.push(item);
    };
    if (opts.engine === 'google') {
      const headings = document.querySelectorAll('a h3');
      for (const h3 of headings) {
        const a = h3.closest('a');
        if (!a) continue;
        const url = cleanUrl(a.getAttribute('href') || a.href, 'google');
        const title = clamp(h3.textContent, 300);
        if (!url || !title) continue;
        let host = '';
        try { host = new URL(url).hostname; } catch (_) {}
        if (/(^|\\.)google\\./i.test(host) || /gstatic\\.com$/i.test(host)) continue;
        const container = h3.closest('div.MjjYud, div.g, div[data-hveid]') || a.parentElement || h3.parentElement;
        let snippet = '';
        if (container) {
          const node = container.querySelector('.VwiC3b, .lEBKkf, [data-sncf], .IsZvec');
          if (node) snippet = node.textContent || '';
          if (!snippet) snippet = (container.innerText || '').replace(title, ' ');
        }
        push({ url, title, snippet: clamp(snippet, opts.snippetChars) });
        if (items.length >= opts.limit) break;
      }
    } else {
      const blocks = document.querySelectorAll('.result');
      for (const block of blocks) {
        if (block.classList.contains('result--ad')) continue;
        const a = block.querySelector('.result__a');
        if (!a) continue;
        const url = cleanUrl(a.getAttribute('href') || a.href, 'duckduckgo');
        const title = clamp(a.textContent, 300);
        const node = block.querySelector('.result__snippet');
        const snippet = node ? clamp(node.textContent, opts.snippetChars) : '';
        push({ url, title, snippet });
        if (items.length >= opts.limit) break;
      }
    }
    return items;
  }, { engine: ENGINE, limit: LIMIT, snippetChars: SNIPPET_CHARS });
  const results = Array.isArray(ext && ext.value) ? ext.value : [];
  return {
    ok: true,
    engine: ENGINE,
    status: nav && typeof nav.status === 'number' ? nav.status : null,
    url: info && info.url ? info.url : URL_TO_OPEN,
    title: info && info.title ? info.title : '',
    results,
  };
} catch (error) {
  return { ok: false, engine: ENGINE, error: String(error && error.message ? error.message : error), results: [] };
} finally {
  if (p) { try { await p.close(); } catch (_) {} }
}
`
}

/** Generate the `run` script for one page fetch. */
export function buildFetchScript({ url, maxChars }) {
  return `
const URL_TO_OPEN = ${jsLiteral(url)};
const MAX_CHARS = ${Number(maxChars)};
let p;
try {
  p = await browser.open('about:blank');
  const nav = await p.goto(URL_TO_OPEN);
  const info = await p.info();
  const raw = await p.read();
  let text = typeof raw === 'string' ? raw : String(raw == null ? '' : raw);
  if (text.startsWith('[UNTRUSTED_PAGE_CONTENT')) {
    const nl = text.indexOf('\\n');
    text = nl >= 0 ? text.slice(nl + 1) : '';
  }
  const end = text.lastIndexOf('[END_UNTRUSTED_PAGE_CONTENT');
  if (end >= 0) text = text.slice(0, end);
  text = text.trim();
  const fullLength = text.length;
  const content = text.length > MAX_CHARS ? text.slice(0, MAX_CHARS) : text;
  let probe = null;
  try {
    const probeExt = await p.evaluateInPage(() => {
      const isVisible = (el) => {
        if (!el || el.hidden) return false;
        const style = getComputedStyle(el);
        if (!style || style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') return false;
        const rect = el.getBoundingClientRect();
        return rect.width > 0 && rect.height > 0;
      };
      const hasPasswordField = Array.from(document.querySelectorAll('input[type="password"]')).some(isVisible);
      const captchaSelectors = [
        'iframe[src*="recaptcha"]',
        'iframe[src*="hcaptcha"]',
        'iframe[src*="challenges.cloudflare.com"]',
        'input[name="cf-turnstile-response"]',
        'textarea[name="g-recaptcha-response"]',
      ];
      const hasCaptcha = captchaSelectors.some((selector) =>
        Array.from(document.querySelectorAll(selector)).some(isVisible));
      const otpSelectors = [
        'input[autocomplete="one-time-code"]',
        'input[name="otp"]',
        'input[name="totp"]',
        'input[name="two_factor_code"]',
      ];
      const hasOtpField = otpSelectors.some((selector) =>
        Array.from(document.querySelectorAll(selector)).some(isVisible));
      return { hasPasswordField, hasCaptcha, hasOtpField };
    });
    if (probeExt && probeExt.value && typeof probeExt.value === 'object') {
      probe = {
        hasPasswordField: probeExt.value.hasPasswordField === true,
        hasCaptcha: probeExt.value.hasCaptcha === true,
        hasOtpField: probeExt.value.hasOtpField === true,
      };
    }
  } catch (_) {}
  return {
    ok: true,
    status: nav && typeof nav.status === 'number' ? nav.status : 200,
    url: info && info.url ? info.url : URL_TO_OPEN,
    title: info && info.title ? info.title : '',
    content,
    truncated: fullLength > content.length,
    fullLength,
    probe,
  };
} catch (error) {
  return { ok: false, error: String(error && error.message ? error.message : error) };
} finally {
  if (p) { try { await p.close(); } catch (_) {} }
}
`
}

/** Validate a fetch URL before it reaches the browser (no file:/chrome:/credentials). */
export function validateFetchUrl(raw) {
  let url
  try {
    url = new URL(raw)
  } catch {
    throw new WebError(`invalid URL "${raw}"`, 'WEB_INVALID_URL')
  }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') {
    throw new WebError(`unsupported URL scheme "${url.protocol}"`, 'WEB_INVALID_URL')
  }
  if (url.username !== '' || url.password !== '') {
    throw new WebError('URLs with embedded credentials are not supported', 'WEB_INVALID_URL')
  }
  return url.href
}

const LOGIN_URL_SEGMENT_RE = /(?:^|\/)(?:login|log-in|logon|signin|sign-in|sign_in|servicelogin|auth|authenticate|authentication|authorize|oauth|oauth2|sso|guest|wp-login\.php|users\/sign_in|sessions?\/new|account\/login|accounts\/login)(?:\/|$)/i
const LOGIN_HOST_RE = /^(?:login|signin|sign-in|log-in|auth|accounts|sso)\./i
const LOGIN_TITLE_RES = [
  /^(?:sign\s*in|sign\s*on|log\s*in|login|logon)\b/i,
  /\b(?:sign\s*in|log\s*in)\s+(?:to|with)\b/i,
  /\|\s*(?:sign\s*in|log\s*in|login|登录|登入|登錄)\s*$/i,
  /^(?:登录|登入|登錄|用户登录|账号登录|账户登录|會員登入)(?:\s*[-–—|·:]|$)/,
  /(?:用户|账号|账户)(?:登录|登入)/,
]
const GATE_TEXT_RE = /\b(?:sign|log)\s*in\s+to\s+(?:continue|view|access|see|read|proceed|your\s+account)\b|\bplease\s+(?:sign|log)\s+in\b|\byou\s+(?:must|need\s+to|have\s+to)\s+(?:be\s+)?(?:signed|logged)\s+in\b|\balready\s+have\s+an\s+account\b|\b(?:login|authentication)\s+required\b|请\s*先?\s*登录|登录后(?:继续|查看|可|才能)|登录以继续|需要登录|登入後|登入以繼續/i
const CHALLENGE_TITLE_RES = [
  /^just a moment\b/i,
  /attention required!?\s*\|\s*cloudflare/i,
  /verify (?:that )?you are human/i,
  /checking your browser/i,
  /^security check\b/i,
  /^ddos-guard\b/i,
  /^(?:人机验证|安全验证|访问验证|滑动验证|验证中心)/,
]
const CHALLENGE_URL_RE = /(?:^|\/)(?:sorry\/index|cdn-cgi\/challenge-platform|__cf_chl|captcha)(?:\/|$)/i
const CHALLENGE_TEXT_RE = /\bverify (?:that )?you are human\b|\bchecking your browser\b|\benable javascript and cookies to continue\b|\bcomplete the security check\b|\bplease complete the captcha\b|请完成(?:安全)?验证|验证您是人类|人机验证|完成验证码/i
const TWO_FACTOR_RE = /\b(?:two[- ]factor|2fa|two[- ]step|verification code|verify your identity|confirm your identity)\b|双重验证|两步验证|身份验证|验证码/i

/** Whether a final URL is a login/auth endpoint (path, hash route, or auth host). */
function looksLikeLoginUrl(raw) {
  let url
  try {
    url = new URL(raw)
  } catch {
    return false
  }
  const route = `${url.pathname}${url.hash}`.toLowerCase()
  return LOGIN_URL_SEGMENT_RE.test(route) || LOGIN_HOST_RE.test(url.hostname)
}

/** Whether a page title names a login page. */
function looksLikeLoginTitle(title) {
  if (title.length === 0 || title.length > 200) return false
  return LOGIN_TITLE_RES.some(re => re.test(title))
}

/** Whether a final URL is a captcha / bot-challenge endpoint. */
function looksLikeChallengeUrl(raw) {
  let url
  try {
    url = new URL(raw)
  } catch {
    return false
  }
  return CHALLENGE_URL_RE.test(url.pathname)
}

/**
 * Detect a login or human-verification wall in a settled browser fetch result.
 * Conservative: normal pages that merely carry a "Sign in" link or "Sign in to
 * comment" snippet do not match; a login URL/title, a visible password/OTP form,
 * or an explicit verification challenge does.
 *
 * @param {{ requestedUrl?: string, finalUrl?: string, status?: number, title?: string,
 *   content?: string, probe?: { hasPasswordField?: boolean, hasCaptcha?: boolean, hasOtpField?: boolean } }} input
 * @returns {{ kind: 'login' | 'verification', reason: string } | null}
 */
export function detectAuthWall(input) {
  const status = Number.isInteger(input?.status) ? input.status : undefined
  const requestedUrl = typeof input?.requestedUrl === 'string' ? input.requestedUrl : ''
  const finalUrl = typeof input?.finalUrl === 'string' && input.finalUrl.length > 0
    ? input.finalUrl
    : requestedUrl
  const title = typeof input?.title === 'string'
    ? input.title.replace(/\s+/g, ' ').trim().slice(0, 200)
    : ''
  const content = typeof input?.content === 'string' ? input.content : ''
  const trimmed = content.trim()
  const shortPage = trimmed.length > 0 && trimmed.length <= AUTH_WALL_MAX_PAGE_CHARS
  const excerpt = trimmed.slice(0, AUTH_WALL_MAX_PAGE_CHARS)
  const probe = input?.probe && typeof input.probe === 'object' ? input.probe : {}
  const hasPasswordField = probe.hasPasswordField === true
  const hasCaptcha = probe.hasCaptcha === true
  const hasOtpField = probe.hasOtpField === true

  const loginUrl = looksLikeLoginUrl(finalUrl)
  const loginTitle = looksLikeLoginTitle(title)
  const gateText = shortPage && GATE_TEXT_RE.test(excerpt)
  const challengeTitle = CHALLENGE_TITLE_RES.some(re => re.test(title))
  const challengeUrl = looksLikeChallengeUrl(finalUrl)
  const challengeText = shortPage && CHALLENGE_TEXT_RE.test(excerpt)
  const twoFactor = TWO_FACTOR_RE.test(title) || TWO_FACTOR_RE.test(finalUrl) || (shortPage && TWO_FACTOR_RE.test(excerpt))

  if (status === 401) return { kind: 'login', reason: 'HTTP 401' }
  if (challengeTitle) return { kind: 'verification', reason: 'verification page title' }
  if (challengeUrl) return { kind: 'verification', reason: 'verification URL' }
  if (challengeText) return { kind: 'verification', reason: 'page text requires human verification' }
  if (hasCaptcha && (shortPage || loginUrl || loginTitle || gateText)) {
    return { kind: 'verification', reason: 'CAPTCHA on page' }
  }
  if (twoFactor && (loginUrl || loginTitle || hasPasswordField || hasOtpField)) {
    return { kind: 'verification', reason: 'two-factor / identity verification page' }
  }
  if (loginUrl && (hasPasswordField || loginTitle || gateText || status === 403)) {
    return { kind: 'login', reason: 'login URL' }
  }
  if (loginTitle && (hasPasswordField || gateText || loginUrl)) {
    return { kind: 'login', reason: 'login page title' }
  }
  if (gateText && (hasPasswordField || loginUrl || loginTitle)) {
    return { kind: 'login', reason: 'page asks the user to sign in' }
  }
  if (status === 403 && (hasPasswordField || loginUrl || loginTitle || gateText)) {
    return { kind: 'login', reason: 'HTTP 403 with login markers' }
  }
  return null
}

/** Run the host takeover helper once; resolve to its first http(s) line or undefined. */
function resolveTakeoverUrl(command) {
  return new Promise((resolve) => {
    const executable = typeof command === 'string' ? command.trim() : ''
    if (executable.length === 0) {
      resolve(undefined)
      return
    }
    execFile(executable, [], {
      timeout: TAKEOVER_COMMAND_TIMEOUT_MS,
      maxBuffer: TAKEOVER_COMMAND_MAX_BUFFER,
      encoding: 'utf8',
    }, (error, stdout) => {
      if (error) {
        resolve(undefined)
        return
      }
      const line = String(stdout ?? '')
        .split(/\r?\n/)
        .map(item => item.trim())
        .find(item => item.length > 0)
      resolve(line && /^https?:\/\//i.test(line) ? line : undefined)
    })
  })
}

/** Origin+path only: keep handoff guidance readable without echoing query secrets. */
function displayUrl(raw) {
  try {
    const url = new URL(raw)
    return `${url.origin}${url.pathname}`
  } catch {
    return String(raw ?? '').slice(0, 300)
  }
}

/** Normalize provider search results and enforce the result count. */
function normalizeSearchResults(value, maxResults, snippetChars) {
  const list = Array.isArray(value?.results) ? value.results : []
  const sources = []
  const seen = new Set()
  for (const item of list) {
    if (!item || typeof item.url !== 'string' || typeof item.title !== 'string') continue
    let url
    try {
      url = new URL(item.url).toString()
    } catch {
      continue
    }
    if (!/^https?:/i.test(url) || seen.has(url)) continue
    const title = item.title.trim().slice(0, MAX_TITLE_CHARS)
    if (!title) continue
    seen.add(url)
    const source = { url, title }
    if (typeof item.snippet === 'string' && item.snippet.trim()) {
      source.snippet = item.snippet.trim().slice(0, snippetChars)
    }
    sources.push(source)
    if (sources.length >= maxResults) break
  }
  return sources
}

/** BrowserOS neo backend shared by the search and fetch providers. */
export class BrowserosBackend {
  constructor(config) {
    this.endpointValid = isValidEndpoint(config.endpoint)
    this.concurrency = Math.max(1, Math.min(4, Math.floor(config.concurrency)))
    this.searchTimeoutMs = Math.max(1000, Math.floor(config.searchTimeoutMs))
    this.fetchTimeoutMs = Math.max(1000, Math.floor(config.fetchTimeoutMs))
    this.maxBodyChars = Math.max(1000, Math.floor(config.maxBodyChars))
    this.snippetChars = Math.max(80, Math.floor(config.snippetChars))
    this.fetchFallbackHttp = config.fetchFallbackHttp === true
    this.takeoverCommand = typeof config.takeoverCommand === 'string' ? config.takeoverCommand.trim() : ''
    this.takeoverUrl = undefined
    this.takeoverPending = undefined
    this.pool = new WorkerPool(this.concurrency, config.endpoint)
    this.httpFetch = new HttpFetchProvider({
      maxResponseBytes: HTTP_FALLBACK_MAX_RESPONSE_BYTES,
      maxBodyChars: this.maxBodyChars,
      timeoutMs: this.fetchTimeoutMs,
      maxRedirects: HTTP_FALLBACK_MAX_REDIRECTS,
      userAgent: HTTP_FALLBACK_USER_AGENT,
    })
  }

  /** Configuration-only check; never touches the network. */
  available() {
    return this.endpointValid
  }

  /** Resolve the host takeover link once; cache success, retry after failure. */
  async #resolveTakeoverUrl() {
    if (this.takeoverUrl !== undefined) return this.takeoverUrl
    if (this.takeoverPending === undefined) {
      this.takeoverPending = resolveTakeoverUrl(this.takeoverCommand).then((url) => {
        this.takeoverPending = undefined
        if (url !== undefined) this.takeoverUrl = url
        return url
      })
    }
    return await this.takeoverPending
  }

  /** Build the model-facing error for a login / verification wall. */
  async #authRequiredError(url, value, wall) {
    const finalUrl = typeof value?.url === 'string' && value.url.length > 0 ? value.url : url
    const status = Number.isInteger(value?.status) ? value.status : undefined
    const requestedDisplay = String(url)
    const finalDisplay = displayUrl(finalUrl)
    const detail = [
      `requested ${requestedDisplay}`,
      finalDisplay !== requestedDisplay ? `final URL ${finalDisplay}` : undefined,
      status !== undefined ? `HTTP ${status}` : undefined,
      wall.reason,
    ].filter(Boolean).join('; ')
    const takeoverUrl = await this.#resolveTakeoverUrl()
    const kind = wall.kind === 'verification' ? 'verification wall' : 'login wall'
    const label = wall.kind === 'verification' ? 'Verification required' : 'Login required'
    const link = takeoverUrl !== undefined
      ? `Takeover link: ${takeoverUrl}`
      : 'Run `neo-takeover-url` on the host to get the takeover link.'
    return new WebError(
      `${label}: BrowserOS neo hit a ${kind} (${detail}). No page content was returned. `
      + `Ask the user to open the takeover link, navigate to ${requestedDisplay} in BrowserOS neo, complete the sign-in or verification, `
      + 'and reply "已登录"; do not retry automatically before that, then retry web_fetch on the same URL. '
      + link,
      AUTH_REQUIRED_CODE,
    )
  }

  async search(request, signal) {
    if (signal?.aborted) throw new WebError('web search aborted', 'WEB_ABORTED')
    if (!this.endpointValid) throw new WebError('BrowserOS neo endpoint is invalid', 'WEB_BROWSEROS_UNAVAILABLE')
    const query = typeof request?.query === 'string' ? request.query.trim() : ''
    if (query.length === 0) throw new WebError('web search query is empty', 'WEB_SEARCH_INVALID_REQUEST')
    const requested = Number.isFinite(request.maxResults) ? Math.floor(request.maxResults) : 10
    const maxResults = Math.max(1, Math.min(MAX_SEARCH_RESULTS, requested))
    const timeoutMs = this.searchTimeoutMs
    const startedAt = Date.now()
    using d = deadline(signal, timeoutMs, 'WEB_BROWSEROS_TIMEOUT')
    let lastError
    for (const engine of SEARCH_ENGINES) {
      if (signal?.aborted) throw new WebError('web search aborted', 'WEB_ABORTED')
      if (timeoutOf(d.signal) !== undefined) break
      const remaining = timeoutMs - (Date.now() - startedAt)
      if (remaining < 500) break
      const attemptTimeout = Math.min(MAX_SEARCH_ENGINE_TIMEOUT_MS, remaining)
      const limit = Math.min(MAX_SEARCH_RESULTS, maxResults + 5)
      const script = buildSearchScript({
        engine,
        url: searchUrl(engine, query, maxResults),
        limit,
        snippetChars: this.snippetChars,
      })
      try {
        const value = await this.pool.use(d.signal, async (client) => {
          const result = await callRun(client, script, { signal: d.signal, timeoutMs: attemptTimeout })
          if (!result || result.ok === false) {
            throw new WebError(
              `BrowserOS neo ${engine} search failed: ${result?.error || 'navigation failed'}`,
              'WEB_BROWSEROS_SEARCH_FAILED',
            )
          }
          return result
        })
        const sources = normalizeSearchResults(value, maxResults, this.snippetChars)
        if (sources.length > 0) return { sources, truncated: false }
        lastError = new WebError(`BrowserOS neo ${engine} search returned no results`, 'WEB_BROWSEROS_SEARCH_EMPTY')
      } catch (error) {
        if (signal?.aborted) throw new WebError('web search aborted', 'WEB_ABORTED', { cause: error })
        lastError = error
      }
    }
    if (signal?.aborted) throw new WebError('web search aborted', 'WEB_ABORTED', { cause: lastError })
    if (timeoutOf(d.signal) !== undefined) {
      throw new WebError(`BrowserOS neo search timed out after ${timeoutMs} ms`, 'WEB_BROWSEROS_TIMEOUT', { cause: lastError })
    }
    if (lastError instanceof WebError) throw lastError
    throw new WebError(`BrowserOS neo search failed: ${errorMessage(lastError)}`, 'WEB_BROWSEROS_SEARCH_FAILED', { cause: lastError })
  }

  async #browserFetch(url, signal) {
    const timeoutMs = this.fetchTimeoutMs
    using d = deadline(signal, timeoutMs, 'WEB_BROWSEROS_TIMEOUT')
    const script = buildFetchScript({ url, maxChars: this.maxBodyChars })
    try {
      const value = await this.pool.use(d.signal, async (client) => {
        const result = await callRun(client, script, { signal: d.signal, timeoutMs })
        if (!result || result.ok === false) {
          throw new WebError(
            `BrowserOS neo navigation failed: ${result?.error || 'unknown error'}`,
            'WEB_BROWSEROS_FETCH_FAILED',
          )
        }
        return result
      })
      if (!value || typeof value.content !== 'string') {
        throw new WebError('BrowserOS neo fetch returned no page text', 'WEB_BROWSEROS_FETCH_FAILED')
      }
      const statusCode = typeof value.status === 'number' && value.status >= 100 && value.status <= 599 ? value.status : 200
      const finalUrl = typeof value.url === 'string' && value.url.length > 0 ? value.url : url
      const wall = detectAuthWall({
        requestedUrl: url,
        finalUrl,
        status: statusCode,
        title: value.title,
        content: value.content,
        probe: value.probe,
      })
      if (wall !== null) throw await this.#authRequiredError(url, value, wall)
      return {
        url: finalUrl,
        statusCode,
        body: { kind: 'text', content: value.content },
        truncated: value.truncated === true,
      }
    } catch (error) {
      if (signal?.aborted) throw new WebError('web fetch aborted', 'WEB_ABORTED', { cause: error })
      if (timeoutOf(d.signal) !== undefined) {
        throw new WebError(`BrowserOS neo fetch timed out after ${timeoutMs} ms`, 'WEB_BROWSEROS_TIMEOUT', { cause: error })
      }
      if (error instanceof WebError) throw error
      throw new WebError(`BrowserOS neo fetch failed: ${errorMessage(error)}`, 'WEB_BROWSEROS_FETCH_FAILED', { cause: error })
    }
  }

  async fetch(request, signal) {
    if (signal?.aborted) throw new WebError('web fetch aborted', 'WEB_ABORTED')
    const url = validateFetchUrl(request?.url)
    if (!this.endpointValid) {
      if (this.fetchFallbackHttp) return await this.httpFetch.fetch({ url }, signal)
      throw new WebError('BrowserOS neo endpoint is invalid', 'WEB_BROWSEROS_UNAVAILABLE')
    }
    let browserError
    try {
      return await this.#browserFetch(url, signal)
    } catch (error) {
      if (signal?.aborted || (error instanceof WebError && error.code === 'WEB_ABORTED')) {
        throw error instanceof WebError ? error : new WebError('web fetch aborted', 'WEB_ABORTED', { cause: error })
      }
      if (error instanceof WebError && error.code === AUTH_REQUIRED_CODE) throw error
      browserError = error
      if (!this.fetchFallbackHttp) {
        throw error instanceof WebError
          ? error
          : new WebError(`BrowserOS neo fetch failed: ${errorMessage(error)}`, 'WEB_BROWSEROS_FETCH_FAILED', { cause: error })
      }
    }
    try {
      return await this.httpFetch.fetch({ url }, signal)
    } catch (fallbackError) {
      if (signal?.aborted || (fallbackError instanceof WebError && fallbackError.code === 'WEB_ABORTED')) {
        throw fallbackError
      }
      const base = errorMessage(browserError)
      if (fallbackError instanceof WebError) {
        throw new WebError(`${fallbackError.message} (BrowserOS neo: ${base})`, fallbackError.code, { cause: fallbackError })
      }
      throw new WebError(
        `BrowserOS neo fetch failed: ${base}; HTTP fallback failed: ${errorMessage(fallbackError)}`,
        'WEB_BROWSEROS_FETCH_FAILED',
        { cause: fallbackError },
      )
    }
  }
}

/**
 * Register the BrowserOS neo search and fetch providers.
 * @param {import('@deepseek-ai/cordis').Context} ctx - plugin context providing `web`.
 * @param {ReturnType<typeof Config>} config - resolved plugin config.
 */
export function apply(ctx, config) {
  const backend = new BrowserosBackend(config)
  const info = {
    id: PROVIDER_ID,
    title: 'BrowserOS neo',
    description: {
      en: 'Uses the local BrowserOS neo browser (JavaScript-capable, signed-in sessions) for search and page reading. Free and local; slower than API backends.',
      zh: '通过本机 BrowserOS neo 浏览器搜索和读取网页（支持 JavaScript 与已登录会话）。免费、本地执行；比 API 后端慢。',
    },
    available: () => backend.available(),
  }
  ctx.web.registerSearchProvider({
    ...info,
    search: (request, signal) => backend.search(request, signal),
  })
  ctx.web.registerFetchProvider({
    ...info,
    fetch: (request, signal) => backend.fetch(request, signal),
  })
}
