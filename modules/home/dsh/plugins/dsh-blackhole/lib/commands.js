// /blackhole* commands — dsh adapter.
//
// dsh's command seam (ctx.commands.register) replaces pi's slash-command layer.
// /blackhole flushes pending memory and runs the OM pipeline (the actual context
// reduction stays with dsh's native /compact, which already drives the
// deterministic engine and injects the OM block); /blackhole-memory shows the
// full pipeline status; /blackhole-recall reuses the `recall` tool's engine.

import { recallExecute, createImageText } from "./recall.js";
import { loadConfig, loadLedger, ledgerStats, setMemoryOverride, cleanupOrphans, configFile } from "./om-store.js";
import { runPipeline, flushAndRun } from "./om.js";
import { renderSummary, parseRecallModifiers } from "./core/recall.js";

const name = "blackhole-commands";
const inject = ["commands", "sessions", "llm"];

function renderStats(sessionId) {
  const s = ledgerStats(sessionId);
  const cfg = loadConfig();
  const lines = [
    "[blackhole]",
    `mode: ${cfg.compaction} (memory ${cfg.memory ? "on" : "off"})`,
    `observations: ${s.observations} (active ${s.activeObservations})`,
    `reflections: ${s.reflections}`,
    `observation pool: ~${s.poolTokens} tokens`,
    `cursors: observer → seq ${s.observerCursor ?? "—"}, reflector → id ${s.reflectorCursor ?? "—"}`,
  ];
  if (s.pendingObservations > 0 || s.pendingReflections > 0) {
    lines.push(`pending (manual): ${s.pendingObservations} observation(s), ${s.pendingReflections} reflection(s)`);
  }
  if (s.lastErrorAt) lines.push(`last error: ${new Date(s.lastErrorAt).toISOString()}${s.lastError ? ` — ${s.lastError}` : ""} (retrying after cooldown)`);
  if (s.cooldowns.length > 0) lines.push(`cooled-down models: ${s.cooldowns.join(", ")}`);
  for (const [stage, w] of Object.entries(s.workers)) {
    lines.push(`last ${stage}: ${w.model} · ${w.calls} calls (${w.failedCalls} failed) · ${w.durationMs}ms · input/output ${w.input}/${w.output} · cache read/write ${w.cacheRead}/${w.cacheWrite}`);
  }
  lines.push("", "Run /compact to perform the deterministic context reduction; the observations/reflections above are injected into the next compaction.");
  return lines.join("\n");
}

function memoryView(sessionId, full) {
  const ledger = loadLedger(sessionId);
  if (!full) ledger.observations = ledger.observations.filter((o) => o.status !== "dropped");
  return renderSummary(ledger.reflections, ledger.observations);
}

function renderConfig() {
  const cfg = loadConfig();
  const path = configFile();
  const lines = [
    `[blackhole config] ${path}`,
    `memory: ${cfg.memory}`,
    `compaction: ${cfg.compaction}`,
    `observeAfterTokens: ${cfg.observeAfterTokens}`,
    `reflectAfterTokens: ${cfg.reflectAfterTokens}`,
    "Context compaction thresholds follow DSH model policies.",
    `observationsPoolMaxTokens: ${cfg.observationsPoolMaxTokens}`,
    `observerChunkMaxTokens: ${cfg.observerChunkMaxTokens}`,
    `observer model: ${cfg.observerModel?.provider}/${cfg.observerModel?.id}`,
    `reflector model: ${cfg.reflectorModel?.provider}/${cfg.reflectorModel?.id}`,
    `dropper model: ${cfg.dropperModel?.provider}/${cfg.dropperModel?.id}`,
    "",
    "Persistent settings: Home Manager modules.dsh.blackhole.settings.",
    "Temporary for this process: /blackhole om-off | om-on | om-reset. PI_BLACKHOLE_MEMORY takes priority.",
  ];
  return lines.join("\n");
}

function apply(ctx, config) {
  ctx.commands.register({
    name: "blackhole",
    description: "Flush memory, configure, cleanup, or temporarily toggle memory (om-off/om-on/om-reset).",
    handler: async (invocation) => {
      const agent = invocation.agent;
      const sub = (invocation.rawInput ?? "").trim().split(/\s+/)[0] ?? "";
      if (["om-off", "om-on", "om-reset"].includes(sub)) {
        const enabled = setMemoryOverride(sub === "om-reset" ? undefined : sub === "om-on");
        const action = sub === "om-reset" ? "override cleared" : "temporary override";
        return { kind: "success", text: `Memory ${enabled ? "on" : "off"} in this process (${action}). PI_BLACKHOLE_MEMORY takes priority.` };
      }
      if (sub === "configure") {
        return { kind: "success", text: renderConfig() };
      }
      if (sub === "cleanup") {
        const liveIds = (ctx.sessions?.list?.() ?? []).map((s) => s?.id).filter(Boolean);
        const removed = cleanupOrphans(liveIds);
        return { kind: "success", text: `blackhole cleanup: cleared ${removed} orphaned file(s).` };
      }
      // default: flush + run pipeline + status
      let text = "";
      try {
        const res = await flushAndRun(agent, ctx);
        text = res.text ? `${res.text}\n` : "";
      } catch { /* graceful */ }
      return { kind: "success", text: `${text}${renderStats(agent?.id)}` };
    },
  });

  ctx.commands.register({
    name: "blackhole-memory",
    description: "Show observational-memory pipeline status, view, or full.",
    input: { hint: "[status|view|full]" },
    handler: (invocation) => {
      const agent = invocation.agent;
      const sub = (invocation.rawInput ?? "").trim().split(/\s+/)[0] ?? "status";
      const text = sub === "view" ? memoryView(agent?.id, false)
        : sub === "full" ? memoryView(agent?.id, true)
        : renderStats(agent?.id);
      return { kind: "success", text };
    },
  });

  ctx.commands.register({
    name: "blackhole-recall",
    description: "Search session history — same engine as the `recall` tool.",
    input: { hint: "[refs] [query] [source:all|file] [page:N]" },
    handler: async (invocation) => {
      const { text: query, source, page, error } = parseRecallModifiers(invocation.rawInput ?? "");
      if (error) return { kind: "success", text: error };
      const args = { query, source, page };
      const text = await recallExecute(args, { agent: invocation.agent }, { imageText: createImageText(ctx) });
      return { kind: "success", text: typeof text === "string" ? text : JSON.stringify(text) };
    },
  });
}

export { name, inject, apply };
