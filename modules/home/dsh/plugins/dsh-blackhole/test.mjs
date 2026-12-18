// 回归测试：观测/反思游标必须在压缩重写 surface 之后继续推进；
// recall 必须从全量事件日志取数、`#N` 恒等于事件 seq、记忆 id 能回放 source 正文；
// 压缩摘要里的 (#N) 必须与 recall 同一编号空间；图片条目必须带 read_image 句柄。
// cleanup 只能清真孤儿（配置与已落盘 session 必须留下）；recall 只索引内容型
// 工具参数（agent 自己的 grep 命令不得命中）；分页必须覆盖全部命中。
// 用法：先 `bash scripts/build.sh`（生成 lib/core/*.js），再 node 本文件。
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const home = fs.mkdtempSync(path.join(os.tmpdir(), "dsh-blackhole-test-"));
process.env.DSH_HOME = home;
fs.mkdirSync(path.join(home, "blackhole"), { recursive: true });
const configPath = path.join(home, "blackhole", "config.json");
const baseConfig = {
  memory: true,
  compaction: "auto",
  sessionFallback: false,
  model: { provider: "test", id: "test-model" },
  observeAfterTokens: 1,
  reflectAfterTokens: 1,
};
fs.writeFileSync(configPath, JSON.stringify(baseConfig, null, 2));

const { runPipeline, flushAndRun } = await import("./lib/om.js");
const { loadLedger, ledgerPath } = await import("./lib/om-store.js");
const { messageSeqIndex, toPiMessagesWithIndices } = await import("./lib/to-pi.js");
const { compile } = await import("./lib/core/compile.js");
const { recallExecute, createImageText } = await import("./lib/recall.js").catch(() => {
  console.error("lib/core/*.js 缺失：先跑 bash scripts/build.sh（需要 esbuild 与 pi-blackhole 源码）");
  process.exit(1);
});

/**
 * A stand-in for one dsh session: an append-only event log plus the live
 * surface. Compaction rewrites the surface only — the log keeps every event,
 * exactly like dsh (which is why the observer reads the log, not the surface).
 */
function makeAgent(id, initialNodes) {
  let events = [...initialNodes];
  const toEvent = (n) => ({ seq: n.seq, message: { role: n.role, content: [{ type: "text", text: n.text }] } });
  return {
    id,
    session: {
      snapshotEvents: () => events.map(toEvent),
      deriveEventMessage: (event) => event.message ?? null,
    },
    /** Simulate a compaction replace: shadowed seqs collapse into one new checkpoint event. */
    compact(removeSeqs, checkpointSeq) {
      events = [
        ...events,
        { seq: checkpointSeq, role: "user", text: "<compacted-summary>checkpoint</compacted-summary>" },
      ];
    },
    append(node) { events = [...events, node]; },
  };
}

let calls = 0;
function workerMock(respond) {
  return { llm: { async *stream(req) {
    const name = req.tools[0].name;
    const text = req.messages[0].content[0].text;
    const args = respond(name, text, req);
    yield { type: 'usage', usage: { inputTokens: 1, cacheReadTokens: 2 } };
    if (args instanceof Error) { yield {type:'finish',reason:{kind:'error',failure:args}}; return; }
    const block = typeof args === 'string' ? {type:'text',text:args}
      : {type:'tool-call',id:`call-${req.messages.length}`,name,arguments:JSON.stringify(args)};
    yield { type: 'block-end', index: 0, block };
    yield { type: 'finish', reason: { kind: block.type === 'text' ? 'stop' : 'tool-calls' } };
  } } };
}
function observation(seq, content = 'fact') {
  return { complete: true, observations: [{ content, relevance:'high', sourceEntryIds:[String(seq)] }] };
}
const ctx = workerMock((name, text) => {
  calls++;
  if (name === 'record_observations') return observation([...text.matchAll(/Source entry id: (\d+)/g)].at(-1)[1], `fact ${calls}`);
  if (name === 'record_reflections') return { complete:true, reflections:[{content:`rule ${calls}`,
    supportingObservationIds:[text.match(/[a-f0-9]{12}/)[0]]}] };
  return 'nothing to prune';
});

// ── 1) 首轮观察：覆盖整个 surface，游标落到最后一个 seq ──────────────────────
const agent = makeAgent("session-cursor-test", [
  { seq: 1, role: "user", text: "把阈值改成 0.4" },
  { seq: 2, role: "assistant", text: "改好了" },
  { seq: 3, role: "user", text: "再跑一遍测试" },
  { seq: 4, role: "assistant", text: "测试通过" },
  { seq: 5, role: "user", text: "提交吧" },
  { seq: 6, role: "assistant", text: "已提交" },
]);
await runPipeline(agent, ctx);
let ledger = loadLedger(agent.id);
assert.equal(ledger.observations.length, 1, "first observation recorded");
assert.equal(ledger.progress.observer?.entryId, "6", "observer cursor advanced to the newest seq");
console.log("ok 1: 首轮观察覆盖到 seq 6");

// ── 2) 压缩把 surface 从 6 项缩到 2 项：游标必须继续推进 ─────────────────────
// 旧的下标游标（=5）在这里会永久卡住：压缩后数组只剩 2 项，index > 5 永远为空。
agent.compact([1, 2, 3, 4, 5], 100);
await runPipeline(agent, ctx);
ledger = loadLedger(agent.id);
assert.equal(ledger.observations.length, 2, "checkpoint observed after compaction");
assert.equal(ledger.progress.observer?.entryId, "100", "cursor moved to the checkpoint seq");
agent.append({ seq: 101, role: "user", text: "继续" });
await runPipeline(agent, ctx);
ledger = loadLedger(agent.id);
assert.equal(ledger.observations.length, 3, "new material after the checkpoint observed");
assert.equal(ledger.progress.observer?.entryId, "101", "cursor kept advancing after compaction");
console.log("ok 2: 压缩后 checkpoint 与新消息都被观察（seq 100 → 101）");

// ── 3) flush 不再把游标清回起点 ─────────────────────────────────────────────
const beforeFlush = loadLedger(agent.id).progress.observer?.entryId;
await flushAndRun(agent, ctx);
assert.equal(loadLedger(agent.id).progress.observer?.entryId, beforeFlush, "flush keeps the observer cursor");
console.log("ok 3: /blackhole flush 后游标保持", beforeFlush);

// ── 4) reflector：dropper 丢掉旧观察后，新观察仍会被反思 ──────────────────────
// 旧的下标游标建在"过滤掉 dropped"的数组上，A 被丢弃后位置前移，紧跟的新观察
// 会被 slice(cursor+1) 永久跳过。
const id = "session-reflector-test";
fs.writeFileSync(ledgerPath(id), JSON.stringify({
  version: 1,
  observations: [
    { id: "aaaaaaaaaaaa", timestamp: "2026-09-24 17:00", relevance: "low", content: "A", source: "t", sourceEntryIds: [], status: "dropped" },
    { id: "bbbbbbbbbbbb", timestamp: "2026-09-24 17:01", relevance: "low", content: "B", source: "t", sourceEntryIds: [], status: "active" },
    { id: "cccccccccccc", timestamp: "2026-09-24 17:02", relevance: "low", content: "C", source: "t", sourceEntryIds: [], status: "active" },
    { id: "dddddddddddd", timestamp: "2026-09-24 17:03", relevance: "low", content: "D", source: "t", sourceEntryIds: [], status: "active" },
  ],
  reflections: [],
  cursors: { observerSeq: 0, reflectorId: "dddddddddddd" },
  cooldowns: {},
}, null, 2));
const reflectorAgent = makeAgent(id, [{seq:8,role:"user",text:"new fact"}]);
await runPipeline(reflectorAgent, ctx);
const after = loadLedger(id);
assert.equal(after.reflections.length, 1);
assert.equal(after.progress.reflector.entryId, "8");
assert.equal(after.observations[0].status, "dropped");
assert.ok(after.reflections[0].supportingObservationIds.includes(after.observations.at(-1).id));
console.log("ok 4: legacy dropped facts preserved, new observation reflected");

// ── 5) 观察门控：未攒够 observeAfterTokens 不打模型，攒够后只打一次 ─────────────
// 与 pi 的 anyStageDue 对齐。门控只看 surface 上未观察原文的 token，不看轮数。
const gateId = "session-gate-test";
fs.writeFileSync(configPath, JSON.stringify({ ...baseConfig, observeAfterTokens: 20000, reflectAfterTokens: 100000 }, null, 2));
const gateAgent = makeAgent(gateId, [{ seq: 1, role: "user", text: "短消息" }]);
const callsBefore = calls;
await runPipeline(gateAgent, ctx);
assert.equal(calls, callsBefore, "below threshold: no worker call");
assert.equal(loadLedger(gateId).progress.observer?.entryId, undefined, "below threshold: cursor untouched");

gateAgent.append({ seq: 2, role: "user", text: "x".repeat(100000) }); // ~25k token
await runPipeline(gateAgent, ctx);
assert.equal(calls, callsBefore + 1, "above threshold: exactly one observer call");
assert.equal(loadLedger(gateId).progress.observer?.entryId, "2", "above threshold: cursor advanced");
// 门控之外的尾部：再跑一轮没有新内容，不能再打模型。
await runPipeline(gateAgent, ctx);
assert.equal(calls, callsBefore + 1, "no new material: no extra call");
console.log("ok 5: 观察按 token 门控（<阈值不调模型，攒够只调一次）");

// ── 6) recall 从事件日志建视图：压缩遮蔽的条目仍可搜到，#N 恒等于 seq ──────────
// deriveMessages() 只含 live surface；recall 改读 snapshotEvents()，所以老条目
// 不会因为一次 compaction replace 从搜索里消失，且 #N 就是该事件的 seq。
const recallId = "session-recall-test";
const longText = "长内容开头 NEEDLE " + "x".repeat(400) + " 结尾标记";
const recallAgent = {
  id: recallId,
  session: {
    snapshotEvents: () => [
      { seq: 8, message: { role: "user", content: [{ type: "text", text: longText }] } },
      { seq: 9, message: { role: "assistant", content: [{ type: "tool-call", id: "c1", name: "write", arguments: JSON.stringify({ command: "create", file_path: "src/a.ts", content: "alpha\nNEEDLE line\nomega" }) }] } },
      { seq: 10, message: { role: "tool", toolCallId: "c1", isError: false, content: [{ type: "text", text: "tool output NEEDLE" }] } },
      { seq: 11, message: { role: "assistant", content: [
        { type: "tool-call", id: "c2", name: "write", arguments: JSON.stringify({ file_path: "src/b.ts", content: "b" }) },
        { type: "tool-call", id: "c3", name: "write", arguments: JSON.stringify({ file_path: "src/c.ts", content: "c" }) },
      ] } },
      { seq: 12, message: { role: "assistant", content: [{ type: "tool-call", id: "c4", name: "edit", arguments: JSON.stringify({ file_path: "src/d.ts", old_string: "OLDTOKEN", new_string: "NEWTOKEN" }) }] } },
      { seq: 100, message: { role: "user", content: [{ type: "text", text: "<compacted-summary>checkpoint</compacted-summary>" }] } },
    ],
    deriveEventMessage: (event) => event.message ?? null,
  },
};
const recall = (args) => recallExecute(args, { agent: recallAgent });

const searchOut = await recall({ query: "NEEDLE" });
assert.match(searchOut, /#8/, "search reaches an entry the live surface no longer contains");
assert.match(searchOut, /#10/, "tool results are searchable (role tool -> toolResult)");

const expanded = await recall({ query: "#8" });
assert.ok(expanded.includes(longText), "expand returns full content, not the clipped summary");

const drill = await recall({ query: "#9:src/a.ts:1:1" });
assert.match(drill, /NEEDLE line/, "drill-down resolves by seq");
assert.match(drill, /Lines 2-2/, "drill-down honors :offset:limit");

const bodyText = await recall({ query: "#8:text" });
assert.ok(bodyText.includes(longText), "#N:text pages the message body");

const ambiguousDrill = await recall({ query: "#11:src/" });
assert.match(ambiguousDrill, /2 file operations matching/, "ambiguous path lists candidates");
assert.match(ambiguousDrill, /#11:src\/b\.ts/, "candidate list names each file");

const scoped = await recall({ query: "#9 NEEDLE" });
assert.match(scoped, /#9/);
assert.doesNotMatch(scoped, /#8|#10/);
const fallback = await recall({ query: "NEEDLE", refs: ["#100"] });
assert.match(fallback, /#8/);

const editSearch = await recall({ query: "OLDTOKEN", source: "file" });
assert.match(editSearch, /#12/, "edit diffs are indexed (old_string/new_string -> oldText/newText)");

const editDrill = await recall({ query: "#12:src/d.ts" });
assert.match(editDrill, /--- old ---\nOLDTOKEN/, "drill renders the edit body");

const touchedOut = await recall({ source: "file" });
assert.match(touchedOut, /files touched/, "touched mode uses pi's header");
assert.match(touchedOut, /#9 \(write\)/, "touched mode names the tool per entry");

const recent = await recall({});
assert.match(recent, /#100/, "no query lists the most recent entries");
console.log("ok 6: recall 读全量事件日志，#N = seq，工具结果可搜");

// ── 7) 记忆 id 回放：sourceEntryIds 是 seq，能还原成原文条目 ──────────────────
const memId = "abcdefabcdef";
fs.writeFileSync(ledgerPath(recallId), JSON.stringify({
  version: 1,
  observations: [{
    id: memId, timestamp: "2026-11-05 20:00", relevance: "high",
    content: "用户要求对齐 recall 行为", source: "t",
    sourceEntryIds: ["8"], status: "active",
  }],
  reflections: [],
  cursors: {},
  cooldowns: {},
}, null, 2));
const memOut = await recall({ query: memId });
assert.match(memOut, /Sources:[\s\S]*\[User @/, "memory recall renders source evidence");
assert.equal(await recall({ refs: "m1" }), memOut);
assert.ok(memOut.includes("长内容开头"), "memory recall returns source content, not just the id");
console.log("ok 7: 记忆 id 回放带出 source 原文");

// ── 8) 摘要 #N 与 recall #N 是同一个编号空间（事件 seq）──────────────────────
// 回归：compile() 不传 sourceIndices 时按数组下标编号（0,1,2…），recall 却按 seq
// 解析 `#N`，于是压缩摘要里写 (#577)、recall 查 #577 命中一个 job 事件 → 404。
const indexMessages = [
  { id: "m-8", role: "user", content: [{ type: "text", text: "第一条：把阈值改成 0.4" }] },
  { id: "m-12", role: "assistant", content: [{ type: "text", text: "第二条：改好了" }] },
];
const indexAgent = {
  id: "session-index-test",
  session: {
    // seq 有大间隔，且第一条之前有一个系统消息（转换时丢弃，不占位）。
    snapshotEvents: () => [
      { seq: 3, message: { id: "m-sys", role: "system", content: [{ type: "text", text: "系统头" }] } },
      { seq: 8, message: indexMessages[0] },
      { seq: 12, message: indexMessages[1] },
    ],
    deriveEventMessage: (event) => event.message ?? null,
    deriveMessages: () => indexMessages,
  },
};
const indexed = toPiMessagesWithIndices(
  indexAgent.session.deriveMessages(),
  messageSeqIndex(indexAgent.session),
);
const indexedSummary = compile({ messages: indexed.messages, sourceIndices: indexed.sourceIndices });
assert.match(indexedSummary, /\(#8\)/, "摘要按事件 seq 编号，不按数组下标");
assert.match(indexedSummary, /\(#12\)/, "第二个条目也按 seq 编号");
const positionalSummary = compile({ messages: indexed.messages });
assert.match(positionalSummary, /\(#0\)/, "不传 sourceIndices 时退回数组下标（修复前的行为）");
const live = await recallExecute({ query: "#8" }, { agent: indexAgent });
assert.match(live, /already in the current window/);
indexAgent.session.deriveMessages = () => indexMessages.slice(1);
const resolved = await recallExecute({ query: "#8" }, { agent: indexAgent });
assert.match(resolved, /第一条/, "摘要里的 (#N) 能被 recall 直接展开");
console.log("ok 8: 摘要 (#N) = 事件 seq，recall 能直接解析");

// ── 9) 图片条目带 read_image 句柄（压缩后图片仍可回看）───────────────────────
const imageMessage = {
  id: "m-image",
  role: "user",
  content: [
    { type: "text", text: "[Image #2] 这个对吗" },
    { type: "image", attachment: { attachmentId: "sha256:abc", mediaType: "image/png", width: 1007, height: 106 } },
  ],
};
const imageAgent = {
  id: "session-image-test",
  session: {
    snapshotEvents: () => [{ seq: 20, message: imageMessage }],
    deriveEventMessage: (event) => event.message ?? null,
  },
};
const fakeCtx = {
  get: (name) => (name === "attachments"
    ? { imageHostPath: () => "/host/objects/abc.png" }
    : name === "fs"
      ? { processPathFromHostPath: (hostPath) => hostPath.replace("/host", "/sandbox") }
      : undefined),
};
const imageText = createImageText(fakeCtx);
const imageBody = await recallExecute({ query: "#20:text" }, { agent: imageAgent }, { imageText });
assert.match(imageBody, /\[Image: "\/sandbox\/objects\/abc\.png"; image\/png; 1007x106\. Use read_image to view it\.\]/,
  "句柄用执行世界的可读路径，并点名 read_image");
const imageHit = await recallExecute({ query: "read_image" }, { agent: imageAgent }, { imageText });
assert.match(imageHit, /#20/, "图片句柄可被文本检索命中");
const imageDegraded = await recallExecute({ query: "#20:text" }, { agent: imageAgent });
assert.match(imageDegraded, /has no path readable from here/, "没有附件服务时降级为无路径句柄，不抛错");
console.log("ok 9: 图片条目渲染 read_image 句柄（无服务时降级）");

// ── 10) cleanup 只清真的孤儿：配置与「当前进程没加载」的 session 都留下 ───────
// 回归：cleanupOrphans 把 config.json 当成 session "config" 清空（设置退回默认），
// 且只认 ctx.sessions.list()（内存里的 session）——dsh 一重启，历史账本全被抹掉。
const omStore = await import("./lib/om-store.js");
const persistedId = "session-persisted-test";
const orphanId = "session-orphan-test";
fs.mkdirSync(path.join(home, "sessions", "--home-workspace--", persistedId), { recursive: true });
fs.writeFileSync(ledgerPath(persistedId), JSON.stringify({
  version: 1,
  observations: [{ id: "ffffffffffff", timestamp: "2026-11-12 10:00", relevance: "low", content: "kept", source: "t", sourceEntryIds: [], status: "active" }],
  reflections: [], cursors: {}, cooldowns: {},
}, null, 2));
fs.writeFileSync(ledgerPath(orphanId), JSON.stringify({
  version: 1,
  observations: [{ id: "00000000000a", timestamp: "t", relevance: "low", content: "gone", source: "t", sourceEntryIds: [], status: "active" }],
  reflections: [], cursors: {}, cooldowns: {},
}, null, 2));
const cleanupRemoved = omStore.cleanupOrphans([]);
assert.ok(cleanupRemoved > 0, "cleanup reports work");
assert.ok(fs.readFileSync(configPath, "utf8").includes("test-model"), "config.json survives cleanup");
assert.equal(loadLedger(persistedId).observations.length, 1, "persisted session survives with no live sessions");
assert.equal(loadLedger(orphanId).observations.length, 0, "a session with no log directory is blanked");
console.log("ok 10: cleanup 保留 config 与已落盘的 session，只清孤儿");

// ── 11) 索引卫生：agent 自己的 grep 命令不算命中 ─────────────────────────────
// 回归：hybrid 打分把工具调用参数也索引，于是 `grep "切分"` 命中它自己，
// 每次搜索都在抬高上次搜索留下的命令，把真正的讨论挤到第二页。
const hygieneAgent = {
  id: "session-hygiene-test",
  session: {
    snapshotEvents: () => [
      { seq: 1, message: { role: "user", content: [{ type: "text", text: "第一次讨论：组边界应该由服务端决定" }] } },
      { seq: 2, message: { role: "assistant", content: [{ type: "tool-call", id: "b1", name: "bash", arguments: JSON.stringify({ command: 'grep -rn "组边界" docs/ | head' }) }] } },
      { seq: 3, message: { role: "tool", toolCallId: "b1", content: [{ type: "text", text: "=== 组边界 ===\n" }] } },
      { seq: 4, message: { role: "assistant", content: [{ type: "tool-call", id: "w1", name: "write", arguments: JSON.stringify({ file_path: "docs/x.md", content: "组边界 由 App 触发，服务端编号" }) }] } },
    ],
    deriveEventMessage: (event) => event.message ?? null,
  },
};
const hygieneOut = await recallExecute({ query: "组边界" }, { agent: hygieneAgent });
assert.match(hygieneOut, /#1/, "the human message is still a hit");
assert.match(hygieneOut, /#4/, "write/edit bodies stay searchable");
assert.doesNotMatch(hygieneOut, /#2/, "the agent's own grep command is not a hit");
assert.doesNotMatch(hygieneOut, /#3/, "a short shell echo is not a hit");
const commandEntry = await recallExecute({ query: "#2" }, { agent: hygieneAgent });
assert.match(commandEntry, /grep -rn/, "expansion still shows the command (only scoring is stripped)");
console.log("ok 11: 只索引内容型工具参数，grep 命令与短回显不进打分");

// ── 12) 分页窗口：搜索 5 条/页，超过 50 条仍能翻页 ────────────────────────────
const pageEvents = Array.from({ length: 60 }, (_, i) => ({
  seq: i + 1,
  message: { role: "user", content: [{ type: "text", text: `条目 ${i + 1} PAGEHIT` }] },
}));
const pageAgent = {
  id: "session-page-test",
  session: { snapshotEvents: () => pageEvents, deriveEventMessage: (event) => event.message ?? null },
};
const firstPage = await recallExecute({ query: "PAGEHIT" }, { agent: pageAgent });
assert.match(firstPage, /Page 1\/12/);
for (const page of [11, 12]) {
  const result = await recallExecute({ query: "PAGEHIT", page }, { agent: pageAgent });
  assert.ok(result.includes(`Page ${page}/12`), result);
  assert.match(result, /#\d+/);
}
console.log("ok 12: 60 hits, pages 11 and 12 reachable");

const toolEvents = [
  { seq: 4, message: { role: "assistant", content: ["alpha", "beta"].map(id => ({
    type: "tool-call", id, name: "bash", arguments: JSON.stringify({ command: `echo ${id}` }),
  })) } },
  { seq: 27, type: "tool/result", data: { message: { id: "result", role: "tool", toolCallId: "beta",
    content: [{ type: "text", text: "original result" }] } } },
  { seq: 91, message: { role: "user", content: ["alpha", "beta"].map(toolCallId => ({
    type: "tool-result", toolCallId, content: [{ type: "text", text: `answer ${toolCallId}` }],
  })) } },
];
const pruned = { ...toolEvents[1].data.message, content: [{ type: "text", text: "pruned" }] };
const toolAgent = { id: "batch", session: { snapshotEvents: () => toolEvents,
  deriveMessages: () => [pruned], deriveEventMessage: event => event.message ?? pruned } };
const drillTool = refs => recallExecute({ refs }, { agent: toolAgent });
assert.match(await drillTool("#27:text"), /echo beta[\s\S]*original result/);
assert.match(await drillTool("#91:text"), /answer alpha[\s\S]*answer beta/);
console.log("ok 13: parallel calls, projected result, embedded batch");

const { saveLedger, renderOmInjection } = await import("./lib/om-store.js");
const { normalizeLedger, renderMemory } = await import("./lib/core/om-core.js");
const memories = normalizeLedger({ observations: [{ id: memId, relevance: "critical", sourceEntryIds: ["8", "9", "10"], content: "rule" }] });
saveLedger(recallId, memories);
assert.match(renderOmInjection(recallAgent), /m1 @ #8-10/);
memories.observations[0].status = "dropped";
memories.reflections.push({ id: "bbbbbbbbbbbb", content: "binding", relevance: "critical", supportingObservationIds: [memId] },
  { id: "cccccccccccc", content: "legacy" });
saveLedger(recallId, memories);
assert.match(await recall({ refs: "m1" }), /dropped.*rule/);
assert.match(await recall({ refs: "m2" }), /binding[\s\S]*长内容开头/);
assert.match(await recall({ refs: "cccccccccccc" }), /legacy/);
const restored = loadLedger(recallId);
assert.match(renderOmInjection(recallAgent), /m2 @ #8-10/);
const budget = { observationsPoolMaxTokens: 0, reflectionsPoolMaxTokens: 12 };
restored.reflections.push(...Array.from({length: 20}, (_, i) => ({ id: `ordinary${i}`, supportingObservationIds: [], content: "noise" })));
assert.match(renderMemory(restored, budget, [8, 9, 10]), /binding/);
assert.match(renderMemory(restored, { ...budget, reflectionsPoolMaxTokens: 0 }, []), /Priority memory notice/);
console.log("ok 14: sticky aliases, anchors, dropped support, priority and legacy records");

const keys = [];
fs.writeFileSync(configPath, JSON.stringify({ ...baseConfig, reflectAfterTokens: 500,
  observerFallbackModels: [{ provider: "test", id: "fallback" }] }));
const retry = makeAgent("retry", [{ seq: 5, role: "user", text: "retry test" }]);
await runPipeline(retry, workerMock((name, text, opts) => {
  keys.push(opts.sessionId);
  return keys.length === 1 ? new Error("HTTP 503 overloaded_error") : observation(5);
}));
const retried = loadLedger(retry.id);
assert.deepEqual(keys, [retry.id, retry.id], "fallback preserves DSH routing and provider attribution");
assert.deepEqual(retried.observations[0].sourceEntryIds, ["5"]);
assert.equal(retried.workers.observer.model, "test/fallback");
assert.equal(retried.workers.observer.failedCalls, 1);
assert.equal(retried.workers.observer.cacheRead, 4);
assert.equal(retried.cooldowns["test/test-model"].cause, "provider_transient");
assert.ok(retried.cooldowns["test/test-model"].until <= Date.now() + 300000);
console.log("ok 15: cooldown, stream failure, fallback, cache and usage");

fs.writeFileSync(configPath, JSON.stringify({ ...baseConfig, reflectAfterTokens: 500,
  observerChunkMaxTokens: 3, observerPreambleMaxTokens: 1 }));
const chunks = makeAgent("chunks", [1, 4].map(seq => ({ seq, role: "user", text: "中文段" })));
await runPipeline(chunks, ctx);
assert.equal(loadLedger(chunks.id).progress.observer.entryId, "4");
assert.deepEqual(loadLedger(chunks.id).observations.map(o => o.sourceEntryIds), [["1"],["4"]]);
console.log("ok 16: CJK token budget and contiguous observation cursor");

fs.writeFileSync(configPath, JSON.stringify({ ...baseConfig, reflectAfterTokens: 50000 }));
const incomplete = makeAgent("invalid", [{ seq: 7, role: "user", text: "remember this" }]);
await runPipeline(incomplete, workerMock(() => "not valid JSON"));
assert.equal(loadLedger(incomplete.id).progress.observer, undefined);
let rounds = 0;
await runPipeline(incomplete, workerMock((name, text, req) => {
  rounds++;
  if (rounds === 1) return observation(999);
  assert.equal(req.messages.at(-1).role, "tool");
  assert.match(req.messages.at(-1).content[0].text, /rejected/);
  return observation(7);
}));
assert.equal(rounds, 2);
assert.deepEqual(loadLedger(incomplete.id).observations.map(o => o.sourceEntryIds), [["7"]]);
incomplete.append({ seq: 9, role: "user", text: "no facts" });
await runPipeline(incomplete, workerMock(() => ({ observations: [], complete: true })));
assert.equal(loadLedger(incomplete.id).journal.at(-1).customType, "om.observations.coverage");
assert.equal(loadLedger(incomplete.id).progress.observer.entryId, "9");
console.log("ok 17: invalid text, corrected citation and explicit empty coverage");

const history = makeAgent("historical", []);
history.session.snapshotEvents = () => [{ seq: 3, time: Date.UTC(2020, 5, 12), message: {
  role: "user", content: [{ type: "text", text: "x".repeat(61000) + "END_OF_INPUT" }] } }];
fs.writeFileSync(configPath, JSON.stringify({ ...baseConfig, reflectAfterTokens: 15000 }));
let reflectionInput;
await runPipeline(history, workerMock((name, text) => {
  if (name === "record_observations") {
    assert.match(text, /END_OF_INPUT/);
    return observation(3);
  }
  reflectionInput = text;
  return "no durable preferences";
}));
assert.match(loadLedger(history.id).observations[0].timestamp, /^2020-06/);
assert.match(reflectionInput, /fact/);
console.log("ok 18: raw token threshold, historical timestamps and long messages");

const pressure = makeAgent("pressure", []);
const pool = Array.from({length:20}, (_, n) => ({ id: String(n).padStart(12, "0"),
  content: `fact ${n} ` + "a".repeat(3000), relevance: n ? "low" : "critical",
  sourceEntryIds: ["3"], timestamp: "2020-06-12 00:00", tokenCount: 750 }));
saveLedger(pressure.id, { observations: pool });
let proposals = 0;
await runPipeline(pressure, workerMock((name, text, req) => {
  proposals++;
  assert.equal(name, "drop_observations");
  return req.messages.length === 1 ? { ids: ["ffffffffffff"] } : "done";
}));
assert.ok(proposals > 0);
assert.equal(loadLedger(pressure.id).observations.filter(o => o.status === "active").length, 20);
console.log("ok 19: 15K/20K pressure triggers dropper, invalid drop id ignored");

fs.writeFileSync(configPath, JSON.stringify({ ...baseConfig, compaction: "manual" }));
const manual = makeAgent("manual", [{seq:8, role:"user", text:"pending"}]);
await runPipeline(manual, ctx);
assert.equal(loadLedger(manual.id).observations.length, 0);
assert.equal(omStore.loadPending(manual.id).observations.length, 1);
await flushAndRun(manual, ctx);
await flushAndRun(manual, ctx);
assert.equal(loadLedger(manual.id).observations.length, 1);
assert.equal(omStore.loadPending(manual.id).journal.length, 0);
console.log("ok 20: manual journal remains private until idempotent flush");

fs.writeFileSync(configPath, JSON.stringify(baseConfig));
const stale = loadLedger(manual.id);
saveLedger(manual.id, { ...stale, lastError: "new version" });
assert.throws(() => saveLedger(manual.id, stale), /ledger changed/);
fs.writeFileSync(path.join(home, "sessions", "incomplete-scan"), "");
assert.equal(omStore.cleanupOrphans([]), 0);
assert.equal(loadLedger(manual.id).lastError, "new version");
const { apply: registerMemory } = await import("./lib/om.js");
let dispose;
const owner = workerMock(() => { dispose(); return observation(1); });
owner.on = () => {};
owner.effect = setup => { dispose = setup(); };
registerMemory(owner);
const late = makeAgent("disposed", [{seq:1, role:"user", text:"cancel"}]);
await runPipeline(late, owner);
assert.equal(fs.existsSync(ledgerPath(late.id)), false);
console.log("ok 21: stale writes, incomplete cleanup scans and disposal");

fs.writeFileSync(configPath, JSON.stringify({ ...baseConfig, reflectAfterTokens: 50000 }));
const truncated = makeAgent("truncated", [1, 5].map(seq => ({seq, role:"user", text:`input ${seq}`})));
let requests = 0;
const recovered = workerMock((name, text) => {
  const seq = text.match(/Source entry id: (\d+)/)[1];
  return observation(seq, `recovered ${seq}`);
});
await runPipeline(truncated, { llm: { async *stream(options) {
  if (++requests > 1) { yield* recovered.llm.stream(options); return; }
  yield { type: "block-end", index: 1, block: {type:"tool-call", name:"record_observations", id:"partial", arguments:'{"observations":['} };
  yield { type: "finish", reason: { kind: "max-tokens" } };
} } });
const shrunk = loadLedger(truncated.id);
assert.deepEqual(shrunk.cooldowns, {});
assert.deepEqual(shrunk.observations.map(o => o.sourceEntryIds), [["1"], ["5"]]);
console.log("ok 22: truncated tool arguments recover via Pi input shrinking");

fs.writeFileSync(configPath, JSON.stringify({ ...baseConfig, compaction:"manual", reflectAfterTokens: 50000 }));
const switched = makeAgent("switched", [{seq:1, role:"user", text:"first"}]);
await runPipeline(switched, ctx);
switched.append({seq:5, role:"user", text:"second"});
fs.writeFileSync(configPath, JSON.stringify({ ...baseConfig, reflectAfterTokens: 50000 }));
await runPipeline(switched, ctx);
const before = calls;
await flushAndRun(switched, ctx);
await runPipeline(switched, ctx);
assert.equal(calls, before);
assert.equal(loadLedger(switched.id).progress.observer.entryId, "5");
assert.equal(loadLedger(switched.id).observations.length, 2);
console.log("ok 23: switching to auto preserves pending coverage without replay");

const capped = makeAgent("drop-limit", []);
saveLedger(capped.id, { observations: pool });
await runPipeline(capped, workerMock((name, text, req) => req.messages.length === 1
  ? { ids: pool.slice(1).map(o => o.id) } : "done"));
const dropped = loadLedger(capped.id).observations.filter(o => o.status === "dropped");
assert.ok(dropped.length > 0 && dropped.length <= 9);
assert.ok(dropped.every(o => o.relevance === "low"));
console.log("ok 24: real drop proposals respect upstream pool-wide cap");

const { apply: registerCommands } = await import("./lib/commands.js");
const commands = new Map();
registerCommands({ commands: { register: cmd => commands.set(cmd.name, cmd.handler) } });
const command = rawInput => commands.get("blackhole")({ rawInput });
const managedConfig = path.join(home, "managed-config");
const configText = JSON.stringify({ ...baseConfig, memory: false });
fs.writeFileSync(managedConfig, configText, { mode: 0o444 });
fs.renameSync(configPath, path.join(home, "config.bak"));
fs.symlinkSync(managedConfig, configPath);
assert.match((await command("om-on")).text, /Memory on/);
assert.equal(omStore.loadConfig().memory, true);
assert.match((await command("om-reset")).text, /Memory off/);
process.env.PI_BLACKHOLE_MEMORY = "false";
assert.match((await command("om-on")).text, /Memory off/);
delete process.env.PI_BLACKHOLE_MEMORY;
assert.equal(omStore.loadConfig().memory, true);
assert.match((await command("om-off")).text, /Memory off/);
assert.equal(omStore.loadConfig().memory, false);
await command("om-reset");
assert.equal(fs.readlinkSync(configPath), managedConfig);
assert.equal(fs.readFileSync(configPath, "utf8"), configText);
saveLedger("writable", { observations: pool });
assert.equal(loadLedger("writable").observations.length, pool.length);
fs.renameSync(path.join(home, "config.bak"), configPath);
console.log("ok 25: read-only config, temporary memory switches and writable ledgers");

if (process.argv.includes("--with-host")) {
  await import("./lib/index.js");
  const { BlackholeCompactionEngine } = await import("./lib/compaction.js");
  const summarize = messages => BlackholeCompactionEngine.prototype.summarize({ messages }, indexAgent);
  const original = await summarize(indexMessages);
  const checkpoint = { role: "user", source: { kind: "compact-checkpoint" }, content: [
    { type: "text", text: "preamble\n\n<compacted-summary>" }, ...original.summary,
    { type: "text", text: "</compacted-summary>" },
  ] };
  assert.deepEqual(await summarize([checkpoint]), original);
  const next = await summarize([checkpoint, { role: "user", content: [{type: "text", text: "next goal"}] }]);
  assert.match(next.summary[0].text, /第一条/);
  assert.match(next.summary[0].text, /next goal/);
  assert.doesNotMatch(next.summary[0].text, /<compacted-summary>/);
  console.log("ok 26: host import and idempotent multi-block checkpoints");
}
