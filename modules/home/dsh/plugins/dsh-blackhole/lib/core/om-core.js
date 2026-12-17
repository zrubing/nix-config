// Persist ordered Pi events alongside legacy facts. The flattened arrays
// for recall and compaction are derived on read.
import { foldLedger, isObservation, isReflection, modelKey, OM_OBSERVATIONS_DROPPED,
  OM_OBSERVATIONS_UNANCHORED, OM_REFLECTIONS_RECORDED } from "./om-upstream.js";
export const MEMORY_ID_PATTERN = /^[a-f0-9]{12}$/;

import {
  assignAliasesForSelection, estimateStringTokens,
  selectPriorObservations, selectReflectionPool, observationToSummaryLine,
  reflectionToSummaryLine, priorityOverflowNote, renderSummary,
} from "./recall.js";

export const estimateTokens = text => estimateStringTokens(String(text ?? ""));
const strings = ids => Array.isArray(ids) ? ids.filter(id => typeof id === "string") : [];
export const relevanceOf = value => ["critical", "high", "medium", "low"].includes(value) ? value : undefined;

export function isValidMemoryId(id) {
  return MEMORY_ID_PATTERN.test(String(id || ""));
}

/** Coerce a possibly-missing/partial parsed ledger into a valid shape. */
export function normalizeLedger(raw) {
  const observations = Array.isArray(raw?.observations) ? raw.observations : [];
  const reflections = Array.isArray(raw?.reflections) ? raw.reflections : [];
  const cursors = raw?.cursors && typeof raw.cursors === "object" ? raw.cursors : {};
  const cooldowns = raw?.cooldowns && typeof raw.cooldowns === "object" ? raw.cooldowns : {};
  const ledger = {
    version: 2, journal: raw?.journal ?? [],
    workers: raw?.workers ?? {},
    observations: observations.map((o) => ({
      id: String(o.id || ""),
      timestamp: String(o.timestamp || ""),
      relevance: relevanceOf(o.relevance) ?? "medium",
      content: String(o.content || ""),
      source: String(o.source || ""),
      sourceEntryIds: strings(o.sourceEntryIds),
      status: o.status === "dropped" ? "dropped" : "active",
      tokenCount: Number.isFinite(o.tokenCount) ? o.tokenCount : estimateTokens(o.content || ""),
    })),
    reflections: reflections.map((r) => ({
      id: String(r.id || ""),
      timestamp: String(r.timestamp || ""),
      content: String(r.content || ""),
      source: String(r.source || ""),
      sourceEntryIds: strings(r.sourceEntryIds),
      supportingObservationIds: strings(r.supportingObservationIds),
      supersedes: strings(r.supersedes),
      relevance: relevanceOf(r.relevance),
      tokenCount: Number.isFinite(r.tokenCount) ? r.tokenCount : estimateTokens(r.content || ""),
    })),
    progress: raw?.progress ?? {},
    cursors: {
      observer: Number.isFinite(cursors.observer) ? Number(cursors.observer) : -1,
      reflector: Number.isFinite(cursors.reflector) ? Number(cursors.reflector) : -1,
      dropper: Number.isFinite(cursors.dropper) ? Number(cursors.dropper) : -1,
      // 稳定游标：observerSeq = 已覆盖到的事件 seq，
      // reflectorId = 最后一条已反思 observation 的 id（见 om.js）。
      observerSeq: Number.isFinite(cursors.observerSeq) ? Number(cursors.observerSeq) : undefined,
      reflectorId: typeof cursors.reflectorId === "string" ? cursors.reflectorId : undefined,
    },
    lastErrorAt: Number.isFinite(raw?.lastErrorAt) ? Number(raw.lastErrorAt) : undefined,
    lastError: typeof raw?.lastError === "string" ? raw.lastError : undefined,
    cooldowns: Object.fromEntries(
      Object.entries(cooldowns)
        .filter(([, v]) => v && typeof v === "object")
        .map(([k, v]) => [k, { until: Number(v.until) || 0, reason: String(v.reason || ""), cause: v.cause }]),
    ),
  };
  const folded = foldLedger(ledger.journal);
  const obsIds = new Set(ledger.observations.map(o => o.id));
  const refIds = new Set(ledger.reflections.map(r => r.id));
  for (const o of folded.observations) if (!obsIds.has(o.id)) ledger.observations.push({ ...o, status: "active" });
  for (const r of folded.reflections) if (!refIds.has(r.id)) ledger.reflections.push(r);
  for (const o of ledger.observations) if (folded.droppedObservationIds.has(o.id)) o.status = "dropped";
  // A DSH ledger is append-only by ID. Persist the first assignment with
  // every ledger write, including dropped records. Never renumber on trim.
  const byId = new Map();
  const used = new Set();
  for (const [id, alias] of Object.entries(raw?.aliases ?? {})) {
    if (isValidMemoryId(id) && /^m[1-9]\d*$/.test(alias) && !used.has(alias)) {
      byId.set(id, alias);
      used.add(alias);
    }
  }
  ledger.aliases = Object.fromEntries(assignAliasesForSelection(
    { byId, nextNumber: 1 }, ledger.reflections, ledger.observations,
  ).byId);
  return ledger;
}

export function persistedLedger(ledger) {
  const folded = foldLedger(ledger.journal);
  return { ...ledger,
    observations: ledger.observations.filter(o => !folded.observationsById.has(o.id)),
    reflections: ledger.reflections.filter(r => !folded.reflectionsById.has(r.id)),
  };
}

// Unsupported legacy facts remain available in recall. The unresolved
// legacy anchor cannot advance Pi's coverage scans over DSH events.
export function journalEntries(ledger) {
  const legacy = persistedLedger(ledger);
  const entries = [];
  function add(customType, data) {
    entries.push({ id: `legacy-${customType}`, type: "custom", customType, seq: -1, data });
  }
  const observations = legacy.observations.filter(isObservation);
  const reflections = legacy.reflections.filter(isReflection);
  const observationIds = observations.filter(o => o.status === "dropped").map(o => o.id);
  if (observations.length) add(OM_OBSERVATIONS_UNANCHORED, { observations });
  if (reflections.length) add(OM_REFLECTIONS_RECORDED, { reflections, coversUpToId: "legacy" });
  if (observationIds.length) add(OM_OBSERVATIONS_DROPPED, { observationIds, coversUpToId: "legacy" });
  return entries.concat(ledger.journal);
}

/** Sum of active observation tokens (the observation pool pressure). */
export function poolTokens(ledger) {
  return ledger.observations
    .filter((o) => o.status !== "dropped")
    .reduce((s, o) => s + (o.tokenCount || estimateTokens(o.content || "")), 0);
}

/** Cooldown expiry for one model key; true means the model is still cooling down. */
export function isCooledDown(cooldowns, key) {
  const entry = cooldowns?.[key];
  if (!entry) return false;
  if ((entry.until || 0) > Date.now()) return true;
  delete cooldowns[key];
  return false;
}

/**
 * Build the ordered candidate list for a stage, mirroring pi-blackhole:
 *   stage primary -> stage fallbacks -> base model
 * The session model is the last resort handled by the caller via `sessionFallback`.
 */
export function candidateModels(cfg, worker) {
  const primary =
    worker === "observer" ? cfg.observerModel
    : worker === "reflector" ? cfg.reflectorModel
    : cfg.dropperModel;
  const fallbacks =
    worker === "observer" ? cfg.observerFallbackModels
    : worker === "reflector" ? cfg.reflectorFallbackModels
    : cfg.dropperFallbackModels;
  const list = [];
  if (primary?.provider && primary?.id) list.push(primary);
  for (const fb of fallbacks || []) {
    if (fb?.provider && fb?.id && modelKey(fb) !== modelKey(primary)) list.push(fb);
  }
  if (cfg.model?.provider && cfg.model?.id && !list.some((m) => modelKey(m) === modelKey(cfg.model))) {
    list.push(cfg.model);
  }
  return list;
}

export function renderMemory(ledger, cfg, seqs) {
  const indexByEntryId = new Map(seqs.map(n => [String(n), n]));
  const context = {
    indexByEntryId, lineageEntryIds: new Set(indexByEntryId.keys()),
    observationById: new Map(ledger.observations.map(o => [o.id, o])),
    aliasById: new Map(Object.entries(ledger.aliases)),
  };
  const active = ledger.observations.filter(o => o.status !== "dropped");
  const observations = selectPriorObservations(active, cfg.observationsPoolMaxTokens,
    o => observationToSummaryLine(o, context));
  const retired = new Set(ledger.reflections.flatMap(r => r.supersedes ?? []));
  const { selected, overflow } = selectReflectionPool(ledger.reflections.filter(r => !retired.has(r.id)), cfg.reflectionsPoolMaxTokens,
    new Map(active.map(o => [o.id, o.relevance])), r => reflectionToSummaryLine(r, context));
  return [renderSummary(selected, observations, undefined, context), priorityOverflowNote(overflow)]
    .filter(Boolean).join("\n");
}
