import assert from 'node:assert/strict'
import { createHmac, randomBytes } from 'node:crypto'
import { mkdirSync, mkdtempSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'

const { createBrowserHandoffs } = await import(`${process.argv[2]}/browser-handoff.js`)
const { McpGateway } = await import(`${process.argv[2]}/protocol.js`)
const key = randomBytes(32)
process.env.XDG_RUNTIME_DIR = mkdtempSync(`${tmpdir()}/handoff-test-`)
const dir = `${process.env.XDG_RUNTIME_DIR}/hermes-dsh`
mkdirSync(dir)
writeFileSync(`${dir}/key`, key)
const name = 'dsh_wait_session', args = { sessionId: 'example' }
const route = randomBytes(32).toString('hex'), time = Date.now(), nonce = randomBytes(32).toString('hex')
const mac = createHmac('sha256', key).update(JSON.stringify([route, time, nonce, name, args])).digest('hex')
const params = { name, arguments: args, _meta: { 'local/browser-handoff': { route, time, nonce, mac } } }
const gateway = new McpGateway({ callTool: (_, __, ctx) => ctx.gatewayRoute ?? 'unsigned' })
assert.equal((await gateway.toolsCall({ name, arguments: { gatewayRoute: route } }, {})).content[0].text, 'unsigned')
assert.ok((await gateway.toolsCall({ ...params, name: 'dsh_answer_request' })).isError)
assert.equal((await gateway.toolsCall(params)).content[0].text, route)
assert.ok((await gateway.toolsCall(params)).isError)

let emit
const relay = createBrowserHandoffs({ on(event, listener) { assert.equal(event, 'session/event'); emit = listener } })
const owner = { caller: { id: 'owner' }, gatewayRoute: route }
const unsigned = { caller: owner.caller }
const other = { ...owner, gatewayRoute: 'other' }
const id = 'example', session = { id }, turn = { sessionId: id }
const event = (type, data) => emit(session, { type, data })
const run = async ({ mode = 'queue' }) => ({ mode })
const early = relay.watch(id, unsigned, () => assert.fail('unauthorized progress'))
await relay.dispatch({ ...turn, create: true }, owner, run)
event('turn/start')
early.progress({})
assert.throws(() => early.result({ text: 'private' }))
const watcher = relay.watch(id, owner, event => assert.equal(event.data.arguments, ''))
watcher.progress({ data: { name: 'web_fetch', arguments: 'private' } })
const denyOthers = async () => {
  for (const ctx of [unsigned, other, { ...owner, caller: { id: 'another' } }]) {
    assert.throws(() => relay.watch(id, ctx))
    await assert.rejects(relay.dispatch(turn, ctx, run))
  }
}
await denyOthers()
await relay.dispatch(turn, owner, run)
await relay.dispatch({ ...turn, mode: 'steer' }, owner, run)
await assert.rejects(relay.dispatch(turn, owner, async () => { throw Error('not admitted') }))
await relay.dispatch(turn, owner, run)
for (let i = 0; i < 2; i++) {
  event('turn/end')
  event('turn/start')
}
const ask = (id, signal, next) => relay.ask({ agent: { session }, signal,
  questions: [{ id: 'browseros', options: [{ label: 'done' }] }] },
  { id, status: 'pending', expiresAt: Date.now() + 60000, failures: [] }, next)
const answer = requestId => ({ requestId, answers: [{ id: 'browseros', selected: ['done'] }] })
const stop = new AbortController()
assert.equal(await ask('a', stop.signal, () => 'web'), 'web')
const pending = ask('b', stop.signal, () => Promise.reject(Error('offline')))
assert.equal(watcher.result({ status: 'timedOut' }).handoffs.at(-1).id, 'b')
assert.throws(() => relay.answer(answer('a'), owner))
assert.throws(() => relay.answer(answer('b'), other))
assert.throws(() => relay.answer(answer('b'), unsigned))
assert.throws(() => relay.answer({ requestId: 'b', answers: [] }, owner))
relay.answer(answer('b'), owner)
assert.deepEqual((await pending).answers, answer('b').answers)
assert.throws(() => relay.answer(answer('b'), owner))
const aborted = ask('c', stop.signal, () => Promise.reject(Error('offline')))
stop.abort()
await assert.rejects(aborted)
assert.throws(() => relay.answer(answer('c'), owner))
event('assistant/message', { message: { content: [{ type: 'text', text: 'fast result' }] } })
event('turn/end')
await denyOthers()
assert.equal(watcher.result({ status: 'idle' }).text, 'fast result')
event('turn/start')
assert.throws(() => watcher.result({ status: 'completed' }))
console.log('handoff: signature, replay, origin, queue, early/late watchers, Web race, abort and duplicate answers passed')
