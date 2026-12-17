// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

import { spawn } from "node:child_process";
import type { AssistantMessage, JsonObject, Message, ThinkingContent } from "@earendil-works/pi-ai";
import {
	type CompactionEntry,
	convertToLlm,
	copyToClipboard,
	type ExtensionAPI,
	type ExtensionCommandContext,
	type ExtensionContext,
	keyHint,
	keyText,
	rawKeyHint,
	type SessionEntry,
	type Theme,
	type ThemeColor,
} from "@earendil-works/pi-coding-agent";
import { decodePrintableKey, matchesKey, type TUI, truncateToWidth } from "@earendil-works/pi-tui";

/* Sib CLI */

type Trace = Record<string, string>;
type LogRow = {
	hash: string;
	parent: string | null;
	names: string[];
	head: boolean;
	summary: string;
};

function sib(args: string[], input = ""): Promise<string> {
	return new Promise((resolve, reject) => {
		// Keep terminal Ctrl+C and the agent's abort signal away from Git.
		const child = spawn("sib", args, { detached: true });
		let out = "",
			err = "";
		child.stdout.setEncoding("utf8").on("data", (s) => (out += s));
		child.stderr.setEncoding("utf8").on("data", (s) => (err += s));
		child.on("error", reject);
		child.stdin.on("error", reject);
		child.on("close", (code, signal) => {
			if (code === 0) resolve(out.trim());
			else reject(new Error(`${args[0]}: ${err.trim() || signal || code}`));
		});
		child.stdin.end(input);
	});
}

function jsonl<T>(output: string): T[] {
	return output ? output.split("\n").map((line) => JSON.parse(line)) : [];
}

async function readGraph(range: string[]) {
	return jsonl<LogRow>(await sib(["log", "--jsonl", "--oneline", ...range]));
}

async function refs() {
	const [out, head] = await Promise.all([
		sib(["ls-refs", "refs/conv/"]),
		sib(["git", "rev-parse", "--verify", "-q", "HEAD"]).catch(() => ""),
	]);
	const names = new Map<string, string[]>();
	for (const line of out ? out.split("\n") : []) {
		const [ref, hash] = line.split(" ");
		names.set(hash, [...(names.get(hash) ?? []), ref.replace(/^refs\/conv\//, "")]);
	}
	return { names, head: head || undefined };
}

async function revList(tip: string, base?: string) {
	return (await sib(["rev-list", tip, ...(base ? ["^" + base] : [])])).split("\n");
}

async function readChain(tip: string) {
	const [hashes, traces] = await Promise.all([
		revList(tip),
		sib(["rev-jsonl", tip]).then(jsonl<Trace>),
	]);
	return traces.map((trace, i) => ({ hash: hashes[i], trace }));
}

function commit(parent: string | undefined, traces: object[]) {
	const input = traces.map((t) => JSON.stringify(t)).join("\n") + "\n";
	return sib(["chain-jsonl", ...(parent ? ["-p", parent] : [])], input);
}

async function save(name: string, hash: string) {
	await sib(["save", "--", name, hash]);
}

/* Conversion */

function* toTraces(entries: SessionEntry[]) {
	for (const entry of entries) {
		if (entry.type !== "message") continue;
		const m = entry.message;
		if (m.role === "user" || m.role === "toolResult") {
			const content =
				typeof m.content === "string"
					? m.content
					: m.content.map((c) => (c.type === "text" ? c.text : "[image omitted]")).join("\n");
			if (m.role === "user") yield { type: "message", role: m.role, content };
			else
				yield {
					type: "function_call_output",
					call_id: callId(m.toolCallId),
					content,
					...(m.isError && { "pi:error": "true" }),
				};
		} else if (m.role === "assistant" && m.stopReason !== "error") {
			const pi = { "pi:model": m.model };
			for (const c of m.content) {
				if (c.type === "thinking") {
					const trace = reasoningTrace(m.api, c);
					if (trace) yield { ...trace, ...pi };
				}
				if (c.type === "text") yield { type: "message", role: m.role, content: c.text, ...pi };
				if (c.type === "toolCall")
					yield {
						type: "function_call",
						call_id: callId(c.id),
						name: c.name,
						content: JSON.stringify(c.arguments),
						...pi,
					};
			}
		}
	}
}

// Pi joins OpenAI's call_id and item id as call_x|fc_y. Keep only the
// call_id, as sib ask does; Anthropic refuses ids with |.
function callId(id: string): string {
	return id.split("|")[0];
}

function reasoningTrace(api: string, c: ThinkingContent): Trace | undefined {
	const signature = c.thinkingSignature;
	if (c.redacted) {
		if (api === "anthropic-messages" && signature)
			return { type: "reasoning", "anthropic:data": signature };
		return undefined;
	}
	const trace = { type: "reasoning", summary: c.thinking };
	if (!signature) return trace;
	if (api === "anthropic-messages") return { ...trace, "anthropic:signature": signature };
	if (api === "openai-responses") {
		// Pi keeps the whole reasoning item; sib ask keeps only its encrypted_content.
		try {
			const item = JSON.parse(signature);
			if (item?.type === "reasoning")
				return item.encrypted_content
					? { ...trace, encrypted_content: item.encrypted_content }
					: trace;
		} catch {}
	}
	return { ...trace, "pi:thinkingSignature": signature };
}

function toThinking(t: Trace, api: string): ThinkingContent {
	const thinking = t.summary ?? "";
	if (t["anthropic:data"])
		return {
			type: "thinking",
			thinking: "[Reasoning redacted]",
			thinkingSignature: t["anthropic:data"],
			redacted: true,
		};
	if (t["anthropic:signature"])
		return { type: "thinking", thinking, thinkingSignature: t["anthropic:signature"] };
	if (t["pi:thinkingSignature"])
		return { type: "thinking", thinking, thinkingSignature: t["pi:thinkingSignature"] };
	// Older Pi chains stored other providers' signatures here too.
	const value = t.encrypted_content;
	if (!value) return { type: "thinking", thinking };
	return {
		type: "thinking",
		thinking,
		thinkingSignature:
			api !== "openai-responses"
				? value
				: JSON.stringify({
						type: "reasoning",
						summary: thinking ? [{ type: "summary_text", text: thinking }] : [],
						content: [],
						encrypted_content: value,
					}),
	};
}

type Lookup = (model: string) => { api: string; provider: string } | undefined;

function origin(t: Trace, lookup: Lookup) {
	const model = t["pi:model"];
	if (!model) return { api: "sib", provider: "sib", model: t["sib:model"] ?? "sib" };
	// A model Pi does not know cannot be the current one, so any api keeps it foreign.
	const known = lookup(model);
	return { api: known?.api ?? "sib", provider: known?.provider ?? "sib", model };
}

function assistant(t: Trace, lookup: Lookup): AssistantMessage {
	return {
		role: "assistant",
		content: [],
		...origin(t, lookup),
		timestamp: 0,
		stopReason: "stop",
		usage: {
			input: 0,
			output: 0,
			cacheRead: 0,
			cacheWrite: 0,
			totalTokens: 0,
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
		},
	};
}

// A trace Pi has no message for: a result without its call, or a role Pi
// does not know.
function compat(t: Trace, lookup: Lookup) {
	const message = assistant(t, lookup);
	message.content.push({ type: "text", text: t.content ?? "" });
	return message;
}

function toolArguments(content = ""): JsonObject {
	try {
		const value = JSON.parse(content);
		if (value && typeof value === "object" && !Array.isArray(value)) return value;
	} catch {}
	return {};
}

// The inverse of toTraces. A Pi assistant message spans several traces, so its
// entry maps to the last of them.
function toPiMessages(chain: { hash: string; trace: Trace }[], lookup: Lookup) {
	const out: { hash: string; message: Message }[] = [];
	const toolNames = new Map<string, string>();
	let turn: AssistantMessage | undefined;
	for (const { hash, trace: t } of chain) {
		const type = t.type ?? "message";
		if (
			type === "function_call" ||
			type === "reasoning" ||
			(type === "message" && t.role === "assistant")
		) {
			const next = assistant(t, lookup);
			if (!turn || turn.provider !== next.provider || turn.model !== next.model) {
				turn = next;
				out.push({ hash, message: turn });
			}
			out.at(-1)!.hash = hash;
			if (type === "function_call") {
				toolNames.set(t.call_id, t.name);
				turn.content.push({
					type: "toolCall",
					id: t.call_id,
					name: t.name,
					arguments: toolArguments(t.content),
				});
				turn.stopReason = "toolUse";
			} else if (type === "reasoning") {
				turn.content.push(toThinking(t, turn.api));
			} else {
				turn.content.push({ type: "text", text: t.content ?? "" });
			}
			continue;
		}
		turn = undefined;
		const toolName = type === "function_call_output" ? toolNames.get(t.call_id) : undefined;
		if (toolName) {
			out.push({
				hash,
				message: {
					role: "toolResult",
					toolCallId: t.call_id,
					toolName,
					content: [{ type: "text", text: t.content ?? "" }],
					isError: !!t["pi:error"],
					timestamp: 0,
				},
			});
		} else if (type === "message" && (t.role === "user" || t.role === "system")) {
			out.push({ hash, message: { role: t.role, content: t.content ?? "", timestamp: 0 } });
		} else {
			out.push({ hash, message: compat(t, lookup) });
		}
	}
	return out;
}

/* State */

// Pi reloads the extension on every session switch; the Sib session must survive it.
const key = Symbol.for("sib.pi.session");
type SibSession = {
	tips: Set<string>;
	anchors: Map<string, string>; // Pi entry ID -> Sib hash, current Pi session only
	// The pi of the newest extension instance; a replaced session's pi is stale.
	pi?: ExtensionAPI;
	// Every row read so far, parents first. A hash fixes its row; only refs move.
	graph: Map<string, { parent: string | null; summary: string }>;
};
const runtime = globalThis as typeof globalThis & { [key]?: SibSession };
const session: SibSession = (runtime[key] ??= {
	tips: new Set(),
	anchors: new Map(),
	graph: new Map(),
});

let queue = Promise.resolve();

function headOf(branch: SessionEntry[]) {
	const entry = branch.findLast((e) => session.anchors.has(e.id));
	return entry && session.anchors.get(entry.id);
}

// A tip on the chain that now ends at `tip` is no longer a tip.
function advance(chain: Iterable<string | undefined>, tip: string) {
	for (const hash of chain) if (hash) session.tips.delete(hash);
	session.tips.add(tip);
}

// Commit on `base`, mapping each entry to the commit of its last trace.
async function commitEntries(base: string | undefined, entries: [SessionEntry, object[]][]) {
	const traces = entries.flatMap(([, t]) => t);
	if (!traces.length) return base;
	const tip = await commit(base, traces);
	const hashes = await revList(tip, base);
	if (hashes.length !== traces.length) throw new Error(`unexpected chain below ${tip}`);
	let n = 0;
	for (const [entry, t] of entries) {
		n += t.length;
		const hash = n ? hashes[n - 1] : base;
		if (hash) session.anchors.set(entry.id, hash);
	}
	advance(await revList(tip), tip);
	return tip;
}

// The summary as the model sees it, then the messages the compaction kept.
function compactionTraces(entry: CompactionEntry, branch: SessionEntry[]) {
	const [summary] = convertToLlm([
		{
			role: "compactionSummary",
			summary: entry.summary,
			tokensBefore: entry.tokensBefore,
			timestamp: 0,
		},
	]);
	const text =
		summary.role === "user" &&
		typeof summary.content !== "string" &&
		summary.content[0]?.type === "text"
			? summary.content[0].text
			: entry.summary;
	const kept = branch.slice(
		branch.findIndex((e) => e.id === entry.firstKeptEntryId),
		branch.indexOf(entry),
	);
	return [{ type: "message", role: "user", content: text }, ...toTraces(kept)];
}

// Returns the tip the branch ends at.
async function commitBranch(branch: SessionEntry[]) {
	const { anchors } = session;
	const i = branch.findLastIndex((e) => anchors.has(e.id));
	let base = i < 0 ? undefined : anchors.get(branch[i].id);
	let rest = branch.slice(i + 1);
	// A compaction starts a new chain; the original stays as it was.
	const c = rest.findLastIndex((e) => e.type === "compaction");
	if (c >= 0) {
		await commitEntries(
			base,
			rest.slice(0, c).map((e) => [e, Array.from(toTraces([e]))]),
		);
		const entry = rest[c] as CompactionEntry;
		base = await commitEntries(undefined, [[entry, compactionTraces(entry, branch)]]);
		rest = rest.slice(c + 1);
	}
	return commitEntries(
		base,
		rest.map((e) => [e, Array.from(toTraces([e]))]),
	);
}

function sync(ctx: ExtensionContext) {
	if (!ctx.sessionManager.getSessionFile()) return;
	const branch = ctx.sessionManager.getBranch();
	const status = (text?: string) => {
		if (ctx.hasUI) ctx.ui.setStatus("sib", text);
	};
	queue = queue
		.then(async () => {
			status("syncing...");
			const tip = await commitBranch(branch);
			status(tip && `* ${tip.slice(0, 7)}`);
		})
		.catch((error) => {
			status();
			const msg = `sib: ${error.message}`;
			if (ctx.hasUI) ctx.ui.notify(msg, "error");
			else console.error(msg);
		});
}

// Like sib log --all plus the tips, but reads only the rows not read before.
async function readAll(): Promise<LogRow[]> {
	const { graph } = session;
	const { names, head } = await refs();
	const tips = new Set([...(head ? [head] : []), ...names.keys(), ...session.tips]);
	const known = [...tips].filter((h) => graph.has(h));
	if (known.length < tips.size) {
		const fresh = [...tips].filter((h) => !graph.has(h));
		// On stdin, git takes the hashes as they are; as arguments, Sib resolves each one.
		const input = [...fresh, ...known.map((h) => "^" + h)].join("\n") + "\n";
		const rows = jsonl<LogRow>(await sib(["log", "--jsonl", "--oneline", "--", "--stdin"], input));
		for (const { hash, parent, summary } of rows)
			if (!graph.has(hash)) graph.set(hash, { parent, summary });
	}
	// The cache keeps chains whose refs are gone; show only what the tips reach.
	const reach = new Set<string>();
	for (const tip of tips)
		for (let h: string | null = tip; h && graph.has(h) && !reach.has(h); h = graph.get(h)!.parent)
			reach.add(h);
	const rows: LogRow[] = [];
	for (const [hash, { parent, summary }] of graph)
		if (reach.has(hash)) {
			rows.push({ hash, parent, names: names.get(hash) ?? [], head: hash === head, summary });
			// Loading a user message checks out its parent, which then has a child;
			// the child's tip reaches it, so it is no longer a tip.
			if (parent) session.tips.delete(parent);
		}
	return rows;
}

/* UI */

type Pick = { action: "load" | "save" | "edit"; hash: string };
type ViewOptions = { focus?: string; select?: string; range: boolean };
type Keys = { matches(data: string, id: string): boolean };
type ToolsState = { getToolsExpanded(): boolean; setToolsExpanded(expanded: boolean): void };
type Line = { refs: string[]; kind: string; text: string };
type Node = { hash: string; parent?: Node; children: Node[]; line: Line };
type Row = { node: Node; prefix: string };
type Forest = ReturnType<typeof buildForest>;

function buildForest(rows: LogRow[], tips: Set<string>, current?: string) {
	const roots: Node[] = [];
	const nodes = new Map<string, Node>();
	let leaf: string | undefined;
	for (const { hash, parent, names, head, summary } of rows) {
		const refs = [];
		if (head) refs.push("HEAD");
		// Neither is a valid ref name.
		if (hash === current) refs.push("*");
		else if (tips.has(hash) && !names.length) refs.push("?");
		refs.push(...names);
		if (hash === current || (head && !leaf)) leaf = hash;
		const [, kind, text] = /^(?:message: )?([\w-]+): ?(.*)$/s.exec(summary) ?? [
			undefined,
			"?",
			summary,
		];
		// A range can omit the parent of its root.
		const up = parent ? nodes.get(parent) : undefined;
		const node: Node = {
			hash,
			parent: up,
			children: [],
			line: { refs, kind, text: text.replace(/[\x00-\x1f\x7f-\x9f]/g, " ") },
		};
		(up?.children ?? roots).push(node);
		nodes.set(hash, node);
	}
	return { roots, nodes, leaf };
}

// A hidden node hands its children to the nearest shown ancestor.
function lift(nodes: Node[], shown: (n: Node) => boolean) {
	const out: Node[] = [];
	const stack = [...nodes].reverse();
	while (stack.length) {
		const n = stack.pop()!;
		if (shown(n)) out.push(n);
		else stack.push(...[...n.children].reverse());
	}
	return out;
}

// A chain stays in one column; only a fork indents.
function layout(roots: Node[], shown: (n: Node) => boolean) {
	const rows: Row[] = [];
	const stack: [Node, string, string][] = lift(roots, shown)
		.reverse()
		.map((n) => [n, "", ""]);
	while (stack.length) {
		const [node, indent, branch] = stack.pop()!;
		rows.push({ node, prefix: indent + branch });
		const kids = lift(node.children, shown);
		const next = indent + (branch === "├─ " ? "│  " : branch ? "   " : "");
		if (kids.length === 1) stack.push([kids[0], next, ""]);
		else kids.reverse().forEach((kid, i) => stack.push([kid, next, i ? "├─ " : "└─ "]));
	}
	return rows;
}

const kindColor: Record<string, ThemeColor> = {
	user: "accent",
	assistant: "success",
	function_call: "muted",
	function_call_output: "muted",
	reasoning: "muted",
};

// Like git log --oneline --decorate.
function drawLine(theme: Theme, hash: string, { refs, kind, text }: Line) {
	const yellow = (s: string) => theme.fg("warning", s);
	const decoration = refs.length
		? yellow(" (") + refs.map((r) => theme.fg("mdLink", r)).join(yellow(", ")) + yellow(")")
		: "";
	return `${yellow(hash.slice(0, 7))}${decoration} ${theme.fg(kindColor[kind] ?? "dim", `[${kind}]`)} ${text}`;
}

const tools = ["function_call", "function_call_output", "reasoning"];
const filters: Record<string, { name: string; test: (l: Line) => boolean }> = {
	"app.tree.filter.labeledOnly": { name: "refs", test: (l) => l.refs.length > 0 },
	"app.tree.filter.userOnly": { name: "user", test: (l) => l.kind === "user" },
};

class SibTreeView {
	// PageUp/PageDown move in the tree instead of scrolling the transcript.
	capturesViewportInput = true;
	private tui: TUI;
	private theme: Theme;
	private keys: Keys;
	private forest: Forest;
	private opts: ViewOptions;
	private done: (pick?: Pick) => void;
	private notify: (msg: string) => void;
	private pi: ToolsState;
	private active = new Set<Node>();
	private focus?: Node;
	private filter?: string;
	private query = "";
	private rows: Row[] = [];
	private index = 0;

	constructor(
		tui: TUI,
		theme: Theme,
		keys: Keys,
		forest: Forest,
		opts: ViewOptions,
		done: (pick?: Pick) => void,
		notify: (msg: string) => void,
		pi: ToolsState,
	) {
		this.pi = pi;
		this.tui = tui;
		this.theme = theme;
		this.keys = keys;
		this.forest = forest;
		this.opts = opts;
		this.done = done;
		this.notify = notify;
		for (let n = forest.nodes.get(forest.leaf ?? ""); n; n = n.parent) this.active.add(n);
		this.focus = opts.focus ? forest.nodes.get(opts.focus) : undefined;
		this.refresh(opts.select ?? forest.leaf);
	}

	private get selected() {
		return this.rows[this.index]?.node;
	}

	private get height() {
		return Math.max(5, Math.floor(this.tui.terminal.rows / 2));
	}

	private refresh(hash = this.selected?.hash) {
		const filter = this.filter ? filters[this.filter].test : () => true;
		// Pi's Ctrl+O state: collapsed tool output hides tool calls and reasoning too.
		const expanded = this.pi.getToolsExpanded();
		const test = (l: Line) => filter(l) && (expanded || !tools.includes(l.kind));
		const words = this.query.toLowerCase().split(/\s+/).filter(Boolean);
		const text = ({ hash, line }: Node) =>
			[hash, ...line.refs, line.kind, line.text].join(" ").toLowerCase();
		let root = this.focus;
		while (root?.parent) root = root.parent;
		this.rows = layout(
			root ? [root] : this.forest.roots,
			(n) => test(n.line) && words.every((w) => text(n).includes(w)),
		);
		const at = new Map(this.rows.map((r, i) => [r.node, i]));
		let n = this.forest.nodes.get(hash ?? "");
		while (n && !at.has(n)) n = n.parent;
		this.index = n ? at.get(n)! : 0;
	}

	private move(by: number, wrap = false) {
		const n = this.rows.length;
		if (!n) return;
		this.index = wrap ? (this.index + by + n) % n : Math.max(0, Math.min(n - 1, this.index + by));
	}

	private title() {
		const hash = this.focus?.hash ?? "";
		const name = this.focus?.line.refs.join(", ") || hash.slice(0, 7);
		const scope = this.opts.range
			? "[range]"
			: this.focus
				? `[focused (${name})] Tab:all`
				: "[all] Tab:focus";
		const filter = this.filter ? ` [${filters[this.filter].name}]` : "";
		return this.theme.fg("accent", "Sib tree") + ` ${scope}${filter}  /` + this.query;
	}

	render(width: number) {
		const t = this.theme;
		const start = Math.max(
			0,
			Math.min(this.index - Math.floor(this.height / 2), this.rows.length - this.height),
		);
		const body = this.rows.slice(start, start + this.height).map(({ node, prefix }, i) => {
			const selected = start + i === this.index;
			const line = drawLine(t, node.hash, node.line);
			const text =
				(selected ? t.fg("accent", "› ") : "  ") +
				t.fg("dim", prefix) +
				(this.active.has(node) ? t.fg("accent", "• ") : "") +
				(selected ? t.bold(line) : line);
			return selected
				? t.bg("selectedBg", truncateToWidth(text, width))
				: truncateToWidth(text, width);
		});
		if (!body.length) body.push(t.fg("muted", "  No entries found"));
		const count = t.fg("muted", `  (${this.rows.length ? this.index + 1 : 0}/${this.rows.length})`);
		const refs = "app.tree.filter.labeledOnly";
		const hints = [
			keyHint("tui.select.confirm", "load"),
			keyHint("app.tree.editLabel", "save as"),
			rawKeyHint("ctrl+e", "edit"),
			this.filter === refs ? t.fg("accent", `${keyText(refs)} refs`) : keyHint(refs, "refs"),
			keyHint("app.message.copy", "copy hash"),
			keyHint("tui.select.cancel", "close"),
		].join("  ");
		return [truncateToWidth(this.title(), width), ...body, count, truncateToWidth(hints, width)];
	}

	invalidate() {}

	handleInput(data: string) {
		const is = (id: string) => this.keys.matches(data, id);
		const filter = Object.keys(filters).find(is);
		const node = this.selected;
		if (is("app.tools.expand")) {
			this.pi.setToolsExpanded(!this.pi.getToolsExpanded());
			this.refresh();
		} else if (!this.opts.range && matchesKey(data, "tab")) {
			if (this.focus) this.focus = undefined;
			else if (node) this.focus = node;
			this.refresh();
		} else if (filter) {
			this.filter = this.filter === filter ? undefined : filter;
			this.refresh();
		} else if (is("tui.select.up")) this.move(-1, true);
		else if (is("tui.select.down")) this.move(1, true);
		else if (is("tui.select.pageUp")) this.move(-this.height);
		else if (is("tui.select.pageDown")) this.move(this.height);
		else if (is("tui.select.confirm")) {
			if (node) this.done({ action: "load", hash: node.hash });
		} else if (is("app.tree.editLabel")) {
			if (node) this.done({ action: "save", hash: node.hash });
		} else if (matchesKey(data, "ctrl+e")) {
			if (node) this.done({ action: "edit", hash: node.hash });
		} else if (is("app.message.copy")) {
			if (node) copyToClipboard(node.hash).catch((e) => this.notify(String(e)));
		} else if (is("tui.select.cancel")) {
			if (!this.query) return this.done();
			this.query = "";
			this.refresh();
		} else if (is("tui.editor.deleteCharBackward")) {
			this.query = this.query.slice(0, -1);
			this.refresh();
		} else {
			const text = decodePrintableKey(data) ?? data;
			if ([...text].some((c) => c < " " || (c >= "\x7f" && c <= "\x9f"))) return;
			this.query += text;
			this.refresh();
		}
		this.tui.requestRender();
	}
}

function pickChain(ctx: ExtensionCommandContext, forest: Forest, opts: ViewOptions) {
	return ctx.ui.custom<Pick | undefined>(
		(tui, theme, keys, done) =>
			new SibTreeView(
				tui,
				theme,
				keys,
				forest,
				opts,
				done,
				(msg) => ctx.ui.notify(msg, "error"),
				ctx.ui,
			),
	);
}

/* Commands */

async function checkout(
	ctx: ExtensionCommandContext,
	hash: string | undefined,
	editorText?: string,
) {
	await ctx.waitForIdle();
	const chain = hash ? await readChain(hash) : [];
	const registry = ctx.modelRegistry;
	const lookup: Lookup = (id) => registry.getAll().find((m) => m.id === id);
	await ctx.newSession({
		async setup(sm) {
			for (const { hash, message } of toPiMessages(chain, lookup))
				session.anchors.set(sm.appendMessage(message), hash);
			if (hash)
				advance(
					chain.map((c) => c.hash),
					hash,
				);
		},
		async withSession(ctx) {
			if (editorText !== undefined) ctx.ui.setEditorText(editorText);
			// Any tool's <prefix>:model names the model.
			const id = chain
				.map(
					({ trace }) => Object.entries(trace).find(([k]) => k.split(":").at(-1) === "model")?.[1],
				)
				.findLast(Boolean);
			const model = id && ctx.modelRegistry.getAvailable().find((m) => m.id === id);
			if (model) await session.pi?.setModel(model);
		},
	});
}

const isText = (t: Trace) => (t.type ?? "message") === "message" && typeof t.content === "string";

// Like Pi's /tree, a user message goes back to the editor to be resent.
async function load(ctx: ExtensionCommandContext, hash: string) {
	const chain = await readChain(hash);
	const { trace } = chain.at(-1)!;
	if (isText(trace) && trace.role === "user")
		await checkout(ctx, chain.at(-2)?.hash, trace.content);
	else await checkout(ctx, hash);
}

// Edit a message of the current chain and rebuild the chain above it.
async function edit(ctx: ExtensionCommandContext, hash: string, current?: string) {
	const chain = current ? await readChain(current) : [];
	const i = chain.findIndex((c) => c.hash === hash);
	if (i < 0) return ctx.ui.notify("Only the current chain can be edited", "error");
	const { trace } = chain[i];
	if (!isText(trace)) return ctx.ui.notify("Only text messages can be edited", "error");
	const content = await ctx.ui.editor(`Edit ${hash.slice(0, 10)}`, trace.content);
	if (content === undefined || content === trace.content) return;
	const rest = chain.slice(i + 1).map((c) => c.trace);
	await checkout(ctx, await commit(chain[i - 1]?.hash, [{ ...trace, content }, ...rest]));
}

async function saveAs(ctx: ExtensionCommandContext, hash: string) {
	const name = (await ctx.ui.input(`Save ${hash.slice(0, 10)} as`))?.trim();
	if (!name) return;
	await save(name, hash);
	ctx.ui.notify(`Saved ${hash.slice(0, 10)} as ${name}`, "info");
}

async function browse(ctx: ExtensionCommandContext, args: string) {
	if (ctx.mode !== "tui") throw new Error("The Sib tree requires interactive mode");
	if (args.startsWith("-")) throw new Error("usage: /sib [<range>]");
	const range = !!args;
	const current = headOf(ctx.sessionManager.getBranch());

	const rows = range ? await readGraph([args]) : await readAll();
	if (!rows.length) return ctx.ui.notify("No Sib history in this range", "info");
	const pick = await pickChain(
		ctx,
		buildForest(rows, session.tips, current),
		// Reverse topological order puts the range tip last.
		{
			focus: range ? undefined : current,
			select: range ? rows.at(-1)!.hash : undefined,
			range,
		},
	);

	if (pick?.action === "load") await load(ctx, pick.hash);
	if (pick?.action === "save") await saveAs(ctx, pick.hash);
	if (pick?.action === "edit") await edit(ctx, pick.hash, current);
}

export default function (pi: ExtensionAPI) {
	session.pi = pi;
	pi.on("turn_end", (_, ctx) => sync(ctx));
	pi.on("agent_settled", (_, ctx) => sync(ctx));
	pi.on("session_compact", (_, ctx) => sync(ctx));
	pi.on("session_shutdown", async (event, ctx) => {
		await queue;
		const hash = headOf(ctx.sessionManager.getBranch());
		// Print after Pi restores the terminal, including on signals.
		if (event.reason === "quit" && hash)
			process.once("exit", () => process.stdout.write(`Sib chain: ${hash}\n`));
		if (event.reason !== "reload") session.anchors.clear();
	});

	pi.registerCommand("sib", {
		description: "Browse the Sib tree: /sib [<range>]",
		async handler(args, ctx) {
			try {
				await queue;
				await browse(ctx, args.trim());
			} catch (error) {
				ctx.ui.notify(`sib: ${error}`, "error");
			}
		},
	});
}
