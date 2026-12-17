// Pi owns the worker loop and all three consolidation stages. DSH supplies
// the active branch, model routing, local persistence and turn boundaries.
import { randomUUID } from "node:crypto";
import {
  Runtime, runConsolidationPipeline, anyStageDue, getCurrentSystemPrompt, getCurrentTools,
  BlockAssembler, createToolResultMessage,
  createAssistantMessageEventStream, modelKey, cooldownDurationMs,
} from "./core/om-upstream.js";
import { classifyCooldownCause } from "./core/recall.js";
import { toPiMessagesFromEvents } from "./to-pi.js";
import { candidateModels, isCooledDown, journalEntries } from "./core/om-core.js";
import { loadConfig, loadLedger, loadPending, savePending, saveLedger, flushPending, mergePending } from "./om-store.js";

const name = "blackhole-om";
const inject = ["sessions", "llm"];

// A worker has exactly its private Pi tool. Reuse DSH assistant blocks on
// subsequent turns, including reasoning and provider-specific replay state.
function streamBridge(ctx, sessionId, runtime, ledger) {
  const replies = new Map();
  const totals = {};
  return (model, transcript, options) => {
    const stream = createAssistantMessageEventStream();
    const message = {
      role: "assistant", content: [], api: model.api, provider: model.provider, model: model.id,
      timestamp: Date.now(), stopReason: "stop",
      usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0,
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
    };
    const stage = runtime.consolidationPhase;
    const stats = totals[stage] ??= { calls: 0, failedCalls: 0, modelsTried: [], input: 0, output: 0,
      cacheRead: 0, cacheWrite: 0, durationMs: 0 };
    ledger.workers[stage] = stats;
    stats.calls++;
    stats.model = modelKey(model);
    if (!stats.modelsTried.includes(stats.model)) stats.modelsTried.push(stats.model);

    async function dispatch() {
      const tools = getCurrentTools(transcript.messages).map(({ name, description, parameters }) => ({ name, description, parameters }));
      if (tools.length !== 1) throw new Error("Expected one private memory tool");
      const messages = transcript.messages.filter(m => m.role !== "system").map(m => {
        if (m.role === "user") return { role: "user", content: m.content };
        if (m.role === "toolResult") return createToolResultMessage({
          callId: m.toolCallId, isError: !!m.isError, content: m.content });
        const reply = replies.get(m.dshReplyId);
        if (!reply) throw new Error("Missing memory tool call history");
        return reply;
      });
      const request = { provider: model.provider, model: model.id, sessionId,
        system: getCurrentSystemPrompt(transcript.messages), tools, messages,
        maxTokens: options.maxTokens, signal: options.signal };
      if (options.reasoning && model.efforts?.includes(options.reasoning)) request.reasoningEffort = options.reasoning;
      const assembler = new BlockAssembler();
      let finish;
      stream.push({ type: "start", partial: message });
      for await (const chunk of ctx.llm.stream(request)) {
        assembler.push(chunk);
        if (chunk.type === "usage") {
          for (const key of ["input", "output", "cacheRead", "cacheWrite"]) {
            message.usage[key] = chunk.usage[`${key}Tokens`] ?? 0;
          }
        }
        if (chunk.type === "finish") { finish = chunk; break; }
      }
      options.signal?.throwIfAborted();
      if (finish?.reason?.failure) throw finish.reason.failure;
      const reason = finish?.reason?.kind;
      if (!["stop", "tool-calls", "max-tokens"].includes(reason)) throw new Error("Incomplete DSH worker stream");
      const id = randomUUID();
      message.dshReplyId = id;
      const reply = assembler.message({ provider: model.provider, model: model.id,
        ...(assembler.replayState ? { replayState: assembler.replayState } : {}) });
      replies.set(id, reply);
      for (const block of reply.content) {
        const contentIndex = message.content.length;
        const event = { contentIndex, partial: message };
        if (block.type === "tool-call") {
          const toolCall = { type: "toolCall", id: block.id, name: block.name, arguments: JSON.parse(block.arguments) };
          message.content.push(toolCall);
          stream.push({ ...event, type: "toolcall_start", id: block.id, toolName: block.name });
          stream.push({ ...event, type: "toolcall_delta", delta: block.arguments });
          stream.push({ ...event, type: "toolcall_end", toolCall });
        } else if (block.type === "text") {
          message.content.push({ type: "text", text: block.text });
          stream.push({ ...event, type: "text_start" });
          stream.push({ ...event, type: "text_delta", delta: block.text });
          stream.push({ ...event, type: "text_end", content: block.text });
        }
      }
      message.stopReason = reason === "tool-calls" ? "toolUse" : reason === "max-tokens" ? "length" : "stop";
    }
    void dispatch().catch(error => {
      stats.failedCalls++;
      message.stopReason = options.signal?.aborted ? "aborted" : "error";
      message.errorMessage = error?.message ?? String(error);
    }).finally(() => {
      stats.durationMs += Date.now() - message.timestamp;
      for (const key of ["input", "output", "cacheRead", "cacheWrite"]) {
        stats[key] += message.usage[key];
        message.usage.totalTokens += message.usage[key];
      }
      const reason = message.stopReason;
      stream.push(reason === "error" || reason === "aborted" ? { type: "error", reason, error: message }
        : { type: "done", reason, message });
      stream.end();
    });
    return stream;
  };
}

class DshRuntime extends Runtime {
  constructor(ctx, sessionId, cfg, ledger) {
    super();
    this.startSession(sessionId);
    this.ctx = ctx;
    this.ledger = ledger;
    // Manual mode uses the same pipeline on an unpublished journal delta.
    // Only /blackhole publishes it. Pi's pending directory is never touched.
    Object.assign(this.config, cfg, { compaction: "auto" });
    this.configLoaded = true;
    this.cursors = { ...ledger.progress };
    this.lastConsolidationErrorAt = ledger.lastErrorAt;
  }
  scheduleCursorFlush() {} // persisted atomically with the OM events
  async resolveModel(_, signal) {
    const candidates = candidateModels(this.config, this.consolidationPhase);
    if (this.config.sessionFallback) {
      const selection = this.ctx.get?.("agentDefaultModel")?.currentSelection?.();
      const id = selection?.model ?? selection?.modelId ?? selection?.id;
      if (selection?.provider && id) candidates.push({ provider: selection.provider, id });
    }
    for (const candidate of candidates) {
      const key = modelKey(candidate);
      if (this.failedInCycle.has(key) || this.sizeSkippedInCycle.has(key) || isCooledDown(this.ledger.cooldowns, key)) continue;
      let info;
      try { info = await this.ctx.llm.resolveModelInfo?.(candidate.provider, candidate.id, signal); }
      catch (error) { this.recordRetryableError(candidate, error); continue; }
      const model = { ...candidate, api: "dsh", reasoning: !!info?.reasoning,
        efforts: info?.reasoning?.efforts?.map(e => e.id),
        contextWindow: info?.context?.contextWindow ?? candidate.contextWindow ?? 128000,
        maxTokens: info?.defaultMaxTokens ?? 8192 };
      return { ok: true, source: "candidate", candidateConfig: candidate, model };
    }
    return { ok: false, reason: "No available DSH worker model" };
  }
  recordRetryableError(model, error) {
    if (!model) return;
    this.skipFailedForCycle(model);
    const key = modelKey(model);
    const cause = classifyCooldownCause(error);
    const duration = cooldownDurationMs(model, cause);
    const until = Date.now() + duration;
    if (duration > 0 && until > (this.ledger.cooldowns[key]?.until ?? 0)) this.ledger.cooldowns[key] = { until, cause, reason: cause };
  }
  recordDeterministicError(model, error) { this.recordRetryableError(model, error); }
}

async function consolidate(agent, ctx, force) {
  const cfg = loadConfig();
  if (!cfg.memory || cfg.compaction === "off") return;
  const id = String(agent.id);
  const manual = cfg.compaction === "manual";
  if (!manual) flushPending(id);
  const main = loadLedger(id);
  const pending = manual ? loadPending(id) : undefined;
  const ledger = manual ? mergePending(main, pending) : main;
  if (force) cfg.observeAfterTokens = 1;
  const runtime = new DshRuntime(ctx, id, cfg, ledger);
  if (!force && runtime.isConsolidationRetryGated()) return;
  const rows = toPiMessagesFromEvents(agent.session).filter(row => row.original.source?.kind !== "compact-checkpoint");
  const tip = rows.at(-1)?.seq ?? -1;
  const branch = rows.map(({ seq, message }) => ({ id: String(seq), type: "message", seq, message }));
  branch.push(...journalEntries(ledger));
  branch.sort((a, b) => a.seq - b.seq);
  if (!force && !anyStageDue(branch, runtime)) return;
  const additions = [];
  const pi = { appendEntry(customType, data) {
    const entry = { type: "custom", id: randomUUID(), seq: tip, customType, data };
    branch.push(entry);
    additions.push(entry);
  } };
  const context = { hasUI: false, modelRegistry: { streamSimple: streamBridge(ctx, id, runtime, ledger) },
    sessionManager: { getBranch: () => branch.slice(), getSessionId: () => id } };
  const generation = runtime.captureGeneration(id);
  const owner = active.get(ctx);
  owner?.add(runtime);
  try {
    await runConsolidationPipeline(pi, runtime, context, generation);
    if (!runtime.isGenerationActive(generation)) return;
    const target = manual ? pending : ledger;
    target.journal.push(...additions);
    target.progress = runtime.cursors;
    target.workers = ledger.workers;
    target.cooldowns = ledger.cooldowns;
    target.lastErrorAt = runtime.lastConsolidationErrorAt;
    target.lastError = runtime.lastObserverError ?? runtime.lastReflectorError ?? runtime.lastDropperError;
    if (manual) savePending(id, target);
    else saveLedger(id, target);
  } finally {
    owner?.delete(runtime);
    runtime.dispose();
  }
}

// Serialize per session, including a manual flush arriving mid-turn.
const running = new Map();
const active = new WeakMap();
const disposed = new WeakSet();
function runPipeline(agent, ctx, options = {}) {
  const id = agent?.id;
  if (id == null) return Promise.resolve();
  const previous = running.get(id) ?? Promise.resolve();
  const task = previous.catch(() => {}).then(async () => {
    if (disposed.has(ctx)) return;
    await consolidate(agent, ctx, options.force === true);
    if (options.flush && !disposed.has(ctx)) return flushPending(id);
  }).finally(() => { if (running.get(id) === task) running.delete(id); });
  running.set(id, task);
  return task;
}
async function flushAndRun(agent, ctx) {
  if (agent?.id == null) return { ok: false, text: "No session id." };
  const result = await runPipeline(agent, ctx, { force: true, flush: true });
  if (!result) return { ok: false, text: "Memory worker disposed." };
  return { ok: true, text: `pending flushed -> ledger: ${result.observationsAdded} observation(s) added (${result.observations} total, ${result.reflections} reflections).` };
}
function apply(ctx) {
  ctx.effect(() => {
    const runtimes = new Set();
    active.set(ctx, runtimes);
    return () => {
      disposed.add(ctx);
      for (const runtime of runtimes) runtime.dispose();
    };
  }, "blackhole.workers");
  ctx.on("agent/turn-stopping", ({ agent }) => {
    void runPipeline(agent, ctx).catch(error => console.warn("blackhole memory failed", error.code ?? error.name));
  });
}
export { name, inject, apply, runPipeline, flushAndRun };
