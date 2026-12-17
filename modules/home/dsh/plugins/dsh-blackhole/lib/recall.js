// DSH owns event addressing and storage. The pinned upstream service owns
// parsing, scoped fallback, live filtering, ranking, pagination and budgets.
import { runRecall, renderMessage } from "./core/recall.js";
import { toPiMessagesFromEvents } from "./to-pi.js";
import { loadLedger } from "./om-store.js";

const SHELL_ECHO_MAX_CHARS = 120;
/** Tool names whose short output is echo noise rather than a finding. */
const SHELL_TOOLS = new Set(["bash", "pwsh", "shell", "zsh", "sh", "terminal"]);
const name = "recall";
const inject = ["tools", "sessions"];

/**
 * Render one image attachment ref as the model-facing handle dsh itself emits
 * in spill output: a read_image-ready path plus type and size.
 *
 * The path is the execution-world (sandbox) view, not the raw host path, so the
 * model can pass it straight to `read_image`. Recall returns text, so this
 * handle is the only way an image survives compaction as anything more than
 * `[image: <mime>]`. A missing service or an unreadable attachment degrades to
 * a type-only handle: a search hit must never fail because an image cannot be
 * located.
 */
function createImageText(ctx) {
  return (ref) => {
    // A foreign (pi-shape) image block carries no attachment: there is nothing
    // to point at, so it gets no handle rather than a useless one.
    if (ref?.attachmentId === undefined) return undefined;
    const mediaType = ref.mediaType ?? "image";
    const size = ref.width && ref.height ? `; ${ref.width}x${ref.height}` : "";
    try {
      // dsh's own path bridge, inlined so this tool has no extra runtime
      // dependency: the attachment backend owns the host object, the
      // filesystem service maps it into the execution world.
      const attachments = ctx?.get?.("attachments");
      const fs = ctx?.get?.("fs");
      const hostPath = attachments?.imageHostPath?.(ref);
      const readonlyPath = hostPath === undefined ? undefined : fs?.processPathFromHostPath?.(hostPath);
      if (readonlyPath !== undefined) {
        return `[Image: ${JSON.stringify(readonlyPath)}; ${mediaType}${size}. Use read_image to view it.]`;
      }
    } catch { /* fall through to the type-only handle */ }
    return `[Image: ${mediaType}${size}; attachment ${String(ref.attachmentId)} has no path readable from here.]`;
  };
}

// ── search index hygiene ────────────────────────────────────────────────────
//
// The index must not contain what the search itself wrote. A `grep "组边界"`
// command is not evidence that the term was discussed — it is a previous query
// coming back, and it made every search boost the commands that produced it
// until the real discussion fell off the first page. Only content-bearing
// arguments (write/edit bodies) are indexed, which is what the tool
// description already promised.
//
// Rendering keeps the full arguments (`#N` expansion must still show the
// command/output), so this is a second, parallel view used for scoring only.

/** Does this tool-call argument object carry a file body? */
function carriesContent(args) {
  if (!args || typeof args !== "object") return false;
  if (typeof args.content === "string" && args.content) return true;
  if (Array.isArray(args.edits) && args.edits.length > 0) return true;
  return typeof args.oldText === "string" || typeof args.newText === "string";
}

/** Drop non-content tool-call arguments, and shell echo output, from scoring. */
function scoringMessage(message) {
  if (message?.role === "toolResult"
    && SHELL_TOOLS.has(String(message.toolName ?? "").toLowerCase())
    && textOf(message.content).length < SHELL_ECHO_MAX_CHARS) {
    return { ...message, content: [] };
  }
  const content = message?.content;
  if (!Array.isArray(content)) return message;
  let changed = false;
  const stripped = content.map((part) => {
    if (part?.type !== "toolCall" || carriesContent(part.arguments)) return part;
    changed = true;
    return { ...part, arguments: {} };
  });
  return changed ? { ...message, content: stripped } : message;
}

function textOf(content) {
  if (typeof content === "string") return content;
  return (content || [])
    .filter((part) => part?.type === "text")
    .map((part) => part.text ?? "")
    .join("\n");
}

function detectWindow(session, rows) {
  try {
    const visible = session.deriveMessages();
    const live = new Map();
    for (const message of visible) {
      if (message?.id == null || !Array.isArray(message.content) || live.has(message.id)) return;
      live.set(message.id, message);
    }
    const entryIds = new Set();
    for (const { seq, original } of rows) {
      const current = live.get(original.id);
      if (current?.content.length && (current.content === original.content ||
          JSON.stringify(current.content) === JSON.stringify(original.content))) entryIds.add(String(seq));
    }
    return { status: "available", entryIds };
  } catch { return undefined; } // unavailable projection: keep history searchable
}

function memoryIndex(ledger) {
  const droppedIds = new Set(ledger.observations.filter(o => o.status === "dropped").map(o => o.id));
  return {
    type: "dsh-ledger",
    aliases: new Map(Object.entries(ledger.aliases)),
    ledger: { reflections: ledger.reflections, droppedObservationIds: droppedIds },
    index: {
      droppedIds,
      observations: ledger.observations.map((observation, recordIndex) => ({ observation, recordIndex, entryId: observation.id })),
      reflections: ledger.reflections.map((reflection, recordIndex) => ({ reflection, recordIndex, entryId: reflection.id })),
    },
  };
}

async function execute(args, exec, options) {
  const agent = exec.agent;
  const rows = toPiMessagesFromEvents(agent?.session, options?.imageText ?? createImageText());
  const entryIds = rows.map(row => String(row.seq));
  const branchEntries = [memoryIndex(loadLedger(agent?.id))];
  // Pi drill-down uses direct numeric subscripts. Search and full rendering
  // need dense parallel arrays instead. No global cache or session file.
  const bySeq = [];
  for (const { seq, message } of rows) {
    bySeq[seq] = message;
    branchEntries.push({ type: "message", id: String(seq), message });
  }
  const render = full => rows.map(({ seq, message }) => renderMessage(message, seq, String(seq), full));
  const view = {
    search: { entryIds, rendered: render(false), rawMessages: rows.map(row => scoringMessage(row.message)) },
    full: () => ({ rendered: render(true) }),
    drill: { rawMessages: bySeq },
  };
  return runRecall(args, {
    sessionFile: view, branchEntries, lineageEntryIds: new Set(entryIds),
    contextWindow: detectWindow(agent?.session, rows),
  });
}

function apply(ctx) {
  const imageText = createImageText(ctx);
  ctx.tools.register({
    name,
    description: "Recover session history missing from the current window. Search text/regex (5 hits/page) or open refs (10/page). " +
      "Combine refs and query to search within the refs first. No arguments shows recent history. " +
      "Use source:file for write/edit content or, without a query, touched files. " +
      "Shell commands and short echoes are excluded from scoring. Open returned image paths with read_image.",
    parameters: {
      type: "object", additionalProperties: false,
      properties: {
        query: { type: "string", description: "Terms or regex, optionally prefixed by refs." },
        refs: {
          anyOf: [{ type: "string" }, { type: "array", items: { type: "string" } }],
          description: "#N, #N-M, #N:text, #N:path (optional :offset:limit or :full), mN or 12-hex memory id.",
        },
        page: { type: "integer", minimum: 1 },
        source: { type: "string", enum: ["all", "file"] },
      },
    },
    output: {
      schema: { type: "string" },
      render: (_args, value) => [{ type: "text", text: String(value ?? "") }],
    },
    execute: (args, exec) => execute(args, exec, { imageText }),
  });
}

export { name, inject, apply, execute as recallExecute, createImageText };
