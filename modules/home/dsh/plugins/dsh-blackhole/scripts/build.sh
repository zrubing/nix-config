#!/usr/bin/env bash
# Build the pi-blackhole core bundles that @jojo/dsh-blackhole imports.
#
# Single source of truth for the esbuild bundling of pi-blackhole's pure TS core.
# Both the Nix derivation (modules/home/dsh/plugins/dsh-blackhole/build.nix) and
# a plain `pnpm build` run this script. The only difference is where
# pi-blackhole's source comes from:
#   - Nix:      PI_BLACKHOLE_SRC=<flake input path>
#   - plain:    node_modules/pi-blackhole  (from the pi-blackhole devDependency)
#
# Output: lib/core/compile.js (deterministic compile()) and
#         lib/core/recall.js  (Recall service and ledger renderers)
#         lib/core/om-upstream.js (consolidation pipeline and real Pi agent loop).
set -euo pipefail

SRC="${PI_BLACKHOLE_SRC:-node_modules/pi-blackhole}"
OUT=lib/core
mkdir -p "$OUT"

if [ ! -f "$SRC/src/core/summarize.ts" ]; then
  echo "pi-blackhole source not found at $SRC (set PI_BLACKHOLE_SRC or run \`pnpm install\`)" >&2
  exit 1
fi

scratch=$(realpath "${TMPDIR:-/tmp}")
work=$(mktemp -d "$scratch/blackhole.XXXXXXXX")
[[ $(realpath "$work") == "$scratch"/blackhole.???????? ]] || exit 1
trap 'rm -rf -- "${work:?}"' EXIT
cp -R "$SRC/src" "$work/src"
chmod -R u+w "$work/src"
STUB="$work/tui-stub.mjs"
# pi-tui's wrapTextWithAnsi is the ONE external runtime dep the compile core pulls;
# the adapter replaces it with a self-contained plain-text wrapper.
cat > "$STUB" <<'STUB'
export function wrapTextWithAnsi(text, maxChars = 120) {
  const plain = String(text).replace(/\x1b\[[0-9;]*[A-Za-z]/g, "");
  const words = plain.split(/(\s+)/);
  const lines = []; let line = "";
  for (const w of words) { if (!w) continue; if (line.length + w.length > maxChars && line.length > 0) { lines.push(line.trimEnd()); line = ""; } line += w; }
  if (line) lines.push(line.trimEnd());
  return lines.length > 0 ? lines : [plain];
}
export const visibleWidth = (s) => String(s).replace(/\x1b\[[0-9;]*[A-Za-z]/g, "").length;
STUB

# 1) deterministic compile() core  (alias target must be absolute)
esbuild "$SRC/src/core/summarize.ts" \
  --bundle --platform=node --format=esm \
  --external:@earendil-works/pi-ai --external:typebox \
  --alias:@earendil-works/pi-tui="$STUB" \
  --outfile="$OUT/compile.js" --log-level=warning

# 2) Replace the Pi storage boundaries in a disposable source tree. The service,
# resolver, reverse lookup, drill-down, ranking and budgets stay upstream.
cat > "$work/src/core/load-messages.ts" <<'EOF'
export function loadAllMessages(view, full, lineage) {
  return full ? (lineage ? view.full() : view.drill) : view.search;
}
EOF
ledger="$work/src/om/ledger"
PI_AI_DIR=${PI_AI_DIR:-$PWD/node_modules/@earendil-works/pi-ai}
PI_AGENT_DIR=${PI_AGENT_DIR:-$PWD/node_modules/@earendil-works/pi-agent-core}
TYPEBOX_DIR=${TYPEBOX_DIR:-$PWD/node_modules/typebox}
DSH_LLM_DIR=${DSH_LLM_DIR:-${DSH_INSTALL_DIR:-$PWD/node_modules/@deepseek-ai/dsh}/../dsh-llm}
echo 'export function debugLog() {}; export function withDebugLogContext(_, fn) { return fn(); }' > "$work/src/om/debug-log.ts"
# Build OM before applying the recall-only index adapter. The upstream ledger,
# prompts, schemas, validation, worker loops and consolidation stay intact.
cat > "$work/ai.mjs" <<EOF
export * from '$PI_AI_DIR/dist/utils/event-stream.js';
export * from '$PI_AI_DIR/dist/utils/identity.js';
export * from '$PI_AI_DIR/dist/utils/overflow.js';
export * from '$PI_AI_DIR/dist/utils/transcript.js';
export * from '$PI_AI_DIR/dist/utils/validation.js';
EOF
cat > "$work/om-host.ts" <<'EOF'
import { estimateStringTokens } from './src/om/tokens';
export function estimateTokens(message) {
  return estimateStringTokens(message.content.map(block => block.text ?? block.thinking ?? JSON.stringify(block)).join('\n'));
}
export function calculateContextTokens(usage) { return usage.totalTokens; }
// Storage and provider calls must go through the DSH session adapter.
export function getAgentDir() { throw new Error('Pi storage unavailable in DSH'); }
export function streamSimple() { throw new Error('Missing DSH stream bridge'); }
EOF
cat > "$work/om.ts" <<EOF
export { BlockAssembler } from '$DSH_LLM_DIR/src/assembler.ts';
export { createToolResultMessage } from '$DSH_LLM_DIR/src/message.ts';
export { runConsolidationPipeline, anyStageDue } from './src/om/consolidation';
export { Runtime } from './src/om/runtime';
export { modelKey, cooldownDurationMs } from './src/om/cooldown';
export { foldLedger, isObservation, isReflection, OM_OBSERVATIONS_RECORDED,
  OM_OBSERVATIONS_DROPPED, OM_OBSERVATIONS_UNANCHORED, OM_REFLECTIONS_RECORDED } from './src/om/ledger/index';
export { createAssistantMessageEventStream, getCurrentSystemPrompt, getCurrentTools } from './ai.mjs';
EOF
esbuild "$work/om.ts" --bundle --platform=node --format=esm \
  --alias:@earendil-works/pi-ai="$work/ai.mjs" \
  --alias:@earendil-works/pi-ai/compat="$work/om-host.ts" \
  --alias:@earendil-works/pi-coding-agent="$work/om-host.ts" \
  --alias:@earendil-works/pi-agent-core="$PI_AGENT_DIR/dist/agent-loop.js" \
  --alias:typebox="$TYPEBOX_DIR/build/index.mjs" \
  --outfile="$OUT/om-upstream.js" --log-level=warning

cat > "$work/host.mjs" <<'EOF'
function unavailable() { throw new Error('DSH_PI_HOST_LEAK'); }
export { unavailable as calculateContextTokens, unavailable as estimateTokens, unavailable as getAgentDir };
EOF
cat > "$ledger/index.ts" <<'EOF'
export { recallMemorySources } from './recall.js';
export const buildAliasMap = entries => ({ byId: entries[0].aliases });
export const foldLedger = entries => entries[0].ledger;
export const memoryDetailsFromCompaction = () => undefined;
EOF
# Feed the already normalized DSH records to the upstream evidence resolver.
# In particular, historical DSH reflections legitimately have no support ids.
sed -i '/^export function indexLedger(/,/^}$/c\export function indexLedger(entries) { return entries[0].index; }' "$ledger/recall.ts"
cat > "$work/entry.ts" <<'EOF'
export { runRecall } from './src/core/recall-service';
export { parseRecallModifiers } from './src/core/recall-refs';
export { renderMessage } from './src/core/render-entries';
export { selectPriorObservations, selectReflectionPool, observationToSummaryLine,
  reflectionToSummaryLine, priorityOverflowNote, renderSummary } from './src/om/ledger/render-summary';
export { assignAliasesForSelection } from './src/om/ledger/aliases';
export { classifyCooldownCause } from './src/om/retryable-error';
export { estimateStringTokens } from './src/om/tokens';
EOF
esbuild "$work/entry.ts" \
  --bundle --platform=node --format=esm \
  --alias:@earendil-works/pi-ai="$PI_AI_DIR/dist/utils/overflow.js" \
  --alias:@earendil-works/pi-coding-agent="$work/host.mjs" \
  --alias:@earendil-works/pi-tui="$STUB" \
  --outfile="$OUT/recall.js" --log-level=warning
if grep -q DSH_PI_HOST_LEAK "$OUT/recall.js"; then
  echo 'Pi host dependency survived bundling' >&2
  exit 1
fi
