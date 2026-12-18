// Observational-memory store + config — dsh adapter.
//
// Owns the per-session ledger file, the pending (manual-mode) file, and the
// blackhole config, plus the injection block the compaction engine appends after
// the deterministic summary. The pure ledger shapes/renderers live in
// ./core/om-core.js; this file wires them to disk and to the dsh seams
// (session id, config path) and resolves the worker model with the
// fallback-chain + cooldown policy from the config.

import { readFileSync, writeFileSync, renameSync, mkdirSync, existsSync, readdirSync, statSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { join } from "node:path";
import { homedir } from "node:os";
import {
  normalizeLedger,
  renderMemory,
  persistedLedger,
  isCooledDown,
  poolTokens,
  estimateTokens,
} from "./core/om-core.js";

const DEFAULT_WORKER_MODEL = { provider: "deepseek-relay", id: "deepseek-flash", thinking: "low" };

// Full pi-blackhole-style config surface, with dsh-friendly defaults. Legacy
// keys (`memoryEnabled`, `observerWorkerModel`, `observationsPoolMax`) are
// migrated on load so existing config files keep working.
const DEFAULT_CONFIG = {
  // ── memory + compaction mode ──
  memory: true,
  compaction: "auto",          // auto | manual | off
  compactionEngine: "blackhole", // informational
  tailBehavior: "minimal",      // informational (dsh drives its own tail)
  midRunCompaction: "off",      // informational (dsh handles auto-compaction)

  // ── token thresholds ──
  observeAfterTokens: 15000,
  reflectAfterTokens: 25000,
  compactAfterTokens: 81000,

  // ── observation pool ──
  observationsPoolMaxTokens: 20000,
  reflectionsPoolMaxTokens: 10000,
  observationsPoolTargetTokens: 10000,
  dropperPressureThreshold: 0.7,   // fraction of observationsPoolMaxTokens
  dropperPoolFullnessThreshold: 0.1,

  // ── input budgets ──
  observerChunkMaxTokens: 40000,
  observerPreambleMaxTokens: 0,
  reflectorInputMaxTokens: 80000,
  dropperInputMaxTokens: 80000,
  agentMaxTurns: 16,

  // ── model resolution ──
  sessionFallback: true,
  model: DEFAULT_WORKER_MODEL,
  observerModel: DEFAULT_WORKER_MODEL,
  reflectorModel: DEFAULT_WORKER_MODEL,
  dropperModel: DEFAULT_WORKER_MODEL,
  observerFallbackModels: [],
  reflectorFallbackModels: [],
  dropperFallbackModels: [],

  debug: false,
  debugLog: false,
};

function dshHome() {
  return process.env.DSH_HOME ?? join(homedir(), ".dsh");
}

export function blackholeDir() {
  return join(dshHome(), "blackhole");
}

export function ledgerPath(sessionId) {
  return join(blackholeDir(), `${String(sessionId)}.json`);
}

export function pendingPath(sessionId) {
  return join(blackholeDir(), `${String(sessionId)}.pending.json`);
}

export function configFile() {
  return join(blackholeDir(), "config.json");
}

// ── config ─────────────────────────────────────────────────────────────────

/** Shallow-merge one legacy worker model into the new key. */
function migrateModelKey(raw) {
  if (raw.observerWorkerModel && !raw.observerModel) raw.observerModel = raw.observerWorkerModel;
  if (raw.reflectorWorkerModel && !raw.reflectorModel) raw.reflectorModel = raw.reflectorWorkerModel;
  if (raw.dropperWorkerModel && !raw.dropperModel) raw.dropperModel = raw.dropperWorkerModel;
  if (raw.memoryEnabled !== undefined && raw.memory === undefined) raw.memory = raw.memoryEnabled;
  return raw;
}

function isModelLike(v) {
  return v && typeof v === "object" && typeof v.provider === "string"
    && (typeof v.id === "string" || typeof v.model === "string");
}

function normalizeModel(v, fallback) {
  if (!isModelLike(v)) return fallback;
  // Accept both `id` (canonical) and legacy `model` for the model identifier.
  const id = typeof v.id === "string" ? v.id : typeof v.model === "string" ? v.model : "";
  if (!id) return fallback;
  return {
    provider: v.provider,
    id,
    thinking: v.thinking,
    cooldownHours: Number.isFinite(v.cooldownHours) ? v.cooldownHours : undefined,
    cooldownMinutesTransient: Number.isFinite(v.cooldownMinutesTransient) ? v.cooldownMinutesTransient : undefined,
    contextWindow: Number.isFinite(v.contextWindow) ? v.contextWindow : undefined,
  };
}

function normalizeModelArray(v) {
  if (!Array.isArray(v)) return [];
  return v.map((m) => normalizeModel(m, null)).filter(Boolean);
}

// The config file is owned by Home Manager. A slash command can temporarily
// override memory for this process. Explicit environment settings win.
let memoryOverride;
export function setMemoryOverride(enabled) {
  memoryOverride = enabled;
  return loadConfig().memory;
}

export function loadConfig() {
  const cfg = { ...DEFAULT_CONFIG };
  try {
    const raw = migrateModelKey(JSON.parse(readFileSync(configFile(), "utf8")));
    if (raw && typeof raw === "object") {
      // scalar fields
      for (const key of [
        "memory", "compaction", "compactionEngine", "tailBehavior", "midRunCompaction",
        "observeAfterTokens", "reflectAfterTokens", "compactAfterTokens",
        "observationsPoolMaxTokens", "reflectionsPoolMaxTokens", "observationsPoolTargetTokens",
        "reflectionSupersedes", "reflectionTimestamps", "workerAttemptTimeoutMs",
        "dropperPressureThreshold", "dropperPoolFullnessThreshold",
        "observerChunkMaxTokens", "observerPreambleMaxTokens",
        "reflectorInputMaxTokens", "dropperInputMaxTokens", "agentMaxTurns",
        "sessionFallback", "debug", "debugLog",
      ]) {
        if (raw[key] !== undefined) cfg[key] = raw[key];
      }
      // 单一开关：`model` 是所有 worker 的默认模型，想换模型只改这一行。
      // 只有需要给某个 stage 单独指定（或跟随不同模型）时才写 observerModel/
      // reflectorModel/dropperModel；不写就跟随 `model`。
      cfg.model = normalizeModel(raw.model, cfg.model);
      cfg.observerModel = normalizeModel(raw.observerModel, cfg.model);
      cfg.reflectorModel = normalizeModel(raw.reflectorModel, cfg.model);
      cfg.dropperModel = normalizeModel(raw.dropperModel, cfg.model);
      cfg.observerFallbackModels = normalizeModelArray(raw.observerFallbackModels);
      cfg.reflectorFallbackModels = normalizeModelArray(raw.reflectorFallbackModels);
      cfg.dropperFallbackModels = normalizeModelArray(raw.dropperFallbackModels);
    }
  } catch { /* missing or invalid config -> defaults */ }

  if (memoryOverride !== undefined) cfg.memory = memoryOverride;
  // Env overrides (mirrors pi's PI_BLACKHOLE_* behavior, minimal subset).
  if (process.env.PI_BLACKHOLE_COMPACTION) {
    const v = process.env.PI_BLACKHOLE_COMPACTION.trim().toLowerCase();
    if (["auto", "manual", "off"].includes(v)) cfg.compaction = v;
  }
  if (process.env.PI_BLACKHOLE_MEMORY !== undefined) {
    const v = process.env.PI_BLACKHOLE_MEMORY.trim().toLowerCase();
    if (["1", "true", "yes", "on"].includes(v)) cfg.memory = true;
    else if (["0", "false", "no", "off"].includes(v)) cfg.memory = false;
  }
  return cfg;
}

// The journal and its cursors share one atomic replacement. Never treat a
// damaged file as an empty ledger during a read-modify-write cycle.
const revisions = new WeakMap();
function readRevision(path) {
  try { return readFileSync(path, "utf8"); }
  catch (error) {
    if (error.code !== "ENOENT") throw error;
    return null;
  }
}
function readLedger(path) {
  const revision = readRevision(path);
  const ledger = normalizeLedger(JSON.parse(revision));
  revisions.set(ledger, revision);
  return ledger;
}
function writeLedger(path, ledger) {
  mkdirSync(blackholeDir(), { recursive: true });
  const file = `${path}.${randomUUID()}.tmp`;
  const data = persistedLedger(normalizeLedger(ledger));
  const json = JSON.stringify(data);
  if (revisions.has(ledger) && readRevision(path) !== revisions.get(ledger)) {
    throw new Error("Memory ledger changed while a worker was running");
  }
  writeFileSync(file, json, { mode: 0o600, flag: "wx" });
  renameSync(file, path);
  revisions.set(ledger, json);
}
export const loadLedger = id => readLedger(ledgerPath(id));
export const saveLedger = (id, ledger) => writeLedger(ledgerPath(id), ledger);
export const loadPending = id => readLedger(pendingPath(id));
export const savePending = (id, ledger) => writeLedger(pendingPath(id), ledger);

export function mergePending(main, pending) {
  const journal = new Map(main.journal.map(e => [e.id, e]));
  for (const entry of pending.journal) journal.set(entry.id, entry);
  const merge = (a, b) => [...new Map([...a, ...b].map(item => [item.id, item])).values()];
  const progress = { ...main.progress };
  for (const [stage, cursor] of Object.entries(pending.progress)) {
    const old = progress[stage];
    if (!old || Number(cursor.entryId) >= Number(old.entryId)) progress[stage] = cursor;
  }
  const merged = normalizeLedger({ ...main,
    observations: merge(main.observations, pending.observations),
    reflections: merge(main.reflections, pending.reflections),
    journal: [...journal.values()].sort((a, b) => a.seq - b.seq), progress,
    workers: { ...main.workers, ...pending.workers }, cooldowns: { ...main.cooldowns, ...pending.cooldowns },
    lastErrorAt: pending.lastErrorAt ?? main.lastErrorAt, lastError: pending.lastError ?? main.lastError,
  });
  revisions.set(merged, revisions.get(main));
  return merged;
}
export function flushPending(id) {
  const main = loadLedger(id);
  const pending = existsSync(pendingPath(id)) ? loadPending(id) : null;
  const merged = pending && (pending.journal.length || pending.observations.length || pending.reflections.length || Object.keys(pending.progress).length)
    ? mergePending(main, pending) : main;
  if (merged !== main) {
    saveLedger(id, merged);
    const cleared = normalizeLedger(null);
    revisions.set(cleared, revisions.get(pending));
    savePending(id, cleared);
  }
  return { observationsAdded: merged.observations.length - main.observations.length,
    observations: merged.observations.length, reflections: merged.reflections.length };
}

// ── injection (called by the compaction engine after compile()) ────────────

/**
 * Build the observational-memory block appended after the deterministic summary.
 * Returns "" when memory is disabled; otherwise the ## Reflections / ##
 * Observations block plus the recall-guidance footer (matching pi-blackhole).
 */
export function renderOmInjection(agent, _signal) {
  const cfg = loadConfig();
  if (!cfg.memory) return "";
  const sessionId = agent?.id;
  if (sessionId == null) return "";
  const ledger = loadLedger(sessionId);
  if (!ledger.observations.length && !ledger.reflections.length) return "";
  const seqs = (agent.session?.snapshotEvents?.() ?? []).map(event => event.seq);
  return renderMemory(ledger, cfg, seqs);
}

// ── status helpers for /blackhole-memory ───────────────────────────────────

export function ledgerStats(sessionId) {
  const ledger = loadLedger(sessionId);
  const pending = loadPending(sessionId);
  return {
    observations: ledger.observations.length,
    activeObservations: ledger.observations.filter((o) => o.status !== "dropped").length,
    reflections: ledger.reflections.length,
    poolTokens: poolTokens(ledger),
    pendingObservations: pending.observations.length,
    pendingReflections: pending.reflections.length,
    observerCursor: ledger.progress.observer?.entryId ?? ledger.cursors.observerSeq,
    reflectorCursor: ledger.progress.reflector?.entryId ?? ledger.cursors.reflectorId,
    dropperCursor: ledger.progress.dropper?.entryId,
    lastErrorAt: ledger.lastErrorAt,
    lastError: ledger.lastError,
    workers: ledger.workers,
    cooldowns: Object.keys(ledger.cooldowns).filter(key => isCooledDown(ledger.cooldowns, key)),
  };
}

/**
 * Session ids that still own a persisted log directory under `$DSH_HOME/sessions`.
 *
 * `ctx.sessions.list()` only knows the sessions loaded in THIS process. After a
 * dsh restart that set is empty, so "not live" must not be read as "orphaned":
 * the ledger is the only copy of the observations, and blanking it loses them.
 */
function persistedSessionIds() {
  const ids = new Set();
  const root = join(dshHome(), "sessions");
  try {
    for (const group of readdirSync(root)) {
      let entries;
      try { entries = readdirSync(join(root, group)); } catch { return undefined; }
      for (const entry of entries) ids.add(entry);
    }
  } catch { return undefined; }
  return ids;
}

/**
 * Blank ledger/pending files whose session no longer exists at all.
 *
 * Two files in this directory are NOT ledgers and must survive:
 *   - `config.json` is shared by every session; the old matcher treated it as a
 *     session named "config" and wrote `{}` over it, silently resetting the
 *     worker model and thresholds.
 */
export function cleanupOrphans(liveSessionIds) {
  const live = new Set((liveSessionIds || []).map(String));
  const persisted = persistedSessionIds();
  if (!persisted) return 0;
  let removed = 0;
  try {
    for (const file of readdirSync(blackholeDir())) {
      if (!file.endsWith(".json")) continue;
      if (file === "config.json") continue;
      const m = file.match(/^(.+?)(\.pending)?\.json$/);
      if (!m) continue;
      const id = m[1];
      if (live.has(id) || persisted.has(id)) continue;
      try {
        statSync(join(blackholeDir(), file));
        writeFileSync(join(blackholeDir(), file), "{}");
        removed += 1;
      } catch { /* ignore */ }
    }
  } catch { /* missing dir */ }
  return removed;
}

export { estimateTokens };
