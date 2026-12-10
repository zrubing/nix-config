// The `bones` tool: project-wide definition lookup over the same tree-sitter
// index that the Emacs frontend (consult-bones) uses. One call answers "where is
// X defined" for every supported language at once, without an LSP and without
// guessing per-language regexes; `ast_grep` stays the tool for structural
// patterns and `rg` for usages.
//
// ## Why the pipeline lives in bash, not in JS
//
// `bones` has no pattern argument: it prints every definition in the tree
// (696 in a small Rust service, six digits in a kernel checkout). Filtering has
// to happen upstream of the executor's output buffer, otherwise a big repo
// fills `maxOutputChars` with records that were about to be discarded and the
// match may never arrive. So the filter is `grep -F` chains (one per term, AND
// semantics) plus `sed -n '1,Np'`, and the model only ever sees surviving lines.
//
// `sed` rather than `head` on purpose: `head` exits after N lines and turns
// every upstream write into EPIPE, so a normal truncated result ships
// `bones: Broken pipe` / `grep: write error: Broken pipe` on stderr, which
// renders as if the call had failed. `sed -n` drains the stream and prints the
// first N lines; there is no early exit, so no noise. The `2>/dev/null` on the
// grep stages only covers the teardown path (timeout/abort), where the
// `[timed out]` marker already explains what happened.
//
// ## Matching contract
//
// Literal substring, over the whole record (file path + definition text), so
// `impl Foo` finds a type's methods and `store.rs` lists one file. Space
// separated terms are AND; matching is case-insensitive unless the input
// contains an uppercase letter (same smart-case rule as consult-bones).
//
// ## Execution seam
//
// Same seam as `dsh-tool-bash`: `ctx.shell.resolve(request)` fills and caps the
// spec, `ctx.shell.execute(spec)` spawns it, `await handle.result()` settles the
// foreground projection. `ShellExecutor` is abstract and exposes no `run()`, so
// the two-step form is the only one that works — a `ctx.shell.run(...)` call
// fails at call time (the service object has no such member), which passthrough
// `inject: ['shell']` cannot catch at load time.
//
// ## Program resolution
//
// PAM gives the dsh --user services a PATH containing
// /etc/profiles/per-user/<user>/bin, where nix installs `bones`
// (nix-config packages/bones). `program` stays configurable for a profile that
// pins it to a store path instead.
//
// POSIX only: the command line is built with POSIX single-quote quoting for the
// bash executor.

import z from "@deepseek-ai/schemastery";
import { isAbsolute, resolve } from "node:path";
import { TOOL_ABORTED, defineTool } from "@deepseek-ai/dsh-tools";
import { HarnessError } from "@deepseek-ai/dsh-llm";
import { canonicalPath, sandboxDenialMarker } from "@deepseek-ai/dsh-sandbox";
import { subprocessSpawnFailure } from "@deepseek-ai/dsh-subprocess";

const name = "tool-bones";
const inject = ["tools", "shell", "shellEnv"];

/** Runtime configuration: the binary and the model-facing output budget. */
const Config = z.object({
	program: z.string().default("bones"),
	maxOutputChars: z.number().default(12000)
});

const LIMIT_DEFAULT = 60;
const LIMIT_MAX = 500;

/** POSIX single-quote one argv item (the executor runs bash -c). */
function shQuote(value) {
	return `'${String(value).replace(/'/g, "'\\''")}'`;
}

/**
 * Translate a preparation/spawn rejection the way `dsh-tool-bash` does: a
 * caller-cancelled run rethrows its own abort reason, and any other errno
 * becomes a `cannot start '<program>'` failure. Without this an ENOENT from a
 * missing binary surfaces as a bare Node error with no tool context.
 */
function launchFailure(error, signal, program) {
	return signal.aborted && error === signal.reason ? error : subprocessSpawnFailure(error, program);
}

/** Resolve an explicit workdir against the session cwd (as dsh-tool-bash). */
function resolveWorkdir(modelWorkdir, exec, policyWorkspaceRoot) {
	const headerCwd = exec.agent?.session.header.cwd;
	const sessionCwd = policyWorkspaceRoot ?? (headerCwd === void 0 ? void 0 : canonicalPath(headerCwd));
	if (modelWorkdir === void 0) return sessionCwd;
	if (sessionCwd !== void 0 && !isAbsolute(modelWorkdir)) return resolve(sessionCwd, modelWorkdir);
	return modelWorkdir;
}

/**
 * Nerd-font private-use glyphs and the double spaces they leave behind are
 * display sugar for the Emacs UI; they cost the model tokens and match nothing.
 */
function cleanLine(line) {
	return line
		.replace(/[\uE000-\uF8FF]/gu, "")
		.replace(/[\u{F0000}-\u{FFFFD}]/gu, "")
		.replace(/\s{2,}/g, " ")
		.trimEnd();
}

/** Shape one finished run into the text the model sees. */
function renderResult(result, limit, cap) {
	let lines = result.stdout.text.split("\n").map(cleanLine).filter((line) => line.trim().length > 0);
	let hidden = 0;
	if (lines.length > limit) {
		hidden = lines.length - limit;
		lines = lines.slice(0, limit);
	}
	let body = lines.join("\n");
	const stderr = result.stderr.text.trim();
	const markers = [];
	if (body === "") body = stderr === "" ? "(no matches)" : "(no output)";
	if (stderr !== "") {
		if (!body.endsWith("\n")) body += "\n";
		body += `[stderr]\n${stderr}`;
	}
	if (result.stdout.truncated) markers.push("[stdout truncated by the executor; narrow paths or raise limit only if this is unexpected]");
	if (result.sandbox?.runnerFailed) markers.push("[sandbox: the sandbox runner itself failed — the command did not run; this is a sandbox problem, not a command failure]");
	else if (result.sandbox?.denied) markers.push(sandboxDenialMarker(result.sandbox.mode));
	if (result.timedOut) markers.push(`[timed out after ${result.timeoutMs}ms]`);
	if (result.signal !== null) markers.push(`[killed by signal: ${result.signal}]`);
	if (hidden > 0) markers.push(`[showing first ${limit}; more matches exist — raise limit or narrow query/paths]`);
	if (body.length > cap) body = `${body.slice(0, cap)}\n[output truncated at ${cap} chars; narrow the query]`;
	if (markers.length === 0) return body;
	if (!body.endsWith("\n")) body += "\n";
	return body + markers.join("\n");
}

function apply(ctx, config = {}) {
	if (process.platform === "win32") throw new Error("tool-bones: POSIX shell quoting only; the win32 pwsh executor is unsupported");
	const program = config.program ?? "bones";
	const maxOutputChars = config.maxOutputChars ?? 12000;
	const defaultMode = ctx.shell.sandboxMode;
	const sandboxPolicy = defaultMode === void 0 ? void 0 : ctx.get("sandboxPolicy");
	if (defaultMode !== void 0 && sandboxPolicy === void 0) throw new Error("tool-bones: the mounted shell executor confines but ctx.sandboxPolicy is missing");
	/** Resolve the complete standing policy for this call when a confining executor is mounted. */
	const resolveSandboxPolicy = (exec) => sandboxPolicy?.resolve(exec.agent === void 0 ? {} : { session: exec.agent.session });

	ctx.tools.register(defineTool({
		name: "bones",
		description: [
			"Project-wide definition lookup: an index of every function, method, type, module and impl that tree-sitter can name, for Rust, Go, C/C++, C#, Java, JS/TS, PHP, Python, Ruby, Lua, Scala, Swift, Zig, OCaml and shell.",
			"Use it to find where a symbol is defined anywhere in the tree in one call — no LSP warm-up, no per-language pattern, no tags file to regenerate; a mid-size repo scans in tens of milliseconds.",
			"`query` is a literal substring matched against the whole record (file path + definition text), so `impl Foo` lists a type's methods and `store.rs` lists one file's definitions. Space-separated terms must all appear; matching is case-insensitive unless the query contains an uppercase letter.",
			"Returns `path:line: definition-head` lines, one per definition. Definitions of nested items repeat their enclosing chain (`impl Foo → fn bar`), so the same name can appear more than once with different paths.",
			"Use rg for usages/callers and ast_grep for structural patterns; neither tells you where a symbol is defined across a whole project this cheaply.",
			"Files with no supported extension (elisp, org, nix, json, yaml) and skipped directories (node_modules, vendor, target, dist, build, dot-dirs) produce no candidates."
		].join(" "),
		parameters: {
			query: {
				type: "string",
				description: "Literal substring to keep; filter terms split on spaces and all must match. Smart-case: any uppercase letter makes it case-sensitive. Omit to list the first definitions found (useful to survey a module or file)."
			},
			paths: {
				type: "string",
				description: "File or directory to index, relative to workdir. Defaults to '.' (the session workspace); pass a common parent directory instead of repeating calls."
			},
			limit: {
				type: "integer",
				description: `Maximum definitions to print. Default ${LIMIT_DEFAULT}, maximum ${LIMIT_MAX}.`
			},
			workdir: {
				type: "string",
				description: "Working directory for this call. Defaults to the session workspace; a relative path is resolved against it."
			}
		},
		output: {
			schema: { type: "string" },
			render: (_args, text) => [{ type: "text", text }]
		},
		isConcurrencySafe: () => true,
		async execute(args, exec) {
			const query = args.query === void 0 ? "" : String(args.query);
			const paths = args.paths === void 0 ? "." : String(args.paths);
			if (paths.trim().length === 0) throw new Error("invalid paths: expected a non-empty string");
			const requested = Number.isInteger(args.limit) ? args.limit : LIMIT_DEFAULT;
			const limit = Math.min(Math.max(requested, 1), LIMIT_MAX);
			const terms = query.split(/\s+/).filter((term) => term.length > 0);
			// Smart-case, same rule as consult-bones: only an uppercase letter (not a
			// case-insensitive [[:upper:]] test) switches matching to case-sensitive.
			const caseFold = !/[A-Z]/.test(query);

			const parts = [`${shQuote(program)} --color never ${shQuote(paths)}`];
			for (const term of terms) parts.push(`grep -F ${caseFold ? "-i " : ""}-- ${shQuote(term)} 2>/dev/null`);
			// `sed -n '1,Np'` (not head): it drains the whole stream, so an
			// ordinary truncation never turns into EPIPE noise on stderr.
			parts.push(`sed -n '1,${limit + 1}p'`);

			const policy = resolveSandboxPolicy(exec);
			const workdir = resolveWorkdir(args.workdir, exec, policy?.workspaceRoot);
			const spec = ctx.shell.resolve({
				command: parts.join(" | "),
				...workdir !== void 0 ? { workdir } : {},
				dshEnv: ctx.shellEnv.collect(exec),
				...policy !== void 0 ? { sandboxPolicy: policy } : {},
				signal: exec.signal
			});
			let result;
			try {
				result = await (await ctx.shell.execute(spec)).result();
			} catch (error) {
				throw launchFailure(error, exec.signal, program);
			}
			if (result.aborted) {
				const error = new HarnessError("tool call aborted", TOOL_ABORTED);
				error.name = "AbortError";
				throw error;
			}
			return renderResult(result, limit, maxOutputChars);
		},
		presentCall: (args) => ({
			card: "generic",
			title: (args.query ?? "") === "" ? "definitions" : args.query,
			kind: "execute",
			rawInput: `${args.query ?? ""}${args.paths === void 0 ? "" : ` · ${args.paths}`}`.trim(),
			content: [{ type: "text", text: "bones · project definition index" }]
		}),
		// `result` is the rendered payload (`{ content: [...] }`), not the raw
		// string execute() returned — same shape ast-grep's presenter consumes.
		presentResult: (_args, result) => {
			const block = result.content.length === 1 ? result.content[0] : void 0;
			const raw = block !== void 0 && block.type === "text" ? block.text : "";
			return {
				card: "generic",
				content: [{ type: "text", text: `\`\`\`\n${raw.replace(/\n+$/, "")}\n\`\`\`` }]
			};
		}
	}));
}

export { Config, apply, inject, name };
