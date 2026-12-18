import { createHmac, timingSafeEqual } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { assistantTextOf } from './dsh-contracts.js'
import { ERROR_CODES, McpError } from './protocol.js'

const seen = new Map()
const deny = () => new McpError(ERROR_CODES.invalidParams, 'Browser handoff unavailable or already resolved')

// 网关签名在 MCP 元数据中，模型只能提供工具参数。
export function gatewayRoute(name, args, meta) {
  const auth = meta?.['local/browser-handoff']
  if (auth === undefined) return
  const { route, time, nonce, mac } = auth ?? {}
  const now = Date.now()
  if (!process.env.XDG_RUNTIME_DIR || !Number.isSafeInteger(time) || Math.abs(now - time) > 60000
      || ![route, nonce, mac].every(s => typeof s === 'string' && /^[0-9a-f]{64}$/.test(s))) throw deny()
  const key = readFileSync(`${process.env.XDG_RUNTIME_DIR}/hermes-dsh/key`)
  const body = JSON.stringify([route, time, nonce, name, args], (_, value) =>
    value && typeof value === 'object' && !Array.isArray(value)
      ? Object.fromEntries(Object.keys(value).sort().map(k => [k, value[k]])) : value)
  const expected = createHmac('sha256', key).update(body).digest()
  if (key.length !== 32 || !timingSafeEqual(expected, Buffer.from(mac, 'hex'))) throw deny()
  for (const [id, expiry] of seen) if (expiry < now) seen.delete(id)
  if (seen.has(nonce)) throw deny()
  seen.set(nonce, time + 60000)
  return route
}

export function createBrowserHandoffs(ctx) {
  const routes = new Map()
  const waiting = new Map()
  const matches = (row, context) => row && row.route === context?.gatewayRoute && row.owner === context?.caller?.id

  ctx.on('session/event', (session, event) => {
    const id = session.id
    const row = routes.get(id)
    if (!row) return
    if (event.type === 'turn/start') {
      clearTimeout(row.timer)
      if (row.closed && !row.queued.size) {
        routes.delete(id)
        return
      }
      row.queued.delete(row.queued.values().next().value)
      row.closed = false
      row.text = ''
    } else if (event.type === 'assistant/message' && !row.closed) {
      row.text = assistantTextOf(event)?.slice(0, 8000) ?? row.text
    } else if (event.type === 'turn/end') {
      row.closed = true
      row.failed = event.data?.reason?.kind === 'error'
      for (const card of row.cards) {
        if (card.status === 'checking' || card.status === 'pending') card.status = 'cancelled'
      }
      row.timer = setTimeout(() => { if (routes.get(id) === row) routes.delete(id) }, 120000)
      row.timer.unref()
    }
  })

  async function dispatch(turn, context, run) {
    const { sessionId } = turn
    const previous = routes.get(sessionId)
    if (previous && !matches(previous, context)) throw deny()
    if (!context?.gatewayRoute) {
      return run(turn)
    }
    if (!context.caller?.id || context.internal) throw deny()
    if (!previous && !turn.create && ctx.get('agents')?.get(sessionId)?.status === 'running') throw deny()
    const row = previous ?? { owner: context.caller.id, route: context.gatewayRoute, cards: [], queued: new Set() }
    // 在投递前登记，interrupt 可能在投递返回前就切换回合。
    const ticket = Symbol()
    row.queued.add(ticket)
    routes.set(sessionId, row)
    try {
      const result = await run(turn)
      if (result.mode === 'steer' && !row.closed) row.queued.delete(ticket)
      return result
    } catch (error) {
      row.queued.delete(ticket)
      if (!previous && routes.get(sessionId) === row && !row.queued.size) routes.delete(sessionId)
      throw error
    }
  }

  function ask(request, card, next) {
    const sessionId = request.agent?.session?.id
    const row = routes.get(sessionId)
    if (!row || row.closed || request.signal.aborted) return next()
    const question = request.questions[0]
    row.cards.push(card)
    if (row.cards.length > 16) row.cards.shift()
    return new Promise((resolve, reject) => {
      const abort = () => finish(undefined, request.signal.reason)
      function finish(answer, error) {
        if (!waiting.delete(card.id)) return
        request.signal.removeEventListener('abort', abort)
        if (error) reject(error)
        else resolve(answer)
      }
      waiting.set(card.id, { sessionId, row, card, question, finish })
      request.signal.addEventListener('abort', abort, { once: true })
      Promise.resolve().then(next).then(value => finish(value), () => {
        // 没有 Web 客户端时仍等网关或宿主取消。
      })
    })
  }

  function watch(sessionId, context, progress) {
    const row = routes.get(sessionId)
    if ((row || context?.gatewayRoute) && !matches(row, context)) throw deny()
    return {
      progress(event) {
        if (routes.get(sessionId) !== row || row?.closed) return
        if (row && ['web_fetch', 'web_search'].includes(event.data?.name)) {
          progress?.({ ...event, data: { ...event.data, arguments: '' } })
        } else progress?.(event)
      },
      result(waited) {
        if (routes.get(sessionId) !== row) throw deny()
        if (!row) return waited
        const result = { ...waited, handoffs: row.cards.map(card => ({ ...card, failures: [...card.failures] })) }
        if (row.closed && !row.queued.size && waited.status === 'idle') {
          result.status = row.failed ? 'error' : 'completed'
          result.text = row.text ?? ''
        }
        return result
      },
    }
  }

  function answer(args, context) {
    const entry = waiting.get(args.requestId)
    if (!entry || !matches(entry.row, context) || routes.get(entry.sessionId) !== entry.row
        || entry.row.closed || Date.now() >= entry.card.expiresAt) throw deny()
    const { question, sessionId } = entry
    const item = args.answers?.[0]
    if (!Array.isArray(args.answers) || args.answers.length !== 1 || item?.id !== question.id
        || !Array.isArray(item.selected) || item.selected.length !== 1 || item.custom != null
        || !question.options.some(option => option.label === item.selected[0])) throw deny()
    entry.finish({ answers: [{ id: question.id, selected: item.selected }] })
    const payload = { sessionId, requestId: args.requestId, kind: 'browseros' }
    return { text: JSON.stringify(payload), structuredContent: payload }
  }

  return { dispatch, ask, watch, answer }
}
