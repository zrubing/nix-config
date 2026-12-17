// pi-blackhole deterministic compaction — dsh engine adapter.
//
// This is a THIN adapter now: the deterministic compile() pipeline is imported
// from the pi-blackhole package (bundled by nix into ./core/compile.js by the
// dsh-blackhole package in modules/home/dsh/plugins/dsh-blackhole). dsh owns
// only the seams:
// mapping dsh Message[] -> pi Message[] (to-pi.js), recovering the prior
// <compacted-summary> checkpoint, and appending the observational-memory
// injection block. No summary logic lives here — an upstream pi-blackhole
// update flows through a re-build, not a manual re-port.
//
// Subclasses BasicCompactionEngine (dsh-compaction-basic) and overrides ONLY
// summarize(): pressure thresholds, /compact, <compacted-summary> framing and
// the tool-result pruner stay as dsh ships them. This is a backend swap.

import { BasicCompactionEngine } from "@deepseek-ai/dsh-compaction-basic";
import { toPiMessagesWithIndices, messageSeqIndex } from "./to-pi.js";
import { compile } from "./core/compile.js";
import { renderOmInjection } from "./om-store.js";

const name = "blackhole-compact";
const inject = ["llm", "tokenMeter", "sessions"];
const Config = BasicCompactionEngine.Config;

// ── engine subclass: override ONLY summarize() ──────────────────────────────

class BlackholeCompactionEngine extends BasicCompactionEngine {
  async summarize(input, agent, signal) {
    if (signal) signal.throwIfAborted();
    // The summary's `(#N)` refs must be the same namespace recall resolves, so
    // compile() gets the event seq of every message instead of falling back to
    // its own array positions (pi-blackhole's global indices).
    // DSH frames a checkpoint across multiple blocks. Only a host checkpoint
    // can supply previousSummary, and it must not also become fresh transcript.
    const fresh = [];
    const previous = [];
    for (const msg of input.messages) {
      const frame = msg.source?.kind === "compact-checkpoint" && msg.role === "user"
        ? msg.content.map(part => part.text ?? "").join("").match(/<compacted-summary>([\s\S]*)<\/compacted-summary>\s*$/)
        : null;
      if (frame) previous.push(frame[1]);
      else fresh.push(msg);
    }
    const { messages: piMessages, sourceIndices } = toPiMessagesWithIndices(
      fresh,
      messageSeqIndex(agent?.session),
    );
    const summary = compile({
      messages: piMessages,
      sourceIndices,
      previousSummary: previous.join("\n\n"),
    });
    if (!summary || !summary.trim()) {
      throw new Error("deterministic compaction produced no summary content");
    }
    const om = renderOmInjection(agent, signal);
    const text = om ? `${summary}\n\n${om}` : summary;
    return {
      summary: [{ type: "text", text }],
      provider: "pi-blackhole",
      model: "deterministic-vcc",
    };
  }
}

function apply(ctx, config) {
  ctx.plugin(BlackholeCompactionEngine, config);
}

export { name, inject, Config, apply, BlackholeCompactionEngine };
