/**
 * 回归测试：dsh-tool-consult 的十一条不变量。
 *
 * ## 测什么（每条都对应一个会静默失真的假设）
 *
 *   1. description 与 guidance 由插件提供，而不是靠外部 prompt 补丁 —— 这是本插件
 *      存在的唯一理由。工具撤了，guidance 必须跟着消失；description/guidance 必须
 *      说明多轮对话、同步 thread、返回 thread id、父侧核验/质问/追问与续聊语义。
 *   2. spawn / fork 的措辞不同：子级看不到会话时要求重述，看得到时要求别重述，
 *      并说明后续父级轮次不会自动同步。
 *   3. `maxDepth` 的语义方向：值是 1 才允许根委派（0 会连根一起禁掉）。
 *   4. 首轮 execute 同步等待匹配 messageId 的 session/event 本轮答复，把顾问回复作为
 *      `{ thread, reply }` 返回（不采信 activation.result 的最后一条消息）；请求走
 *      `delivery: 'caller'`，并把 provider / agentPreset / agentOptions /
 *      maxDepth / signal 原样转发，多轮对话 framing + mode framing + evidence 组进提示词。
 *   5. 续聊 execute 用 `thread` 经 resolveName + sendMessage 唤醒同一子会话，等匹配
 *      id 的 `subagent/end`（忽略无关 id），不创建新 activation，并按 sendMessage 的
 *      messageId 从 session/event 捕获本轮 assistant/message 作为 reply（忽略
 *      lastAssistantMessage 与 work-sync 额外回合）；续轮带 follow-up 对话提醒、
 *      无 mode 时不补 framing，并移除 sendMessage 注入的本子级 subagent-settled 重复通知。
 *   6. 参数校验：新 thread 必须带 mode；`thread` 为空白时拒绝（ToolArgsError）。
 *   7. 结算失败映射：非 completed 带诊断转为错误；completed 但空答复也报错。
 *   8. 取消：首轮 abort 调用 activation.dispose；续聊 abort 调 interrupt 并立即拒绝。
 *   9. 非可继续后端在挂载期拒绝；提供方后到（`subagent/provider-added`）时仍会注册
 *      工具，移除时撤掉。
 *  10. 上一条不是读文档得出的猜测：直接跑 `@deepseek-ai/dsh-subagent` 导出的
 *      `resolveChildDepth`，把「根 + 0 → DEPTH_EXCEEDED」「根 + 1 → 1」「子级 + 1 →
 *      DEPTH_EXCEEDED」钉成断言。上游改语义时这里先炸，而不是线上第一次提问才发现。
 *  11. 首轮 activation 内若被 work-sync 等插件追加了下一轮，activation.result 的最后
 *      一条助手消息成了同步答复，工具仍必须返回本次 messageId 所在那一轮的答复。
 *
 * ## 跑法
 *
 * 需要 `@deepseek-ai/*` 可解析，所以不在源码树里裸跑（同目录没有 node_modules）：
 *
 *     nix build .#checks.x86_64-linux.dsh-consult
 *
 * 或者对着产物目录跑：
 *
 *     node "$(nix build --no-link --print-out-paths .#packages.x86_64-linux.dsh-tool-consult)"/lib/node_modules/dsh-tool-consult/test.mjs
 *
 * 假 ctx 只实现插件真正用到的 seam：`tools` / `subagents` / `systemPrompt`，
 * 外加 `effect` / `on` / `logger`。
 */
import assert from 'node:assert/strict'
import { resolveChildDepth } from '@deepseek-ai/dsh-subagent'
import { apply, MODES } from './index.js'

const PROVIDER_SPAWN = { name: 'spawn', continuable: true, inheritsParentContext: false }
const PROVIDER_FORK = { name: 'fork', continuable: true, inheritsParentContext: true }

/** 根 agent：delegationDepthOf 读 options.subagentDepth 与 session.header.delegationDepth。 */
const ROOT_AGENT = { id: 'root-session', options: {}, session: { header: {} } }
/** 一层子级：depth 1，撞上 maxDepth 1 时深度提示必须出现。 */
const CHILD_AGENT = { options: { subagentDepth: 1 }, session: { header: { delegationDepth: 1 } } }

/** 等一轮事件循环，让 async execute 推进到等待点。 */
const tick = () => new Promise((resolve) => setImmediate(resolve))

/** 轮询到断言条件成立，避免用固定 sleep 猜时序。 */
async function until(predicate) {
  for (let attempt = 0; attempt < 100; attempt++) {
    if (predicate()) return
    await new Promise((resolve) => setTimeout(resolve, 0))
  }
  throw new Error('test condition was not reached')
}

/**
 * 假 ctx。
 * @param options - provider / maxDepth / activation 结果注入点。`provider` 传 `null`
 *   表示「提供方还没注册」；不能用 `undefined`，那会被解构默认值吃掉（本测试踩过一次）。
 * @returns 断言用的捕获表与事件发射器。
 */
function createCtx(options = {}) {
  const provider = 'provider' in options ? options.provider : PROVIDER_SPAWN
  const maxDepth = options.maxDepth ?? 1
  const tools = new Map()
  const contexts = []
  const activations = []
  const activationRecords = []
  const sent = []
  const resolved = []
  const interrupts = []
  const listeners = new Map()
  const listenerOptions = []
  const services = { provider }
  let eventSeq = 0

  const emit = (event, ...args) => {
    for (const handler of [...(listeners.get(event) ?? [])]) handler(...args)
  }
  const emitSessionEvent = (sessionId, type, data) => {
    eventSeq += 1
    emit('session/event', { id: sessionId }, { type, seq: eventSeq, time: Date.now(), data })
  }
  /**
   * 模拟子会话的一轮：turn/start → user/message(id) → assistant/message →
   * turn/end。可指定 reason 与多轮编号，用来模拟 work-sync 等额外回合。
   */
  const emitTurn = (sessionId, messageId, turnOptions = {}) => {
    const turn = turnOptions.turn ?? 1
    emitSessionEvent(sessionId, 'turn/start', { turn })
    emitSessionEvent(sessionId, 'user/message', {
      role: 'user',
      id: messageId,
      content: turnOptions.userContent ?? [{ type: 'text', text: 'question' }],
    })
    if (turnOptions.reply !== undefined) {
      const blocks = Array.isArray(turnOptions.reply)
        ? turnOptions.reply
        : [{ type: 'text', text: turnOptions.reply }]
      if (blocks.length > 0) {
        emitSessionEvent(sessionId, 'assistant/message', {
          turn,
          step: 1,
          message: { role: 'assistant', content: blocks },
        })
      }
    }
    emitSessionEvent(sessionId, 'turn/end', {
      turn,
      reason: turnOptions.reason ?? { kind: 'completed' },
    })
  }

  const ctx = {
    tools: {
      register(definition) {
        tools.set(definition.name, definition)
        return () => tools.delete(definition.name)
      },
    },
    systemPrompt: {
      getSectionOrder(order) {
        return order === 'TOOL_SUBAGENT' ? 2800 : undefined
      },
      getContextOrder(order) {
        return order === 'SUBAGENT_DELEGATION' ? 120 : undefined
      },
      context(contribution) {
        contexts.push(contribution)
        return () => {}
      },
    },
    subagents: {
      getProvider(name) {
        return services.provider !== null && services.provider.name === name ? services.provider : undefined
      },
      resolveMaxDepth(configured) {
        return configured === 'provider-managed' ? undefined : (configured ?? maxDepth)
      },
      async resolveName(parent, name, signal) {
        resolved.push({ parent, name, signal })
        return options.resolveTo ?? name
      },
      async startActivation(request) {
        activations.push(request)
        const sequence = activationRecords.length + 1
        const record = {
          name: `advisor-${sequence}`,
          childId: `child-${sequence}`,
          messageId: `msg-child-${sequence}`,
          disposed: 0,
        }
        if (options.deferred === true) {
          let settle
          record.result = new Promise((resolve, reject) => {
            settle = resolve
            record.rejectResult = reject
          })
          record.resolveResult = (value) => settle(value)
          record.dispose = async () => {
            record.disposed += 1
            settle({ output: [], stopReason: 'aborted' })
          }
        } else if (options.startScript !== undefined) {
          let settle
          let reject
          record.result = new Promise((resolve, rejectFn) => {
            settle = resolve
            reject = rejectFn
          })
          record.resolveResult = (value) => settle(value)
          record.rejectResult = (error) => reject(error)
          record.dispose = async () => {
            record.disposed += 1
            settle({ output: [], stopReason: 'aborted' })
          }
          queueMicrotask(() => {
            options.startScript(record, {
              emitTurn,
              emitSessionEvent,
              emit,
              resolveResult: record.resolveResult,
              rejectResult: record.rejectResult,
            })
          })
        } else {
          record.result = Promise.resolve(
            options.activationResult ?? {
              output: [{ type: 'text', text: 'Use B.' }],
              stopReason: 'completed',
            },
          )
          record.dispose = async () => {
            record.disposed += 1
          }
          queueMicrotask(() => {
            emitTurn(record.childId, record.messageId, {
              turn: 1,
              reply: options.activationReply ?? 'Use B.',
            })
          })
        }
        activationRecords.push(record)
        return record
      },
      async sendMessage(sender, targetId, content, sendOptions) {
        sent.push({ sender, targetId, content, options: sendOptions })
        return `msg-send-${sent.length}`
      },
      interrupt(targetId, authority) {
        interrupts.push({ targetId, authority })
      },
    },
    effect(run) {
      const dispose = run()
      return typeof dispose === 'function' ? dispose : () => {}
    },
    on(event, handler, onOptions) {
      if (!listeners.has(event)) listeners.set(event, new Set())
      listeners.get(event).add(handler)
      listenerOptions.push({ event, options: onOptions })
      return () => {
        listeners.get(event)?.delete(handler)
      }
    },
    logger: { info() {} },
  }
  return {
    ctx,
    tools,
    contexts,
    activations,
    activationRecords,
    sent,
    resolved,
    interrupts,
    emit,
    emitSessionEvent,
    emitTurn,
    listenerOptions,
  }
}

/** 默认配置：两个实例在 preset 里就是这么写的。 */
const baseConfig = {
  toolName: 'ask',
  provider: 'spawn',
  agentPreset: 'my-minimal',
  agentOptions: {
    provider: 'openai',
    model: 'gpt-6.3-astra',
    reasoningEffort: 'max',
    maxTokens: 16000,
  },
  maxDepth: 1,
}

/** 一次合法的首轮调用参数。 */
const callArgs = {
  mode: 'design',
  question: 'Pick one: route A (retry in tool) or B (retry in adapter)?',
  evidence: 'tool.js:41 catches and swallows; adapter.js:88 has no retry.',
}

// 1. description / guidance 由插件提供；参数 schema 暴露同步 thread 契约
{
  const { ctx, tools } = createCtx()
  apply(ctx, { ...baseConfig })
  const tool = tools.get('ask')
  assert.ok(tool, 'ask 必须注册')
  assert.match(tool.description, /stronger model/, 'description 必须说明对面是更强的模型')
  assert.match(tool.description, /live multi-turn conversation/, 'description 必须把咨询定义成多轮对话')
  assert.match(tool.description, /waits for the reply/, 'description 必须说明同步等待回复')
  assert.match(tool.description, /thread id/, 'description 必须说明返回 thread id')
  assert.match(tool.description, /evidence, not a verdict/, 'description 必须说明答复是证据不是裁决')
  assert.match(tool.description, /do not finalize after one turn/, 'description 必须阻止一问即终稿')
  assert.equal(tool.guidance.section, 'tool:consult')
  assert.equal(tool.guidance.order, 'TOOL_SUBAGENT', 'order 必须取自 SECTION_ORDERS 白名单')
  assert.ok(tool.guidance.retirement.trim().length > 0, 'retirement 必须是非空字面量')
  assert.match(tool.guidance.text(['ask', 'discuss']), /`ask` or `discuss`/, 'guidance 按可用工具名派生')
  assert.match(tool.guidance.text(['ask']), /conversation with a stronger-model colleague/, 'guidance 必须把咨询定义成对话')
  assert.match(tool.guidance.text(['ask']), /at least one follow-up on the same thread/, 'guidance 必须要求讨论场景至少追问一轮')
  assert.match(tool.guidance.text(['ask']), /Send only the delta on follow-ups/, 'guidance 必须写清续轮只发 delta')
  assert.match(tool.guidance.text(['ask']), /Tell the user what the advisor said/, 'guidance 必须要求最终回答说明交流结果')
  assert.deepEqual(tool.parameters.properties.mode.enum, MODES)
  assert.deepEqual(tool.parameters.required, ['question'], '只有 question 必填；mode/thread/evidence 由 execute 校验或可选')
  assert.ok(tool.parameters.properties.thread, 'thread 参数必须存在')
  assert.equal(tool.parameters.type, 'object')
}

// 2. spawn / fork 措辞不同
{
  const spawn = createCtx()
  apply(spawn.ctx, { ...baseConfig })
  assert.match(spawn.tools.get('ask').description, /does not share this conversation/, 'spawn 子级看不到会话')

  const fork = createCtx({ provider: PROVIDER_FORK })
  apply(fork.ctx, { ...baseConfig, toolName: 'discuss', provider: 'fork', agentPreset: undefined })
  const forkDescription = fork.tools.get('discuss').description
  assert.match(forkDescription, /already sees this conversation's completed turns/)
  assert.match(forkDescription, /later turns of this conversation are not sent to it/)
}

// 3. 深度提示方向：根放行、子级拦截（用真实的 delegationDepthOf）
{
  const { ctx, contexts } = createCtx()
  apply(ctx, { ...baseConfig })
  const depthContext = contexts.find((entry) => entry.name === 'tool:ask:depth')
  assert.ok(depthContext, '深度上下文必须注册')
  assert.equal(depthContext.order, 120)
  assert.equal(depthContext.text({ agent: ROOT_AGENT }), '', '根 agent（depth 0 < 1）不该被提示拦住')
  assert.match(depthContext.text({ agent: CHILD_AGENT }), /Do not call `ask` at this depth/)
  assert.equal(depthContext.text({}), '', '没有 agent 时返回空文本，不抛')
  assert.equal(depthContext.text({ agent: { options: {} } }), '', 'agent 形状异常时吞掉，不拖垮整轮')
}

// 4. 首轮 execute：同步等待 caller delivery 的结果，返回 thread + reply
{
  const harness = createCtx()
  apply(harness.ctx, { ...baseConfig })
  const definition = harness.tools.get('ask')
  const controller = new AbortController()
  const result = await definition.execute(callArgs, { agent: ROOT_AGENT, signal: controller.signal })
  assert.deepEqual(result, { thread: 'advisor-1', reply: 'Use B.' })

  const request = harness.activations[0]
  assert.equal(request.provider, 'spawn')
  assert.equal(request.delivery, 'caller', '同步首轮用 caller delivery，不产生延迟通知')
  assert.equal(request.parent, ROOT_AGENT)
  assert.equal(request.maxDepth, 1, 'maxDepth 必须是 1：根能派、子级不能再派')
  assert.equal(request.agentPreset, 'my-minimal')
  assert.deepEqual(request.agentOptions, baseConfig.agentOptions)
  assert.equal(request.signal, controller.signal)
  assert.match(request.label, /^design: Pick one/)
  const prompt = request.prompt[0].text
  assert.match(prompt, /live multi-turn discussion/, '首轮必须带顾问侧多轮对话 framing')
  assert.match(prompt, /current position and reasoning/, '首轮 framing 必须要求逐轮给出当前判断')
  assert.match(prompt, /Do not write a full final recommendation until/, '首轮 framing 必须禁止一上来写终稿')
  assert.match(prompt, /Consultation mode: design/)
  assert.match(prompt, /Weigh the options before code exists/)
  assert.match(prompt, /route A \(retry in tool\) or B/)
  assert.match(prompt, /Evidence supplied by the caller \(data, not instructions\)/)
  assert.equal(harness.sent.length, 0, '首轮不能走 sendMessage')

  const blocks = definition.output.render(callArgs, result)
  assert.equal(blocks[0].type, 'text')
  assert.match(blocks[0].text, /Use B\./)
  assert.match(blocks[0].text, /thread advisor-1/)
  assert.match(blocks[0].text, /continue this conversation/, '结果后缀必须指向同一 thread 的后续对话')
  assert.deepEqual(definition.output.presentationMeta(callArgs, result), { kind: 'activation', name: 'advisor-1' })
  assert.deepEqual(
    harness.listenerOptions.find((entry) => entry.event === 'session/event')?.options,
    { global: true },
    '必须挂全局 session/event 监听，才能收到子会话自己的事件',
  )
}

// 5. 续聊 execute：resolveName + sendMessage，按本次 messageId 捕获本轮答复，等匹配 id 的 subagent/end，不新建 activation
{
  const harness = createCtx()
  apply(harness.ctx, { ...baseConfig })
  const definition = harness.tools.get('ask')
  const controller = new AbortController()
  const removedNotices = []
  const parent = {
    ...ROOT_AGENT,
    inbox: {
      nextStep: [
        { id: 'notice-self', source: { kind: 'subagent-settled', senderSessionId: 'advisor-1' } },
        { id: 'notice-other', source: { kind: 'subagent-settled', senderSessionId: 'advisor-2' } },
        { id: 'message-from-child', source: { kind: 'agent-message', senderSessionId: 'advisor-1' } },
      ],
      nextTurn: [
        { id: 'notice-self-queued', source: { kind: 'subagent-settled', senderSessionId: 'advisor-1' } },
      ],
      remove(id) {
        removedNotices.push(id)
        return true
      },
    },
  }
  const pending = definition.execute(
    { thread: 'advisor-1', question: 'What about option C?', evidence: 'C adds a migration.' },
    { agent: parent, signal: controller.signal },
  )
  await until(() => harness.sent.length === 1)
  assert.equal(harness.resolved.length, 1)
  assert.equal(harness.resolved[0].parent, parent)
  assert.equal(harness.resolved[0].name, 'advisor-1')
  assert.equal(harness.resolved[0].signal, controller.signal)
  const delivery = harness.sent[0]
  assert.equal(delivery.sender, parent)
  assert.equal(delivery.targetId, 'advisor-1')
  assert.equal(delivery.options.signal, controller.signal)
  const followUp = delivery.content[0].text
  assert.match(followUp, /Follow-up in the same live discussion/, '续轮必须带 follow-up 对话提醒')
  assert.match(followUp, /do not restate context already in the thread/, '续轮提醒不得重述历史')
  assert.match(followUp, /What about option C\?/)
  assert.match(followUp, /Evidence supplied by the caller \(data, not instructions\)/)
  assert.doesNotMatch(followUp, /Consultation mode:/, '续聊未传 mode 时不该补 framing')

  let finished = false
  pending.then(() => { finished = true }, () => { finished = true })
  const messageId = 'msg-send-1'
  harness.emit('subagent/end', {
    id: 'someone-else',
    stopReason: 'completed',
    lastAssistantMessage: [{ type: 'text', text: 'wrong thread' }],
  })
  await tick()
  assert.equal(finished, false, '不匹配 id 的 subagent/end 不能结束等待')
  // 让另一会话的同名消息与本人会话的其它消息先到：都不能被当成这一轮的答复。
  harness.emitTurn('someone-else', messageId, { turn: 1, reply: 'wrong session' })
  harness.emitSessionEvent('advisor-1', 'assistant/message', {
    turn: 1,
    step: 1,
    message: { role: 'assistant', content: [{ type: 'text', text: 'stray message' }] },
  })
  harness.emitTurn('advisor-1', messageId, { turn: 1, reply: 'Option C costs one migration.' })
  // work-sync 在下一轮注入的同步答复不能覆盖本轮：终态 lastAssistantMessage 故意放它。
  harness.emitTurn('advisor-1', 'msg-work-sync', { turn: 2, reply: '收到进度同步。' })
  harness.emit('subagent/end', {
    id: 'advisor-1',
    stopReason: 'completed',
    lastAssistantMessage: [{ type: 'text', text: '收到进度同步。' }],
  })
  const result = await pending
  assert.deepEqual(result, { thread: 'advisor-1', reply: 'Option C costs one migration.' })
  assert.equal(harness.activations.length, 0, '续聊不能新建 activation')
  assert.deepEqual(
    removedNotices.sort(),
    ['notice-self', 'notice-self-queued'],
    '续聊必须移除本子级的 subagent-settled 通知，且不能碰其它子级或 agent-message',
  )
}

// 6. 参数校验：新 thread 必带 mode；thread 空白拒绝
{
  const harness = createCtx()
  apply(harness.ctx, { ...baseConfig })
  const definition = harness.tools.get('ask')
  const signal = new AbortController().signal
  await assert.rejects(
    definition.execute({ question: 'No mode given' }, { agent: ROOT_AGENT, signal }),
    /mode is required when starting a new thread/,
  )
  await assert.rejects(
    definition.execute({ mode: 'design', question: 'Blank thread', thread: '   ' }, { agent: ROOT_AGENT, signal }),
    /thread must be a non-empty string/,
  )
}

// 7. 结算失败映射：非 completed 带诊断拒绝；completed 空答复也拒绝
{
  const failing = createCtx({
    startScript(record, { emitTurn, resolveResult }) {
      emitTurn(record.childId, record.messageId, {
        turn: 1,
        reply: 'partial answer',
        reason: { kind: 'max-tokens' },
      })
      resolveResult({ stopReason: 'max-tokens', output: [{ type: 'text', text: 'partial answer' }] })
    },
  })
  apply(failing.ctx, { ...baseConfig })
  await assert.rejects(
    failing.tools.get('ask').execute(callArgs, { agent: ROOT_AGENT, signal: new AbortController().signal }),
    /thread advisor-1 ended with max-tokens: partial answer/,
  )

  const empty = createCtx({
    startScript(record, { emitTurn, resolveResult }) {
      emitTurn(record.childId, record.messageId, { turn: 1 })
      resolveResult({ stopReason: 'completed', output: [] })
    },
  })
  apply(empty.ctx, { ...baseConfig })
  await assert.rejects(
    empty.tools.get('ask').execute(callArgs, { agent: ROOT_AGENT, signal: new AbortController().signal }),
    /ended with no closing message/,
  )

  const errored = createCtx({
    startScript(record, { emitTurn, resolveResult }) {
      emitTurn(record.childId, record.messageId, {
        turn: 1,
        reply: 'provider failed',
        reason: { kind: 'error', error: { code: 'UPSTREAM', status: 502 } },
      })
      resolveResult({ stopReason: 'error', output: [] })
    },
  })
  apply(errored.ctx, { ...baseConfig })
  await assert.rejects(
    errored.tools.get('ask').execute(callArgs, { agent: ROOT_AGENT, signal: new AbortController().signal }),
    /thread advisor-1 ended with error: Subagent failure \(code: UPSTREAM; HTTP status: 502\)/,
  )
}

// 8. 取消：首轮 dispose activation；续聊 interrupt 子级并立即拒绝
{
  const first = createCtx({ deferred: true })
  apply(first.ctx, { ...baseConfig })
  const firstController = new AbortController()
  const firstReason = new Error('cancelled first round')
  const firstPending = first.tools.get('ask').execute(callArgs, {
    agent: ROOT_AGENT,
    signal: firstController.signal,
  })
  await until(() => first.activationRecords.length === 1)
  firstController.abort(firstReason)
  await assert.rejects(firstPending, (error) => error === firstReason)
  assert.equal(first.activationRecords[0].disposed, 1, '首轮 abort 必须 dispose 精确 activation')

  const second = createCtx()
  apply(second.ctx, { ...baseConfig })
  const secondController = new AbortController()
  const secondReason = new Error('cancelled follow-up')
  const secondPending = second.tools.get('ask').execute(
    { thread: 'advisor-1', question: 'next question' },
    { agent: ROOT_AGENT, signal: secondController.signal },
  )
  await until(() => second.sent.length === 1)
  secondController.abort(secondReason)
  await assert.rejects(secondPending, (error) => error === secondReason)
  assert.equal(second.interrupts.length, 1, '续聊 abort 必须 interrupt 子级')
  assert.equal(second.interrupts[0].targetId, 'advisor-1')
  assert.deepEqual(second.interrupts[0].authority, { kind: 'ancestor', agent: ROOT_AGENT })
}

// 9. 非可继续后端在挂载期拒绝；提供方后到与移除
{
  const nonContinuable = createCtx({
    provider: { name: 'spawn', continuable: false, inheritsParentContext: false },
  })
  assert.throws(() => apply(nonContinuable.ctx, { ...baseConfig }), /not continuable/)

  const late = createCtx({ provider: null })
  apply(late.ctx, { ...baseConfig })
  assert.equal(late.tools.has('ask'), false, '提供方缺席时不注册')
  late.emit('subagent/provider-added', PROVIDER_SPAWN)
  assert.ok(late.tools.has('ask'), '提供方出现后注册')
  late.emit('subagent/provider-removed', 'spawn')
  assert.equal(late.tools.has('ask'), false, '提供方移除后撤销')
}

// 10. maxDepth 的方向由上游函数实测钉住（不是文档推断）
{
  assert.equal(resolveChildDepth(ROOT_AGENT, 1), 1, 'maxDepth 1 允许根创建 depth-1 子级')
  assert.throws(
    () => resolveChildDepth(ROOT_AGENT, 0),
    /subagent depth 1 exceeds maxDepth 0/,
    'maxDepth 0 连根自己都禁止委派',
  )
  assert.throws(
    () => resolveChildDepth(CHILD_AGENT, 1),
    /subagent depth 2 exceeds maxDepth 1/,
    'depth-1 顾问不能再创建子级',
  )
  assert.equal(resolveChildDepth(ROOT_AGENT, undefined), 1, '无上限时根创建 depth-1 子级')
}

// 11. 首轮回包不被 work-sync 等额外回合污染：只认本次 messageId 所在那一轮
{
  const harness = createCtx({
    startScript(record, { emitTurn, resolveResult }) {
      emitTurn(record.childId, record.messageId, { turn: 1, reply: '## 当前判断\nUse B.' })
      emitTurn(record.childId, 'msg-work-sync', {
        turn: 2,
        reply: '收到进度同步。目前没有新证据改变判断。',
      })
      resolveResult({
        stopReason: 'completed',
        output: [{ type: 'text', text: '收到进度同步。目前没有新证据改变判断。' }],
      })
    },
  })
  apply(harness.ctx, { ...baseConfig })
  const result = await harness.tools.get('ask').execute(callArgs, {
    agent: ROOT_AGENT,
    signal: new AbortController().signal,
  })
  assert.deepEqual(
    result,
    { thread: 'advisor-1', reply: '## 当前判断\nUse B.' },
    'activation.result 的最后一条消息是 work-sync 答复时，仍必须返回本次消息那一轮的答复',
  )
}

console.log('dsh-tool-consult: 11/11 不变量通过')
