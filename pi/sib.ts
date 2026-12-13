// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

import { spawn } from "node:child_process";
import { copyToClipboard, keyHint, keyText, TreeSelectorComponent,
	type ExtensionAPI, type ExtensionCommandContext, type ExtensionContext,
	type SessionEntry, type SessionTreeNode, type Theme, type ThemeColor,
} from "@earendil-works/pi-coding-agent";
import { matchesKey, truncateToWidth, type TUI } from "@earendil-works/pi-tui";
import type { AssistantMessage, JsonObject, ThinkingContent, ToolResultMessage, UserMessage } from "@earendil-works/pi-ai";

/* Sib CLI */

type Trace = Record<string, string>;
type LogRow = { hash: string; parent: string | null; names: string[]; head: boolean; summary: string };

function sib(args: string[], input = ""): Promise<string> {
	return new Promise((resolve, reject) => {
		// Keep terminal Ctrl+C and the agent's abort signal away from Git.
		const child = spawn("sib", args, { detached: true });
		let out = "", err = "";
		child.stdout.setEncoding("utf8").on("data", s => out += s);
		child.stderr.setEncoding("utf8").on("data", s => err += s);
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
	return output ? output.split("\n").map(line => JSON.parse(line)) : [];
}

async function readGraph(range: string[]) {
	return jsonl<LogRow>(await sib(["log", "--jsonl", "--oneline", ...range]));
}

async function revList(tip: string, base?: string) {
	return (await sib(["rev-list", tip, ...(base ? ["^" + base] : [])])).split("\n");
}

async function readChain(tip: string) {
	const [hashes, traces] = await Promise.all([revList(tip), sib(["rev-jsonl", tip]).then(jsonl<Trace>)]);
	return traces.map((trace, i) => ({ hash: hashes[i], trace }));
}

function commit(parent: string | undefined, traces: object[]) {
	const input = traces.map(t => JSON.stringify(t)).join("\n") + "\n";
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
			const content = typeof m.content === "string" ? m.content :
				m.content.map(c => c.type === "text" ? c.text : "[image omitted]").join("\n");
			if (m.role === "user") yield { type: "message", role: m.role, content };
			else yield { type: "function_call_output", call_id: callId(m.toolCallId), content,
				...(m.isError && { "pi:error": "true" }) };
		} else if (m.role === "assistant" && m.stopReason !== "error") {
			const pi = { "pi:provider": m.provider, "pi:model": m.model };
			for (const c of m.content) {
				if (c.type === "thinking" && !c.redacted)
					yield { type: "reasoning", ...reasoningKeys(c, m.api), ...pi };
				if (c.type === "text")
					yield { type: "message", role: m.role, content: c.text, ...pi };
				if (c.type === "toolCall")
					yield { type: "function_call", call_id: callId(c.id), name: c.name,
						content: JSON.stringify(c.arguments), ...pi };
			}
		}
	}
}

// Pi joins OpenAI's call_id and item id as call_x|fc_y. Keep only the
// call_id, as sib ask does; Anthropic refuses ids with |.
function callId(id: string): string {
	return id.split("|")[0];
}

// Spell the provider's opaque reasoning in its own API field names.
function reasoningKeys(c: ThinkingContent, api: string): Trace {
	const signature = c.thinkingSignature;
	if (!signature) return { content: c.thinking };
	if (api === "anthropic-messages")
		return { content: c.thinking, signature };
	try {
		// openai-responses keeps the whole reasoning item.
		const item = JSON.parse(signature);
		if (item?.type === "reasoning")
			return { content: c.thinking, ...(item.encrypted_content && { encrypted_content: item.encrypted_content }) };
	} catch {}
	return { content: c.thinking, "pi:signature": signature };
}

function toThinking(t: Trace): ThinkingContent {
	const thinking = t.content ?? "";
	if (t.encrypted_content) return { type: "thinking", thinking, thinkingSignature: JSON.stringify({
		type: "reasoning", summary: thinking ? [{ type: "summary_text", text: thinking }] : [],
		content: [], encrypted_content: t.encrypted_content }) };
	if (t.signature) return { type: "thinking", thinking, thinkingSignature: t.signature };
	if (t["pi:signature"]) return { type: "thinking", thinking, thinkingSignature: t["pi:signature"] };
	return { type: "thinking", thinking };
}

type ApiOf = (provider: string, model: string) => string | undefined;

// Messages from elsewhere stay foreign to every Pi model, so pi-ai normalizes them.
function origin(t: Trace, apiOf: ApiOf) {
	const provider = t["pi:provider"], model = t["pi:model"];
	const api = provider && model && apiOf(provider, model);
	return api ? { api, provider, model } : { api: "sib", provider: "sib", model: t["sib:model"] ?? "sib" };
}

function assistant(t: Trace, apiOf: ApiOf): AssistantMessage {
	return {
		role: "assistant", content: [], ...origin(t, apiOf), timestamp: 0, stopReason: "stop",
		usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0,
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
	};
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
function toPiMessages(chain: { hash: string; trace: Trace }[], apiOf: ApiOf) {
	const out: { hash: string; message: UserMessage | AssistantMessage | ToolResultMessage }[] = [];
	const toolNames = new Map<string, string>();
	let turn: AssistantMessage | undefined;
	for (const { hash, trace: t } of chain) {
		const type = t.type ?? "message";
		if (type === "function_call" || type === "reasoning" || (type === "message" && t.role === "assistant")) {
			const next = assistant(t, apiOf);
			if (!turn || turn.provider !== next.provider || turn.model !== next.model) {
				turn = next;
				out.push({ hash, message: turn });
			}
			out.at(-1)!.hash = hash;
			if (type === "function_call") {
				toolNames.set(t.call_id, t.name);
				turn.content.push({ type: "toolCall", id: t.call_id, name: t.name, arguments: toolArguments(t.content) });
				turn.stopReason = "toolUse";
			} else if (type === "reasoning") {
				turn.content.push(toThinking(t));
			} else {
				turn.content.push({ type: "text", text: t.content ?? "" });
			}
			continue;
		}
		turn = undefined;
		const toolName = type === "function_call_output" ? toolNames.get(t.call_id) : undefined;
		if (toolName) {
			out.push({ hash, message: { role: "toolResult", toolCallId: t.call_id, toolName,
				content: [{ type: "text", text: t.content ?? "" }], isError: !!t["pi:error"], timestamp: 0 } });
		} else if (type === "message" && t.role === "user") {
			out.push({ hash, message: { role: "user", content: t.content ?? "", timestamp: 0 } });
		} else {
			// Never privileged instructions, and never a result without its call.
			const message = assistant({}, apiOf);
			message.content.push({ type: "text", text: `[${t.role ?? type}] ${t.content ?? ""}` });
			out.push({ hash, message });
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
};
const runtime = globalThis as typeof globalThis & { [key]?: SibSession };
const session: SibSession = runtime[key] ??= { tips: new Set(), anchors: new Map() };

let queue = Promise.resolve();

function headOf(branch: SessionEntry[]) {
	const entry = branch.findLast(e => session.anchors.has(e.id));
	return entry && session.anchors.get(entry.id);
}

async function commitBranch(branch: SessionEntry[]) {
	const { tips, anchors } = session;
	const base = headOf(branch);
	const rest = branch.slice(branch.findLastIndex(e => anchors.has(e.id)) + 1);
	const perEntry = rest.map(e => Array.from(toTraces([e])));
	const traces = perEntry.flat();
	if (!traces.length) return;
	const tip = await commit(base, traces);
	const hashes = await revList(tip, base);
	if (hashes.length !== traces.length) throw new Error(`unexpected chain below ${tip}`);
	let n = 0;
	rest.forEach((e, i) => {
		n += perEntry[i].length;
		const hash = n ? hashes[n - 1] : base;
		if (hash) anchors.set(e.id, hash);
	});
	if (base) tips.delete(base);
	tips.add(tip);
}

function sync(ctx: ExtensionContext) {
	if (!ctx.sessionManager.getSessionFile()) return;
	const branch = ctx.sessionManager.getBranch();
	// Pi resends the prompt of a failed run; committing the attempt would leave a dead tip.
	const last = branch.findLast(e => e.type === "message");
	if (last?.type === "message" && last.message.role === "assistant" && last.message.stopReason === "error") return;
	queue = queue.then(() => commitBranch(branch)).catch(error => {
		const msg = `sib: ${error.message}`;
		if (ctx.hasUI) ctx.ui.notify(msg, "error");
		else console.error(msg);
	});
}

/* UI */

type Forest = ReturnType<typeof buildForest>;
type Pick = { action: "load" | "save"; hash: string };
type TreeList = ReturnType<TreeSelectorComponent["getTreeList"]>;
type ViewOptions = { focus?: string; select?: string; range: boolean };

// Sib hashes masquerade as Pi entry IDs here; never pass them to navigateTree.
function buildForest(rows: LogRow[], tips: Set<string>, current?: string) {
	const roots: SessionTreeNode[] = [];
	const nodes = new Map<string, SessionTreeNode>();
	const rootOf = new Map<string, SessionTreeNode>();
	const lines = new Map<string, Line>();
	let leaf: string | undefined;
	for (const { hash, parent, names, head, summary } of rows) {
		const refs = [];
		if (head) refs.push("HEAD");
		// Neither is a valid ref name.
		if (hash === current) refs.push("*");
		else if (tips.has(hash) && !names.length) refs.push("?");
		refs.push(...names);
		if (hash === current || (head && !leaf)) leaf = hash;
		const [, kind, text] = /^(?:message: )?([\w-]+): ?(.*)$/s.exec(summary) ?? [, "?", summary];
		lines.set(hash, { refs, kind, text: text.replace(/[\x00-\x1f\x7f-\x9f]/g, " ") });
		const base = { id: hash, parentId: parent, timestamp: "" };
		const node: SessionTreeNode = {
			// Only for TreeList's filters; drawLine renders every node.
			entry: kind === "user"
				? { ...base, type: "message", message: { role: "user", timestamp: 0, content: "" } }
				: { ...base, type: "custom_message", customType: kind, content: "", display: true },
			// The refs filter tests label !== undefined, but TreeList draws only a truthy one.
			label: refs.length ? "" : undefined,
			children: [],
		};
		nodes.set(hash, node);
		// A range can omit the parent of its root.
		const ancestor = parent ? nodes.get(parent) : undefined;
		(ancestor?.children ?? roots).push(node);
		rootOf.set(hash, (parent && rootOf.get(parent)) || node);
	}
	return { roots, nodes, rootOf, leaf, lines };
}

type Line = { refs: string[]; kind: string; text: string };

const kindColor: Record<string, ThemeColor> = {
	user: "accent", assistant: "success",
	function_call: "muted", function_call_output: "muted", reasoning: "muted",
};

// Like git log --oneline --decorate.
function drawLine(theme: Theme, hash: string, { refs, kind, text }: Line) {
	const yellow = (s: string) => theme.fg("warning", s);
	const decoration = refs.length
		? yellow(" (") + refs.map(r => theme.fg("mdLink", r)).join(yellow(", ")) + yellow(")") : "";
	return `${yellow(hash.slice(0, 7))}${decoration} ${theme.fg(kindColor[kind] ?? "dim", `[${kind}]`)} ${text}`;
}

class SibTreeView {
	// Let TreeList handle PageUp/PageDown instead of scrolling the transcript.
	capturesViewportInput = true;
	private tui: TUI;
	private theme: Theme;
	private forest: Forest;
	private opts: ViewOptions;
	private done: (pick?: Pick) => void;
	private notify: (msg: string) => void;
	private isRefsKey: (data: string) => boolean;
	private focus?: SessionTreeNode;
	private refsOnly = false;
	private list: TreeList;

	constructor(tui: TUI, theme: Theme, forest: Forest, opts: ViewOptions,
		done: (pick?: Pick) => void, notify: (msg: string) => void, isRefsKey: (data: string) => boolean) {
		this.isRefsKey = isRefsKey;
		this.tui = tui;
		this.theme = theme;
		this.forest = forest;
		this.opts = opts;
		this.done = done;
		this.notify = notify;
		this.focus = opts.focus ? forest.nodes.get(opts.focus) : undefined;
		this.list = this.rebuild(opts.select ?? forest.leaf);
	}

	private rebuild(selected?: string) {
		const { roots, rootOf, leaf } = this.forest;
		const root = this.focus && rootOf.get(this.focus.entry.id);
		const active = leaf && (!root || rootOf.get(leaf) === root) ? leaf : null;
		const selector = new TreeSelectorComponent(root ? [root] : roots, active, this.tui.terminal.rows,
			hash => this.done({ action: "load", hash }), () => this.done(), undefined, selected,
			this.refsOnly ? "labeled-only" : "default");
		const list = selector.getTreeList();
		const line = (node: SessionTreeNode) => this.forest.lines.get(node.entry.id)!;
		// TreeList has no hook for drawing an entry.
		Object.assign(list, {
			getEntryDisplayText: (node: SessionTreeNode, selected: boolean) => {
				const text = drawLine(this.theme, node.entry.id, line(node));
				return selected ? this.theme.bold(text) : text;
			},
			getSearchableText: (node: SessionTreeNode) => {
				const { refs, kind, text } = line(node);
				return [node.entry.id, ...refs, kind, text].join(" ");
			},
		});
		list.onLabelEdit = hash => this.done({ action: "save", hash });
		list.onCopy = () => {
			const hash = list.getSelectedNode()?.entry.id;
			if (hash) copyToClipboard(hash).catch(e => this.notify(String(e)));
		};
		return list;
	}

	private toggleRefs() {
		this.refsOnly = !this.refsOnly;
		this.list = this.rebuild(this.list.getSelectedNode()?.entry.id);
	}

	private toggleFocus() {
		const selected = this.list.getSelectedNode()?.entry.id;
		if (this.focus) this.focus = undefined;
		else if (selected) this.focus = this.forest.nodes.get(selected);
		else return;
		this.list = this.rebuild(selected);
	}

	private title() {
		const hash = this.focus?.entry.id ?? "";
		const name = this.forest.lines.get(hash)?.refs.join(", ") || hash.slice(0, 7);
		const scope = this.opts.range ? "[range]"
			: this.focus ? `[focused (${name})] Tab:all` : "[all] Tab:focus";
		const refs = this.refsOnly ? " [refs]" : "";
		return this.theme.fg("accent", "Sib tree") + ` ${scope}${refs}  /` + this.list.getSearchQuery();
	}

	render(width: number) {
		const hints = [keyHint("tui.select.confirm", "load"), keyHint("app.tree.editLabel", "save as"),
			this.refsOnly ? this.theme.fg("accent", `${keyText("app.tree.filter.labeledOnly")} refs`)
				: keyHint("app.tree.filter.labeledOnly", "refs"),
			keyHint("app.message.copy", "copy hash"),
			keyHint("tui.select.cancel", "close")].join("  ");
		return [truncateToWidth(this.title(), width), ...this.list.render(width), truncateToWidth(hints, width)];
	}

	invalidate() {
		this.list.invalidate();
	}

	handleInput(data: string) {
		if (!this.opts.range && matchesKey(data, "tab")) this.toggleFocus();
		else if (this.isRefsKey(data)) this.toggleRefs();
		else this.list.handleInput(data);
		this.tui.requestRender();
	}
}

function pickChain(ctx: ExtensionCommandContext, forest: Forest, opts: ViewOptions) {
	return ctx.ui.custom<Pick | undefined>((tui, theme, keys, done) =>
		new SibTreeView(tui, theme, forest, opts, done, msg => ctx.ui.notify(msg, "error"),
			data => keys.matches(data, "app.tree.filter.labeledOnly")));
}

/* Commands */

async function checkout(ctx: ExtensionCommandContext, hash: string) {
	await ctx.waitForIdle();
	const chain = await readChain(hash);
	const registry = ctx.modelRegistry;
	const apiOf: ApiOf = (provider, model) => registry.find(provider, model)?.api;
	await ctx.newSession({
		async setup(sm) {
			for (const { hash, message } of toPiMessages(chain, apiOf)) session.anchors.set(sm.appendMessage(message), hash);
			session.tips.add(hash);
		},
	});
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

	const rows = await readGraph(range ? [args] : ["--all", ...session.tips]);
	if (!rows.length) return ctx.ui.notify("No Sib history in this range", "info");
	const pick = await pickChain(ctx, buildForest(rows, session.tips, current),
		// Reverse topological order puts the range tip last.
		{ focus: range ? undefined : current, select: range ? rows.at(-1)!.hash : undefined, range });

	if (pick?.action === "load") await checkout(ctx, pick.hash);
	if (pick?.action === "save") await saveAs(ctx, pick.hash);
}

export default function (pi: ExtensionAPI) {
	pi.on("turn_end", (_, ctx) => sync(ctx));
	pi.on("agent_settled", (_, ctx) => sync(ctx));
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
